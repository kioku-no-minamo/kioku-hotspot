# 诊断命令速查

> [← 返回 README](../README.md) [← 排障手册（实战案例）](07-troubleshooting.md) [快速自检表 →](09-checklist.md)

---

# 12. 诊断命令速查

## 手机侧

```bash
# 统一入口（推荐，下面这些都可以用 ah 代替）
ah status
ah on
ah off
ah restart
ah log 50
ah loc
ah clients
ah ap
ah help

# 单独调用（不使用 ah 时）
su -c 'sh /data/adb/modules/auto_hotspot/tools/status.sh'

# 热点流量走 VPN
ah vpn status                  # 状态 + 规则明细 + 上次下发
ah vpn detect                  # 环境探测：AP/VPN 接口、路由表、DNS 来源
ah vpn on                      # 立即下发（并解除临时禁用）
ah vpn off                     # 立即撤销 + 临时禁用自动模式
su -c 'sh /data/adb/modules/auto_hotspot/tools/vpn.sh detect'
su -c 'sh /data/adb/modules/auto_hotspot/vpnshare.sh ensure'   # 守护用的对账（幂等）

# VPN 共享诊断：规则计数器 / 路由表 / 回包方向
iptables -L tetherctrl_FORWARD -v -n | grep autohs-vpn
iptables -t nat -L tetherctrl_nat_POSTROUTING -v -n | grep autohs-vpn
iptables -t nat -L PREROUTING -v -n | grep autohs-vpn
ip rule | grep -E '^(12500|20400|20500):'
cat /proc/net/nf_conntrack | grep 198.19     # 回包 sport=53 来源是隧道 DNS 即说明 DNS 已进隧道

# 条件判定日志
tail -f /data/local/tmp/auto_hotspot.log

# 强制模式（忽略条件保持热点）
forceap status              # 查看
forceap on                  # 强制开启
forceap off                 # 退出，恢复正常判定

# 当前定位（可复用的独立命令）
loc              # 已安装到 $PREFIX/bin/loc
loc --raw        # lat,lon,acc,provider,age

# 热点 AP 的 MAC 随机化（钉 MAC / 看状态 / 恢复）
sh /data/adb/modules/auto_hotspot/tools/apmac.sh status
sh /data/adb/modules/auto_hotspot/tools/apmac.sh on
sh /data/adb/modules/auto_hotspot/tools/apmac.sh off

# 热点 AP 配置
dumpsys wifi | awk '/mCurrentSoftApConfiguration/{f=1} f{print; n++} n>7{exit}'

# 热点接口与地址
ip -4 addr show wlan2
ip route get <对端IP>          # 关键：看走哪个接口/表
ip route show table local_network | grep 192.168

# 关联客户端
iw dev wlan2 station dump | grep -E "^Station|signal"

# 找电脑当前 IP（按 MAC）
pcip [MAC]

# 抓包（Termux 的 tcpdump，需 root + LD_LIBRARY_PATH）
export LD_LIBRARY_PATH=/data/data/com.termux/files/usr/lib
tcpdump -i wlan2 -n -e "arp or icmp or udp port 53"
```

## 电脑侧

```powershell
ipconfig | Select-String "IPv4|默认网关"
Get-NetIPAddress -InterfaceAlias "WLAN"
Find-NetRoute -RemoteIPAddress 192.168.1.1
ping 192.168.1.1
Test-NetConnection 192.168.1.1 -Port 8022
ssh -p 8022 u0_a484@192.168.1.1
nslookup www.baidu.com 223.5.5.5      # 注意：不走 DoH，仅供参考
Resolve-DnsName www.baidu.com         # 走系统解析器（含 DoH）
Get-NetAdapterBinding -Name "WLAN" | Format-Table DisplayName, ComponentID, Enabled -AutoSize
```

---
