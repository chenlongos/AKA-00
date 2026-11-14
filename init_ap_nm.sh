#!/bin/bash
# =============================================================================
# 开机自动创建 chenlong-robot-xxxx 热点（基于 NetworkManager AP 模式）
#
# 背景: init_ap_web.sh 依赖 hostapd，但本机未安装 hostapd 且当前无外网可安装；
#       实测无线网卡驱动支持 AP 模式，NetworkManager 的共享(shared)AP 可直接用。
#
# 网卡: 不写死 wlan0，开机自动发现第一块 wifi 设备（nmcli 查 DEVICE,TYPE），
#       找不到时依次退回 wlan1/wlan0；实际接口名会同步写进 NM profile 的
#       connection.interface-name，保证整卡克隆到别的车后仍能工作。
#
# 约定: SSID 后缀沿用 init_ap_web.sh 的既有规则（无线网卡 MAC 去冒号后取末段
#       做取模 +1），得到 6 位编号，同一块板每次开机结果相同。
#
# 信道: 开机时扫描周边 2.4GHz AP，在 1/6/11 中选占用最少的；结果相同或扫描
#       失败则随机选一个。信道只在开机时决定一次，运行期间不跳变，选择原因
#       写入日志（journalctl -u chenlong-ap）。
# =============================================================================
set -e

IFACE=""
CON_NAME="chenlong-ap"
AP_ADDR="192.168.4.1/24"
IW="/usr/sbin/iw"

# 日志走 stderr，避免污染 pick_channel 的命令替换输出
log() { echo "[ap] $*" >&2; }

# 自动发现无线网卡：优先 nmcli 报告的 wifi 设备，其次 wlan1/wlan0
discover_iface() {
    local dev
    dev=$(nmcli -t -f DEVICE,TYPE device 2>/dev/null | awk -F: '$2=="wifi"{print $1; exit}')
    if [ -z "$dev" ]; then
        for dev in wlan1 wlan0; do
            [ -d "/sys/class/net/${dev}" ] && break
            dev=""
        done
    fi
    echo "$dev"
}

# 等待无线接口出现（驱动加载可能晚于本服务）
for _ in $(seq 1 30); do
    IFACE=$(discover_iface)
    [ -n "$IFACE" ] && [ -d "/sys/class/net/${IFACE}" ] && break
    IFACE=""
    sleep 1
done
[ -n "$IFACE" ] || { echo "[ap] 未找到无线网卡（nmcli 与 wlan1/wlan0 均无），放弃" >&2; exit 1; }
log "无线网卡: ${IFACE}"

# SSID: 与 init_ap_web.sh 完全一致的生成规则（基于实际发现的网卡 MAC）
MAC_SUFFIX=$(cat "/sys/class/net/${IFACE}/address" 2>/dev/null | tr -d : | tail -c 6)
[ -n "${MAC_SUFFIX}" ] || { echo "[ap] 读取 ${IFACE} MAC 失败" >&2; exit 1; }
RANDOM_ID=$((16#${MAC_SUFFIX} % 9999999 + 1))
SSID="chenlong-robot-${RANDOM_ID}"
log "SSID=${SSID} (MAC后缀=${MAC_SUFFIX})"

nmcli radio wifi on || true
nmcli device set "$IFACE" managed yes || true

# ---- 信道选择：扫描周边 AP，1/6/11 中取占用最少的；无差异/扫描失败则随机 ----
pick_channel() {
    local out counts c1 c6 c11 min ch
    local -a best

    # 扫描需要接口处于 managed 且没有激活的连接
    nmcli con down "$CON_NAME" >/dev/null 2>&1 || true
    nmcli device disconnect "$IFACE" >/dev/null 2>&1 || true
    sleep 1
    ip link set "$IFACE" up 2>/dev/null || true

    out=""
    for _ in 1 2 3; do
        out=$("$IW" dev "$IFACE" scan 2>/dev/null || true)
        [ -n "$out" ] && break
        sleep 2
    done

    if [ -z "$out" ]; then
        ch=$((1 + 5 * (RANDOM % 3)))
        log "信道选择: 扫描不可用，随机选 ch${ch}"
        echo "$ch"
        return
    fi

    # 只统计 2.4GHz 下 1/6/11 三个非重叠信道的 BSS 数量
    counts=$(printf '%s\n' "$out" | awk '
        /^[ \t]*freq:/ {
            f = $2 + 0
            if (f >= 2412 && f <= 2472) ch = int((f - 2407) / 5)
            else if (f == 2484) ch = 14
            else ch = 0
            if (ch == 1 || ch == 6 || ch == 11) c[ch]++
        }
        END { printf "%d %d %d", c[1] + 0, c[6] + 0, c[11] + 0 }')
    read -r c1 c6 c11 <<< "$counts"

    min=$c1
    [ "$c6" -lt "$min" ] && min=$c6
    [ "$c11" -lt "$min" ] && min=$c11

    best=()
    [ "$c1" -eq "$min" ] && best+=(1)
    [ "$c6" -eq "$min" ] && best+=(6)
    [ "$c11" -eq "$min" ] && best+=(11)

    ch=${best[$((RANDOM % ${#best[@]}))]}
    if [ "${#best[@]}" -eq 3 ]; then
        log "信道选择: 扫描到 ch1=${c1} ch6=${c6} ch11=${c11}，三者相同，随机选 ch${ch}"
    else
        log "信道选择: 扫描到 ch1=${c1} ch6=${c6} ch11=${c11}，占用最少为 ${best[*]}，随机选 ch${ch}"
    fi
    echo "$ch"
}

CHANNEL=$(pick_channel)
log "本次开机固定使用信道 ch${CHANNEL}"

# ---- 建/改 AP profile 并激活（autoconnect=no：由本服务决定信道后再拉起）----
if nmcli -t -f NAME con show | grep -qx "$CON_NAME"; then
    nmcli con modify "$CON_NAME" \
        connection.interface-name "$IFACE" \
        802-11-wireless.ssid "$SSID" \
        802-11-wireless.mode ap \
        802-11-wireless.band bg \
        802-11-wireless.channel "$CHANNEL" \
        ipv4.method shared \
        ipv4.addresses "$AP_ADDR" \
        ipv6.method ignore \
        connection.autoconnect no \
        connection.autoconnect-priority 100
else
    nmcli con add type wifi ifname "$IFACE" con-name "$CON_NAME" \
        ssid "$SSID" \
        802-11-wireless.mode ap \
        802-11-wireless.band bg \
        802-11-wireless.channel "$CHANNEL" \
        ipv4.method shared \
        ipv4.addresses "$AP_ADDR" \
        ipv6.method ignore \
        connection.autoconnect no \
        connection.autoconnect-priority 100
fi

# 首次 up 可能因 NM 刚启动而失败，重试
for i in 1 2 3; do
    nmcli con up "$CON_NAME" && break
    log "第 ${i} 次激活 AP 失败，2 秒后重试"
    sleep 2
done

sleep 1
ip -4 -o addr show "$IFACE" || true
