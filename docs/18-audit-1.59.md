# 1.59/1.60 代码审计记录

1.60 继续修复了 1.59 遗留项：USB-only DNS/LAN、原子锁、service 级 daemon 监督、健康时 2 秒轮询、Clash API 检查、输入校验/安全追加、portal 退避、WebUI 实时日志/忙遮罩、文档同步。

范围：模块全部 shell 脚本、WebUI 源码/API、安装/卸载、DNS/转发、测试。只修缺陷，不加功能。

## 已修复（确认）

### 致命

1. `daemon.sh` 地理围栏 `src="live"` 却判断 `"实时"`，整个实时定位分支、缓存回退和 `LASTFIX` 写入不可达。改为 `"live"`；定位调用加 `LOC_TIMEOUT`（默认 12s），避免 daemon 卡死。
2. 全新安装没有 `config.conf`（`package.sh` 只带 example），daemon 的 `POLL_INTERVAL`/`CLOSE_CONFIRM` 为空，`sleep ""` 变 100% CPU 忙循环。`customize.sh` 现在会生成默认配置，`daemon.sh` 也有防御默认值。
3. 无 VPN（`state=absent`）被 stabilityd 当作故障，每秒撤 20450/2001，tunshare 2 秒后又加回，客户端策略路由反复抖动。现在 absent 不 fail-open、不撤客户端规则，只保留 DNS 兜底标记；只有 `down`/relay 进程消失才撤。
4. VPN 接口名称写死 `tun0`。现在 `VPN_SHARE_IFACE` 为空时自动从 vpnshare 状态/默认路由识别 `tun|wg|ppp|tap`，tunshare/stabilityd/API 三处一致。
5. 重启脚本只按 `/proc/<pid>` 判断 PID，PID 复用会杀掉无关进程。`restart.sh` 改为 cmdline 校验，并同时重启 stabilityd/tunshare/netwatch，确保加载新代码。
6. `uninstall.sh` 先杀 tunshare 再停 stabilityd，stabilityd 会在 1 秒内把 tunshare 拉回来并重建规则。现在先停稳定性树/netwatch/代理保活，再停 daemon/tunshare/sing-box，最后清规则。
7. 代理保活 `stop` 不杀循环，5 秒后 restore 被覆盖，uninstall 后设置又回来。现在先 TERM/kill 循环，再 restore。

### 高

- 全局 `pidof sing-box`/`killall sing-box` 会误判/误杀用户自己的 sing-box。现在只认 `auto_hotspot/bin/sing-box` 或 `tunshare/sing-box` 的 cmdline，按 PID kill。
- 分流配置变更/uid 变更时先 kill sing-box 再启动，期间 20450 还指向死 sb0。现在先 `clear_rules`。
- netmon `dns_alive` 只验证“任意 dnsmasq”，可能把 5354 当成 5353。现在同时校验 `--port=5353`。
- AP 重建后地址变化，netmon 只比较上游，dnsmasq 继续监听旧地址，客户端 DNS 黑洞。现在记录 `dns.addr`，地址变化就重启代理。
- 只有一个探测成功就退出 fail-open，边缘隧道会来回抖；现在 down→up 需要连续 2 次成功。
- 5353 直补实例启动后不校验，失败会每秒重拉；现在校验 IPv4 上游、监听地址，等待 1 秒并确认存活，失败记录日志。
- `service.sh` 不清 `/data/local/tmp` 的 suspend/idle/airplane/owned 等状态，重启后可能永远不开热点或把用户热点误认成模块的。现在启动时清理这些状态。
- `enable_hotspot` 只检查一次 6 秒；TetheringManager 慢时 `OWNED` 丢失，之后永远不关热点。现在最多再等 2×3 秒。
- `disable_hotspot` 不清 `IDLE_FILE`，下次开热点会立刻因旧计时被关。现在清理。
- 卸载不恢复 `soft_ap_timeout_enabled`。现在首次修改前保存原值，uninstall 恢复。
- `stabilityd stop` 不停最外层 guard，guard 会重新拉起。现在 stop 同时停 guard/super/child，并清理 PID 文件。
- `customize.sh` 旧配置语法坏时先覆盖再删除，结果没有配置。现在先验证旧文件，失败则保留并生成默认配置。
- vpnshare 快速路径不比较 DNS 和 LAN 网段，VPN 换 DNS 或 AP/USB 换网段后继续用旧规则。现在纳入 fingerprint。
- 配置删除键后 tunshare/stabilityd 仍保留旧全局值；现在 load_cfg/read_cfg 先重置默认值。companion uid 缓存加 5 分钟 TTL。
- WebUI 确认框的按钮不是表单提交，恢复备份/清空统计永远无法确认。现在 `<form method="dialog">` + 显式 `close()`。
- WebUI 配置值用双引号且不转义 `$`/反引号，保存 `pa$$w0rd` 会被 shell 展开，`$(...)` 会以 root 执行。现在 POSIX 单引号转义。
- WebUI API 参数直接拼 root shell，域名/MAC 可注入命令。现在逐参数单引号转义，`kick` 的 MAC/秒数分开传。
- 清空圆心但保留半径会保存成功、daemon 按 0,0 计算导致围栏永远失败；空 SSID/WPA 密码同理。现在跨字段校验。
- 系统 AP 接口检测统一改为 IFF_UP 标志（`<...UP`），不再依赖 `state UP`，覆盖 clients/portal/forceap/pcip/apmac/ah/stats/portfwd/api/diy。
- `netwatch` stop 杀进程组/子进程，不再留下 `ip monitor`；fallback DNS 不再硬编码。
- `do_status`/`status.sh` 的 daemon 存活检查加 cmdline 校验，避免 PID 复用误报。
- P2 的 5354 dnsmasq 空转（1.58 已修）保持：FIFO + 3 秒 CPU 看门狗。
- 部署包曾因 Windows CRLF 使所有 Shell 脚本在设备上 `sh -n` 失败；新增 `.gitattributes` 强制 LF，部署 tar 前也做 LF 归一化。

## 仍存在/未修（已知边界）

- `VPN_SHARE=off` 时 tunshare 不维护 20400/12500 LAN 例外；只开 USB、AP 关闭时 DNS 代理/兜底仍依赖 AP alias。需要单独重构 USB-only DNS。
- stabilityd 仍是 1 秒循环，guard/super 也是 1 秒；待机耗电比 30 秒轮询高，但这是 P1 快速恢复的代价。
- 单实例锁仍是“检查 PID 文件再写”的 TOCTOU；两个同时启动的入口理论上可双开。
- 配置备份/客户端名单/端口转发仍有 `>>` 追加，手工编辑文件末尾无换行时可能粘连。
- `clients.sh`/`portfwd.sh` 的输入校验仍偏弱（MAC/IP/端口），API 转义只解决 shell 注入，不解决业务校验。
- WebUI 的“实时日志”开关只刷新一次；“busy”状态没有 UI；“恢复备份”对话框已修，但其他错误文案仍有中英混合。
- `portal.sh` 的 `nc` 循环失败时没有退避，端口被占可能忙循环。
- `daemon.sh` 没有父监督；daemon 被系统杀死后要等重启。
- sing-box 健康探测只验证手机自己的 VPN 出口，不验证 sb0 中转本身是否在转发；sb0 在但转发挂住仍可能判 up。
- 12550 兜底规则是 `to DNS_FALLBACK` 全端口，不限于 53。
- `tunshare` 的 LAN 例外、IPv6/DoH 在 USB-only 场景可能缺失。
- `customize.sh` 更新模块不会自动重启旧 tunshare/stabilityd；需要 WebUI“重启守护”或重启手机。
- docs/02/03 的字段数量/标签页/默认值仍有漂移。

## 验证

- 全部 shell `sh -n` 通过。
- WebUI smoke 通过。
- 设备端 `smoke.sh --live` 在部署后复跑。
- 重点真机复现：无 VPN 时 20450 不再抖动；`restart.sh` 不误杀；卸载顺序；地理围栏 live 分支。


## 1.62 DHCP DNS\n\n- 通过 
dc tether dns set 0 <addr> 设置 tether forwarder；PC 实测 DHCP option6 拿到 192.168.1.1。\n- DHCP_DNS=1、DHCP_DNS_ADDR=192.168.1.1 默认开启；关闭时恢复原 upstream（可能需要重连热点后 DHCP 参数才刷新）。\n- 53 DNAT 保留为静态 DNS 兜底；USB-only 使用同一 tether forwarder。\n