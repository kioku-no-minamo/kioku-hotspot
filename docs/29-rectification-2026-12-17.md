# 29. 架构整改记录（2026-12-17）

> [← 返回文档索引](README.md) · [← 架构审计（2026-12-16）](27-architecture-audit-2026-12-16.md) · [28 网络策略所有权](28-net-policy-ownership.md)
>
> 按 docs/27 §3 的整改顺序落地。本文是「做了什么、怎么验证、还剩什么」，不是设计文档（设计见 28）。
> 版本：1.76（`versionCode=76`；`module.prop` 增加 `buildId`，打包时写入真实值）。

---

## 0. 一页总览（docs/27 逐项对照）

| docs/27 | 问题 | 本轮整改 | 验证 |
| :--- | :--- | :--- | :--- |
| **P0-1** | iptables / ip rule 多个人各写各的 | 新增 `tools/netctl.sh`（唯一 writer）+ `tools/netlib.sh`（统一探测）；vpnshare/tunshare/stabilityd/netmon/netwatch **不再写内核策略**，只写意图 JSON + `netctl reconcile`；IPv4 转发/MSS/DoH/IPv6/DNS 全收进 `AHCTL_*` 链，`iptables-restore --noflush` 整链原子替换；受管 ip rule 按 pref diff；`cleanup-legacy` 清旧规则；`audit` 查漂移；`netwatch` 降为事件触发器 | `tests/test_netctl.sh`（离线 mock 内核，plan/reconcile/幂等/漂移自愈/多接口/fail-open/absent/off/旧规则清理/flush）；`smoke.sh` 单一写入者静态门禁；设备 `netctl audit` |
| **P0-2** | 4 进程 + 文件标志的分布式状态机、反馈环 | `tools/decide.sh` 纯函数决策表（vpn × DNS × path × latch）；stabilityd 只做计时/探针/写状态；修掉 `SB_FAILOPEN_DELAY` 被绕过、`SB_PATH_CHECK=0` 删标记、`SB_REQUIRE_VPN` 失效、health 用 uid 0 / gate 用 SB_UID 不一致；`tunshare` 改为读 `net.json` 的 gate；`net.json` 过期 → 保守 fail-open + 5354 顶层 | `tests/test_decide.sh`（16 例）；`tests/test_stability_logic.sh`；`drill.sh` 场景 |
| **P0-3** | 无名文本文件 + 哨兵当控制信号 | 版本化 JSON 快照 `/data/local/tmp/ah_state/*.json`（扁平、原子写、schema 校验、单 writer）；`tools/state.sh`（无 jq/python）；事件改 JSONL；UI/API 改读状态；旧 `vpn.health`/`tunshare.failopen`/`auto_hotspot.vpn`/`stability.events` 不再写 | `tests/test_state.sh`（26 例）；schema 文件 `conf/schema/*`；`smoke --live` 校验 |
| **P0-4** | 没有客户端视角端到端检查 | stabilityd 新增：① DNS 探针要「答对」（`one.one.one.one → 1.1.1.1/1.0.0.1`，被投毒/报错均 fail；UDP 失败再 TCP）；② 客户端路径探针（`ip route get 1.1.1.1 from <真实客户端> iif <iface>` 判定 relay/direct/weak）；③ VIP 探针（规则 + ping 目标）；④ 原有 VPN 探针。DNS 故障检测加快到 2s 一轮、首次彻底失败即顶层切 5354（≤~5s），连续 2 次失败异步请求 netmon 重启 5353 | `tests/test_stability_logic.sh`（DNS 判对/路径分类）；`drill.sh dns-freeze` 等 |
| **P0-5** | 重复实现 / 契约靠字符串 | 探测逻辑集中 `netlib.sh`（ap/usb/share/lans/tun/table/dns/cell/alias… 原 6 份拷贝）；规则只由 netctl 一份生成（`vs_apply`/`vs_apply_inc` 双份删除）；daemon 写结构化 `daemon.json` 结论，`api.sh last_verdicts` 不再 grep 英文日志；`api.sh statejson/integrity` 新增 | `tests/test_netctl.sh`、`smoke.sh` lans 规范化回归（改测 netlib）；`api.sh` 在设备上的输出 |
| **P1-6** | 4 层 supervisor + 手写 cmdline 检查 | 新 `tools/supervisor.sh`（flock 单实例；直接管理 daemon/tunshare/stabilityd/netwatch/connlog/proxy_keepalive/cpuwatch；wait 回收；指数退避；TERM→3s→KILL；启动时 pid+starttime 校验清理旧孤儿）；删 `stabilityd-guard/super` 与 daemon 的 `*_guard()`；`service.sh` 直接 `exec supervisor run`；`restart.sh` 改 supervisor 包装（保留 CODEFP 语义）；`killdaemon.sh`→supervisor stop；demo/uninstall 改用 supervisor | `tests/test_cpuwatch.sh` 的 supervisor 分支、`tests/test_drill_static.sh`；设备 `supervisor.sh start/status/restart/stop` |
| **P1-7** | 没有通用 CPU 看门狗 | 新 `tools/cpuwatch.sh`（每 2s 一次 awk 扫 `/proc/*/stat`，连续 5 次 >70% 才动作；启动宽限、低阈值迟滞、冷却/冷却目录、按 starttime 复核）；分类：5353/5354 dnsmasq → 重启；系统 `dns_tether` → 安全 tether stop/等 AP 消失/start/等 AP 上线/dhcpdns ensure；`tr`/模块孤儿 shell → 杀；未知/受保护只记日志。现场再次复现系统 dns_tether 空转（PID 3375，~97% CPU） | `tests/test_cpuwatch.sh`（84 例）；设备实跑见 §4 |
| **P1-8** | DNS 栈最脆 | 本轮先做：5353 探针「答对」+ 2s 级失败切换 + `netmon dns restart`（owner 内部重启，不再被「AP 还在」拒绝）+ dnsmasq SIGSTOP 可被 CONT→TERM→KILL 收掉 + 5353 去重保留非 T / 带 `--server=/` 的实例 + `dns_stop` 不再阻塞。**未做**：把 3 个 dnsmasq 并成 1 个（见 §5） | `drill dns-freeze`；`netmon.sh dns restart` 设备行为 |
| **P1-9** | 没有演练/场景测试 | 新 `tools/drill.sh`（9 个场景：dns-freeze / singbox-kill / tunshare-kill / stabilityd-kill / stabilityd-freeze / vpn-absent / rule-drift / rule-drift-hook / manifest-check；每场景注入→断言客户端 DNS/HTTP/路由→恢复→审计；全局 trap 恢复；`--yes` 才跑）；`stability-test.sh` → 薄包装；离线 `tests/` + `tests/run.sh` + GitHub Actions CI | `tests/*.sh`；设备 `drill.sh --yes`（见 §4） |
| **P1-10** | 发布/升级链路无指纹 | 新 `tools/manifest.sh`（`manifest.sha256` + `manifest.id` + `buildId` 写入暂存 `module.prop`；`verify` 写 `integrity.json`；外部 witness `ah_state/manifest.expected` 识别整目录回滚；首次成功校验才建立/安装时更新基线）；`package.sh`/`build-release.sh` 生成；`customize.sh` 安装时写 witness+自检；`service.sh` 启动 verify；`api.sh integrity` 输出；`module.prop` 1.76/buildId | `tests/test_manifest.sh`（77 例）；设备 `manifest.sh verify` + `integrity.json` |
| **P2** | 性能/可观测性/配置 schema | 观测：事件 JSONL（按天、保留 2 天、5000 行封顶）；`netlib nl_refresh` 每轮只取一次 ip 快照（netctl 期望计算与 legacy 探测共用）；netctl 按 digest 5s 内跳过核验。**未做**：配置 schema 化、主日志 JSONL、Go/Rust 控制面 | 见 §5 |

---

## 1. 新增 / 主要改动文件

**新增（运行时）**
- `tools/netctl.sh` — 网络策略唯一写入者（期望状态 → AHCTL 链/钩子 + 受管 ip rule + table 2001；plan/reconcile/audit/status/cleanup-legacy/flush）
- `tools/netlib.sh` — 共享网络探测（nl_*），所有组件只此一份
- `tools/state.sh` + `conf/schema/{daemon,vpn,tun,net,dns,netctl,integrity}.schema` — JSON 状态/事件
- `tools/decide.sh` — 纯函数决策表
- `tools/supervisor.sh` — 单层 supervisor
- `tools/cpuwatch.sh` — 通用 CPU 空转看门狗
- `tools/drill.sh` — 故障注入演练
- `tools/manifest.sh` — 构建指纹/完整性校验
- `tests/`（离线测试 + `tests/run.sh` + `tests/mockbin/` 有状态假 ip/iptables）、`.github/workflows/ci.yml`

**重写 / 修改**
- `vpnshare.sh`（1057→425 行：只做探测+写 `vpn.json`+reconcile；CLI 不变）
- `tunshare.sh`（618→541 行：只做 sing-box 生命周期+写 `tun.json`；`path_gate` 读 net.json；去掉规则/旧状态/hook_service）
- `tools/stabilityd.sh`（重写为决策控制器 + 4 类探针；写 `net.json`；5354 仍归它）
- `tools/netmon.sh`（DNS 段重写：只跑 5353 dnsmasq；写 `dns.json`；新增 `dns restart`；`dns_kill` CONT→TERM→KILL；`dns_dedupe` 保留非 T/带分流项；`dns_upstream` 读 net.json/vpn.json）
- `tools/netwatch.sh`（薄事件源 → `netctl reconcile --force`）
- `daemon.sh`（删 `*_guard()` / 规则删除；写结构化 `daemon.json`；`log_group` 保留原日志文案）
- `service.sh`（单层 supervisor exec；启动清 OFF_FLAG/旧 command/stop 标记；启动时 manifest verify）
- `tools/restart.sh`、`tools/killdaemon.sh`、`tools/demo.sh`、`uninstall.sh`（迁移到 supervisor / netctl）
- `webroot/api.sh`（verdicts 读 daemon.json；avail/stability/events 读新状态+JSONL；新增 `statejson`/`integrity`；兼容旧文件 fallback）
- `tools/smoke.sh`（新静态门禁 + 新 `--live` 检查；旧的 lans 规范化回归改测 netlib）
- `config.conf.example`（新增 `CPU_*`、DNS 探针、决策节拍默认值）
- `module.prop` 1.76 + `buildId`；`tools/package.sh`、`tools/build-release.sh`、`customize.sh` 接入 manifest
- **删除**：`tools/stabilityd-guard.sh`、`tools/stabilityd-super.sh`

**文档**
- 新增 `docs/28-net-policy-ownership.md`（所有权矩阵 + 状态机 + 部署）、本文件
- `docs/README.md`、`docs/27` 顶部指针

---

## 2. 行为变化（升级须知）

1. **`ah vpn off` / `VPN_SHARE=off` 现在真的会停掉 20450/20500/20400/12500**（旧 `vs_apply` 无视它们；由 netctl 统一执行）。
2. **fail-open 时不再拦 DoH / IPv6**：客户端直连（20500→蜂窝）时，旧的 DoH REJECT / IPv6 REJECT 会误伤；现在只在 `mode=tun` 时装。
3. **`SB_FAILOPEN_DELAY` 真正生效**（默认 10s；`absent`/进程死仍立即）；DNS 故障则**立即**切 5354（不迟滞）。
4. **DNS 探针失败阈值**：2s 一轮；首次彻底失败（UDP+TCP 均不对）→ 顶层切 5354；连续 2 次不答对 → 请求重启 5353（旧：5s 一轮、x2 重启、x4 才切，且 `dns off` 被拒是空操作）。
5. **`health` 探针与 `path_gate` 用同一个 `SB_UID`**（旧：uid 0 vs SB_UID 不一致）；`SB_PATH_CHECK=0` 只跳过健康/VIF 检查，不再删 fail-open 标记。
6. **无蜂窝表时不出 20500**（不再把直连兜底指向 VPN 表/死路）；无 tun 时不再留 20500。
7. **`auto_hotspot.vpn.off` 开机清理**（旧「重启前有效」实际会跨重启保留）。
8. **`service.sh` 变成 `exec supervisor.sh run`**；`main` 日志前缀 `[supervisor]` / `[cpuwatch]` 出现；旧 guard/super 日志/事件不再出现。
9. **`stabilityd.sh stop` / `stabilityd-guard.sh stop` 不再存在**：用 `supervisor.sh stop` / `restart stabilityd`。
10. 旧状态文件（`vpn.health`、`tunshare.failopen`、`auto_hotspot.vpn`、`stability.events`）不再写；迁移后旧文件若还在无影响（api 有 fallback，uninstall 清）。

---

## 3. 离线测试

| 测试 | 覆盖 | 结果 |
| :--- | :--- | :--- |
| `tests/test_state.sh` | JSON 原子写、schema 校验（缺/多/类型/枚举）、转义往返、事件 JSONL/旧格式兼容、snapshot、损坏文件拒绝 | **26 通过 / 0 失败** |
| `tests/test_decide.sh` | vpn up/down/absent/unknown × delay × dns_hint/dns_up × path_fails × latch | **16 / 0** |
| `tests/test_stability_logic.sh` | `dns_answer_ok`（正确/投毒/报错文本/私有/答错/空）；`probe_path`（relay/direct/weak 五种情形） | **14 / 0** |
| `tests/test_netlib.sh` | Astrill 拆分默认路由（`0.0.0.0/1`+`128.0.0.0/2`+`192.0.0.0/3`）→ tun0；default wg0；无隧道；/29 网段；USB 多接口 | **10 / 0** |
| `tests/test_netctl.sh` | 基准 tun plan、首次 reconcile（链/钩子/顺序/幂等）、漂移自愈（ip rule 缺失、钩子丢失）、fail-open（撤 20450/清 DoH+v6/顶层 5354）、恢复、VPN absent、5353 代理不在（→隧道 DNS）、tun 未 ready、状态过期、stale+5354 兜底、多接口、VPN_SHARE=off、cleanup-legacy、flush | **104 / 0** |
| `tests/test_cpuwatch.sh` | 采样/持续检测/迟滞/宽限/间隔重置、分类矩阵、decide/cooldown、冷却门、supervisor/tether 分支；含实机 `Binder:netd` 形状 | **86 / 0** |
| `tests/test_manifest.sh` | generate/verify、witness 首次创建、篡改/缺失/extra、manifest 缺失、witness 不符、换版、安装更新基线 | **77 / 0** |
| `tests/test_drill_static.sh` | drill 语法、场景存在、无 killall/pkill、pid 校验、client_dns 取 DNAT 目标、`--yes` 门禁 | **72 / 0** |

`sh tests/run.sh` 一次跑全部（CI 用）。本地 Windows/MSYS 的 `test_netctl.sh` 每轮 reconcile 约十几秒（fork 慢），适合单独后台跑或在 Linux/设备上跑。

---

## 4. 设备实测（OnePlus 15T / Android 16 / KernelSU，PLZ110）

> 时间：2026-12-17 00:24–00:50（Asia/Shanghai）。所有操作在**设备本地**由 root 执行（SSH 走 wlan2 局域网 → 改转发策略不影响 SSH 本身）。
> 部署脚本（临时、未入库；设备 `/data/local/tmp/ah_takeover.sh` / `ah_rollback.sh`）：备份旧模块/规则 → 停旧 guard/super/daemon/tunshare → 装新文件 → `netctl cleanup-legacy` → `manifest generate/verify` → `supervisor start` → 健康自检通过后 touch `ah_deploy_ok`；900s 未确认自动回滚。

### 4.1 部署前基线（整改前，旧 1.75）

- `ip rule`：12500/12550/20400/20450/20500 各就位；`iptables` 里 `autohs-vpn`、`tunshare`、无注释 netmon 53 DNAT、`ah-vip` 并存（53 DNAT **三份**：netmon 无注释 2 条 + vpnshare 带注释 2 条）。
- 系统 `dns_tether` dnsmasq **PID 3375** 占 ~97% CPU（ticks 407k+，load average ~14），与审计 §1 的 22189 同一现象再次复现。
- 现场还观察到 DNS 主动探针每 ~2 分钟失败 x2 触发 netmon 重启：日志 `DNS probe failed x2`，恢复要 ~9s（因 `netmon dns off` 被 AP-up 拒绝、实为无操作）。

### 4.2 第一次部署（00:24）→ 自动回滚（00:30）——发现并修掉一个实机路由形状 bug

第一次切换后 6 分钟内未 touch 确认标记（会话中断），看门狗 00:30:04 自动回滚成功（旧 1.75 栈复起、`vpn.health=up`）——说明回滚路径有效。
回看日志发现新栈 **VPN 一直被当成 absent**：`vpnshare` 报 `tun=? table=?`、`stabilityd` 报 `VPN=absent`、netctl `mode=none`。
根因：Astrill 重连后把默认路由写成 **`0.0.0.0/1` + `128.0.0.0/2` + `192.0.0.0/3`**（不再是 `0/1 + 128/1`），
旧的 `nl_tun_iface` 只认 `default` 路由（并且沿用了只认 `128.0.0.0/1` 的 split 判断）→ 找不到 `tun0`。
修复：`nl_tun_iface` 覆盖 `default` / `0/1` / `128/2` / `192/3` 等拆分写法，并加 `ip route get 1.1.1.1 uid 0`（root 默认出口）兜底；
`nl_tun_table` 也接受拆分默认路由（VpnService 重连会换表名）。**回归**：`tests/test_netlib.sh`（10/0）+ 实机 `nl_tun_iface` → `tun0` / `tun0` / `rmnet_data1` / `rmnet_data1`。

### 4.3 第二次部署（00:37:57 → 00:38:45，自检 19s 通过）

- `manifest: buildId=76-20261216T163817Z-nogit`（后因 drill/cpuwatch 修补又重建，见 §4.6）；`verify ok=1 expected=actual`、missing=0 changed=0 total=106（当时；最终补入 HANDOFF.md 后 107）。
- supervisor PID 26129；daemon 26199 / tunshare 26171 / stabilityd 26180 / netwatch 26188 / connlog 26209；cpuwatch 当时 `CPU_WATCH=0`（先避让系统 dns_tether 恢复）。
- 自检：`net.json vpn=up`、`netctl mode=tun`、`netctl audit in sync`（19s，含 stabilityd 首次探测/两次恢复确认）。
- `netctl status`：`mode=tun iprule=7 iptable=11`；受管 ip rule 7 条 + table 2001 两条路由 + `AHCTL_FWD`(7 条)/`AHCTL_DNS`(2)/`AHCTL_DNS_TOP`(0)/`AHCTL_MANGLE`(1)/`AHCTL_FWD6`(1)。
- `net.json`：`vpn=up code=204 dns_probe=ok dns_answer="1.0.0.1 1.1.1.1" fail_open=0 dns_failover=0 fallback_alive=1 path_ok=1 client_path=relay client_src=10.133.16.207 path_why="wlan2: 10.133.16.207 → sb0 (20450)" vip_ok=1`。
- `tun.json`：`ready=1 phase=up sb_ok=1 sb_uid=0 sb_pid=…`；`dns.json`：`proxy_alive=1 addr=192.168.1.1:5353 upstream=198.19.255.254 split_count=186`；`vpn.json`：`tun=tun0 table=tun0 tblid=1052 dns=198.19.255.254`。
- **`smoke.sh --live`：137 通过 / 0 失败**（含 schema 校验、netctl audit、无旧规则残留、DNS 目标→监听、5353/5354 不空转、路径探针=relay、事件 JSONL、发布指纹校验）。
- **PC 作为真实客户端**（默认网关 10.133.16.138）：`Resolve-DnsName -Server 192.168.1.1 one.one.one.one` → `1.0.0.1 1.1.1.1`；`www.google.com` → 8 个 Google 地址（不是 5354 的投毒地址）；`curl https://www.gstatic.com/generate_204` → **204**；`curl ipinfo.io/ip` → `140.99.222.92`（VPN 出口）。
- `api.sh`：`avail` → `relay=up relay_alive=1 sb=… vpn=up ifaces=wlan2 split_count=186`；`stability` → `health=up failopen=0 dns_probe=ok dns_failover=0 client_path=relay path_ok=1`；`integrity ok=1`；
  `last_verdicts` 在 force 模式下拿 `daemon.json.act` + 日志兜底补齐 charge/temp/geo（与旧 UI 一致）。
- `restart.sh`：首次（CODEFP 仍是旧值）走 stop+start 全量重载 → 恢复 `mode=tun`、`smoke 137/0`；再跑一次（代码未变）走
  `code unchanged: restarting daemon only` → `restarted daemon (PID …)`，`mode=tun fail_open=0`、audit in sync。

### 4.4 `drill.sh` 设备实测（各场景单独跑；全部通过）

| 场景 | 结果 | 关键实测（阈值） |
| :--- | :--- | :--- |
| `manifest-check` | ✓ | `manifest verify rc=0`、`integrity ok=1` |
| `dns-freeze`（SIGSTOP 5353） | **11/0** | 顶层切 5354 **4.2s**、客户端经 5354 答对 **5.3s**（阈值 ≤8s；数据面 fail_open 仍 0）；CONT 后 5353 探针 ok 1.6s、顶层撤 2.6s、5353 答对 2.8s、audit 0 3.3s |
| `singbox-kill` | ✓ | 20450 撤 + 客户端直连 **1.0s**；故障窗口 DNS 仍答对；新 sing-box + 20450 回 **3.4s**；audit 0 4.0s |
| `tunshare-kill` | **6/0** | supervisor ~1s 内重拉 tunshare；故障窗口 **20450 保持有效（sb0 + sing-box 仍活着，无黑洞）**；client DNS 仍答对；新 pid + 20450 3.2s；audit 0 3.8s |
| `stabilityd-kill` | ✓ | 新 pid **1.6s**；健康/审计恢复 **16.1s**（≤20s；期间 tunshare 因 net.json 过期暂停、新 stabilityd 重新探测后恢复） |
| `stabilityd-freeze` | **8/0** | 无人工触发：stale 自动 fail-open（20450 撤/直连/5354 顶层/netctl.fail_open=1/audit 0）**17.1s**；CONT 后恢复 10.6–11.8s |
| `vpn-absent`（真实 `ip link set tun0 down`） | **18/0** | fail-open：20450 撤 2.8s、直连 2.9s、fail_open=1 2.9s、dns_failover=1 3.0s、5354 顶层 DNS 答对 7.3s、audit 0 7.8s；`link up` 后恢复 20450/顶层/探针/基线 19.2–20.7s。**Astrill 把接口重建为 `tun1`、表 `tun1/#1058`**——`vpnshare` 自动写 `vpn.json tun=tun1 tblid=1058`，netctl 自动切 20450/2001，audit in sync（动态 tun/表号自愈成立）。drill 期间 SSH 被网络重建断了一次，重连后 drill 已正常收尾（trap 清理 ✓、lock 释放 ✓） |
| `rule-drift`（删 20450） | ✓ | audit 0.7s 报漂移；stabilityd 周期 reconcile **4.2s** 自愈；client_route sb0 4.3s |
| `rule-drift-hook`（删 AHCTL_FWD 钩子） | ✓ | audit 0.6s 报漂移；**3.2s** 自愈；钩子/20450/路由恢复 |

**两点与 docs/27 字面目标的偏差（有意，且更合理）**
1. `tunshare-kill`：docs/27 写「tunshare kill ≤3s 撤 20450」。实际 supervisor 在 ~1s 内把 tunshare 重新拉起，期间 sing-box/sb0 一直在、20450→sb0 路径有效；
   强行先撤 20450 再恢复反而制造断流。所以 drill 断言改为「故障窗口无黑洞」：**要么** 20450 撤+直连，**要么** 20450 在 + 路由 sb0 + 模块 sing-box 仍活；
   `singbox-kill` 场景仍严格验证「sing-box 死 → ≤3s 撤 20450 直连」（实测 1.0s）。
2. DNS 失败阈值：原设计「连续 2 次失败才切 5354」实测 8–10s（两次 2s 探针 + UDP/TCP 重试 + reconcile），超过「≤5s」目标；
   改为 **首次彻底失败（UDP+TCP 都不对）就切 5354**（`DNS_HINT_AFTER=1`），x2 仍用于重启 5353。实测 4.2s 状态切换 / 5.3s 客户端经 5354 答对。

### 4.5 CPU 看门狗实测（P1-7）

- 首次启动 cpuwatch 后 15s 无 `cpu_high`：`classify dnsmasq … "Binder:netd"` → `unknown` ——实机 `netd` 的主线程 comm 是 **`Binder:netd`** 而非 `netd`。
  修复 `classify_proc`：父 comm 含 `netd` 即 `dns_tether`，并以 `--user dns_tether` / `--listen-mark` 兜底；`tests/test_cpuwatch.sh` 加实机形状（86/0）。
- 00:46:38 cpuwatch 重启（修复后）；**00:47:25** 检测 `pid=3375 comm=dnsmasq class=dns_tether pct=100 n=5 action=tether_restart` →
  `tether stop rc=0 out=STOPPED`（00:47:26）→ `tether start rc=0 out=OK` → **00:47:27 `tether recovery ok`**。
  PC 侧观测：WLAN/SSH down ~**14s** 后自动回来（网关仍是 10.133.16.138）。
- 新系统 dns_tether dnsmasq PID **15146**，`state=S ticks=0`（空转消失）；事件 `cpu_high`/`cpu_recover_start`/`cpu_recover_ok` 入 JSONL。
- tether 重启期间 AP 消失 → tunshare 归零/停 sing-box → 恢复后重新起 sing-box（`failopen_on:singbox_dead` → 10s 后 off）；
  00:47:51 回到 `mode=tun`，`audit in sync`，PC `curl 204`、DNS `1.1.1.1/1.0.0.1`，`smoke --live 137/0`。
- 之后 `CPU_WATCH=1` 保持开启（`/data/adb/modules/auto_hotspot/config.conf` 已写入；设备配置是运行时私有文件，不进 git）。

### 4.6 最终设备状态

- 模块：`version=1.76 (2026-12-17)`、`buildId=76-20261216T164634Z-nogit`（最后一次 manifest 重建：cpuwatch 修复后）；
  `manifest verify ok=1 total=107`、`integrity.json ok=1`。
- `smoke --live`：**137 通过 / 0 失败**；`netctl audit: in sync`；`net.json vpn=up/fail_open=0/dns_probe=ok/client_path=relay`；
  `supervisor status`：daemon/tunshare/stabilityd/netwatch/connlog/cpuwatch 全 running，`restarts` 仅反映 drill/重启次数。
- 设备 `/data/adb/modules/auto_hotspot` 与 repo 一致：`manifest.sha256` 覆盖 107 个文件（sha256sum），`verify` 无 missing/changed；
  `config.conf` 被 manifest 排除（保留本机配置）；`docs/drafts/` 未部署。

---

## 5. 未做 / 遗留（按 docs/27 诚实交代）

> **2026-12-17 第二轮（版本 1.77）进展见 [docs/30 遗留项收敛](30-leftovers-2026-12-17.md)**：
> 本条 1（portfwd/VIP 收编 netctl + 其余 writer fence）、4（config schema）、6（外部 witness + service.d 守卫）、
> 7（getbeacon/setsoftap 打包）、8（5354 cpu-restart handler）已处理；2（单 dnsmasq）、3（Go/Rust 控制面）、
> 5 的主日志归档仍保留（理由/路线见 docs/30 §8）。下文保留第一轮结束时的事实。

1. **clients.sh / vipmap.sh / portfwd.sh / daemon ensure_firewall / forceap** 仍直接写各自的链/规则（独立资源，不碰 netctl 受管 pref/AHCTL 链；`smoke` 的单一写入者门禁只覆盖 5 个已迁移核心文件）。后续可把它们变成 netctl 的 feature rule 组（需先给 portfwd 的裸 PREROUTING/FORWARD 规则加 tag）。
2. **DNS 栈没有合成「一个 dnsmasq + 上游 failover」**：仍是 5353 代理 + 5354 蜂窝兜底；本轮已把 5353 故障检测/切 5354/重启、SIGSTOP 收尸、去重、阻塞问题修好。P1-8 的「只留 1 个」是下一步（需要改 dnsmasq 上游策略与 5354 角色）。
3. **控制面仍是 shell**：未迁 Go/Rust、未用 netlink 事件替轮询（netwatch 只负责触发）；netctl 已做 digest 节流 + nl_refresh 缓存。
4. **配置 schema 化**：`config.conf` 仍 source + 各脚本默认值；`config.conf.example` 已补新键。
5. **主日志**仍是 512KB 环形文本；事件已 JSONL 2 天。审计 P2「日志保留 24h 结构化」只做了事件层。
6. **发布 witness 局限**：如果 KernelSU 把整个模块目录回滚到**没有** manifest 的旧版本（或旧版本自带自己的 manifest 且与 witness 不同），只有 witness 在 `/data/local/tmp` 才能识别；若 `/data/local/tmp` 也被清则无法发现（需要 `/data/adb` 外部 witness + service.d 引导器）。
7. `getbeacon/`、`setsoftap/` 未在 `package.sh` 的 DIRS（历史问题）；本机当前模块也没有这两个目录（服务脚本 `cp` 静默失败）。未在本轮改动。
8. `stabilityd` 里保留 5354 的空转 guard（`cell_cpu_guard`）；cpuwatch 也会处理 5354（当前 stabilityd 无 `cpu-restart` handler → cpuwatch 走 kill 回退，由 stabilityd 下一轮拉起）。两者可能先后动作，但都不会误伤其它进程。

---

## 6. 常用命令（整改后）

```sh
# 网络策略
sh tools/netctl.sh status
sh tools/netctl.sh plan            # 只打印期望规则
sh tools/netctl.sh audit           # 有漂移 exit 1
sh tools/netctl.sh reconcile --force
sh tools/netctl.sh cleanup-legacy
sh tools/netctl.sh flush

# 状态（JSON）
cat /data/local/tmp/ah_state/net.json
cat /data/local/tmp/ah_state/netctl.json
cat /data/local/tmp/ah_state/vpn.json   # / tun.json / dns.json / daemon.json / integrity.json
sh webroot/api.sh statejson | head -c 1000
sh webroot/api.sh events 20
sh webroot/api.sh integrity
sh tools/state.sh events 20
sh tools/state.sh snapshot

# 进程 / 监督
sh tools/supervisor.sh status
sh tools/supervisor.sh restart daemon        # 只重启 daemon
sh tools/supervisor.sh restart stabilityd    # / tunshare / cpuwatch …
sh tools/supervisor.sh stop
sh tools/restart.sh [--all]

# 演练 / CPU 看门狗
sh tools/drill.sh --list
sh tools/drill.sh --yes dns-freeze
sh tools/drill.sh --yes                      # 全部（含 vpn-absent）
sh tools/drill.sh --yes stabilityd-freeze
sh tools/cpuwatch.sh once                    # 看当前候选（只读）
sh tools/cpuwatch.sh classify dnsmasq "..." netd 0 0

# 完整性 / 构建
sh tools/manifest.sh status
sh tools/manifest.sh verify
sh tools/manifest.sh generate <staging-dir>
sh tools/package.sh                          # 需要 zip + bin/sing-box
```

---

## 7. 回滚

`/data/local/tmp/ah_backup_pre_netctl/module.tar.gz`（旧 1.75 模块全量）+ `rules/{iptables,ip6tables}.save`、`iprule.txt`、`route2001.txt`。
设备侧临时脚本 `/data/local/tmp/ah_rollback.sh`（未入库）：`supervisor stop` → 杀已校验的残余新进程 → `netctl flush` → 恢复旧树 → 清 `ah_state/ah_supervisor` → 起旧 `service.sh`。
自动回滚：takeover 启动 900s 未 touch `/data/local/tmp/ah_deploy_ok` 即执行（首次部署 360s 窗口内因会话中断触发过一次，回滚成功；第二次起由脚本末尾健康自检自动 touch）。
**本轮实测中自动回滚确实跑过一次并恢复了旧 1.75 栈（见 §4.2）**。
