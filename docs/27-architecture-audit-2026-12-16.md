# 27. 架构审计与交接（2026-12-16）

> **整改状态（2026-12-17）**：本审计的 P0/P1 已按 §3 顺序落地，见 [28 网络策略所有权](28-net-policy-ownership.md)
> 与 [29 整改记录](29-rectification-2026-12-17.md)。下文保留为历史证据，其中描述的是整改前的实现。
>
> [← 返回文档索引](README.md) · 写给下一个接手的 agent。
>
> 写于 2026-12-16 23:20（Asia/Shanghai）。仓库 HEAD = `f2bf6e6`，已 push，工作区干净。
> 这篇不是「又修了哪个 bug」，而是两天事故之后回头看 **模块架构本身哪里不合理**，
> 以及接手必须知道的设备/命令/坑。

---

## 0. 接手第一天先看这里

### 0.1 设备怎么连

- 设备：OnePlus 15T `PLZ110`，Android 16 (API 36)，KernelSU。
- 模块目录：`/data/adb/modules/auto_hotspot`（version 1.75 / 2026-12-14 打包）。
- 运行时状态：`/data/local/tmp/…`（跨重启保留）。
- SSH：PC 上 `ssh -i D:\Documents\deepseek-harness\default-workspace\.ssh\id_mobile -p 8022 u0_a484@<网关>`，
  登录后 `su -c "…"` 拿 root。

**⚠ 手机热点重启/重开会换网段，ssh 地址会变。** 2026-12-16 一天内见过
`10.216.160.146 → 10.133.16.138`（PC 的 `ipconfig` 里 Default Gateway 就是手机 wlan2 的地址）。
连不上先 `ipconfig` 看默认网关；换 IP 后 host key 校验会失败（`Host key verification failed`），
用临时 known_hosts：

```powershell
$kh = "$env:TEMP\kh_ah.txt"
ssh -i $k -p 8022 -o BatchMode=yes -o ConnectTimeout=8 -o UserKnownHostsFile=$kh u0_a484@<网关> 'su -c "date +%H:%M:%S; cat /data/local/tmp/vpn.health | head -1"'
```

- PowerShell 里嵌套引号很脆。复杂脚本用 **base64** 送过去再 `sh`：
  `$b64=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s))`，
  `ssh … "su -c 'echo $b64 | base64 -d > /data/local/tmp/x.sh; sh /data/local/tmp/x.sh'"`，
  用完 `rm -f` 点名删（**不要用 `g*.sh` 之类的 glob**，见 §4）。
- `ssh` 的前台命令在连接断掉后会**留在设备上**（`sh -c` 的父进程变 init）——
  长操作一定 `setsid … </dev/null >/dev/null 2>&1 &` 或写成 `nohup`，别指望 ssh 断开会自动收尾。

### 0.2 常用日志 / 状态文件

| 文件 | 内容 |
| --- | --- |
| `/data/local/tmp/auto_hotspot.log` | 主日志（daemon/stabilityd/netmon/… 共用，512KB / 留 400 行，会被轮转） |
| `/data/local/tmp/tunshare.log` | tunshare 独立日志（paused/active 都在这里，不在主日志！） |
| `/data/local/tmp/stability.events` | `ts\|event\|detail`（vpn_up/vpn_down/failopen_*/dns_fb_*/dns_probe_*），最多 200 行 |
| `/data/local/tmp/vpn.health` | `state=up|down|absent` / `ts=` / `code=` / `fails=` / `why=`（稳定性探针写的） |
| `/data/local/tmp/tunshare.failopen` | 有=控制面认为 VPN 数据面异常（tunshare 单写 20450 的开关） |
| `/data/local/tmp/auto_hotspot.vpn` | vpnshare 的 8 字段 STATE：`ts\|tun\|tbl\|tblid\|dns\|ifcs\|cfgfp\|lans` |
| `/data/local/tmp/ah_net/` | netmon：`dns.pid`、`dns.up`（当前上游）、`dns.log`、`dns-cell.log`、`dns-cell.pid`(5354)… |
| `/data/local/tmp/ah_stats/YYYY-MM-DD.tsv` | `seconds sessions peak mah maxtemp`（maxtemp = skin，见 `tools/stats.sh`） |
| `/data/local/tmp/auto_hotspot.force` | 强制模式标记（**今天一直开着**，17:16 起） |

### 0.3 今天的改动（都已在 repo & 已部署到设备）

```
c2154fb badge 淡色 tint（UI 颜色）
87e3e02 围栏/信标 OR 的 chip 配色
ef252af 首页 chip 语义色（success 绿 / error 红 / info）
0bd4d9d 连接页 recent connections 默认折叠前 10
3ae4648 按钮原地 loading（处理中→✓完成），删掉全屏遮罩
c8b5435 alias_conflict 忽略 /32（VIP 地址）—— 12-15 晚「无 Internet」根因
a77bda1 vs_apply_inc 的 ip rule del 失败检查；enable_hotspot 等 ap_iface
eac6156 forceap off 不再停热点；vip_ifaces 不看 VPN_SHARE_USB
32e0c2a tunshare path_gate「VIF 不在」分支改 pause（不再 return 0）
3a55385 path_gate 的 health 缺失/过期（>10s）→ set_failopen + pause（之前 return 0 放行）
8a24550 stabilityd DNS 主动探针（每 5s dig 5353，失败重启/切 5354）
f2bf6e6 全仓 43 处 tr '\0' ' ' < /proc/*/cmdline → cat … | tr（tr 空转）
```

另外 docs/07 加了 11.20–11.25 六篇事故复盘；本次审计就是写在这篇 27。
**注意**：18:52 KernelSU 更新 + 重启后，模块整个目录（12 个 .sh + webroot）被还原成 12-14 16:37
的安装版，19:27 才重新部署 .sh，webroot 到 22:4x 才补（见 §2 的 P1-10）。**每次重启/更新后先对比
device vs repo 的全目录 md5**（不能只比 .sh）。

---

## 1. 两天里发生的事（架构问题的证据）

| 时间 | 事故 | 根因 |
| --- | --- | --- |
| 12-15 22:32→23:08 | 热点重启后 192.168.1.1 没了、Wi-Fi/USB 都「无 Internet」 | vipmap 把 VIP `192.168.1.2/32` 加到 rndis0；`alias_conflict()` 把 /32 当网段冲突 → `apply_alias` 跳过 alias |
| 12-16 10:04–10:05 | VPN absent 后 tunshare 33 秒还在 20450 | path_gate 的 VIF-missing 分支 `return 0` |
| 10:12–10:16 | 演练：tun0/tun1 down → fail-open 生效（45 次 ping 全 True） | — |
| 18:52 | KernelSU(ksud) 更新 + 重启 → 整个 module 目录回到 12-14 安装版（webroot 也旧了） | 没版本指纹；老版 vs_lans 又把 /32 当 LAN → 每 30s `lans changed` 重下发 → 断流 |
| 19:28 | 我的 ssh 命令（部署后 smoke→restart）断线后留在设备 → 卡在 stabilityd-guard stop 的 `/proc` 遍历；tr 空转 3h24 | `tr < /proc/$p/cmdline` 目标消失后死循环；ssh 断线的前台命令 |
| 19:47–19:56 | VPN 抖；health 文件过期 >10s 期间 path_gate 默认放行 → 客户端进死隧道 | health 10s 新鲜度 + 默认 return 0 |
| 21:17–21:28 | state=up、隧道通，但 192.168.1.1:5353 dnsmasq 10 分钟不应答 | 旧检查只看 pid+listen；DNS 无主动探针 |
| 22:56 | 两个 100% CPU：tr（上面那条）+ 系统 dns_tether dnsmasq 22189（烧 3h54） | 无通用 CPU 看门狗；系统 dnsmasq 自旋 bug |

---

## 2. 审计结论：不合理的地方（按严重度）

### P0-1 没有单一 owner：iptables / ip rule 是多个人各写各的

- 写规则的：**vpnshare**（20400/12500/20500、53 DNAT、DoH REJECT、IPv6、NAT、MSS）、
  **tunshare**（20450/2001、filter/mangle）、**stabilityd**（top_dns 5354 DNAT、12550）、
  **netwatch**（接口消失 → 单独撤 20450）、**vipmap**（VIP 的 DNAT/SNAT）、**dhcpdns**（ndc tether dns）、**daemon**（防火墙/alias）。
- 正确性靠**插入顺序 / pref** 维持：`top_dns_on` 要先 `top_dns_clear` 再插最前（否则被 vpnshare 的 5353 规则抢优先级），
  20500 到底指哪张表取决于 tunshare 是否活着…… 129 处 iptables 引用、57 处 ip rule 引用。
  这一路踩过的：VIP /32 与 alias_conflict、dedupe 误杀、top_dns 优先级、20500 的 ts_fb 判定。
- **建议**：一个 `netctl` 协调器持「期望状态」（iface 集合、规则/优先级表、DNAT、fail-open?、DNS 目标），
  只由它计算并 diff-apply（`iptables-restore --noflush` 一笔事务 + `ip rule` 批量）。其它组件通过文件/socket 提请求，禁止直接写 iptables。

### P0-2 控制面是「4 个进程 + 文件标志」的分布式状态机，还有反馈环

stabilityd ↔ tunshare（`vpn.health` / `tunshare.failopen` / `PATH_NOTE`）↔ vpnshare（`auto_hotspot.vpn` / 20450 存在性）
↔ netmon（看 failopen 标记选上游）。没有显式状态模型，全靠约定；一个「新鲜度阈值」没设对就是 10–30 秒盲区
（health 过期 → 放行 / absent 分支没 pause / 谁清 failopen 标记……）。
**建议**：把 VPN/DNS 的决策收进一个控制器，列一张状态表：`vpn ∈ {up, down, absent} × dns ∈ {ok, fail}` → 动作
（超时、迟滞、冷却、恢复条件）；别的人只执行。核心不变量：**任何时刻客户端至少有一条被验证可用的路径**。

### P0-3 状态 = 「无名文本文件 + 哨兵」；「有没有这个文件」就是控制信号

`/data/local/tmp` 252 处引用：8 字段 `|` 拼接的 STATE、靠 `-f` 判定的 failopen 标记、`ts` 新鲜度魔法数（10s / 90s）。
本轮就踩了「health 文件 10s 过期 → 误 pause」。
**建议**：一个带 `version` 的 JSON 快照（原子写 + schema 校验）；每字段单一 writer；时间戳/过期策略写进 schema；
UI/脚本只读它（别再各自 `cut -d'|'`）。

### P0-4 没有从「客户端视角」的端到端健康检查（今天才补了 DNS 一条）

旧检查都是间接的：进程活着、端口 listen、`ip route get`、curl 走系统解析器……
21:17–21:28 dnsmasq 不应答 10 分钟，所有监控都说正常。今天加的 DNS 主动探针是第一步。
**建议**：每一条客户端路径常驻探针：① 20450 → tun 的 route ② 客户端 DNS（要「答对」不是「有响应」）③ VIP；
用同一张决策表；收敛目标写死（如 DNS 故障 ≤5s 切 5354）。

### P0-5 重复实现 / 契约靠字符串

- `vs_apply` 与 `vs_apply_inc` 是同一套规则的两种生成（会漂移；修过 lans 规范化）。
- UI 的 `verdictOf`、api 的 `last_verdicts`（**grep daemon 的英文日志**）、`index.html` 的 LOG_RULES、docs 四份必须同步的契约。
**建议**：daemon 写结构化 `status.json`（各条件 verdict/值/时间），api 直出，webui 读它；规则生成只留一个函数
（全量 = 增量的特例，或永远 diff-apply、不 teardown）。

### P1-6 监督层：4 层 supervisor，单例靠 pid 文件 + 手写 cmdline 检查

`service.sh`→daemon；`stabilityd-guard`→`stabilityd-super`→`stabilityd`→`tunshare`；`netwatch`…
事故：`/proc/[0-9]*` 的 `tr < cmdline` 空转 3.5h 把整条 restart 链卡死，自愈静默失效（**没人知道**）；多次 ssh 断线留下的僵尸 `sh -c`。
**建议**：一层 supervisor + `flock`；用 wait/pidfd 语义而非扫 `/proc` 猜；子进程死了要 wait 回收；杀不掉要超时升级 kill -9；
长操作 `setsid` 在设备上跑，不依赖 ssh 生命周期。

### P1-7 CPU 空转没有通用看门狗

今天两台：`tr`（/proc 读错空转）和系统 dns_tether dnsmasq（91% 内核态）；都烧了几小时没人发现。
只有我们自己给 5354 dnsmasq 写过 `cell_cpu_guard`。
**建议**：全局「高 CPU 持续 N 秒」检测（/proc/<pid>/stat），超过就 log + 自动处理（重启/隔离）；成本很低，这两条一眼能抓到。

### P1-8 DNS 栈最脆

3 个 dnsmasq（系统 53 dns_tether、netmon 5353、cell 5354）+ 多层 DNAT + 上游由文件/探针选 + 系统 dns_tether 自己会自旋。
被它坑了至少 4 次。
**建议**：长期只留 **1 个**面向客户端的 dnsmasq（5353）+ failover 上游（dnsmasq 多 `--server` 或上游选择）；
把系统 dns_tether 停掉（`ndc tether dns clear` 后没人命 53）；5354 退化成普通上游。

### P1-9 没有演练 / 场景测试，只有 83 条静态 smoke

每次都是用户真实使用当测试。需补 scenario（故障注入）：VPN absent / down / tun 消失、dnsmasq 冻结、alias 冲突、
网段切换、重启、模块被还原…… 对每个场景断言「客户端 DNS/HTTP 在 X 秒内仍可用」。
今天手工做过的 drills 可以产品化成 `tools/drill.sh`：`ip link set tun0 down`、`kill -STOP dnsmasq`、`kill -STOP stabilityd`、
（v4/v6）之后 `SIGCONT`/`ip link set up` 恢复。CI 跑；改 rule/tunshare 必过。

### P1-10 发布 / 升级链路

monkey-patch module 文件（scp/tar）；KernelSU 更新后整个目录被还原成 12-14 安装版——12 个 .sh + webroot **全部回退**，
几小时后才发现（`ksud` mtime 18:52、模块目录 16:37）。无版本指纹、无启动校验。
**建议**：只走模块 zip（build id 写进 module.prop）；启动时比对「期望 manifest 的 hash」；不匹配就在 UI 顶部红条提示。

### P2

- **性能**：1–2 秒一圈、每圈 fork awk/cat/ip/iptables 的轮询很贵；用 netlink/事件或批处理替换；核心控制面用 Go/Rust（哪怕先换 stabilityd）。
- **可观测性**：log 是 512KB 环形、无结构，出事已被转没（今天查峰值时刻就没查到）。改 JSONL（event + 关键状态快照），保留 24h。
- **配置 schema**：把 config 校验/默认值/文档一条链。

---

## 3. 建议的整改顺序

1. **P0-1 单一 writer**：先列 ownership matrix（谁写哪条、pref/chain 固定），再谈重构；短期可先加 change-log。
2. **P0-2/3 状态收敛**：一个状态 JSON + 一张决策表；fail-open/DNS 切换收进 stabilityd 一处。
3. **P0-4 探针补齐**（DNS 已做）→ 进 CI 演练（P1-9）。
4. **P1-6/7 监督层简化 + 通用 CPU 看门狗**。
5. 长期：DNS 栈砍成 1 个 + 上游 failover；控制面迁出 shell。

---

## 4. 未完成 / 已知遗留（下一个 agent 可以直接捡）

1. **`dns5353_dedupe` 会保错的进程**（`tools/stabilityd.sh`）：21:37:01
   `⚠ duplicate 5353 resolver: killed 28595, kept 6508` —— 6508 是被 SIGSTOP 冻住的旧实例，新的 28595 被杀。
   应挑「能应答」/ 非 T 态的，或先 `kill -CONT` 再挑。
2. **`netmon dns off`（dns_stop）遇到 SIGSTOP 的 dnsmasq 杀不动**：`stabilityd` 的 DNS probe 在 fails=2 时调用它，
   会阻塞约 9 秒（等 TERM 生效），老进程还占着 5353。需要定级：TERM → sleep → KILL。
3. **系统 dns_tether dnsmasq 自旋没有看门狗**（22189，烧 3h54，手动 kill）。当时 kill 后 netd tether DNS 报
   `ndc tether dns set failed: 400`，需要 tether stop/start 重建（`su 1000 -c "/data/local/tmp/tether.sh stop"` → start）。
4. **`iptables-restore` 是正常的**：netd 的常驻 worker（ppid 2133，`pipe_read`，TIME 不涨）。**别 kill 它**。
   之前「多个 iptables-restore」是 tether DNS 挂掉后 netd 重启 worker 的连锁。
5. **我的清理事故**：`rm -f /data/local/tmp/g*.sh` 误删了 `getloc_env.sh` / `getloc.sh` / `getbeacon.sh`
   （service.sh 开机生成，见 `service.sh` 20–50 行）→ 需按同一段重建（BOOTCLASSPATH 取 `/proc/$(pidof system_server)/environ`）。
   已重建过，但请记住：**清理只按明确文件名**。
6. **`/data/local/tmp` 下 `.dex` 等也是 service.sh 生成的**（getloc.dex/getbeacon.dex/setsoftap.dex/tether.dex）——
   被删会连环坏。
7. **`vs_lans` 的 /32 skip / vs_lans_norm / poll_sleep / wait_hotspot 等**都在 repo，但**重启/重装会被回退**（见 P1-10）。

---

## 5. 常见操作 / 命令速查

- smoke：`sh /data/adb/modules/auto_hotspot/tools/smoke.sh`（今天 83 项）。
- 重启：`sh /data/adb/modules/auto_hotspot/tools/restart.sh`（有 CODEFP 指纹：代码没变只重启 daemon；`--all` 全量；
  全量会 fail-open ~17s）。
- 状态：`sh /data/adb/modules/auto_hotspot/webroot/api.sh status | grep -E '^(alive|ap_up)='`。
- WebUI 构建：`cd webui; npm run build:mod`（产物写到 `webroot/`，index.html 引 `assets/index-*.js` / `style-*.css`）；
  部署 `webroot/index.html + webroot/assets/*`，**并删掉旧 hash 的 asset**。
- 定时/后台：`setsid … &`；`timeout N …`。
- 读设备 md5 对比 repo（全目录）：拿 `find . -name '*.sh' -exec md5sum` 与本地比。
- dril：`kill -STOP $(cat /data/local/tmp/ah_net/dns.pid)`（DNS 冻结）、`kill -STOP $(cat /data/local/tmp/stabilityd.pid)`（health 过期）、
  `ip link set tun0 down`（VPN absent）—— 都要记得恢复（CONT / up / tether restart）。
- 注意：hotspot 重启 → 换网段 → ssh 地址变（`ipconfig` 的默认网关）。

---

## 6. 相关文档

- 事故复盘：`docs/07-troubleshooting.md` §11.20–11.25（今天加的）
- 历史审计：`docs/21-audit-1.74.md`、`docs/18-audit-1.59.md`
- 架构/内部细节：`01-architecture.md`、`04-internals.md`、`16-tunshare.md`、`12-vpn-share.md`
