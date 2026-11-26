#!/bin/bash
# =============================================================================
# 开机自启部署（hostapd 方案）：热点 chenlong-ap + 网页服务 aka-00
#
# 与早期 NetworkManager 方案的区别：热点不再走 NM 的 AP 模式，改由
# init_ap_hostapd.sh 自己起 hostapd + dnsmasq。原因见该脚本头部：NM 不暴露
# DTIM/WMM/HT/beacon 间隔，且给 AP 地址加 noprefixroute 会丢直连路由。
# hostapd 方案要求 NetworkManager **不托管** wlan*（部署时会写 conf.d 配置）。
#
# 用法（在控制板上、以要运行服务的那个用户执行）：
#   ./deploy_ap_services.sh              # 部署 + 开机自启 + 立即启动
#   ./deploy_ap_services.sh --no-start   # 只部署并 enable，本次不启动
#   ./deploy_ap_services.sh --user cat --python /usr/bin/python3.11
#
# 单元里的用户/项目路径/解释器不写死：services/*.service 是模板，含
# __USER__ / __APP_DIR__ / __PYTHON__ 占位符，部署时按实际环境替换。
# =============================================================================
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$SCRIPT_DIR"
APP_USER="${SUDO_USER:-$(id -un)}"
PYTHON_BIN="${AKA_PYTHON:-}"
LOG_DIR="/var/log/aka-00"
START_NOW=1

while [ $# -gt 0 ]; do
    case "$1" in
        --user)    APP_USER="${2:-}"; shift ;;
        --app-dir) APP_DIR="${2:-}"; shift ;;
        --python)  PYTHON_BIN="${2:-}"; shift ;;
        --no-start) START_NOW=0 ;;
        -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
        *) echo "未知参数: $1（--help 查看用法）" >&2; exit 2 ;;
    esac
    shift
done

SUDO=""
[ "$(id -u)" -eq 0 ] || SUDO="sudo"

[ "$APP_USER" != "root" ] || echo "⚠️  以 root 用户运行服务，端口/证书归属需注意（可用 --user 指定普通用户）"
[ -f "$APP_DIR/run.py" ] || { echo "❌ 项目目录不对：$APP_DIR 下没有 run.py"; exit 1; }
[ -f "$APP_DIR/init_ap_hostapd.sh" ] || { echo "❌ 缺少 $APP_DIR/init_ap_hostapd.sh"; exit 1; }
[ -f "$APP_DIR/services/hostapd-aka.conf" ] || { echo "❌ 缺少 services/hostapd-aka.conf"; exit 1; }
[ -f "$APP_DIR/services/dnsmasq-aka.conf" ] || { echo "❌ 缺少 services/dnsmasq-aka.conf"; exit 1; }

# ── 1. 依赖：hostapd / dnsmasq / iptables ───────────────────────────────────
MISSING=""
for b in hostapd dnsmasq; do
    command -v "$b" >/dev/null 2>&1 || MISSING="$MISSING $b"
done
[ -z "$MISSING" ] || command -v iptables >/dev/null 2>&1 || MISSING="$MISSING iptables"
if [ -n "$MISSING" ]; then
    echo "安装依赖:$MISSING"
    $SUDO DEBIAN_FRONTEND=noninteractive apt-get install -y $MISSING
fi
# dnsmasq 的 systemd 实例会和热点自起的实例抢 53 端口（NM 也在用），禁掉
$SUDO systemctl disable --now dnsmasq >/dev/null 2>&1 || true

# ── 2. iptables 后端：本内核 nft 不可用，必须切到 legacy 才能加 NAT ─────────
if ! iptables -t nat -L -n >/dev/null 2>&1 && [ -x /usr/sbin/iptables-legacy ]; then
    echo "iptables 的 nft 后端不可用，切换到 iptables-legacy（NAT 需要）..."
    $SUDO update-alternatives --set iptables /usr/sbin/iptables-legacy >/dev/null 2>&1 || true
    $SUDO update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy >/dev/null 2>&1 || true
fi

# ── 3. 转发开关持久化（热点客户端借有线口上网）─────────────────────────────
if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" != "1" ]; then
    printf 'net.ipv4.ip_forward=1\n' | $SUDO tee /etc/sysctl.d/99-aka-ap.conf >/dev/null
    $SUDO sysctl -qw net.ipv4.ip_forward=1 || true
    echo "已开启 net.ipv4.ip_forward=1"
fi

# ── 4. 选解释器：必须能 import 服务依赖（tornado 等）─────────────────────────
if [ -z "$PYTHON_BIN" ]; then
    for cand in /usr/bin/python3 /usr/bin/python /usr/local/bin/python3; do
        [ -x "$cand" ] || continue
        if $SUDO -u "$APP_USER" "$cand" -c 'import tornado' >/dev/null 2>&1; then
            PYTHON_BIN="$cand"
            break
        fi
    done
    [ -n "$PYTHON_BIN" ] || { echo "❌ 未找到可 import tornado 的 python3，请先装依赖或 --python 指定"; exit 1; }
fi
$SUDO -u "$APP_USER" "$PYTHON_BIN" -c 'import tornado' >/dev/null 2>&1 \
    || { echo "❌ 用户 $APP_USER 用 $PYTHON_BIN 无法 import tornado"; exit 1; }
echo "运行用户: $APP_USER"
echo "项目目录: $APP_DIR"
echo "解释器  : $PYTHON_BIN ($($PYTHON_BIN -V 2>&1))"

# ── 5. 特权端口 80/443：给解释器加 cap_net_bind_service ──────────────────────
PY_REAL="$(readlink -f "$PYTHON_BIN")"
if ! getcap "$PY_REAL" 2>/dev/null | grep -q cap_net_bind_service; then
    echo "为 $PY_REAL 添加 cap_net_bind_service（绑定 80/443 所需）..."
    $SUDO setcap cap_net_bind_service=ep "$PY_REAL" \
        || echo "⚠️  setcap 失败，80/443 可能起不来（可改用 APP_HTTP_PORT=8080 或 root 运行）"
fi
getcap "$PY_REAL" 2>/dev/null | sed 's/^/  /' || echo "  （getcap 不可用，跳过校验）"

# ── 6. 日志目录（aka-00.service 用 append: 写文件，启动前必须存在且可写）─────
$SUDO mkdir -p "$LOG_DIR"
$SUDO chown "$APP_USER:" "$LOG_DIR"
$SUDO chmod 755 "$LOG_DIR"
echo "日志目录: $LOG_DIR"

# ── 7. 渲染并安装单元 ────────────────────────────────────────────────────────
render() {
    sed -e "s|__USER__|$APP_USER|g" \
        -e "s|__APP_DIR__|$APP_DIR|g" \
        -e "s|__PYTHON__|$PYTHON_BIN|g" \
        "$1"
}

chmod +x "$APP_DIR/init_ap_hostapd.sh" 2>/dev/null || true

for unit in chenlong-ap aka-00; do
    tpl="$APP_DIR/services/${unit}.service"
    [ -f "$tpl" ] || { echo "❌ 缺少模板: $tpl"; exit 1; }
    grep -q '__APP_DIR__' "$tpl" || { echo "❌ 模板 $tpl 未参数化（缺 __APP_DIR__ 占位符）"; exit 1; }
    render "$tpl" | $SUDO tee "/etc/systemd/system/${unit}.service" >/dev/null
    $SUDO chmod 644 "/etc/systemd/system/${unit}.service"
    echo "✅ 已安装 /etc/systemd/system/${unit}.service"
done
$SUDO systemctl daemon-reload

for unit in chenlong-ap aka-00; do
    $SUDO systemctl stop "${unit}.service" 2>/dev/null || true
    $SUDO systemctl enable "${unit}.service" >/dev/null 2>&1 || $SUDO systemctl enable "${unit}.service"
    echo "✅ 已启用开机自启: $unit"
done

if [ "$START_NOW" -eq 0 ]; then
    echo ""
    echo "已部署并 enable，本次未启动（--no-start）。下次开机生效，或手动："
    echo "  sudo systemctl start chenlong-ap aka-00"
    exit 0
fi

# ── 8. 起热点，再起网页服务 ─────────────────────────────────────────────────
echo ""
echo "启动热点（会断开当前 WiFi 连接）..."
if $SUDO systemctl start chenlong-ap.service; then
    $SUDO systemctl status chenlong-ap.service --no-pager -l | sed -n '1,6p'
else
    echo "⚠️  热点启动失败（不阻断网页服务），详见 journalctl -u chenlong-ap"
    journalctl -u chenlong-ap.service --no-pager -n 15 || true
fi

echo ""
echo "启动网页服务..."
$SUDO systemctl start aka-00.service
sleep 3
if systemctl is-active --quiet aka-00.service; then
    echo "✅ aka-00 已启动"
else
    echo "⚠️  aka-00 启动失败，最近日志："
    journalctl -u aka-00.service --no-pager -n 20 || true
    exit 1
fi

# ── 9. 验证 ─────────────────────────────────────────────────────────────────
WLAN=$(ls /sys/class/net | while read -r i; do [ -d "/sys/class/net/$i/wireless" ] && echo "$i" && break; done)
echo ""
echo "==== 验证 ===="
[ -n "$WLAN" ] && iw dev "$WLAN" info 2>/dev/null | sed -n '1,8p' | sed 's/^/  /'
echo "  热点 IP   : $(ip -4 -o addr show dev "${WLAN:-lo}" 2>/dev/null | awk '{print $4}')"
echo "  路由      : $(ip -4 route show dev "${WLAN:-lo}" 2>/dev/null | head -1)"
echo "  客户端数  : $(iw dev "${WLAN:-lo}" station dump 2>/dev/null | grep -c '^Station')"
echo "  NAT 规则  : $($SUDO iptables -t nat -S POSTROUTING 2>/dev/null | grep -c MASQUERADE) 条"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1/ 2>/dev/null || echo 000)
echo "  本机 HTTP : http://127.0.0.1/ -> $code"
echo ""
echo "管理命令:"
echo "  状态: $SUDO systemctl status chenlong-ap aka-00"
echo "  日志: journalctl -u chenlong-ap -f   /   tail -f /run/aka-ap/hostapd.log"
echo "  重启: $SUDO systemctl restart chenlong-ap aka-00"