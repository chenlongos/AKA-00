#!/bin/bash
# =============================================================================
# 开机自动创建 chenlong-robot-xxxx 热点（hostapd 方案，低延迟优化）
#
# 为什么从 NetworkManager AP 改成 hostapd：
#   本机无线模组 AP6275S(BCM43752A2) 走 Rockchip 内建 bcmdhd 驱动，AP 角色由
#   驱动把主接口切过去实现。NM 不暴露 DTIM / WMM / HT 参数，早期固件
#   (18.35.387.11) 下客户端按 DTIM/U-APSD 省电时，ACK 被拖到 300ms~1s 的
#   整数倍，吞吐掉到 2KB/s，表现为"能连上热点、能拿到 IP、但网页一直加载不
#   出来"。hostapd 能直接控制这些参数，故改用它。
#   2026-11 换上 18.35.387.23.57 固件后该问题消失，热点参数已恢复常规值
#   （HT/WMM 开启、beacon_int=100），见 services/hostapd-aka.conf。
#   （原 NM 方案保留在 init_ap_nm.sh，仅作历史参考。）
#
# 网卡: 不写死 wlan0，开机自动发现第一块 wifi 设备（nmcli 查 DEVICE,TYPE），
#       找不到时退回 wlan0/wlan1。
# 约定: SSID 后缀沿用既有规则（无线网卡 MAC 去冒号取末段取模 +1），同一块板
#       每次开机结果相同。
# 信道: 开机扫描周边 2.4GHz AP，在 1/6/11 中选占用最少的；扫描不可用时沿用
#       上次的值，都没有才随机。信道只在开机时决定一次。
# =============================================================================
set -e

IFACE=""
CON_NAME="chenlong-ap"
AP_IP="192.168.4.1"
AP_ADDR="${AP_IP}/24"
NETMASK="255.255.255.0"
AP_NET="192.168.4.0/24"
DHCP_START="192.168.4.10"
DHCP_END="192.168.4.100"

RUNDIR="/run/aka-ap"
HOSTAPD_CONF="${RUNDIR}/hostapd.conf"
DNSMASQ_CONF="${RUNDIR}/dnsmasq.conf"
LAST_CHANNEL_FILE="${RUNDIR}/channel"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TPL_DIR="${SCRIPT_DIR}/services"
IW="/usr/sbin/iw"

# 日志走 stderr，避免污染 pick_channel 的命令替换输出
log() { echo "[ap] $*" >&2; }

# 自动发现无线网卡：优先 nmcli 报告的 wifi 设备，其次 wlan0/wlan1
discover_iface() {
    local dev
    dev=$(nmcli -t -f DEVICE,TYPE device 2>/dev/null | awk -F: '$2=="wifi"{print $1; exit}')
    if [ -z "$dev" ]; then
        for dev in wlan0 wlan1; do
            [ -d "/sys/class/net/${dev}" ] && break
            dev=""
        done
    fi
    echo "$dev"
}

# ---- 前置检查 ----
command -v hostapd >/dev/null 2>&1 || { echo "[ap] 未安装 hostapd（apt install hostapd）" >&2; exit 1; }
command -v dnsmasq >/dev/null 2>&1 || { echo "[ap] 未安装 dnsmasq（apt install dnsmasq）" >&2; exit 1; }
[ -f "${TPL_DIR}/hostapd-aka.conf" ] || { echo "[ap] 缺少模板 ${TPL_DIR}/hostapd-aka.conf" >&2; exit 1; }
[ -f "${TPL_DIR}/dnsmasq-aka.conf" ] || { echo "[ap] 缺少模板 ${TPL_DIR}/dnsmasq-aka.conf" >&2; exit 1; }

# ---- 停掉上一次实例（幂等，可重复执行）----
stop_instance() {
    if [ -f "${RUNDIR}/hostapd.pid" ] && kill -0 "$(cat "${RUNDIR}/hostapd.pid")" 2>/dev/null; then
        kill "$(cat "${RUNDIR}/hostapd.pid")" 2>/dev/null || true
        sleep 1
    fi
    if [ -f "${RUNDIR}/dnsmasq.pid" ] && kill -0 "$(cat "${RUNDIR}/dnsmasq.pid")" 2>/dev/null; then
        kill "$(cat "${RUNDIR}/dnsmasq.pid")" 2>/dev/null || true
        sleep 1
    fi
    pkill -f "hostapd .*${HOSTAPD_CONF}" 2>/dev/null || true
}
mkdir -p "$RUNDIR"
stop_instance

# ---- 等待无线接口出现（驱动加载可能晚于本服务）----
for _ in $(seq 1 30); do
    IFACE=$(discover_iface)
    [ -n "$IFACE" ] && [ -d "/sys/class/net/${IFACE}" ] && break
    IFACE=""
    sleep 1
done
[ -n "$IFACE" ] || { echo "[ap] 未找到无线网卡（nmcli 与 wlan0/wlan1 均无），放弃" >&2; exit 1; }
log "无线网卡: ${IFACE}"

# ---- SSID：基于实际网卡 MAC，与 init_ap_nm.sh / init_ap_web.sh 规则一致 ----
MAC_SUFFIX=$(cat "/sys/class/net/${IFACE}/address" 2>/dev/null | tr -d : | tail -c 6)
[ -n "${MAC_SUFFIX}" ] || { echo "[ap] 读取 ${IFACE} MAC 失败" >&2; exit 1; }
RANDOM_ID=$((16#${MAC_SUFFIX} % 9999999 + 1))
SSID="chenlong-robot-${RANDOM_ID}"
log "SSID=${SSID} (MAC后缀=${MAC_SUFFIX})"

# ---- 让 NetworkManager 永久交还无线网卡 ----
# 只在运行时 set managed no 不够：NM 重启/开机后会重新接管并周期性离信道扫描，
# 打断 AP 收发。因此写一份 conf.d 配置让它开机就不托管 wlan*。
NM_CONF="/etc/NetworkManager/conf.d/20-aka-ap-unmanaged.conf"
if [ ! -f "$NM_CONF" ]; then
    mkdir -p "$(dirname "$NM_CONF")"
    cat > "$NM_CONF" <<'EOF'
# AKA-00 热点使用 hostapd 自管无线网卡，禁止 NetworkManager 托管/扫描。
# 否则 NM 会周期性离信道扫描，打断 AP 收发。
[keyfile]
unmanaged-devices=interface-name:wlan*
EOF
    log "已写入 ${NM_CONF}（NM 不再托管 wlan*）"
    nmcli general reload 2>/dev/null || true
fi
nmcli device set "$IFACE" managed no 2>/dev/null || true
nmcli con down "$CON_NAME" >/dev/null 2>&1 || true
# NM 的 AP profile 已由 hostapd 取代，留着会和本脚本抢接口
if nmcli -t -f NAME con show 2>/dev/null | grep -qx "$CON_NAME"; then
    nmcli con delete "$CON_NAME" >/dev/null 2>&1 && log "已删除旧的 NM AP profile: ${CON_NAME}"
fi

# ---- 关闭固件漫游扫描（防御性：老固件在 AP 下仍会按 STA 逻辑离信道扫描）----
# config.txt 由驱动加载固件时读取，每行一个 iovar。已在文件里时不做任何改动，
# 因此重复开机不会反复重启射频；只有首次（或换卡后）才补并重启一次射频。
FW_CONF=""
for cand in /lib/firmware/config.txt /vendor/etc/wifi/config.txt /system/etc/wifi/config.txt; do
    [ -f "$cand" ] && { FW_CONF="$cand"; break; }
done
if [ -n "$FW_CONF" ]; then
    if grep -q '^[[:space:]]*roamoff=1' "$FW_CONF"; then
        log "固件漫游已关闭: ${FW_CONF} 已含 roamoff=1"
    elif cp -a "$FW_CONF" "${FW_CONF}.bak-aka00" 2>/dev/null \
        && printf '\nroamoff=1\n' >> "$FW_CONF"; then
        log "已向 ${FW_CONF} 追加 roamoff=1（关闭固件漫游扫描），重启射频使其生效"
        nmcli radio wifi off || true
        sleep 3
        nmcli radio wifi on || true
        sleep 6
    else
        log "警告: 无法写入 ${FW_CONF}，AP 单播可能被固件漫游扫描打断"
    fi
fi

# ---- 信道选择：扫描周边 AP，1/6/11 中取占用最少的 ----
pick_channel() {
    local out counts c1 c6 c11 min ch
    local -a best

    ip link set "$IFACE" up 2>/dev/null || true
    out=""
    for _ in 1 2 3; do
        out=$("$IW" dev "$IFACE" scan 2>/dev/null || true)
        [ -n "$out" ] && break
        sleep 2
    done

    if [ -z "$out" ]; then
        if [ -s "$LAST_CHANNEL_FILE" ]; then
            ch=$(cat "$LAST_CHANNEL_FILE")
            log "信道选择: 扫描不可用，沿用上次 ch${ch}"
            echo "$ch"
            return
        fi
        ch=$((1 + 5 * (RANDOM % 3)))
        log "信道选择: 扫描不可用且无历史值，随机选 ch${ch}"
        echo "$ch"
        return
    fi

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
echo "$CHANNEL" > "$LAST_CHANNEL_FILE"

# ---- 渲染 hostapd / dnsmasq 配置 ----
render() {
    sed -e "s|__IFACE__|${IFACE}|g" \
        -e "s|__SSID__|${SSID}|g" \
        -e "s|__CHANNEL__|${CHANNEL}|g" \
        -e "s|__AP_IP__|${AP_IP}|g" \
        -e "s|__NETMASK__|${NETMASK}|g" \
        -e "s|__DHCP_START__|${DHCP_START}|g" \
        -e "s|__DHCP_END__|${DHCP_END}|g" \
        "$1"
}
render "${TPL_DIR}/hostapd-aka.conf" > "$HOSTAPD_CONF"
render "${TPL_DIR}/dnsmasq-aka.conf" > "$DNSMASQ_CONF"

# ---- 起 hostapd ----
# hostapd 会自己把接口切到 AP 模式；失败时保留日志便于排查
if ! hostapd -B -P "${RUNDIR}/hostapd.pid" -f "${RUNDIR}/hostapd.log" "$HOSTAPD_CONF" 2>"${RUNDIR}/hostapd.err"; then
    log "错误: hostapd 启动失败，详见 ${RUNDIR}/hostapd.err"
    sed 's/^/    /' "${RUNDIR}/hostapd.err" >&2 || true
    exit 1
fi

# 等接口真的进入 AP 状态
for _ in $(seq 1 10); do
    "$IW" dev "$IFACE" info 2>/dev/null | grep -q "type AP" && break
    sleep 1
done
if ! "$IW" dev "$IFACE" info 2>/dev/null | grep -q "type AP"; then
    log "错误: ${IFACE} 未进入 AP 模式"
    exit 1
fi
log "hostapd 已就绪: ${IFACE} ch$(sed -n 's/^channel=//p' "$HOSTAPD_CONF")"

# ---- 配地址与路由 ----
# noprefixroute 是 NM 留下的习惯标志，这里不用它：内核会自动生成直连路由，
# 避免上一版"回包从 eth0 出去"的坑。
ip addr flush dev "$IFACE" scope global 2>/dev/null || true
ip addr add "$AP_ADDR" dev "$IFACE"
ip link set "$IFACE" up
ip route replace "$AP_NET" dev "$IFACE" proto kernel scope link src "$AP_IP"

#wanghh add
sleep 5
sudo nmcli device set wlan0 managed no
sleep 6

log "地址与路由: ${AP_ADDR} on ${IFACE}, ${AP_NET} dev ${IFACE}"

# AP 接口的 power_save 默认可能为 on，会让射频间歇停发；关掉以降低时延
if [ -x "$IW" ]; then
    $IW dev "$IFACE" set power_save off 2>/dev/null \
        && log "已关闭 ${IFACE} 的 power_save" \
        || log "提示: 设置 ${IFACE} power_save off 失败（部分驱动 AP 模式不支持，可忽略）"
fi

# ---- 起 dnsmasq（只服务热点网段）----
dnsmasq -C "$DNSMASQ_CONF" -x "${RUNDIR}/dnsmasq.pid" \
    || { log "错误: dnsmasq 启动失败"; exit 1; }
log "dnsmasq 已启动: ${DHCP_START}-${DHCP_END}"

# ---- 允许热点客户端借有线口上网（NAT）----
# 注意：本内核的 iptables 默认走 nft 后端时会报
#   iptables/1.8.7 Failed to initialize nft: Protocol not supported
# 规则全部静默失败，客户端只能访问本机。因此优先用 iptables-legacy。
sysctl -qw net.ipv4.ip_forward=1 || true
IPT=""
for cand in iptables-legacy iptables; do
    command -v "$cand" >/dev/null 2>&1 || continue
    if $cand -t nat -L -n >/dev/null 2>&1; then IPT="$cand"; break; fi
done
if [ -z "$IPT" ]; then
    log "提示: 无可用的 iptables（nft/legacy 都不可用），客户端只能访问本机 ${AP_IP}"
elif $IPT -t nat -C POSTROUTING -s "$AP_NET" ! -d "$AP_NET" -j MASQUERADE 2>/dev/null; then
    log "NAT 规则已存在（${IPT}）"
elif $IPT -t nat -A POSTROUTING -s "$AP_NET" ! -d "$AP_NET" -j MASQUERADE 2>/dev/null; then
    log "已添加 NAT 规则（${IPT}），热点客户端可借有线口上外网"
else
    log "提示: 添加 NAT 规则失败（${IPT}），客户端只能访问本机 ${AP_IP}"
fi

# ---- 自检 ----
probe=$(ip route get "${DHCP_START}" 2>/dev/null | head -1)
case "$probe" in
    *"dev ${IFACE}"*) log "回包路径正常: ${probe}" ;;
    *) log "警告: 到 AP 网段的回包没走 ${IFACE} -> ${probe}" ;;
esac
log "热点已就绪: SSID=${SSID} 地址=http://${AP_IP}/"
