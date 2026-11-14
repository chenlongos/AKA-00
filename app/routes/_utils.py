import os
import socket
import struct

try:
    import fcntl
    _HAS_FCNTL = True
except Exception:
    _HAS_FCNTL = False


def _wifi_ifaces():
    """按 ifindex 顺序列出本机无线网卡（/sys/class/net 下带 wireless 子目录的设备）。"""
    names = []
    try:
        for name in os.listdir("/sys/class/net"):
            if os.path.isdir(f"/sys/class/net/{name}/wireless"):
                names.append(name)
    except Exception:
        pass

    def _ifindex(name):
        try:
            with open(f"/sys/class/net/{name}/ifindex") as f:
                return int(f.read().strip())
        except Exception:
            return 9999

    return sorted(names, key=_ifindex)


def get_wifi_iface():
    """自动发现无线网卡名，避免写死 wlan0。

    规则与 init_ap_nm.sh 保持一致：优先第一块已配置 IPv4 的无线网卡，
    否则取第一块无线网卡；系统里一块都没有时退回 wlan1/wlan0。
    """
    ifaces = _wifi_ifaces()
    for name in ifaces:
        if get_ip(name) != "未分配":
            return name
    if ifaces:
        return ifaces[0]
    for name in ("wlan1", "wlan0"):
        if os.path.isdir(f"/sys/class/net/{name}"):
            return name
    return "wlan0"


def get_ip(ifname="wlan0"):
    if not _HAS_FCNTL:
        return socket.gethostbyname(socket.gethostname())
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        return socket.inet_ntoa(
            fcntl.ioctl(
                s.fileno(),
                0x8915,
                struct.pack('256s', ifname[:15].encode('utf-8'))
            )[20:24]
        )
    except Exception:
        return "未分配"


def get_wifi_ip():
    """获取无线网卡 IP（自动发现接口名，优先已分配 IPv4 的那块）"""
    iface = get_wifi_iface()
    ip = get_ip(iface)
    if ip and ip != "未分配":
        return ip
    return socket.gethostbyname(socket.gethostname())


def get_mac_address(ifname=None):
    """读取无线网卡 MAC；不传接口名时自动发现。"""
    if not ifname:
        ifname = get_wifi_iface()
    try:
        with open(f"/sys/class/net/{ifname}/address", "r") as f:
            return f.read().strip()
    except Exception:
        return "unknown"
