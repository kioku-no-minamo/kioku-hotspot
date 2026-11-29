# 快速自检表

> [← 返回 README](../README.md) [← 诊断命令速查](08-commands.md) [Wi-Fi 延迟尖刺排查记录 →](10-latency-case.md)

---

# 13. 快速自检表

| 现象 | 优先查 | 常见原因 |
| :--- | :--- | :--- |
| 热点搜不到 | `ip link`、`cmd wifi status` | Wi-Fi 射频关闭（飞行模式）→ `ensure_wifi_on` |
| 搜到连不上 | `dumpsys wifi` 的 SecurityType/MaxClient | 用了 `cmd wifi start-softap` 而非 TetheringManager |
| 连上但没网 | `dumpsys tethering`、`iptables -t nat -S` | 未走 tethering 流程 / NAT 未生效 |
| 热点自己关 | 日志 `✗ not charging` / `✗ location` / `✗ temps` | 80% 限充、定位丢失、温度超限 |
| 热点反复开关 | `grep -c "开启热点"` 计数 | 抖动（见 11.3） |
| 就是要它一直开 | `forceap on` | 强制模式，忽略所有条件直到 `forceap off` |
| 手机连不到电脑 | `ip route get <电脑IP>` | 别名网段未进 `local_network` 表 |
| 电脑 ping 不通手机 | `ip -4 addr show wlan2` | 别名未添加 / 防火墙 |
| ping 通但 SSH 不通 | `iptables -S TERMUX_SSHD` | 8022 白名单未包含热点网段 |
| DNS 全超时 | 手机抓包看有无 53 包 | 本机 VPN/安全软件拦 IPv4 UDP → 用 DoH |

*最后更新：2026-11-20（新增第 11~13 章：排障手册、诊断命令速查、快速自检表）*
