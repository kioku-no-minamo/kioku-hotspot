# 文档索引

> [← 返回模块 README](../README.md)

Auto Hotspot Trigger 的全部文档。每篇顶部都有「← 返回」与「上一篇 / 下一篇」导航。

> 当前版本 **2.08**（2026-12-25）。01–16、19–20、22、24–26 为常青参考；18、21、27–80 多为当轮审计/调查记录，按日期保留作历史证据（结论以文内标注的版本为准）。最近更新：[80 Force Mode 定时/倒计时/通知节流](80-force-mode-schedule-auto-off-notify.md)、[79 README 五语 + WebUI 西语 l10n + 语言按钮循环](79-multilingual-readmes-spanish-l10n-language-cycle.md)、[78 fail-open 恢复确认 + DNS 告警拆分](78-failopen-recovery-confirm-and-dns-alert-split.md)、[77 许可变更](77-license-mit-mixed.md)、[76 2.05 DNS S-hang 根因](76-dns-s-hang-tcp-no-daemon-fix.md)。旧版逐版记录已归档到 [docs/CHANGELOG.md](CHANGELOG.md)。

## 按用途查找

| 我想… | 看这篇 |
| :--- | :--- |
| 了解它怎么工作、有哪些文件 | [01 工作原理与目录结构](01-architecture.md) |
| 改配置（围栏、电量、温度、热点参数） | [02 配置与判定逻辑](02-config.md) |
| 重启 / 查状态 / 卸载 | [03 日常操作](03-operations.md) |
| 搞懂实现细节和那些"坑" | [04 技术要点与踩坑](04-internals.md) |
| 重新编译定位 / 热点组件 / WebUI | [05 重新编译组件](05-build.md) |
| 看兼容性说明、隐私注意 | [06 常见问题 / 隐私 / 兼容性](06-faq.md) |
| **排查具体故障** | [07 排障手册（实战案例）](07-troubleshooting.md) |
| 抄命令 | [08 诊断命令速查](08-commands.md) |
| 一分钟定位问题类别 | [09 快速自检表](09-checklist.md) |
| 网络时快时慢 / 延迟尖刺 | [10 Wi-Fi 延迟尖刺排查记录](10-latency-case.md) · [11 指纹手册](11-latency-fingerprints.md) |
| 换 ROM / 换设备能不能用 | [14 跨 ROM / 跨设备兼容性](14-portability.md) |
| 限制谁能连、给不给提示页、做端口映射、看耗电统计 | [15 客户端管控 / 受限提示页 / 端口转发 / 统计 / 备份](15-advanced.md) |
| **让热点里的设备走手机 VPN** | [12 热点流量走 VPN](12-vpn-share.md) · [16 热点中转（sing-box）](16-tunshare.md) |
| **看最近两次 DNS 故障与修复** | [76 S-hang 根因](76-dns-s-hang-tcp-no-daemon-fix.md) · [78 fail-open 恢复确认 / DNS 告警拆分](78-failopen-recovery-confirm-and-dns-alert-split.md) |
| **多语言 / README / 许可** | [README](../README.md)（English） · [Español](../README.es.md) · [Latina](../README.la.md) · [79 多语言与西语 l10n](79-multilingual-readmes-spanish-l10n-language-cycle.md) · [77 许可](77-license-mit-mixed.md) |
| **强制模式定时 / 自动关闭倒计时 / 通知省电** | [80 Force Mode 定时、倒计时与通知节流](80-force-mode-schedule-auto-off-notify.md) |
| **看这个仓库的历史是怎么来的** | [13 版本控制与提交历史](13-git-history.md) |
| **改代码前先看上次审计** | [21 1.73/1.74 审计记录](21-audit-1.74.md) · [18 1.59/1.60 审计记录](18-audit-1.59.md) · [27 架构审计（2026-12-16）](27-architecture-audit-2026-12-16.md) |
| **网络策略谁在写 / 状态机 / 23 号审计的整改结果** | [28 网络策略所有权与 netctl](28-net-policy-ownership.md) · [29 整改记录（2026-12-17）](29-rectification-2026-12-17.md) · [30 遗留项收敛（第二轮）](30-leftovers-2026-12-17.md) · [31 第三轮（单解析器/netd/日志/UI schema）](31-round3-2026-12-17.md) · [32 第四轮（冻结恢复/停 tether/i18n/时区）](32-round4-2026-12-17.md) · [33 第五轮（DNS 稳定性/CI）](33-round5-2026-12-17.md) · [34 第六轮（内置 dnsmasq 2.93）](34-round6-2026-12-17.md) · [35 第七轮（tunshare 采用 / T 双触发去重）](35-round7-2026-12-17.md) · [36 第八轮（可观测性/配置迁移/native/soak）](36-round8-2026-12-17.md) · [37 第九轮（Go 看门狗阶段1/WebUI 归档/迁移落地/VPN 保活）](37-round9-2026-12-18.md) · [38 第十轮（保存后端校验/决策表入 Go/native 深测/soak 自启）](38-round10-2026-12-18.md) · [39 第十一轮（DNS 探测入 Go/备份排除/soak 跨午夜/24h 观测）](39-round11-2026-12-18.md) · [40 S-hang 突发调查（23:10–23:33）+ 突发升级](40-shang-burst-2026-12-19.md) · [41 上游 RTT 采样 / soak CPU 修正 / 1.87 后观察](41-rtt-soak-cpu-2026-12-19.md) · [42 strict-order 慢主上游实验室 + 突发阈值 2](42-strict-order-lab-2026-12-19.md) · [43 15:08 自然 S-hang（RTT 正常）+ VIP addr churn 修复](43-natural-shang-vip-churn-2026-12-19.md) · [44 NETMON_DNS=0 实测 + gating 修复 + native tether 失败](44-netmon-dns0-2026-12-19.md) · [45 Go 阶段 2c vpnprobe](45-vpnprobe-phase2c.md) · [46 dns_watch_context + 多域名 RTT](46-shang-context-multidomain-rtt.md) · [47 缓存指标 + witness/CI/VPN 审计](47-cache-witness-vpn-audit.md) · [48 clients 协议化（diy 审计）](48-clients-diy-protocolization.md) · [49 native tether ERR18 重建](49-native-tether-rebuild-2026-12-19.md) · [50 path/VIP 探针入 Go](50-path-vip-probes-go.md) · [51 diy 防火墙协议化](51-diy-protocolization.md) · [52 DHCP option6 实测闭环](52-dhcp-option6-toggle-2026-12-19.md) · [53 witness 加固](53-witness-hardening.md) · [54 缓存指标入 API/WebUI](54-cache-metrics-ui.md) · [55 vpnstate Go 状态机](55-vpnstate-go.md) · [56 S-hang 与多域名 RTT 相关性](56-shang-correlation-2026-12-19.md) · [57 probe 失败上下文 + dnslog tail](57-shang-probe-evidence.md) · [58 直连上游 RTT 采样](58-rtt-direct-upstream.md) · [59 wake 等待入 Go](59-wakewait-go.md) · [60 dnsstate Go 状态机](60-dnsstate-go.md) · [61 S-hang 关联报告工具](61-shang-correlate.md) · [62 probe-fail 安全演练脚本](62-probe-fail-drill.md) · [63 daemon hotpolicy Go](63-hotpolicy-go.md) · [64 过夜观察/VPN absent/soak 跨日/GitHub CI](64-overnight-vpn-absent-soak-rollover-2026-12-20.md) · [65 daemon daphase Go](65-daphase-go.md) · [66 hotpolicy/clients/diy 真机演练](66-daemon-clients-diy-live-drills-2026-12-20.md) · [67 2.00 teardown 死循环/CPU 修复](67-cpu-teardown-loop-fixes.md) · [68 2.01 helper 降载/netd 核查](68-cpu-helper-optimizations.md) · [69 Go dnswatch 节拍](69-go-dnswatch-tick.md) · [70 2.02 state_get/看门狗/TTL](70-cpu-cache-netmon-watchdog.md) · [71 netd 系统侧排查](71-netd-system-side-audit.md) · [72 netd 3s 配额轮询根因](72-netd-quota-poll-root-cause.md) |

## 全部文档

| # | 文档 | 内容 |
| :--- | :--- | :--- |
| 01 | [工作原理与目录结构](01-architecture.md) | 判定流程、模块文件树、运行时生成的文件 |
| 02 | [配置与判定逻辑](02-config.md) | 全部配置项、充电/温度/位置算法、热点所有权机制 |
| 03 | [日常操作](03-operations.md) | 重启守护、看状态、自测定位、占位命令、卸载 |
| 04 | [技术要点与踩坑](04-internals.md) | 21 条实现细节：脱敏、uid 1000、BOOTCLASSPATH、路由表、热区单位、日志去重… |
| 05 | [重新编译组件](05-build.md) | `GetLoc` / `StartTether` 源码与 `javac` + `d8` 步骤、companion APK、WebUI（`npm run build:mod` + 冒烟测试）、打包 zip（`tools/package.sh`）、sing-box 下载 / `sbwrap` 编译 / `build-release.sh` |
| 06 | [常见问题 / 隐私 / 兼容性](06-faq.md) | 故障速查表、隐私提醒、版本兼容说明 |
| 07 | [排障手册（实战案例）](07-troubleshooting.md) | 15 个真实故障：现象 → 判断 → 处理 |
| 08 | [诊断命令速查](08-commands.md) | 手机侧 / 电脑侧常用命令合集 |
| 09 | [快速自检表](09-checklist.md) | 9 行「现象 → 优先查 → 常见原因」 |
| 10 | [Wi-Fi 延迟尖刺排查记录](10-latency-case.md) | 案例：AX211 × 手机热点，p90 100ms → 6ms |
| 11 | [网络延迟 · 指纹手册](11-latency-fingerprints.md) | 延迟问题的现象指纹与验证命令清单 |
| 12 | [热点流量走 VPN](12-vpn-share.md) | 热点客户端流量 + DNS 进 VPN：规则、配置、`ah vpn`、实测与排障 |
| 13 | [版本控制与提交历史](13-git-history.md) | 补建历史的由来、诚实声明、源码位置、不入库项 |
| 14 | [跨 ROM / 跨设备兼容性](14-portability.md) | 依赖分层、兼容矩阵、换机型适配清单与验证步骤；`system_server` 失效时的手工软 AP 兜底（`ah diy`） |
| 15 | [客户端管控 / 受限提示页 / 端口转发 / 统计 / 备份](15-advanced.md) | 白名单、上限、踢人、未授权设备重定向提示页、DNAT 端口转发、用量统计、备份恢复、WebUI 设备页、流量统计（每客户端 / 按域名近似） |
| 16 | [热点中转（sing-box）](16-tunshare.md) | 为什么上游 VPN 会丢弃转发包、`sb0` 中转架构、`SB_UID` / 出口自检 / 断网策略、sing-box 配置要点与第三方许可 |
| 17 | [代理应用保活](17-proxy-keepalive.md) | Doze 白名单 / AppOps / oom 优先级、假死重启，以及它不做什么 |
| 18 | [1.59/1.60 代码审计记录](18-audit-1.59.md) | 那次审计的致命/高危项、修复方式与已知边界 |
| 19 | [DHCP DNS 下发](19-dhcp-dns.md) | `ndc tether dns`、option6 下发与恢复、USB-only 场景 |
| 20 | [VIP 固定入口](20-vip.md) | VIP 是什么、DNAT + 反向 SNAT 怎么走、`.2` 偶发不通的排查 |
| 21 | **[1.73/1.74 代码审计记录](21-audit-1.74.md)** | 本次改动的审计：轮转只在启动执行、i18n 漏规则、vipmap 残留规则等；附可复用检查清单 |
| 22 | [连接记录与分流规则](22-connections.md) | 采集来源（Clash API）、connlog.sh / rules.tsv 格式、规则如何渲染成 sing-box route、API 与验证方法、已知边界 |
| 23 | [展示模式](23-demo-mode.md) | 临时演示状态：假数据覆盖面、停功能/恢复的实现与顺序、自动退出的触发点、边界（不是安全边界） |
| 24 | [管道卫生：不要 … | grep -q](24-pipe-sweep.md) | 4KB cmdline 与提前退出读端互等的真实故障、等价写法的规则、本轮 75 处改写与保留项、smoke 防回归 |
| 25 | [平板 / 横屏适配](25-wide-layout.md) | 断点、底栏变侧栏的做法、保存栏/提示条的固定定位补偿、配置页双列的条件、smoke 静态检查 |
| 26 | [BLE 信标（位置条件的 OR 分支）](26-beacon.md) | BEACON_* 配置、GetBeacon 扫描器（app_process + BluetoothServiceManager 补初始化）、daemon 的 check_beacon / check_location、日志与边界 |
| 27 | **[架构审计与交接（2026-12-16）](27-architecture-audit-2026-12-16.md)** | 两天事故后的架构问题清单（P0/P1/P2）+ 建议整改顺序 + 交接（设备/IP、日志、坑、遗留项） |
| 28 | **[网络策略所有权与单一写入者（netctl）](28-net-policy-ownership.md)** | 所有权矩阵、`tools/netctl.sh` 设计、状态 JSON/决策表、客户端探针、部署与回滚 |
| 29 | **[架构整改记录（2026-12-17）](29-rectification-2026-12-17.md)** | 按 docs/27 逐项落地：改了什么、验证结果、未做的与下一步 |
| 30 | **[遗留项收敛（第二轮，2026-12-17）](30-leftovers-2026-12-17.md)** | 1.77：VIP/portfwd 收编 netctl、5354 cpu-restart、config schema、外部 witness + service.d 守卫、getbeacon/setsoftap 打包；仍遗留项的取舍 |
| 31 | **[第三轮：单解析器 / netlink·Go / 日志归档 / WebUI schema（2026-12-17）](31-round3-2026-12-17.md)** | 1.78：单客户端 dnsmasq + 上游 failover（含 12:22 事故根因 NETMON 变量碰撞）、`ah-netd` Go netlink 守护、logrotate 24h 归档、WebUI 113 键同步 |
| 32 | **[第四轮：冻结恢复 ≤5s / 停系统 dns_tether / WebUI i18n / netd 时区（2026-12-17）](32-round4-2026-12-17.md)** | 1.79：独立 5353 冻结看门狗（实测 0.8–2.3s，drill 阈值回 5s）、dhcpdns 先写 DHCP DNS 再停系统 dns_tether、WebUI 239/239 文案 i18n、`ah-netd` 本地时间戳 |
| 33 | **[第五轮：DNS 稳定性收口 + CI 补齐（2026-12-17）](33-round5-2026-12-17.md)** | 1.80：非 T 2-strike + 0.3s 复检（T 仍立即）、看门狗 Recv-Q S 挂死快检、退役 cpuwatch tether 旧路径 + 2s tether guard、CI 三 job（shell/go/webui） |
| 34 | **[第六轮：内置新版 dnsmasq 2.93（静态 arm64）+ 多上游 failover（2026-12-17）](34-round6-2026-12-17.md)** | 1.81：`bin/dnsmasq` 2.93（Zig 0.17.1 静态交叉编译，可复现）、`--strict-order` 主→直连 223.5.5.5 fallback、`--user=`（Android 特例）、tick_dns 兼容、修 1.80 tether /proc 全扫性能 bug（dns-freeze 回 1.0/0.7s） |
| 35 | **[第七轮：supervisor 采用既有 tunshare / T 冻结只发一次重启（2026-12-17）](35-round7-2026-12-17.md)** | 1.82：`adopt_tunshare`（结束每 60s 的 rc=0 重启循环，采用 pid 9477→restart 正常）、`dns.restart_req` + `set -C` 3s 占位（22:51 dns-freeze delta=1，1.0s）、`test_supervisor` 19/0、`test_dns_single` 219/0 |
| 36 | **[第八轮：可观测性 / 配置迁移 / native DNS / 24h 采样（2026-12-17）](36-round8-2026-12-17.md)** | 1.83：`dns-report.sh` + `dns_proxy_start`/`dns_restart_storm` 事件 + WebUI DNS 卡/告警 + `status.sh`；`config-validate --missing` + `config-migrate`；`dhcpdns native` + detached tether 重建演练；`soak.sh` 已启动；旧备份清 122MB；仍未做 Go 迁移等（§7） |
| 37 | **[第九轮：Go DNS 看门狗阶段 1 / WebUI 归档·范围·缓存 / 配置迁移落地 / VPN 保活通知（2026-12-18）](37-round9-2026-12-18.md)** | 1.84：5353 看门狗迁入 `ah-netd` + 心跳/shell 兜底（Go 18/0；真机 0.5s，兜底 1.8s）；日志归档浏览器、48 键范围校验、S.cfg 修复；设备 config 66→113；VPN 保活/通知“未连接”；未做 Go 阶段 2/3、do_save 后端校验等（§8） |
| 38 | **[第十轮：保存后端校验 / 决策表入 Go（阶段 2a）/ native DHCP 深测 / soak 自启（2026-12-18）](38-round10-2026-12-18.md)** | 1.85：`do_save` 后端 config-validate（设备越界被拒）；`ah-netd decide` 与 `decide.sh` 一致（20 Go 测试）；native 二次 tether 重建后 DHCP option6 仍模块 DNS（需热点 toggle）；service.sh 开机续跑 soak；未做 Go 探针/主循环等（§6） |
| 39 | **[第十一轮：DNS 探测执行入 Go（阶段 2b）/ 配置备份排除 manifest / soak 跨午夜修 / 24h 观测（2026-12-18）](39-round11-2026-12-18.md)** | 1.86：`ah-netd dnsprobe`（UDP/TCP、A 解析；Go 25/0；设备与 dig 一致）；`manifest` 排除 `config.conf.bak.*`；soak report reset 标记；24h 到点报告；未做状态机/主循环等（§6） |
| 40 | **[S-hang 突发调查（2026-12-18 23:10–23:33）+ 突发升级缓解（2026-12-19）](40-shang-burst-2026-12-19.md)** | 1.87：12 次/22 分钟 S-hang 取证（非本地过载；假设=主 VPN DNS 慢+strict-order）；更正 docs/39 时间线；Go 看门狗 3 次/5 分钟 → `force_fb` 120s 切直连（复用既有机制；Go 26/0；待真机验证） |
| 41 | **[第十三轮：上游 RTT 采样 / soak CPU 逐区间修正 / 1.87 后自然观察（2026-12-19）](41-rtt-soak-cpu-2026-12-19.md)** | 1.88：`ah-netd dnsprobe --rtt` + `tools/dns-rtt.sh`（30s 主/备 RTT，已启动）；soak CPU 改逐区间法，24h 重算 dns 0.03%/stabilityd 1.08%（旧法低估）、38h 0.03%/1.36%；1.87 后 ~14h 无自然 S-hang；dnsmasq 2.93 无 `--log-time` |
| 42 | **[strict-order 慢主上游实验室 + S-hang 突发阈值下调（2026-12-19）](42-strict-order-lab-2026-12-19.md)** | 1.89：lab 证实 strict-order+慢主 2s → 1s 探针失败（2002ms），fast-dns-retry 无效，all-servers 快但有投毒面；24 并发 Recv-Q 仍 0B（真实 Recv-Q 另有原因）；阈值 3→2 次/5min（更早 force_fb）；Go 26/0，test_netd 142 |
| 43 | **[15:08 自然 S-hang（RTT 正常）+ VIP addr churn 修复（2026-12-19）](43-natural-shang-vip-churn-2026-12-19.md)** | 1.90：自然 S-hang recvq=9216B 时主 RTT 15–21ms（否定 slow-primary，阈值 2 未触发）；发现 vipmap 每轮对已存在 192.168.1.2/32 无条件 replace → netd 每 ~30s reconcile；修 add_addr 幂等（case 匹配，不用 grep -q 管道）；真机 netd addr trigger 5次/60s→0/75s；VIP/规则/audit 正常；15:57 reboot 验证 soak/dns-rtt 自启；test_vipmap_idem 19/0 |
| 44 | **[NETMON_DNS=0 实测 + gating 修复 + native tether 失败 + 首次自然 force_fb（2026-12-19）](44-netmon-dns0-2026-12-19.md)** | 1.91：修 stabilityd（DNS_ON gate/探针/on）与 Go 看门狗（dnsWatchConfigActive 每 tick 重读）无视 NETMON_DNS=0 拉回 5353；实测 0：5353 停、DNAT 隧道 DNS 198.19.255.254:53、PC 解析/204 正常；还原 1 后 ~4s 恢复；native `StartTether` ERR 18 / ndc 400 仍失败；期间 16:36:50、17:10:25、17:11:08 自然 S-hang（RTT 正常），17:10+17:11 首对触发阈值 2 → force_fb 120s；Go 27/0，全量 28 文件/2092 |
| 45 | **[Go 阶段 2c：VPN HTTP 探针执行入 Go `ah-netd vpnprobe`（2026-12-19）](45-vpnprobe-phase2c.md)** | 1.92：`ah-netd vpnprobe`（net/http、2xx/3xx/401/403/404、3s、Android CA/dns.up、IPv4-only）；`stabilityd.probe_vpn` Go 优先 + curl 回落；真机 `ok=1 code=204` ~1s；Go 45 tests（Linux 45/0）；test_vpnprobe 118/0；二进制 6.4MB（上限 8MB） |
| 46 | **[S-hang 取证增强：`dns_watch_context` + 多域名 RTT（2026-12-19）](46-shang-context-multidomain-rtt.md)** | 1.92：触发时事件/日志抓 pid/state/wchan/rchar..syscw/load/memavail/dnslog/net.json（dns-freeze 真机验证 wchan=do_signal_stop）；dns-rtt 第 8 列 extras + 3 域名（msftconnecttest/google/youtube）+ 逐域名 report；test_dns_rtt 73/0；尚待自然 S-hang 上下文 |
| 47 | **[缓存/TTL 可观测性 + witness/CI/VPN 取舍审计（2026-12-19）](47-cache-witness-vpn-audit.md)** | 1.92：dns-report 新增 8 键（queries/A/cached/forwarded/hit_pct/size/ttl/min_ttl；设备验证 hit_pct 5–11%、size 1000、ttl 0）；test_cache_metrics 119/0；witness 局限/CI Ubuntu/VPN fail-open 投毒审计（不改用户配置）；实际 TTL 不可观测 |
| 48 | **[clients.sh 全量协议化（diy.sh 仅审计）+ netctl 客户端链（2026-12-19）](48-clients-diy-protocolization.md)** | 1.92：`clients.json`→netctl 生成 AH_CLIENTS(v4/v6)/AH_PAUSE/AH_PORTAL（顺序/钩子/audit/stale/flush）；legacy 直写降级保留；真机 apply want=0 audit sync；test_clients 106/0、ownership 55/0、features 46/0、netctl 125/0；diy 未改（分阶段方案） |
| 49 | **[native tether ERR 18 根因 + detached rebuild/退避 + DHCP option6（2026-12-19）](49-native-tether-rebuild-2026-12-19.md)** | 1.92：ensure 调度 `_native-worker` stop→start + REBUILD_MARK 180s；真机 tether pid 9428 重建成功、AP blip ~3–10s、alias/VIP/tun/PC 解析恢复；DHCP option6 仍未切（NATIVE_MARK 抑制 ensure、ipconfig renew 未变、待热点 toggle）；test_dhcpdns_rebuild 26/0 |
| 50 | **[Go 阶段 2d：pathprobe / vipprobe（2026-12-19）](50-path-vip-probes-go.md)** | 1.93：`ah-netd pathprobe`（ip rule/neigh/route → path_ok/client_path/client_src/path_why）与 `vipprobe`（iptables ahctl-vip + ping → vip_ok/vip_target/vip_why）；stabilityd Go 优先 + 旧 shell/GO=0 回落；真机 path relay→sb0、vip ok；Go 68 tests；test_pathvip 278/0；test_netd 148/154 |
| 51 | **[diy.sh 防火墙协议化第一步（2026-12-19）](51-diy-protocolization.md)** | 1.93：`diy.json`→netctl `AH_DIY_FWD`/`AH_DIY_NAT`（顺序在 AH_PAUSE/AH_CLIENTS 后、AHCTL_FWD 前；有意的行为变化）；legacy fallback；local_network/TERMUX_SSHD 仍 diy；无 diy.json 完全旧行为；test_diy 140/0、ownership 69/0、features 54/0；真机 diy on/off 未练 |
| 52 | **[DHCP option6 实测闭环（2026-12-19）](52-dhcp-option6-toggle-2026-12-19.md)** | 1.94：`tests/lab/dhcpdiscover` 绑 wlan2 发 DHCPDISCOVER → normal/native **OPTION6_DNS 都是 10.119.89.206**；normal 由 `AHCTL_DNS` 把 wlan2:53 全 DNAT→192.168.1.1:5353，native 系统 dnsmasq 监听 10.119.89.206:53（上游 218.104.78.2/58.242.2.2）；PC 用 `-Server 10.119.89.206` 两模式都解析成功；PC 旧租约 17:29:57 的 192.168.1.1/223.5.5.5 是历史值（未续租），**option6 已闭环/可用** |
| 53 | **[witness 加固：去静默 TOFU / marker / bootstrap / guard / watch（2026-12-19）](53-witness-hardening.md)** | 1.94：双 witness 缺失且已有 baseline marker → `verify` ok=0 `witness_missing` + alert（不重建）；`manifest.sh bootstrap` 显式锚定；`guard` fail-closed（无 marker 旧安装兼容 exit0）；`watch` 1800s 周期复核（service.sh 拉起）；卸载清 marker；真机 witness_mismatch→bootstrap 恢复、marker 2、guard 0、watch pid 12241、smoke 166/0；test 170/190/86 |
| 54 | **[dnsmasq 缓存/TTL 指标入 API/WebUI（2026-12-19）](54-cache-metrics-ui.md)** | 1.94：`api.sh stability` 8 个 `dns_cache_*` 透传；WebUI DNS 可观测性新增“DNS 缓存”小节（命中率/查询/A/size/TTL；0=未限制；en/ja）；status 缓存行；`npm run build:mod` 新资产 `index-D-qkiWUT.js`；真机 API 8 键/status；test_cache_ui 152、observability 269；hits 仍日志行级近似 |
| 55 | **[Go 阶段 2e：VPN 健康状态机 `ah-netd vpnstate`（2026-12-19）](55-vpnstate-go.md)** | 1.94：纯 Go 状态转移（FAILS/OKS/EDGE_OKS/HEALTH_STATE，ok=1/0 分支与旧 shell 逐字节）；`VPN_STATE_GO=0`/坏输出/curl 回落旧路径；真机 `unknown→up`，stabilityd pid 23486，vpn on/probe ok/audit sync；Go 75（Win 72+3 skip，Linux 75/0）；test_vpnstate 200、stability 88、netd 161 |
| 56 | **[S-hang 与多域名 RTT 相关性（2026-12-19）](56-shang-correlation-2026-12-19.md)** | 1.94：270 样本 base>=200ms **0**，extras>=200ms msft 49/google 32/youtube 39；19 个可对拍自然 S-hang 中 9 个（47%）前 45s 有 extras>=200ms、**0 个**有 base>=200ms；直接主上游 msft 冷查 568ms（223=53–87ms）、5353 缓存 20ms；尖峰不充分（19:04:24 981ms 无 S-hang）；自然 26 次、Recv-Q=0 未解 |
| 57 | **[S-hang 取证深化：dns_probe_fail_context + dnslog_tail（2026-12-19）](57-shang-probe-evidence.md)** | 1.95：首次 probe 失败新事件（21 字段：dns_probe/dns_fails/state/pid/recvq/wchan/io/load/memavail/dnslog/tail/net；recvq=0 有效 vs -=不可读；仅首败、不改 2-strike/冷却）；dnswatch context 末尾 dnslog_tail（T drill 真机 query/reply 尾）；test_probe_context 58/0、dns_single 253/0、netd 173/0；自然 probe_fail_context 待样本 |
| 58 | **[直连主上游多域名 RTT 采样（绕过 5353 缓存）（2026-12-19）](58-rtt-direct-upstream.md)** | 1.95：`dns-rtt-direct.sh` 每 30s 直连 dns.up + 223 对照（one/msft/google/youtube；9 列 TSV + report ge200）；service.sh 自启；设备 pid 12746、首 6 样本 primary msft max 358ms ge200 1/6、ctrl 0；test 171/0；待 2–4h 数据对齐 |
| 59 | **[Go 阶段 2f：wake 等待入 Go `ah-netd wakewait`（2026-12-19）](59-wakewait-go.md)** | 1.95：inotify+`--also-file`+poll 降级、不删文件；`sleep_loop` Go 优先（WAKEWAIT_GO=0/坏输出回落旧 0.25s）；真机 wakewait 进程出现、dns-freeze 14/0 9.5s、恢复 0.7/0.8s；Go 89（Win 85+4 skip；Linux 89/0）；test_wakewait 175/0、dns_single 253、netd 173 |
| 60 | **[Go 阶段 2g：DNS 探针失败/成功状态机 `ah-netd dnsstate`（2026-12-19）](60-dnsstate-go.md)** | 1.96：纯决策 18 行 KV（计数/阈值/hint/restart/fallback/force_fb/claim）；`DNS_STATE_GO=1` 默认、=0/坏输出回落旧逻辑；事件/claim/context/pending 保留；566k+9.7k 穷举与 1152 组集成差分 0 差异；Go 100（Win 96+4 skip；Linux 100/0）；test_dnsstate 430、stability 142、dns_single 281、netd 191；真机部署/CLI/VPN up；自然 probe fail 待样本 |
| 61 | **[S-hang 关联报告 `shang-correlate.sh`（2026-12-19）](61-shang-correlate.md)** | 1.96：只读对齐 events+context/tail+前 45s RTT/direct+follow force_fb；测试 337/0；真机 45 watch（8 压测+2 T+35 自然）、tail 5 客户端域名（immersivetranslate×2、ytimg、alipay、visualstudio）、extras ge200 13/28 vs base 0、direct 3/5 vs ctrl 0、force_fb 18；docs/61 |
| 62 | **[probe-fail 受控演练脚本 `probe-fail-drill.sh`（2026-12-20）](62-probe-fail-drill.md)** | 1.97：只丢本机 `OUTPUT lo udp 5353`（不影响客户端）；预检/`--run`/`--seconds`/`--expect`/trap+detached 清理/退出码；真机受控 3 次取得 `dns_probe_fail_context`（recvq=0,state=S,wchan=do_sys_poll,tail=reply），x2→restart、x3→fallback ttl120、恢复；`recvq=0` 不等同静默挂死；测试 264/0；docs/62 |
| 63 | **[Go 阶段 3a：daemon 热点条件决策 `ah-netd hotpolicy`（2026-12-20）](63-hotpolicy-go.md)** | 1.98：纯决策 `ok/reason/fail_count/close_confirm/hotspot_on/owned → new_fail_count/should_close/action`（7 枚举）；daemon Go 优先/`HOTPOLICY_GO=0` 回落旧块；2352 组 0 差异；Go 109（Win 105+4 skip；Linux 109/0）；test_hotpolicy 430、netd 212；真机 CLI/daemon 重启 force 模式；条件分支待非 force 验证 |
| 64 | **[过夜观察（12-20）：S-hang 静默 / VPN absent / soak 跨日修复 / GitHub CI 首跑](64-overnight-vpn-absent-soak-rollover-2026-12-20.md)** | 1.98：S-hang 仅 1（01:02）；VPN absent 3 次→fail-open/回主导致 restarts 20/1h6/alert1；自然 probe_fail 4 全 recvq=0/state=S/do_sys_poll，恢复 1–4s；soak 跨日 bug 修复（旧写 12-19/791 样本→新 12-20 文件 sample1；test_soak_rollover 22/0）；GitHub Actions 1.97 run 50588210641 3/3 success；clients 白名单真机见 docs/48 §11 |
| 65 | **[Go 阶段 3b：daemon daphase（airplane>force>suspend>normal）](65-daphase-go.md)** | 1.99：18 输入→phase+15 do_*；daemon Go 优先/`DAPHASE_GO=0` 回落旧原文；`exp_rst` 修复；Go 123（Win 119+4 skip；Linux 123/0/0）；983040 组差分/不变量 0 差异；test_daphase 512/0（real 615）、netd 259；真机 force Go/`HOTPOLICY_GO=0`/`DAPHASE_GO=0`/suspend clear（sysfs 只读→hold/airplane 离线） |
| 66 | **[1.99 真机演练：hotpolicy 全分支 / clients kick·portal·白名单重启持久化 / diy on·off](66-daemon-clients-diy-live-drills-2026-12-20.md)** | 1.99：skip-manual/disable/keep-ours/1-2→2-2 disable→idle-off→re-enable/temp 首败关/geo debounce；kick 6s（DROP 8/308B、audit 5 drift→sync）；portal（AH_PORTAL DNAT 80→8088，PC 被拒 ping=0 但 HTTP 200/2209B 访问受限×3）；白名单跨重启（whitelist=1/allow/AH_CLIENTS v4+v6/audit sync/PC 放行）；diy --force ap0/diy.json/AH_DIY_*/audit sync，dnsmasq UDP/67 忙（framework DHCP），off 清链幂等；两次重启 VPN 未自动重连；SSH 改 192.168.1.1 |
| 67 | **[2.00：热点关闭时 teardown 死循环 / VIP 告警 / 调试进程 CPU 修复](67-cpu-teardown-loop-fixes.md)** | 2.00：vpnshare teardown 幂等（off 时 exit 0）+ ensure force=0 跳 reconcile；VIP 无共享即跳过/转换才告警；netmon tick 无对象早退；dns-watch 心跳新鲜 1s；vip_guard 空转跳过；设备 NETCTL_EVERY 4→30（75s lockbusy 0）；停 soak/rtt/direct/connlog/cpuwatch；off 演练 123s：teardown=1/vipmissing=0/lockbusy=6（原 130/237/84）；新 test_cpu_loop_fixes 54/0；WSL/CI 全量 47/6473（本地相关测试全过） |
| 68 | **[2.01：on-state helper 降载、dnswatch/wakewait、netd-iptables-restore 核查](68-cpu-helper-optimizations.md)** | 2.01：portfwd 未变 1.17→0.17s、vipmap 0.68→0.20s、netmon `NETMON_TICK_MIN=60`（2.71s→60s 内 0.03s）、wakewait 去 timeout 壳；ah-netd 1.7→1.0%、stabilityd 子 0.7→0.25%；netd worker 父 2148/netctl 0 apply → 系统侧；vpnshare 0.50s、supervisor 0.5%、netmon 单次 2.7s 为残留 |
| 69 | **[Go dnswatch pacing：config 2s / 心跳 1s（2.01）](69-go-dnswatch-tick.md)** | 2.01：dnswatch 250ms 拍不再每拍读 config/写心跳；大 tick 1s housekeeping；S-hang 第 8 拍时延不变；新 5 顶层 Go 测试；Go 128（Win 124+4 skip；Linux 128/0/0）；真机 hb age=0、CPU 1.7→1.0% |
| 70 | **[2.02：state_get 快速路径、非阻塞 dns 看门狗、helper TTL、force 去重](70-cpu-cache-netmon-watchdog.md)** | 2.02：state_get 纯 shell（100 次 5044→133ms）；dns_watchdog 跨拍采样（netmon tick 2.8→0.76s real）；force 去重；vpn/clients/dhcp TTL 60s + vpn 指纹；dns-watch 2s；supervisor 2s（待重启）；30s delta：netwatch 0.87%、stabilityd 父0.70/子0.07%、daemon 0.13%；test_cpu_loop 101/0 |
| 71 | **[netd 系统侧高占用排查：restore worker 3s 重放、Astrill/NetworkPolicy/OEM tether 统计](71-netd-system-side-audit.md)** | 71：netd 2148 子进程 29160/5816 是系统 iptables-restore 常驻 worker；rchar 每 ~3s 同字节(v4=v6)脉冲，暂停 daemon+stabilityd 22s 仍持续；归一化规则稳定（仅偶发 bw_costly_tun0 重建）；logcat：NetworkPolicy 更新/TetherController 3s/OplusTetheringStatistician/Astrill VPN(uid 10332) requestNetwork；非模块；建议见文 |
| 72 | **[netd 3s iptables-restore 根因：ColorOS 热点通知轮询 → NetworkStats → NetworkPolicy 配额重下发](72-netd-quota-poll-root-cause.md)** | 72：`OplusTetheringNotification` 按 `softap.notify.freq`（默认 3s）→ `getTotalTraffic()`（forceUpdate+querySummary）→ NPM `UsageCallback(threshold=0)` → `updateNetworkRulesNL()` → `rmnet_data6`/`tun0` remove+setInterfaceQuota → netd `bw_costly_*` 重建 → v4/v6 restore worker 脉冲；关限额无效；可调大属性（需客户端变化/重启热点生效），本轮已恢复默认未落地 |
| 73 | **[2.03：热点通知轮询降载落地为 WebUI 高级配置 SOFTAP_NOTIFY_OPT（默认开启）](73-softap-notify-adv-config.md)** | 2.03：WebUI 高级→通知开关（默认开）→ softap.notify.freq=30（关=3）；schema 114 键；service.sh 开机/daemon netmon_tick/api do_save 调用；真机重启热点后 3s 脉冲消失（FORCE_UPDATE +3/10s→+1/12s，rchar 24–30s）；test_softap_notify 54/0；WSL 48/6571 |
| 74 | **[2.03 收尾审计 + main 合并 / 分支清理](74-audit-and-merge.md)** | 2.03：审计 40 commits；修时钟回拨 TTL（daemon vpn/dhcp/clients）/netmon 节流/dns-watch 心跳；state_get fuzz 18 值一致；113 shell sh -n；do_save 退出码已在 4cb5b78 修；test_cpu_loop 106/0；WSL 48/6576；main fast-forward；删除 feat/webui-lit-rewrite·fix/ap-mac-pin·feature/diy·dsh 旧分支；只留 main |
| 75 | **[2.04 桌面组件品牌迁移：Kioku Hotspot / com.kiokunominamo.autohotspot](75-companion-rebrand-kioku-hotspot.md)** | 包名全链路改新包（Java/metadata/action/notify/pin/tunshare/proxy/stabilityd/customize/uninstall；升级清旧包）；三语应用名/快捷方式 Kioku Hotspot；About=Kioku Hotspot + 副标题 An Auto Hotspot Trigger.（module.prop/do_about/app.js/bundle）；APK 重编+真机换包、FGS/通知/About 核过；test_companion_rebrand 64/0；WSL 49/6652；首字母大写修正 Kioku Hotspot / App 1.1 |
| 76 | **[2.05：DNS S-hang 根因——`--no-daemon` 让 dnsmasq 在主循环同步处理 TCP DNS](76-dns-s-hang-tcp-no-daemon-fix.md)** | 真机 `/proc` 抓到主进程 `wchan=wait_woken`、`readv fd=10`（上游 VPN DNS TCP）阻塞；`--no-daemon` 是 debug 模式（不为 TCP 查询 fork），改 `--keep-in-foreground` + bundled `--log-facility=-` + 显式 `--pid-file`；5354 同修；`dns_procs` 排除 TCP fork 子进程；test_dns_single +14；2.05 |
| 77 | **[许可变更：自有代码 MIT + 第三方组件保留原许可证](77-license-mit-mixed.md)** | 自有代码改 MIT（旧版本仍 GPL-3.0）；sing-box GPL-3.0-or-later / dnsmasq GPL-2.0-or-later 不变；THIRD-PARTY 一次补齐 WebUI 前端依赖（lit BSD-3-Clause、Material Apache-2.0、qrcode-generator MIT、tslib 0BSD 等）；发布白名单纳入根 LICENSE 与新增许可全文；test_license |
| 78 | **[2.06：fail-open 恢复先确认隧道路由 + DNS 重启告警拆分](78-failopen-recovery-confirm-and-dns-alert-split.md)** | fail-open 退出先 pending（写 fail_open=0 让 netctl 装回路由，保持 latch、DNS 仍 223）；pathprobe 按 relay 期望确认 20450→sb0 后才清 latch/宣告 recovered；120s 超时或依赖丢失回退；`dns_restarts_unexpected_1h` / `dns_restarts_switch_1h` 拆分（`dns_upstream_switch`=正常切换，其余=意外失败重启），告警只数意外失败；netmon storm/API/status/WebUI/i18n 同步 |
| 79 | **[2.07：README 五语 + WebUI 西语 l10n + 语言按钮循环修复](79-multilingual-readmes-spanish-l10n-language-cycle.md)** | 整理 README/文档：新增 Español / Latina；旧版逐版记录归档到 docs/CHANGELOG*.md；docs 索引按编号重排；docs/03/04/13/23 过时说明修正。WebUI 西语完整 l10n（773 词条/46 规则/207 日志/16 单位），check-i18n 扩 en/ja/es，smoke 验西语全页+日志；语言按钮循环改为 中文 → 日本語 → Español → Latina → English（不再重复系统英文）；test_i18n_docs 新增；2.07 |
| 80 | **[2.08：Force Mode 定时/倒计时自动关闭 + 通知节流 + 端口转发嵌入](80-force-mode-schedule-auto-off-notify.md)** | 新增 3 个高级配置：`FORCE_DURATION_PICKER`、`FORCE_SCHEDULE_ENABLE`、`FORCE_SCHEDULE_RANGES`；`force-schedule.sh` 按本地时段自动开关 + 倒计时到期；Status 弹窗 4 选项（手动/1h/3h/自定义）+ 不再询问；Status/通知倒计时；通知热点开≤60s、待机不刷新；端口转发规则嵌进高级「端口转发」组，关闭时不显示；tests/test_force_controls；2.08 |
| — | [WebUI 美化方案](UI-BEAUTIFY-PLAN.md) | 现状诊断（D1–D10）、间距/字号/动效 token、图标体系、验收清单与回滚方式 |

## 历史归档

- [docs/CHANGELOG.md](CHANGELOG.md) — 英文完整版本记录（1.0–2.06，2026-12-24 从根 README 移入）。
- [docs/CHANGELOG.zh.md](CHANGELOG.zh.md) — 中文版本记录归档（截至 1.75；后续摘要见根 README.zh.md）。
- [docs/CHANGELOG.ja.md](CHANGELOG.ja.md) — 日本語変更履歴アーカイブ（1.75 まで；以降の要約は README.ja.md）。
- [UI-BEAUTIFY-PLAN.md](UI-BEAUTIFY-PLAN.md) — 1.27 的视觉整改方案，仅作历史参考；当前 UI 以其后记录与 WebUI 源码为准。

## 推荐阅读顺序

**首次使用**
```
README → 01 → 02 → 03
```

**出问题了**
```
09 快速自检表 → 07 排障手册 → 08 命令速查
```

**想改代码 / 深挖原理**
```
04 技术要点 → 05 重新编译
```

**网络卡顿 / 延迟不稳**
```
10 案例（看结论）→ 11 指纹手册（逐项验证）
```

**热点里的电脑要跟着手机走 VPN**
```
12（原理与 CLI）→ 02 配置（VPN_SHARE_*）→ 08 命令速查
```

---

*最后更新：2026-12-25（2.08）*
