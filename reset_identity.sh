#!/bin/bash
# =============================================================================
# 拷卡后一次性身份重置脚本（整卡 dd 到另一台同型号车之后执行）
#
# 用法（需要 root）：
#   sudo bash /home/radxa/aka00/reset_identity.sh --dry-run
#       只打印将要做的操作，不修改任何文件（默认行为，可省略）
#   sudo bash /home/radxa/aka00/reset_identity.sh --yes
#       真正执行重置
#   sudo bash /home/radxa/aka00/reset_identity.sh --yes --hostname chenlong-02
#       重置的同时把主机名改成唯一值
#
# 幂等：可以重复执行；已经不存在的东西（SSH host key、cert.pem）会跳过，
#       已执行过的重置也可以再跑一次，只是会再生成一套新身份。
#
# 做四件事：
#   1. 重新生成 /etc/machine-id（克隆卡与源板会重复）
#   2. 删除 /etc/ssh/ssh_host_* 并重建（避免所有车共用同一套 SSH 主机密钥）
#   3. 删除仓库根目录 cert.pem / key.pem 并重启 aka-00（首启用新私钥重新自签）
#   4. 可选：设置唯一 hostname（--hostname）；hostname 默认不动
#
# 脚本最后会提示人工确认项（不会自动改）：
#   - 逐台核对无线网卡 MAC 是否唯一（SSID 与云端身份都由它派生）
#   - 按本车机械实际重新标定 arm_angles.json / speed_config.json
# =============================================================================
set -e

APP_DIR="/home/radxa/aka00"
APPLY=0
NEW_HOSTNAME=""
HOSTNAME_SET=0

usage() {
    cat <<'EOF'
用法（需要 root）：
  sudo bash /home/radxa/aka00/reset_identity.sh --dry-run
      只打印将要做的操作，不修改任何文件（默认行为，可省略）
  sudo bash /home/radxa/aka00/reset_identity.sh --yes
      真正执行重置
  sudo bash /home/radxa/aka00/reset_identity.sh --yes --hostname chenlong-02
      重置的同时把主机名改成唯一值
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)  APPLY=0 ;;
        --yes|-y)   APPLY=1 ;;
        --hostname) NEW_HOSTNAME="${2:-}"; HOSTNAME_SET=1; shift ;;
        -h|--help)  usage ;;
        *) echo "未知参数: $1（用 --help 查看用法）" >&2; exit 2 ;;
    esac
    shift
done

[ "$(id -u)" -eq 0 ] || { echo "请用 root 执行：sudo bash $0 $*" >&2; exit 1; }

if [ "$APPLY" -eq 1 ]; then
    echo "===== 即将执行身份重置（会修改系统身份文件）====="
else
    echo "===== DRY-RUN：只列出将要执行的操作，不做任何修改 ====="
fi
echo "主机名        : $(hostname)"
echo "machine-id    : $(cat /etc/machine-id 2>/dev/null || echo 无)"
echo "无线网卡 MAC  : $(for i in $(ls /sys/class/net); do [ -d /sys/class/net/$i/wireless ] && echo -n "$i=$(cat /sys/class/net/$i/address) "; done)"
echo "目标主机名    : ${NEW_HOSTNAME:-（不修改）}"
echo "-----------------------------------------------------------"

do_or_show() {
    if [ "$APPLY" -eq 1 ]; then
        echo "[执行] $*"
        "$@"
    else
        echo "[计划] $*"
    fi
}

# 1. machine-id
if [ -s /etc/machine-id ]; then
    echo "1) 重新生成 /etc/machine-id"
    if [ "$APPLY" -eq 1 ]; then
        truncate -s 0 /etc/machine-id
        systemd-machine-id-setup >/dev/null
        echo "   -> 新 machine-id: $(cat /etc/machine-id)"
    fi
else
    echo "1) /etc/machine-id 为空，生成新值"
    [ "$APPLY" -eq 1 ] && systemd-machine-id-setup >/dev/null
fi

# 2. SSH host key
shopt -s nullglob
SSH_KEYS=(/etc/ssh/ssh_host_*)
shopt -u nullglob
if [ ${#SSH_KEYS[@]} -gt 0 ]; then
    echo "2) 删除 ${#SSH_KEYS[@]} 个 SSH host key 并重建"
    if [ "$APPLY" -eq 1 ]; then
        rm -f /etc/ssh/ssh_host_*
        ssh-keygen -A >/dev/null
        systemctl try-restart ssh.service >/dev/null 2>&1 || true
        echo "   -> 已重建 $(ls /etc/ssh/ssh_host_*_key 2>/dev/null | wc -l) 个私钥"
    fi
else
    echo "2) 未发现 SSH host key（已重置过），跳过"
fi

# 3. 仓库自签证书
if [ -f "$APP_DIR/cert.pem" ] || [ -f "$APP_DIR/key.pem" ]; then
    echo "3) 删除 $APP_DIR/cert.pem 与 key.pem，并重启 aka-00 让它重新自签"
    if [ "$APPLY" -eq 1 ]; then
        rm -f "$APP_DIR/cert.pem" "$APP_DIR/key.pem"
        if systemctl is-enabled aka-00 >/dev/null 2>&1; then
            systemctl restart aka-00
            echo "   -> aka-00 已重启，新证书将在启动时生成"
        fi
    fi
else
    echo "3) 未发现 cert.pem / key.pem（已重置过），跳过"
fi

# 4. hostname（可选）
if [ "$HOSTNAME_SET" -eq 1 ]; then
    if [ -z "$NEW_HOSTNAME" ]; then
        echo "4) --hostname 后缺少值，跳过主机名修改" >&2
    elif [ "$(hostname)" = "$NEW_HOSTNAME" ]; then
        echo "4) 主机名已经是 $NEW_HOSTNAME，跳过"
    else
        echo "4) 设置主机名: $(hostname) -> $NEW_HOSTNAME"
        do_or_show hostnamectl set-hostname "$NEW_HOSTNAME"
    fi
else
    echo "4) 未指定 --hostname，主机名保持 $(hostname)（多车同网段建议改成唯一值）"
fi

echo "-----------------------------------------------------------"
if [ "$APPLY" -eq 1 ]; then
    echo "身份重置完成。"
else
    echo "身份重置完成（dry-run，未做任何修改）。"
fi
echo
echo "还需人工确认（本脚本不会自动做）："
echo "  * 逐台核对无线网卡 MAC 唯一：cat /sys/class/net/\$(ls /sys/class/net | while read i; do [ -d /sys/class/net/\$i/wireless ] && echo \$i; done | head -1)/address"
echo "    若与源板相同，请为这台的 AP 设置固定 MAC："
echo "    nmcli con modify chenlong-ap 802-11-wireless.cloned-mac-address <本车MAC>"
echo "  * 按本车机械实际重新标定 $APP_DIR/arm_angles.json 与 speed_config.json"
echo "  * 建议重启一次，让 journald / D-Bus 等全部切到新 machine-id"
