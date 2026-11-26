# 板载 WiFi SoftAP 问题记录

> 一句话：客户端能连上热点、能拿到 IP，但打不开 `192.168.4.1`。根因在无线固件，2026-11 更换固件后解决。

相关脚本：`init_ap_hostapd.sh`、`services/hostapd-aka.conf`、`services/dnsmasq-aka.conf`、`deploy_ap_services.sh`。

## 最终结论

问题是**无线固件**的缺陷，不是路由、防火墙或 hostapd 配置。更换固件后消失：

| 项目 | 换固件前 | 换固件后 |
| --- | --- | --- |
| 固件文件 | `fw_bcm43752a2_ag.bin` 685923 字节 | 同文件 778905 字节 |
| 固件版本 | `18.35.387.11`（2019-12） | `18.35.387.23.57`（2021-08） |
| FWID | `01-ae9dfd3b` | `01-fe5d6591` |
| nvram | `nvram_ap6275s.txt` 8361 字节 | 同文件 8355 字节 |
| 下行单播 | 基本不通，页面打不开 | 正常 |

注意：新固件仍是 `_ag`（STA 版）而不是 `_apsta`，说明厂商是在新版 STA 固件里修掉了 AP 模式的实现缺陷，并没有提供独立的 APSTA 固件。

## 现象（换固件前）

hostapd 起 AP（open 无加密、ch6、`ieee80211n=0`、`wmm_enabled=0`）后：

- `iw dev wlan0 info` 显示 `type AP`，接口正常
- 手机能扫到 SSID、能关联、DHCP 能拿到 `192.168.4.10` ~ `192.168.4.100` 的地址
- 上行（手机 → 板子）正常
- 下行（板子 → 手机）单播基本不通：板子回的 SYN-ACK 在同接口 tcpdump 里能看到发出，手机却收不到、一直重发 SYN，服务器→客户端字节数为 0
- 下行偶尔能过时，固定延迟约 12 个 beacon interval（`beacon_int=100` 时约 1237ms）

## 三个独立的根因

### 1. 固件漫游扫描抢射频（userspace 可绕过）

老固件在 AP 模式下仍按 STA 的逻辑周期性离信道扫描，扫描期间整个射频静默，发给客户端的单播被延迟或丢弃。

绕过方式：向 `/lib/firmware/config.txt` 追加 `roamoff=1`，驱动加载固件时读取。`init_ap_hostapd.sh` 已固化该步骤（幂等，已存在则不动）。

### 2. DTIM 被硬编码在约 12 个 beacon（userspace 可绕过）

hostapd 下发的 `dtim_period=1` 被固件无视。客户端按 DTIM 省电时，下行排队延迟恒定在 12 个 beacon：`beacon_int=100` 时 1237ms，压到 `20` 后 63ms（比例验证成立）。

换固件后该缺陷消失，`beacon_int` 已恢复标准值 `100`。

### 3. 下行单播失效、SCB 授权失败（只能换固件）

```text
wl_ext_iapsta_link : [A] Link up w/o creating? (etype=16)
IAPSTA-ERROR) wl_ext_in4way_sync_sta : connect failed at 1
CFG80211-ERROR) wl_cfg80211_change_station : WLC_SCB_AUTHORIZE sta_flags_mask not set
wl_notify_connect_status_ap : event WLC_E_DEAUTH(5) status 0 reason 3
```

关联阶段和授权阶段没有走通，固件没有创建 AP 侧站点表项，下行单播没有可用的目的 SCB。这一项 userspace 无法绕过，只能换固件。

## 已排除的因素

| 已排除 | 依据 |
| --- | --- |
| 路由 / 回包路径 | `ip route get 192.168.4.x` 确认走 wlan0。NetworkManager 配 AP 地址时带 `noprefixroute`，内核不会生成 `192.168.4.0/24` 直连路由，回包会按 default 从 eth0 出去。改用 hostapd 后由脚本显式加 link 路由，此坑不再存在 |
| NetworkManager 抢管或周期扫描 | wlan 已从 NM 完全摘出（`/etc/NetworkManager/conf.d/20-aka-ap-unmanaged.conf`），NM 不再扫描 |
| AP 侧省电 | `iw dev wlan0 set power_save off`，`config.txt` 追加 `mpc=0` |
| NAT / 转发 | iptables-legacy + MASQUERADE + ip_forward 已生效；纯本机访问同样复现，与外网无关 |
| 加密方式 | open 无加密复现，与 WPA2 无关 |
| 业务代码 | `python3 -m http.server` 加 96 字节静态页复现同样现象 |
| 蓝牙共存 | 蓝牙未使用，问题依旧 |

另外该内核 **iptables 的 nft 后端不可用**（`Failed to initialize nft: Protocol not supported`），NAT 规则会静默失败，必须用 `iptables-legacy`。这与固件无关，但会独立造成"热点能连、上不了外网"。

## 当前配置

`services/hostapd-aka.conf` 的关键参数：

```text
hw_mode=g
ieee80211n=1        # 1x1 20MHz 约 150Mbps；纯 11g 只有 54Mbps
wmm_enabled=1
beacon_int=100      # 标准值，换固件后已恢复
dtim_period=1       # 低延迟取向
disassoc_low_ack=0  # 新固件仍报 SCB_AUTHORIZE 错误，重传偏多，防止误踢
skip_inactivity_poll=1
```

实测（换固件后，手机活跃时）：

| 阶段 | 小包 RTT | 大包 1400B RTT | 高频大包 800 个 |
| --- | --- | --- | --- |
| `beacon_int=20` + 11g | avg 23.7ms | avg 36.5ms / max 255ms | — |
| `beacon_int=100` + 11g | avg 22.5ms | avg 9.2ms / max 19ms | — |
| 再加 11n + WMM | avg 16.9ms | avg 13.7ms | 0% 丢包 |

## 换固件后仍存在的现象（非致命）

1. `WLC_SCB_AUTHORIZE sta_flags_mask not set` 仍会打印，但不再影响转发。
2. `iw dev wlan0 station dump` **仍然没有** `signal` / `tx bitrate` / `bytes` 字段，只有 `inactive time`。所以它不能作为验收依据，验收要看实际吞吐。
3. 手机锁屏休眠时 ping 丢包可达 20%~30%，逐包 RTT 呈约 600ms 一次的峰谷。这是**客户端省电**的行为（每 N 个 beacon 醒一次），不是 AP 故障；手机亮屏交互时恢复正常。

## 若问题复现：给板厂的需求单

向供应商提问时，问"AP 模式怎么正确启用 / 有没有 APSTA 固件"，不要直接说"你们固件有 bug"。

**环境信息**（采集命令见下）：

| 项目 | 值 |
| --- | --- |
| 板卡 | FengHao Pi-5，compatible `fenghao,rk3576-fenghaopi-5` |
| 内核 | `Linux 6.1.99-rk3576` |
| 模组 | AP6275S，SDIO ID `02d0:aae8`（BCM43752A2） |
| 驱动 | bcmdhd（编译进内核），DHD `101.10.591.52.27` |
| hostapd | v2.10 |

**需要问清的四点**：

1. 出厂固件是否包含 AP 功能？若包含，正确的启用方式（iovar / nvram / hostapd 配置）是什么？
2. 若不包含，请提供支持 SoftAP 的固件包（固件 + clm + nvram），附文件名、字节数、md5。
3. 是否支持 AP + STA 并发？若支持，对信道有什么约束？
4. `WLC_SCB_AUTHORIZE sta_flags_mask not set` 在供应商平台上是否出现过？根因是什么？

**一次性采集这些材料后再发给对方**：

```bash
# 内核日志（含固件加载与 802.11 事件）
sudo dmesg > dmesg.log

# 无线能力与当前状态
iw list > iw.txt
iw dev wlan0 info >> iw.txt
iw dev wlan0 station dump >> iw.txt

# 固件文件校验值，便于对向比对
md5sum /lib/firmware/fw_bcm43752a2_ag.bin \
       /lib/firmware/nvram_ap6275s.txt \
       /lib/firmware/clm_bcm43752a2_ag.blob \
       /lib/firmware/config.txt

# 运行配置
cat /run/aka-ap/hostapd.conf > hostapd.conf
sudo dmesg | grep -E "Driver:|Firmware:"
```

**验收标准**（换固件后实测）：

```bash
iw dev wlan0 info                       # type AP
ping -i 0.2 -c 50 192.168.4.x           # 丢包 0，RTT 中位数 < 10ms
sudo ping -i 0.002 -c 800 -s 1400 192.168.4.x   # 高频大包应 0% 丢包（手机须亮屏）
curl -o /dev/null http://192.168.4.1/big.bin    # 速率 >= 5 Mbps
```