// csrc/motor_pair.cpp

#include "csrc/motor_pair.hpp"

#include <chrono>

#include "csrc/log.hpp"

namespace csrc {

namespace {
/// 包装 TtPidChassis 为 MotorPair（TtPidChassis 本身即满足接口语义）
class TtPidMotorPair : public MotorPair {
public:
    explicit TtPidMotorPair(std::unique_ptr<TtPidChassis> chassis) : chassis_(std::move(chassis)) {}

    void set_speed(int left, int right) override { chassis_->set_speed(left, right); }
    void get_speeds(int& l, int& r) override { chassis_->get_speeds(l, r); }
    void brake() override { chassis_->brake(); }
    void sleep() override { chassis_->sleep(); }
    void close() override { chassis_->close(); }
    bool reinitialize() override { return chassis_->reinitialize(); }
    void get_encoder(int& c1, int& c2) override { chassis_->get_encoder(c1, c2); }
    void move_distance(uint8_t dir, uint8_t speed, int32_t target) override {
        chassis_->move_distance(dir, speed, target);
    }
    void send_cmd_noresp(uint8_t cmd, const uint8_t* payload, size_t len) override {
        chassis_->send_cmd_noresp(cmd, payload, len);
    }
    bool ping() override { return chassis_->ping(); }
    int move_state() const override { return chassis_->move_state(); }

private:
    std::unique_ptr<TtPidChassis> chassis_;
};

constexpr int64_t kPingIntervalMs = 1500;   // 已连接时的心跳间隔
constexpr int kPingFailsBeforeDrop = 2;     // 连续几次 ping 失败判定掉线
constexpr int64_t kBackoffBaseMs = 500;     // 重连退避起点
constexpr int64_t kBackoffCapMs = 30000;    // 重连退避上限
}  // namespace

// ─────────────────── AutoReconnectMotorPair ───────────────────

AutoReconnectMotorPair::AutoReconnectMotorPair(std::string port, int baudrate, int ppr,
                                               const std::string& backend, bool swap_lr,
                                               bool invert_left, bool invert_right)
    : backend_(backend),
      port_(std::move(port)),
      baudrate_(baudrate),
      ppr_(ppr),
      swap_lr_(swap_lr),
      invert_left_(invert_left),
      invert_right_(invert_right) {
    // active_ 初始就是空的 —— **没有 mock 兜底**（2026-09-18 删除）。
    // 以前这里塞的是 MockMotorPair：配置坏了（config.toml 为空 → backend 取默认 "dev"）
    // 或者串口连不上时，指令全被 mock 吞掉，车不动而界面/接口都不报错。
    // 现在"没有真底盘"就是一个可观测的状态：指令丢弃 + ERROR + /api/motor/status 报未连接。
    if (backend_ == "tt_pid") {
        enabled_ = true;
        // 后台立刻尝试首次连接（构造不阻塞、不抛异常 → 服务必然能起）
        worker_ = std::thread([this] { worker_loop(); });
        CAM_INFO("[motor] auto-reconnect enabled (port=%s baud=%d ppr=%d)",
                 port_.c_str(), baudrate_, ppr_);
    } else {
        // 不认识的 backend（含老配置里的 "dev"）：明确报错，绝不"假装能动"。
        // enabled_ 仍置 true，是为了让 /api/motor/status 报出"未连接"这一状态 ——
        // 界面只在 enabled && !connected 时才提示"底盘未连接"，否则又是一次静默失败。
        std::lock_guard<std::mutex> lk(mu_);
        enabled_ = true;
        error_ = "backend=\"" + backend_ + "\" 不支持（mock 已移除，只认 tt_pid）";
        CAM_ERROR("[motor] backend=\"%s\" 不支持：mock 已移除，只认 tt_pid —— 不会驱动底盘",
                  backend_.c_str());
    }
}

AutoReconnectMotorPair::~AutoReconnectMotorPair() { close(); }

std::shared_ptr<MotorPair> AutoReconnectMotorPair::active() const {
    std::lock_guard<std::mutex> lk(mu_);
    return active_;
}

// ── 转发方法：active() 可能为空（底盘没连上）—— 空就丢弃指令并告警，绝不假装能动 ──

void AutoReconnectMotorPair::warn_if_no_chassis(const char* what) {
    bool should_log = false;
    {
        std::lock_guard<std::mutex> lk(mu_);
        auto now = std::chrono::steady_clock::now();
        if (now - no_chassis_warn_at_ >= std::chrono::seconds(1)) {
            no_chassis_warn_at_ = now;
            should_log = true;
        }
    }
    if (should_log)
        CAM_ERROR("[motor] %s 被丢弃：底盘未连接（%s）—— 车不会动", what, port_.c_str());
}

// ── 接线标定：上层逻辑 (left,right) ↔ 底盘物理通道 ──
// 正常线序 = 通道1 接左轮、通道2 接右轮、两路 + 都是前进（这是底盘固件 move_distance 那套
// dir 约定的唯一自洽解，见 move_distance 里的注释）。成员存的是这台车相对正常线序的偏差：
//   invert_left/right_    那**一个轮子**的电机极性接反 → 按轮子取反（与 swap_lr 无关）
//   swap_lr_              左右插头插错座 → 取反之后再对调通道
// 顺序是"先按轮子取反、再对调通道"，所以现场判读两条各自独立：点前进时哪个轮子往后退就填
// 哪个 invert；左右转反了才填 swap_lr。反过来写（先对调再取反）会让 invert 的含义变成
// "哪个通道"，必须先判明插头有没有插错才能填对 —— 一台车填错、OTA 又保留 config.toml，
// 就会把错标定带过整个升级。
void AutoReconnectMotorPair::to_phys(int& l, int& r) const {
    if (invert_left_)  l = -l;
    if (invert_right_) r = -r;
    if (swap_lr_.load(std::memory_order_relaxed)) { const int t = l; l = r; r = t; }
}

// 回读必须是下发的**逆序**（先还原对调、再还原按轮子取反）。以前两段写成一模一样是对的：
// 只有"对调"和"两路同反"两个开关时它们各自是对合且可交换，复合起来是自逆的；一旦允许
// 单通道取反就不再自逆 —— 抄下发那段会把闭环 PID 的转速反馈算反，速度环越追越偏。
void AutoReconnectMotorPair::from_phys(int& l, int& r) const {
    if (swap_lr_.load(std::memory_order_relaxed)) { const int t = l; l = r; r = t; }
    if (invert_left_)  l = -l;
    if (invert_right_) r = -r;
}

void AutoReconnectMotorPair::set_speed(int left, int right) {
    auto p = active();
    if (!p) {
        if (left != 0 || right != 0) warn_if_no_chassis("set_speed");
        return;
    }
    int l = left, r = right;
    to_phys(l, r);
    p->set_speed(l, r);
}

void AutoReconnectMotorPair::get_speeds(int& l, int& r) {
    auto p = active();
    if (!p) { l = 0; r = 0; return; }
    p->get_speeds(l, r);
    from_phys(l, r);
}

void AutoReconnectMotorPair::brake() {
    auto p = active();
    if (!p) return;   // 没连上就没什么可刹的（真实底盘失联时它自己会停）
    p->brake();
}

void AutoReconnectMotorPair::sleep() {
    auto p = active();
    if (!p) return;
    p->sleep();
}

void AutoReconnectMotorPair::get_encoder(int& c1, int& c2) {
    auto p = active();
    if (!p) { c1 = 0; c2 = 0; return; }
    p->get_encoder(c1, c2);
}

void AutoReconnectMotorPair::move_distance(uint8_t dir, uint8_t speed, int32_t target) {
    auto p = active();
    if (!p) { warn_if_no_chassis("move_distance"); return; }
    // dir: 0=forward 1=backward 2=left 3=right（见 control_service）。
    // 固件的 dir 就是四种通道符号组合（172.16.11.14 实测：0=(+,+) 1=(-,-) 2=(-,+) 3=(+,-)，
    // 和 CMD_SET_SPEEDS 同一套通道号约定、不做镜像补偿），所以标定对 dir 的作用必须等于
    // 同一套变换作用在符号上，而不是另写一张表 —— 由此自动导出：
    //   swap_lr=true → {2↔3}；invert=both → {0↔1, 2↔3}；
    //   invert=left → {0↔2, 1↔3}；invert=right → {0↔3, 1↔2}。
    if (dir > 3) { p->move_distance(dir, speed, target); return; }  // 未知 dir 原样转发
    static const int8_t kSign[4][2] = {{1, 1}, {-1, -1}, {-1, 1}, {1, -1}};
    int a = kSign[dir][0], b = kSign[dir][1];
    to_phys(a, b);
    uint8_t d = dir;
    for (uint8_t i = 0; i < 4; i++) {
        if (kSign[i][0] == a && kSign[i][1] == b) { d = i; break; }
    }
    p->move_distance(d, speed, target);
}

void AutoReconnectMotorPair::send_cmd_noresp(uint8_t cmd, const uint8_t* payload, size_t len) {
    auto p = active();
    if (!p) return;
    p->send_cmd_noresp(cmd, payload, len);
}

bool AutoReconnectMotorPair::ping() {
    auto p = active();
    if (!p) return false;      // 没连上就是不通（基类默认恒 true 会骗人）
    return p->ping();
}

int AutoReconnectMotorPair::move_state() const {
    // 没连上 → -1（"没有状态源"，调用方据此退化成等停稳，见 services.cpp 的 move_distance）
    auto p = active();
    if (!p) return -1;
    return p->move_state();
}

MotorLinkStatus AutoReconnectMotorPair::link_status() const {
    std::lock_guard<std::mutex> lk(mu_);
    MotorLinkStatus st;
    st.backend = backend_;
    st.enabled = enabled_;
    st.connected = connected_;
    // state：connected / reconnecting（tt_pid 正在重连）/ error（backend 就不对）
    st.state = connected_ ? "connected"
                          : (backend_ == "tt_pid" ? "reconnecting" : "error");
    st.attempts = attempts_;
    st.error = error_;
    return st;
}

/// 断开当前真实驱动（active_ 置空、连接状态清零）。
/// expected=nullptr 无条件断；非空时仅当 active_ 仍是 expected 才断（防误杀新链）。
bool AutoReconnectMotorPair::drop(const std::shared_ptr<MotorPair>& expected) {
    std::shared_ptr<MotorPair> old;
    {
        std::lock_guard<std::mutex> lk(mu_);
        if (expected && active_ != expected) return false;  // 已被他人重连/替换
        old = std::move(active_);
        active_ = nullptr;
        connected_ = false;
    }
    if (old) {
        CAM_INFO("[motor] link dropped");
        old->close();
    }
    return true;
}

/// 打断退避/心跳并立刻重连（异步：断开 → worker 马上重试）
void AutoReconnectMotorPair::request_reconnect() {
    {
        std::lock_guard<std::mutex> attempt_lk(attempt_mu_);
        drop(nullptr);
        std::lock_guard<std::mutex> lk(mu_);
        wake_ = true;
    }
    cv_.notify_all();
}

bool AutoReconnectMotorPair::reinitialize() {
    // 语义：已连上 → 原地重发 INIT/CONFIG（清 PID/编码器，不掉线不打断运行）；
    // 未连上或原地重发失败 → 断开并完整重连一次（自愈）。
    // backend 不对（含老配置的 "dev"）没什么可重连的：mock 已移除，只有真底盘一条路。
    if (backend_ != "tt_pid") return false;
    std::lock_guard<std::mutex> attempt_lk(attempt_mu_);
    std::shared_ptr<MotorPair> cur;
    {
        std::lock_guard<std::mutex> lk(mu_);
        if (connected_) cur = active_;
    }
    if (cur && cur->reinitialize()) {
        return true;  // 链路健康：原地 INIT/CONFIG 成功
    }
    drop(cur);  // 仅当还是同一条链才断（防误杀并发重连的新链）
    bool ok = try_connect();
    {
        std::lock_guard<std::mutex> lk(mu_);
        wake_ = true;  // 让 worker 立即感知当前状态（连上→维护，失败→继续重试）
    }
    cv_.notify_all();
    return ok;
}

void AutoReconnectMotorPair::close() {
    {
        std::lock_guard<std::mutex> lk(mu_);
        stop_ = true;
        wake_ = true;
    }
    cv_.notify_all();
    if (worker_.joinable()) worker_.join();
    drop(nullptr);
}

/// 同步尝试建连一次（attempt_mu_ 持有时调用）。
/// 成功后切 active_ 到真实驱动并清零错误计数。
bool AutoReconnectMotorPair::try_connect() {
    auto chassis = std::make_unique<TtPidChassis>(port_, baudrate_, ppr_, 20000);
    if (!chassis->ok()) {
        std::lock_guard<std::mutex> lk(mu_);
        attempts_++;
        error_ = chassis->error().empty() ? "ESP32 init failed" : chassis->error();
        CAM_WARN("[motor] connect attempt #%d failed: %s", attempts_, error_.c_str());
        return false;
    }
    auto real = std::make_shared<TtPidMotorPair>(std::move(chassis));
    std::shared_ptr<MotorPair> old;
    {
        std::lock_guard<std::mutex> lk(mu_);
        old = std::move(active_);
        active_ = real;
        connected_ = true;
        attempts_ = 0;
        error_.clear();
    }
    if (old) old->close();   // 换掉的那条旧链路（以前这里还要排除 mock）
    CAM_INFO("[motor] ✓ real chassis connected (%s)", port_.c_str());
    return true;
}

void AutoReconnectMotorPair::wait_cancelable(int64_t ms) {
    std::unique_lock<std::mutex> lk(mu_);
    const auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(ms);
    while (!stop_ && !wake_) {
        // 分段等待，保证 stop/wake 的响应延迟 ~≤250ms
        const auto now = std::chrono::steady_clock::now();
        if (now >= until) break;
        auto remain = std::chrono::duration_cast<std::chrono::milliseconds>(until - now);
        if (remain.count() > 250) remain = std::chrono::milliseconds(250);
        cv_.wait_for(lk, remain);
    }
    if (wake_) wake_ = false;
}

void AutoReconnectMotorPair::worker_loop() {
    if (!enabled_) return;

    while (true) {
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (stop_) return;
            wake_ = false;
        }

        // ── 未连接 → 尝试建连；已连接（如 reinitialize 刚连上）→ 直接维护 ──
        bool connected;
        {
            std::lock_guard<std::mutex> lk(mu_);
            connected = connected_;
        }
        if (!connected) {
            {
                std::lock_guard<std::mutex> attempt_lk(attempt_mu_);
                if (try_connect()) connected = true;
            }
            if (!connected) {
                int64_t backoff;
                {
                    std::lock_guard<std::mutex> lk(mu_);
                    backoff = kBackoffBaseMs << (attempts_ > 0 ? (attempts_ - 1) : 0);
                    if (backoff > kBackoffCapMs) backoff = kBackoffCapMs;
                }
                wait_cancelable(backoff);  // 可被 request_reconnect/close 打断
                continue;
            }
        }

        // ── 已连接：周期探活，连续失败判定掉线 → 回到连接循环 ──
        int fails = 0;
        while (true) {
            {
                std::lock_guard<std::mutex> lk(mu_);
                if (stop_) return;
                if (wake_) {  // request_reconnect：立刻重连
                    wake_ = false;
                    break;
                }
            }
            auto p = active();
            bool alive = p && p->ping();
            if (!alive) {
                if (++fails >= kPingFailsBeforeDrop) {
                    CAM_WARN("[motor] heartbeat lost %d times → reconnecting", fails);
                    std::lock_guard<std::mutex> attempt_lk(attempt_mu_);
                    drop(p);  // 只断自己探测的这条链路
                    break;
                }
            } else {
                fails = 0;
            }
            wait_cancelable(kPingIntervalMs);
        }
    }
}

std::unique_ptr<MotorPair> create_motor_pair(const std::string& port,
                                             const std::string& backend,
                                             int baudrate, int ppr, bool swap_lr,
                                             bool invert_left, bool invert_right) {
    // mock 已删除：只认 tt_pid。其它值直接交给代理去报错（"不假装能动"），
    // 而不是像以前那样静默换成一个吞指令的 mock。
    return std::make_unique<AutoReconnectMotorPair>(port, baudrate, ppr, backend,
                                                    swap_lr, invert_left, invert_right);
}

}  // namespace csrc
