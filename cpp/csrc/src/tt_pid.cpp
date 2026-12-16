// csrc/tt_pid.cpp

#include "csrc/tt_pid.hpp"

#include <chrono>
#include <cstring>
#include <thread>

#include "csrc/log.hpp"

namespace csrc {

TtPidChassis::TtPidChassis(const std::string& port, int baudrate, int ppr, int pwm_freq)
    : ppr_(ppr), pwm_freq_(pwm_freq) {
    if (!ser_.open(port, baudrate, 0.1)) {
        err_ = "open " + port + " failed: " + ser_.error();
        CAM_WARN("[tt_pid] %s", err_.c_str());
        return;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(500));  // 等 ESP32 枚举
    ser_.clear_input();

    if (!init_chassis()) {
        err_ = "ESP32 init failed";
        CAM_WARN("[tt_pid] %s", err_.c_str());
        return;
    }
    if (!config(ppr, pwm_freq)) {
        err_ = "ESP32 config failed";
        CAM_WARN("[tt_pid] %s", err_.c_str());
        return;
    }
    ok_ = true;
    CAM_INFO("[tt_pid] ✓ port opened, ppr=%d pwm_freq=%d", ppr, pwm_freq);
}

TtPidChassis::~TtPidChassis() { close(); }

void TtPidChassis::close() { ser_.close(); }

bool TtPidChassis::init_chassis() {
    int rsp = send_cmd(CMD_INIT, nullptr, 0, nullptr, nullptr);
    return rsp == RSP_ACK;
}

bool TtPidChassis::config(int ppr, int pwm_freq) {
    // struct.pack(">HH", ppr, pwm_freq) — 2 个大端 u16
    uint8_t payload[4] = {
        (uint8_t)(ppr >> 8), (uint8_t)ppr,
        (uint8_t)(pwm_freq >> 8), (uint8_t)pwm_freq,
    };
    int rsp = send_cmd(CMD_CONFIG, payload, sizeof payload, nullptr, nullptr);
    return rsp == RSP_ACK;
}

void TtPidChassis::send_cmd_noresp(uint8_t cmd, const uint8_t* payload, size_t len) {
    if (!ok_) return;
    std::lock_guard<std::mutex> lk(io_mu_);
    uint8_t chk = cmd ^ (uint8_t)len;
    for (size_t i = 0; i < len; i++) chk ^= payload[i];

    uint8_t frame[260];
    frame[0] = FRAME_H1;
    frame[1] = FRAME_H2;
    frame[2] = cmd;
    frame[3] = (uint8_t)len;
    if (len) std::memcpy(frame + 4, payload, len);
    frame[4 + len] = chk;

    ser_.clear_input();  // 发前清输入缓冲，防残留干扰
    if (!ser_.write(frame, 4 + len + 1)) {
        CAM_WARN("[tt_pid] tx 0x%02X write failed", cmd);
    }
    if (csrc::log_level() >= csrc::LogLevel::Debug) {
        char hex[64];
        size_t n = 4 + len + 1;
        for (size_t i = 0; i < n && i * 3 + 2 < sizeof hex; i++) {
            snprintf(hex + i * 3, sizeof hex - i * 3, "%02X ", frame[i]);
        }
        CAM_DEBUG("[tt_pid/tx] 0x%02X len=%zu -> %s", cmd, len, hex);
    }
}

bool TtPidChassis::recv_frame(uint8_t* rsp, uint8_t* payload, size_t* payload_len, double timeout) {
    uint8_t header[4];
    if (!ser_.read_exact(header, 4)) {
        CAM_DEBUG("[tt_pid/rx] header timeout");
        return false;
    }
    if (header[0] != FRAME_H1 || header[1] != FRAME_H2) {
        CAM_DEBUG("[tt_pid/rx] bad header %02X %02X", header[0], header[1]);
        return false;
    }
    uint8_t cmd = header[2];
    uint8_t len = header[3];

    uint8_t tmp[256];
    if (len && !ser_.read_exact(tmp, len)) return false;
    if (payload && payload_len && len <= *payload_len) {
        std::memcpy(payload, tmp, len);
        *payload_len = len;
    } else if (payload_len) {
        *payload_len = len;
    }

    uint8_t chk_b;
    if (!ser_.read_exact(&chk_b, 1)) return false;
    uint8_t expected = cmd ^ len;
    for (size_t i = 0; i < len; i++) expected ^= tmp[i];
    if (expected != chk_b) {
        CAM_DEBUG("[tt_pid/rx] chk mismatch");
        return false;
    }
    if (rsp) *rsp = cmd;
    return true;
}

int TtPidChassis::send_cmd(uint8_t cmd, const uint8_t* payload, size_t len,
                           uint8_t* rsp_payload, size_t* rsp_len, double timeout) {
    if (!ok_ && cmd != CMD_INIT && cmd != CMD_CONFIG) return -1;
    std::lock_guard<std::mutex> lk(io_mu_);
    ser_.clear_input();
    uint8_t chk = cmd ^ (uint8_t)len;
    for (size_t i = 0; i < len; i++) chk ^= payload[i];
    uint8_t frame[260];
    frame[0] = FRAME_H1;
    frame[1] = FRAME_H2;
    frame[2] = cmd;
    frame[3] = (uint8_t)len;
    if (len) std::memcpy(frame + 4, payload, len);
    frame[4 + len] = chk;
    if (!ser_.write(frame, 4 + len + 1)) return -1;

    // 不再"收到任意 ACK 就当成功"：Starry 上 tcflush(TCIFLUSH) 不会丢弃已排队
    // 输入，缓冲里可能残留其它命令的应答帧，取第一帧会把上一条命令的结果当成本
    // 条的。这里在超时窗口内连续取帧，只接受真正属于本条命令的应答：
    //   - RSP_ACK / RSP_NACK 且 payload[0] == cmd（固件 sendAck/sendNack 回显命令号）
    //   - cmd 本身（GET_ENCODER 这类查询命令用命令号作为应答字）
    // 其余帧（旧命令的 ACK/STATUS）直接丢弃并继续读。
    size_t cap = (rsp_payload && rsp_len) ? *rsp_len : 0;
    const auto deadline = std::chrono::steady_clock::now() +
                          std::chrono::duration_cast<std::chrono::steady_clock::duration>(
                              std::chrono::duration<double>(timeout > 0 ? timeout : 0.2));
    size_t skipped = 0;
    for (;;) {
        uint8_t payload_buf[256];
        size_t plen = sizeof payload_buf;
        uint8_t rsp = 0;
        if (!recv_frame(&rsp, payload_buf, &plen, timeout)) break;
        bool matched = (rsp == cmd) || ((rsp == RSP_ACK || rsp == RSP_NACK) && plen >= 1 &&
                                        payload_buf[0] == cmd);
        if (!matched) {
            skipped++;
            if (std::chrono::steady_clock::now() >= deadline) break;
            continue;
        }
        if (rsp_payload && rsp_len) {
            size_t n = plen < cap ? plen : cap;
            std::memcpy(rsp_payload, payload_buf, n);
            *rsp_len = plen;
        }
        return rsp;
    }
    CAM_DEBUG("[tt_pid] cmd 0x%02X: no matching response (skipped %zu stale frame(s))", cmd,
              skipped);
    return -1;
}

void TtPidChassis::set_speed(int left, int right) {
    int l = left < -100 ? -100 : (left > 100 ? 100 : left);
    int r = right < -100 ? -100 : (right > 100 ? 100 : right);
    // struct.pack(">hh", left, right) — 2 个大端 i16
    uint8_t payload[4] = {
        (uint8_t)(l >> 8), (uint8_t)l,
        (uint8_t)(r >> 8), (uint8_t)r,
    };
    send_cmd_noresp(CMD_SET_SPEEDS, payload, 4);
}

void TtPidChassis::brake() {
    send_cmd_noresp(CMD_BRAKE, (const uint8_t*)"\x02", 1);
}

void TtPidChassis::sleep() {
    send_cmd_noresp(CMD_STOP, (const uint8_t*)"\x02", 1);
}

bool TtPidChassis::reinitialize() {
    if (!ok_) return false;
    bool a = init_chassis();
    bool b = config(ppr_, pwm_freq_);
    return a && b;
}

void TtPidChassis::get_speeds(int& left_rpm, int& right_rpm) {
    left_rpm = right_rpm = 0;
    if (!ok_) return;
    std::lock_guard<std::mutex> lk(io_mu_);
    // ESP32 固件 GET_STATUS(0x21) 响应:
    //   [state, m1_hi, m1_lo, m2_hi, m2_lo, distActive, distResult]
    // 不依赖 tcflush(TCIFLUSH)：Starry 上它不会丢弃已排队输入，缓冲里可能还有
    // 上一条命令的 ACK 或历史 STATUS。这里在超时窗口内连续取帧，直到拿到本次
    // 请求的 STATUS 应答（固件对 GET_STATUS 只回 STATUS，0x80 一定是别的命令的 ACK）。
    uint8_t chk = CMD_GET_STATUS ^ 0;
    uint8_t frame[5] = {FRAME_H1, FRAME_H2, CMD_GET_STATUS, 0, chk};
    if (!ser_.write(frame, sizeof frame)) return;

    const auto deadline = std::chrono::steady_clock::now() +
                          std::chrono::duration_cast<std::chrono::steady_clock::duration>(
                              std::chrono::duration<double>(0.1));
    size_t skipped = 0;
    uint8_t last_rsp = 0;
    size_t last_len = 0;
    for (;;) {
        uint8_t payload[7];
        size_t plen = sizeof payload;
        uint8_t rsp = 0;
        if (!recv_frame(&rsp, payload, &plen, 0.1)) break;
        last_rsp = rsp;
        last_len = plen;
        if (rsp != RSP_STATUS || plen < 5) {
            skipped++;
            if (std::chrono::steady_clock::now() >= deadline) break;
            continue;
        }
        left_rpm = (int)(int16_t)(((uint16_t)payload[1] << 8) | payload[2]);
        right_rpm = (int)(int16_t)(((uint16_t)payload[3] << 8) | payload[4]);

        // 闭环状态缓存（新固件 7B 回包；旧固件 5B 时保持 0=未知）
        if (plen >= 7) {
            int active = payload[5] != 0;
            int result = payload[6];  // 0 无/运行中, 1 done, 2 aborted
            move_state_ = active ? 1 : (result == 1 ? 2 : (result == 2 ? 3 : 0));
        }
        return;
    }
    CAM_DEBUG("[tt_pid] GET_STATUS failed (rsp=0x%02X len=%zu, skipped %zu stale frame(s))",
              last_rsp, last_len, skipped);
}

void TtPidChassis::get_encoder(int& c1, int& c2) {
    c1 = c2 = 0;
    if (!ok_) return;
    uint8_t payload[8];
    size_t plen = sizeof payload;
    int rsp = send_cmd(CMD_GET_ENCODER, nullptr, 0, payload, &plen);
    (void)rsp;
    if (plen >= 8) {
        c1 = (int)(int32_t)(((uint32_t)payload[0] << 24) | ((uint32_t)payload[1] << 16) |
                            ((uint32_t)payload[2] << 8) | payload[3]);
        c2 = (int)(int32_t)(((uint32_t)payload[4] << 24) | ((uint32_t)payload[5] << 16) |
                            ((uint32_t)payload[6] << 8) | payload[7]);
    }
}

bool TtPidChassis::ping() {
    if (!ok_) return false;
    std::lock_guard<std::mutex> lk(io_mu_);
    ser_.clear_input();
    uint8_t chk = CMD_GET_STATUS ^ 0;
    uint8_t frame[5] = {FRAME_H1, FRAME_H2, CMD_GET_STATUS, 0, chk};
    if (!ser_.write(frame, sizeof frame)) {
        CAM_WARN("[tt_pid] ping: tx write failed");
        return false;
    }

    uint8_t payload[7];
    size_t plen = sizeof payload;
    uint8_t rsp = 0;
    // 超时放宽到 0.5s：单核忙时 0.15s 太容易假失败（真失联由 ESP32 看门狗兜底）
    if (!recv_frame(&rsp, payload, &plen, 0.5) || rsp != RSP_STATUS || plen < 1) {
        CAM_WARN("[tt_pid] ping: no reply within 0.5s (rsp=0x%02X len=%zu) — 串口瞬时没回包",
                 rsp, plen);
        return false;
    }
    // 关键：仅"有应答"不够——ESP32 重启后处于 UNINIT(0)/IDLE(1) 也会应答 GET_STATUS，
    // 但固件对速度命令要求 sysState >= READY(2)。状态未就绪视为掉线，交给自动重连
    // 重新走 INIT/CONFIG（否则命令被固件 NACK、车不动，只能靠手动 reinitialize）。
    // 稳态只有 READY(2)/RUNNING(3)；SYS_ERROR(4)/AUTO_TUNE(5) 也按未就绪处理。
    uint8_t st = payload[0];
    if (st != 2 && st != 3) {
        CAM_WARN("[tt_pid] ping: ESP32 state=%u not READY/RUNNING — 已被看门狗停(IDLE)或异常，需 INIT/CONFIG",
                 st);
        return false;
    }
    return true;
}

void TtPidChassis::move_distance(uint8_t dir, uint8_t speed, int32_t target) {
    // struct.pack(">BBi", d, speed, target) — dir(1) speed(1) target(4B 大端)
    uint8_t payload[6] = {
        dir, speed,
        (uint8_t)(target >> 24), (uint8_t)(target >> 16),
        (uint8_t)(target >> 8), (uint8_t)target,
    };
    send_cmd_noresp(CMD_MOVE_DISTANCE, payload, 6);
    CAM_INFO("[tt_pid] CMD_MOVE_DISTANCE dir=%u speed=%u target=%d", dir, speed, target);
}

}  // namespace csrc
