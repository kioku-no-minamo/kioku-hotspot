# 62. 安全 probe-fail 演练脚本：只丢本机 OUTPUT lo:5353 → context / 2-strike / restart / fallback / 恢复（1.97）

> [← 返回文档索引](README.md) · [← 57 dns_probe_fail_context](57-shang-probe-evidence.md) · [← 60 Go dnsstate](60-dnsstate-go.md) · [← 39 drill 风格](39-round11-2026-12-18.md)
>
> 目标版本 **1.97**。新增 `tools/probe-fail-drill.sh`（默认只读预检；`--run` 才注入）、
> `tests/test_probe_fail_drill.sh`、本文。脚本只临时加一条
> **`OUTPUT -o lo -p udp --dport 5353` + comment 的 DROP**，让 stabilityd 的**主动 DNS 探针**走完
> 首败 context → hint/fallback → 2-strike 重启 → x3 上游 fallback → 恢复；trap + detached 双保险清理；
> 结束断言同 comment 规则数 0、`dns_probe=ok`、`netctl audit in sync` 并打印摘要。
> **本轮未 SSH、未在真机运行本脚本、未改版本/配置/阈值、未 commit、未跑全量**；真机数据引用 lead
> 00:11–00:12 的手动注入验证（见 §6.2）。

---

## 0. 总览

| 项 | 结果 / 设计 | 证据 |
| :--- | :--- | :--- |
| **A. 演练脚本** | `tools/probe-fail-drill.sh`：无参数=只读预检（root/iptables/现有规则/dns pid+上游/stabilityd/net.json/force_fb/audit/events/事件基线）；`--run` 才注入；`--seconds 3..60`（默认 18）；`--comment`（默认 `ah-drill-probe-fail`，仅 `[A-Za-z0-9_.:-]`，≤64）；`--events FILE`（默认自动今天/最近一天）；`--expect context\|restart\|fallback\|all`（默认 all）；无 `--keep-rule` | §2、§3 |
| **B. 唯一内核变更** | `iptables -w 5 -I OUTPUT 1 -o lo -p udp -m udp --dport 5353 -m comment --comment "$COMMENT" -j DROP`；解除用**同 spec 的精确 `-D`**（`-w 5`）。不碰入向客户端/DNAT、不碰其它链、不按链清空、不停止/重启任何进程、不改配置/阈值 | §2、§4；测试断言所有 fake iptables 调用仅限允许 spec 与只读 `-S` |
| **C. 双保险清理** | ① trap `EXIT/INT/TERM/HUP` → 精确 `-D`（重试 5 次并计数断言 0）；② 注入成功后启动 detached `sleep(${seconds}+2)` + 同精确 `-D` 的 `--cleanup-worker`（脚本被 `kill -9` 也会删）；正常清理成功后停掉 worker；清理失败则保留 worker 再试并 **exit 3** 打印精确人工命令 | §2.4、§5；`trap`/`kill -9` 用例 |
| **D. 期望与退出码** | `0`=期望满足 + 恢复 + 清理/审计成功；`1`=期望未满足/超时/恢复超时/审计失败；`2`=参数/预检失败；`3`=清理失败；信号中断（清理成功后）`129/130/143`。任何模式都要求：新增 `dns_probe_ok` + 最终 `dns_probe=ok` + audit in sync + 规则数 0；restart/fallback/all 还要求 `dns.pid` 前后变化 | §3.3、§4.2 |
| **E. 测试** | 新 `tests/test_probe_fail_drill.sh` **264/0**（Windows MSYS `sh`、`dash` 与 **WSL Ubuntu `sh`=dash** 均通过）；fake `id`/`iptables`/`sleep`/`date` + fake netctl + fake 事件时间线（不碰真实 iptables/设备/进程）；覆盖静态契约、预检拒绝、参数校验、四种 `--expect` 成功路径、摘要解析、期望/恢复/审计/清理失败、trap、kill -9 detached、stale lock；回归 `test_drill_static` 75/0、`test_probe_context` 58/0、`test_netd` 185/0 | §7.1、§7.3 |
| **F. 真机（lead）** | 00:11–00:12 lead 手动 `-I OUTPUT 1 -o lo -p udp --dport 5353 ... -j DROP` 持有 18s（context/restart/fallback/恢复/PC 不受影响）；**00:59 本脚本 `--run --seconds 18 --expect all` 真机执行：预检 PASS、持有 11s 提前解除、事件 1/1/1/1/1/1、dns pid 29433→3881、恢复 1s、audit in sync、退出码 0、规则清理 0** | §6.2 + 文末 lead 真机补记 |
| **仍未做** | 真机只跑了 `--expect all` 成功路径一次；未在真机验证 `--expect context/restart/fallback` 单独模式、退出码 1/2/3、trap/`kill -9` 异常路径；未验证真机 `netctl audit` 与注入规则共存细节（只在注入前/删除后审计）；未验证 Android toybox `setsid` 分支；未改版本/manifest/README/docs 索引 | §8 |

---

## 1. 原理：为什么只丢 `OUTPUT -o lo --dport 5353` 就能只影响探针

1. stabilityd 主动探针（`dns_probe_once`，默认每 1s）向 `PHONE_ALIAS_IP:5353`（默认 `192.168.1.1:5353`）
   发 UDP 查询；本机到本机地址走 loopback 路由，报文在 **filter OUTPUT、出接口 `lo`** 命中我们插入的规则。
   本机 RTT/直连 RTT 采样对 5353 的查询同样走 `lo`，在持有的几秒窗口内也会被丢弃（见 §8）。
2. 客户端（PC/手机）的 DNS 请求从 `wlan2`/USB 入向到达，经 `nat PREROUTING → AHCTL_DNS` DNAT 到
   本机 5353，进入 dnsmasq 的入向 socket；**不经过 filter OUTPUT 的 `-o lo`**。所以客户端 DNS 不受影响
   （lead 手动验证期间 PC 正常，见 §6.2）。
3. 规则只匹配 `-o lo` + `-p udp` + `--dport 5353` + 固定 comment；`-I OUTPUT 1` 插在 OUTPUT 最前，
   但匹配面极窄。不碰 INPUT/FORWARD、不碰 nat 表/DNAT，也不按链清空。
4. stabilityd 的判定/阈值完全不动，按现有路径自然走：

```text
探针 UDP 超时(1s) + 0.3s 复检失败 → x1: dns_probe_fail → dns_probe_fail_context → dns_probe_fallback(hint)
                                     x2: dns_probe_restart → netmon 重启 5353（新 pid）
                                     x3: dns_upstream_fallback ttl=120（写 dns.force_fb=now+120）→ 再重启
删除临时规则 → 下一拍探针答对 → dns_probe_ok（FAILS/HINT 清零，dns_failover 回 0）
```

> 上游 fallback（`dns.force_fb`）TTL 默认 120s：`--expect fallback/all` 成功后它仍会保留到 TTL 过期，
> 这是正常行为；脚本**不**清 `dns.force_fb`（不属于本演练的清理对象）。期间 5353 用 223.5.5.5 上游
> 继续答对，探针恢复；TTL 到期后 netmon 自行切回隧道 DNS。若不想留 fallback 状态，请用
> `--expect context` 或 `--expect restart` 的短 drill。

---

## 2. 安全边界（与实现一一对应）

### 2.1 允许的唯一变更

```sh
# 注入（仅 --run，预检 PASS 之后；先复查同 comment 规则数=0）
iptables -w 5 -I OUTPUT 1 -o lo -p udp -m udp --dport 5353 \
  -m comment --comment "$COMMENT" -j DROP
# 精确删除（主流程 / trap / detached worker；同一 spec，-w 5）
iptables -w 5 -D OUTPUT -o lo -p udp -m udp --dport 5353 \
  -m comment --comment "$COMMENT" -j DROP
```

- 删除后按 `iptables -w 5 -S OUTPUT` 中 `--comment` 的精确匹配计数，要求 0；**不按链清空**、不
  `iptables -F`、不 `iptables-restore`、不操作 nat 表、不碰 INPUT/FORWARD/PREROUTING、不碰 `AHCTL_DNS`。
- 脚本静态上只有两处 `-I`/`-D` 的 iptables 变更（主流程与 worker 各一处 `-D`）；测试用 fake iptables
  记录全部调用，断言除允许的 spec 与只读 `-S OUTPUT`/`-S` 外没有任何调用、全部带 `-w 5`。
- **没有 `--keep-rule` 或类似保留选项**；规则只在 `--seconds` 上限内存在，期望事件提前满足会**提前解除**
  （减少暴露时间）。

### 2.2 预检拒绝（退出码 2；零注入）

默认（无 `--run`）只读；`--run` 也先做同一套预检。任一不满足都拒绝注入：

- 非 root（`id -u` != 0）；缺 `iptables`/`awk`/`date`/`sleep`/`id`；`iptables -w 5 -S OUTPUT`/`-S` 不可读。
- `AH_STATE_DIR/net.json` 缺失，或 `dns_probe != ok`、`fail_open != 0`、`dns_failover != 0`（基线不干净）。
- `stabilityd` pid 缺失/不存活；`$NETMON_DIR/dns.pid` 缺失/不存活，或其 `/proc/<pid>/cmdline` 可读时
  不是 `dnsmasq --port=5353`（读不到 cmdline 时只跳过该校验并提示）。
- `dns.force_fb` 仍是未过期 epoch（已在 fallback 中）；`dns.watch_restart` 距今 <4s；
  `dns.restart_req` 距今 <3s；最近 10s 内刚有 `dns_proxy_start` 事件（可能仍在 restart grace）。
- **已有同 comment 规则**（`iptables -w 5 -S OUTPUT` 或整个 filter `-S` 中任意链）→ 拒绝并给出精确 `-D`。
- **已有任意 comment 的 `OUTPUT -o lo ... --dport 5353 ... -j DROP`** → 也拒绝（其它旧演练/人工规则会干扰）。
- `netctl audit` 非零/不含 `in sync`；`--events FILE` 显式指定但不存在/不可读。
- `--run` 单实例：`$AH_STATE_DIR/父目录/ah_probe_fail_drill.lock.d`（mkdir 目录锁 + pid 存活清理）；
  持有者不存活时自动清 stale lock，存活则退出 2。

### 2.3 不碰进程 / 配置 / 状态

- **不停止、不重启、不冻结任何模块进程**：不调用 netmon/stabilityd/supervisor/netctl reconcile；不写
  config、不改 `DNS_RESTART_AFTER`/`DNS_FALLBACK_AFTER`/`DNS_FALLBACK_TTL`/`DNS_RESTART_COOLDOWN` 等阈值；
  不写任何事件/状态文件（只读）。让 stabilityd 自己走 2-strike / fallback。
- 脚本里的 `kill` 只有：`kill -0 <pid>` 存活检查；以及清理成功后 `kill "$DETACHED_PID"` 停掉**自己启动的**
  detached worker。没有 `kill -STOP/-CONT/-KILL`、`killall`、`pkill`。
- 运行时只写两处辅助文件（均在 `AH_STATE_DIR` 的父目录，默认 `/data/local/tmp`）：
  `ah_probe_fail_drill.lock.d/`（锁）与 `ah_probe_fail_drill_cleanup.log`（删除/worker 日志）。
- 无 `grep -q` 提前退出管道；事件计数/规则计数全部用 `awk` 读完再判定。

### 2.4 双保险清理时序

1. 预检 PASS → 复查同 comment 规则数 0 → `iptables -w 5 -I ...` → 再数一次必须 **1**（否则立即清理并 exit 2）。
2. `RULE_ADDED=1` 后立刻启动 detached worker：`sh <script> --cleanup-worker <seconds+2> <comment>`，
   独立进程（有 `setsid` 则 `setsid`；否则后台子 shell），`</dev/null >>cleanup.log 2>&1`。
   worker 先 `sleep delay`，再按**同一精确 spec** `-D` 并计数（最多 3 次）；HUP 忽略，TERM 可被主流程停止。
3. 持有循环每 `PROBE_DRILL_POLL`（默认 0.2s）读新增事件；满足 `--expect` 即提前解除；到 `--seconds` 也解除。
4. 主流程清理：`-D` → 计数必须 0（失败重试 5 次，间隔 0.2s）；成功后 `kill` worker；失败 →
   **exit 3**，保留 worker 继续到点重试，并打印精确人工 `-D` 命令与确认命令（`iptables -w 5 -S OUTPUT`，
   不要按链清空）。
5. trap `EXIT/INT/TERM/HUP` 走同一 `cleanup_rule`；`EXIT` 时若清理失败 → **exit 3**（优先级高于其它退出码）；
   信号中断清理成功 → 129/130/143，并打印已采集到的摘要。
6. 结束时（主流程）再次用 `-S OUTPUT` 断言同 comment 规则数 0；随后断言 `net.json dns_probe=ok`、
   `netctl audit in sync`、新增 `dns_probe_ok`，并打印摘要。

> 残余窗口：`-I` 成功后到 worker 启动前只有几条 shell 命令；若恰在此窗口被 `kill -9`，trap 和 worker 都
> 来不及，规则可能残留。预检的“已有同 comment/lo→5353 DROP 即拒绝”会阻止下一次演练；按 §5.5 的精确
> `-D` 人工删除即可。正常信号（INT/TERM/HUP）不受此窗口影响（trap 在注入前已安装）。

---

## 3. 用法

### 3.1 选项

```text
sh tools/probe-fail-drill.sh                   # 只读预检（默认；不注入）
sh tools/probe-fail-drill.sh --run             # 预检 PASS → 注入 → 期望/恢复/清理 → 摘要
sh tools/probe-fail-drill.sh --run --expect context --seconds 3    # 短 drill，只验首败 context
sh tools/probe-fail-drill.sh --run --expect restart --seconds 8
sh tools/probe-fail-drill.sh --run --expect fallback --seconds 15
sh tools/probe-fail-drill.sh --run --seconds 18 --comment ah-drill-probe-fail --events FILE
sh tools/probe-fail-drill.sh --help
```

| 选项 | 默认 | 说明 |
| :--- | :--- | :--- |
| （无 `--run`） | — | 只读预检；PASS 退出 0，失败退出 2；不创建锁、不改规则 |
| `--run` | 关 | 预检通过后才注入；单实例锁 |
| `--seconds N` | `18` | 注入持有**上限**（3..60 整数；不接受前导零/负数/小数）；期望事件提前满足会提前解除。超过上限即解除并进入恢复/判定 |
| `--comment NAME` | `ah-drill-probe-fail` | 规则 comment；仅 `[A-Za-z0-9_.:-]`、1..64 字符（避免 iptables 参数注入）。所有注入/删除/计数/拒绝都用它 |
| `--events FILE` | 自动 | 显式文件必须存在/可读；自动=今天 `events-YYYY-MM-DD.jsonl` 存在则用它，否则 `AH_STATE_DIR` 下最近一天的 `events-*.jsonl`（通常昨天），都不存在则用今天的路径（允许守护进程稍后创建） |
| `--expect MODE` | `all` | `context` / `restart` / `fallback` / `all`；见 §4.2 |
| `-h, --help` | — | 用法；退出 0 |
| 未知选项 / 位置参数 | — | stderr 报错 + 退出 2（不进入预检、不调 iptables） |

环境变量（离线测试/调参）：`AH_STATE_DIR`（默认 `/data/local/tmp/ah_state`）、`NETMON_DIR`
（默认 `/data/local/tmp/ah_net`）、`STABILITYD_PIDF`（默认 `/data/local/tmp/stabilityd.pid`）、
`PROBE_DRILL_NETCTL`（默认 `$MODDIR/tools/netctl.sh`）、`PROBE_DRILL_PROC`（默认 `/proc`）、
`PROBE_DRILL_POLL`（默认 `0.2`）、`PROBE_DRILL_RECOVER_TIMEOUT`（默认 `25`）。
这些只影响读取路径/轮询，**不改变**注入规则或阈值。

### 3.2 退出码

| 退出码 | 含义 |
| :--- | :--- |
| `0` | `--run` 期望事件满足（+ restart/fallback 时 pid 已变化）且恢复（新增 `dns_probe_ok` + 最终 `dns_probe=ok`）、`audit in sync`、清理成功（规则数 0） |
| `1` | 期望未满足（`--seconds` 内未出现）、恢复超时、最终 `dns_probe != ok`、`audit` 失败、或 restart/fallback 期望下 `dns.pid` 未变化；清理成功时仍返回 1 |
| `2` | 参数错误 / 预检失败 / 锁被占用 / 注入失败（`-I` 非 0 或注入后规则数异常；已清理） |
| `3` | **清理失败**（精确 `-D` 重试仍未删掉 / 清理后计数非 0）；打印精确人工命令与确认方式；detached worker 保留再试 |
| `129/130/143` | HUP/INT/TERM 中断（清理成功后）；清理失败则仍为 `3` |

### 3.3 摘要（`--run` 结束时打印）

固定包含一行机器可解析的 `probe-fail-drill summary:`，以及分项说明：

```text
==== probe-fail drill 摘要 ====
  · 参数: seconds=3 hold_actual=1s early_release=yes comment=ah-drill-probe-fail expect=context
  · events(auto): /data/local/tmp/ah_state/events-2026-12-20.jsonl
  · 新事件: dns_probe_fail=1 dns_probe_fail_context=1 dns_probe_fallback=1 dns_probe_restart=0 dns_upstream_fallback=0 dns_probe_ok=1
  · 期望(context): 事件命中 context=1 restart=0 fallback=0 → expect_ok=1；pid_ok=1
  · 恢复: final_dns_probe=ok new_dns_probe_ok=1 → recovery_ok=1
  · ctx: recvq=0 (min=0 max=0) ctx_pid=12345 state=S wchan=do_sys_poll
  · dns pid: before=12345 after=12346 changed=yes
  · 耗时: 3s（hold=1s recovery=0s）
  · 规则: added=1 count_after=0 cleanup=ok
  · audit: in_sync（rc=0）
probe-fail-drill summary: result=0 fail=1 context=1 restart=0 fallback=0 recovery=1 hint=1 recvq=0 ctx_pid=12345 pid=12345->12346 elapsed=3s rule_cleanup=ok rule_count=0 audit=in_sync expect=context expect_ok=1 pid_ok=1 recovery_ok=1
```

- `fail`=`dns_probe_fail`，`context`=`dns_probe_fail_context`，`restart`=`dns_probe_restart`，
  `fallback`=`dns_upstream_fallback`（上游 223.5.5.5；另单列 `hint`=`dns_probe_fallback`），
  `recovery`=`dns_probe_ok`。全部是**本次运行相对基线的新增条数**（跨午夜时自动合并
  `events-*.jsonl`；显式 `--events` 只统计该文件）。
- `recvq`/`ctx_pid`/`state`/`wchan` 从**新增的** `dns_probe_fail_context` detail 解析；多个 context 取最后一个，
  `min/max` 为数值 min/max（`-` 不参与）。`pid=before->after` 为 `$NETMON_DIR/dns.pid` 前后值；
  `changed=yes` 是 restart/fallback/all 的硬要求（context 不要求）。
- `elapsed` 为整次 `--run`（含预检之后到审计结束），`hold_actual` 为实际持有秒数。
- 退出 3 时额外打印 `‼‼ 清理失败` + 精确 `-D` 人工命令 + `iptables -w 5 -S OUTPUT` 确认提示，并说明
  detached worker 还会再试；在确认规则数 0 之前不要重跑。

---

## 4. 期望事件表

### 4.1 事件链（默认阈值：`DNS_HINT_AFTER=1`、`DNS_RESTART_AFTER=2`、`DNS_FALLBACK_AFTER=3`、`DNS_FALLBACK_TTL=120`、`DNS_RESTART_COOLDOWN=30`）

| 阶段 | 触发（按当前实现） | 新事件（detail） | 关键观察点 |
| :--- | :--- | :--- | :--- |
| **x1 首败** | 1s UDP 超时 + 0.3s 复检失败，`DNS_PROBE_FAILS` 0→1 | `dns_probe_fail`（`one.one.one.one`）→ **`dns_probe_fail_context`**（21 字段）→ `dns_probe_fallback`（`one.one.one.one`） | `context`：`dns_probe=fail dns_fails=1 state=S pid=<dns pid> recvq=0 wchan=do_sys_poll ... dnslog_tail=...`；`net.json` 下一拍 `dns_failover=1`/`dns_hint=1` |
| **x2 2-strike** | `DNS_PROBE_FAILS>=2` 且过冷却 → claim → pending | `dns_probe_restart`（`one.one.one.one`） | `dns.pid` 变新；`dns.restart_req` 写 now；随后 `dns_proxy_start`（pid 新、upstream 旧/隧道）由 netmon 记；`dns.force_fb` 尚未写 |
| **x3 上游 fallback** | `DNS_PROBE_FAILS>=3` 且 `dns.force_fb` 缺失/过期 → claim → 写 `dns.force_fb=now+120` → pending | `dns_upstream_fallback`（`ttl=120`） | `dns.force_fb` 内容为 epoch（now+120）；再次 `dns_probe_restart`（若冷却/claim 允许）→ `dns.pid` 更新；`dns_proxy_start` upstream=223.5.5.5（若启用现代引擎） |
| **恢复** | 规则删除 → 下一拍探针答对 | `dns_probe_ok`（`1.1.1.1 1.0.0.1`） | `net.json` `dns_probe=ok`、`dns_fails=0`、`dns_hint=0`、`dns_failover=0`；`dns.force_fb` **仍可能未过期**（TTL=120s，正常） |

> `dns_probe_fail_context` 的完整 21 字段、`dnslog_tail` 口径、`recvq=0` vs `-` 的区别见 docs/57。
> 本脚本只解析 `recvq`/`pid`/`state`/`wchan` 做摘要；**不把 `recvq=0` 当作硬要求**（`ss` 不可用/无匹配
> 时是 `-`；`recvq` 非 0 也仍可产出 context）。脚本也不检查 `dns_proxy_start` 的 pid/upstream（那是 netmon
> 的观测，`--expect` 只按稳定事件；需要可在真机用事件/日志核对）。
>
> `dns_probe_fail_context` 只在**首次计数失败**写；若 drill 开始时 stabilityd 仍在 grace（`DNS_GRACE_UNTIL`，
> 内存态不可读）或 watchdog <4s 忽略窗口，第一次失败可能不计数。预检已检查最近 `dns.watch_restart` <4s、
> `dns.restart_req` <3s、最近 `dns_proxy_start` <10s；仍建议确认基线稳定 ≥10s 再跑。

### 4.2 `--expect` 判据

| `--expect` | 必需的新增事件 | 额外硬要求 |
| :--- | :--- | :--- |
| `context` | `dns_probe_fail` ≥1 且 `dns_probe_fail_context` ≥1 | —（`dns_probe_fallback` 通常同拍出现，但不作要求） |
| `restart` | `context` 全部 + `dns_probe_restart` ≥1 | `dns.pid` before != after |
| `fallback` | `context` 全部 + `dns_upstream_fallback` ≥1 | `dns.pid` before != after |
| `all`（默认） | `context` + `dns_probe_restart` ≥1 + `dns_upstream_fallback` ≥1 | `dns.pid` before != after |

**所有模式共同要求**：新增 `dns_probe_ok` ≥1、最终 `net.json dns_probe=ok`、`netctl audit in sync`、
同 comment OUTPUT 规则数 0（清理成功）。不要求 `dns_probe_fallback`（hint，默认 x1 同拍）、
`dns_proxy_start`、`dns_upstream_switch` 等旁路事件；它们在摘要里可见（`hint` 单列）但不影响退出码。

---

## 5. 真机步骤（lead）

### 5.1 前置

- 设备已部署含 1.95/1.96（`dns_probe_fail_context`、Go `dnsstate`）的 stabilityd/ah-netd；
  `net.json dns_probe=ok`、`fail_open=0`、`dns_failover=0`、`audit in sync`、VPN up。
- 有 root（`su -c`）；不与其他故障演练/手动注入/`dns-freeze` 并发；RTT 采样在持有窗口内对 5353 的查询
  也会被丢（见 §8），需要连续 RTT 数据时避开。
- 记下当前 `dns.pid`、`events-$(date +%Y-%m-%d).jsonl` 行数/时间、`dns.force_fb` 是否为空。

### 5.2 只读预检（先跑，不注入）

```sh
su -c 'sh /data/adb/modules/auto_hotspot/tools/probe-fail-drill.sh'
```

期望：打印 模块/uid=0/iptables 路径/net.json/ dns pid 与默认上游（dnsmasq cmdline 的 `--server=<IP>`，
不含 CN 分流）/stabilityd pid/force_fb/watch_restart/restart_req/当前 OUTPUT 规则计数/audit/events/事件基线，
最后 `预检结果: PASS（只读；未注入）`，退出 0。若 FAIL 按提示修复基线（不要带病演练）。

### 5.3 短 drill：只验 context（推荐先做；3s 上限）

```sh
su -c 'sh /data/adb/modules/auto_hotspot/tools/probe-fail-drill.sh --run --expect context --seconds 3'
```

- 注入后首败即提前解除（通常 ~1.3–2.5s 内）；规则最多 3s（+ detached 2s 余量）。
- 期望：`dns_probe_fail` → `dns_probe_fail_context` → `dns_probe_fallback`；之后 `dns_probe_ok`；
  摘要 `result=0 fail=1 context=1 ... recovery=1 ... recvq=0 ... rule_count=0 audit=in_sync`；退出 0。
- 若 3s 内没出现首败/context（例如刚重启在 grace）：退出 1，规则已清理；等 10s 再试或改 18s。

### 5.4 完整 drill：默认 expect=all / 18s

```sh
su -c 'sh /data/adb/modules/auto_hotspot/tools/probe-fail-drill.sh --run'
```

期望（参照 lead 手动时序）：x1 context（约 2–3s）→ x2 `dns_probe_restart`（约 +4–5s，新 pid）→
x3 `dns_upstream_fallback ttl=120` + 再重启（约 +8–10s）；事件满足即提前解除（≤18s）；恢复
`dns_probe_ok`（约 1–3s）；摘要 `result=0 fail>=1 context=1 restart>=1 fallback>=1 recovery=1 ...`；退出 0。
`dns.force_fb` 会保留到 now+120s；`dns_failover` 恢复后回 0。

观察命令（只读）：

```sh
E=/data/local/tmp/ah_state/events-$(date +%Y-%m-%d).jsonl
tail -n 30 "$E"
tail -n 30 /data/local/tmp/auto_hotspot.log
sh /data/adb/modules/auto_hotspot/tools/netctl.sh audit
iptables -w 5 -S OUTPUT          # 应无 --comment ah-drill-probe-fail 行
cat /data/local/tmp/ah_state/net.json
cat /data/local/tmp/ah_net/dns.pid /data/local/tmp/ah_net/dns.force_fb 2>/dev/null
```

同时可在 PC 上做几次普通网页/DNS 查询确认客户端不受影响（lead 手动验证时 PC 正常）。

### 5.5 异常处理

- **退出 1**：看摘要 `expect_ok/recovery_ok/pid_ok/audit` 哪项 0；规则已清理（`rule_count=0`）。
  常见：`--seconds` 太短（如 all 用 3s）、`expect=restart` 但冷却/claim 被占、刚重启在 grace、
  阈值被改（`DNS_RESTART_AFTER`/`DNS_FALLBACK_AFTER`/`DNS_PROBE_EVERY`）、自然 DNS 抖动干扰。
  先等 10s、确认 `dns.force_fb` 过期/基线 ok，再 `--run --seconds 18`；或先用 `--expect context`。
- **退出 2**：参数/预检问题，未注入（除“注入失败”分支会先清理）。按输出修复；同 comment 旧规则按
  给出的精确 `-D` 删除后再跑。
- **退出 3 / 信号清理失败**：按输出立即执行精确命令，确认 `iptables -w 5 -S OUTPUT` 中无
  `--comment <COMMENT>` 行、`rule_count=0` 后再做其它事；detached worker 若存活会在安全截止时间再试。
  **不要按链清空**，不要带规则重跑（预检也会拒绝）。
- **被 `kill -9`**：trap 不执行；detached worker 会在 `--seconds+2` 秒内按精确 spec 删除（日志
  `ah_probe_fail_drill_cleanup.log`）。若在注入后几毫秒的残余窗口被杀，按 §5.5 精确 `-D` 手工清理；
  下次 `--run` 的预检/锁会因 stale lock/残留规则给出提示或自动清 stale lock。

---

## 6. 实测结果

### 6.1 离线测试（本轮实际执行）

> `sh tests/test_probe_fail_drill.sh` → **264 通过 / 0 失败**；`dash tests/test_probe_fail_drill.sh` → 同为
> **264/0**（`AH_TEST_SH=dash`）。环境：Windows + Git `sh`/`dash`；fake `id/iptables/sleep/date` + fake
> netctl + fake 事件时间线；真实 sleep 仅用于 trap / kill -9 / worker 用例。全程未碰真实 iptables/设备/进程。
> **WSL Ubuntu 复跑**（`wsl -d Ubuntu -- bash -lc 'cd <worktree> && sh tests/test_probe_fail_drill.sh'`，Ubuntu
> `sh`=dash，有 `setsid`）→ 同为 **264/0**。首轮 WSL 曾 244/20：fake iptables 原先用 `. hook "$verb"` 传参，
> dash 的 `.` 忽略参数（`$1` 仍是外层 iptables 的 `-w`），导致 fake `-D` 的恢复模拟没触发、`--run` 均 exit 1；
> 改为 `sh "$FAKE_IPT_HOOK" "$verb"`（独立子进程传参）后 MSYS/dash/WSL 全绿。

### 6.2 真机数据（**lead 手动注入验证**，2026-12-19 00:11–00:12；不是本脚本运行）

- 规则：`iptables -w 8 -I OUTPUT 1 -o lo -p udp --dport 5353 -m comment --comment ah-drill-probe-fail -j DROP`
  （本脚本用 `-w 5`，其余 spec 相同；`-w 8` → `-w 5` 只是 xtables 锁等待上限）。
- 持有约 18s 后自动删除；期间只丢本机出向 `lo→5353` 的探针/RTT 查询，**PC 客户端 DNS 不受影响**。
- 事件：`dns_probe_fail` + `dns_probe_fail_context(recvq=0,state=S,wchan=do_sys_poll,dnslog_tail=...)` +
  `dns_probe_fallback`；x2 → `dns_probe_restart` + proxy 新 pid（00:12:03/04）；x3 →
  `dns_upstream_fallback ttl=120` + 再重启（00:12:08/10）；00:12:17 恢复；规则清理为 0。
- 这证明：该注入面只影响探针路径、stabilityd 的 2-strike/fallback/恢复路径工作、玩家客户端不受影响、
  清理可行；也给出默认 18s / `--expect all` 的现实时序依据。
- **本脚本 `--run` 真机结果**：lead 00:59 在 1.97 设备执行 `--run --seconds 18 --expect all` 成功（预检 PASS →
  11s 提前解除 → 事件 1/1/1/1/1/1 → 恢复 1s → audit in sync → 退出码 0 → 规则 0；dns pid 29433→3881）。
  详见文末“1.97 lead 真机运行补记”。真机 `--expect` 其它模式与异常路径（exit 1/2/3、trap、kill -9）尚未实测。

---

## 7. 测试与验证

### 7.1 新测试 `tests/test_probe_fail_drill.sh`

- **静态**：`sh -n`（脚本+测试）；trap EXIT/INT/TERM/HUP、`--cleanup-worker`、detached 兜底、`SAFETY_GRACE=2`；
  精确 add/del spec（`-w 5 -I OUTPUT 1` / `-w 5 -D OUTPUT` + `-o lo -p udp -m udp --dport 5353` + comment +
  `-j DROP`）；源码不含 INPUT/FORWARD/PREROUTING/AHCTL_DNS/`-t nat`/`--to-destination`/`iptables-restore`/
  `--flush`/`-F OUTPUT`/`killall`/`pkill`/`kill -STOP`/`-CONT`/`-KILL`/`grep -q`/`--keep-rule`/`config.conf`/
  `netmon.sh`/`supervisor`；默认仅预检、`--run` 才注入；`--seconds` 3..60、默认 18、expect=all、comment 默认值。
- **只读预检**：PASS、零 `-I/-D`（仅 `-S`）、不建锁；打印 root/iptables/规则/dns pid+默认上游（不含 CN 分流）/
  stabilityd/net.json/force_fb/audit/events/基线；自动选今天、今天不存在回退最近一天、都不存在用今天路径；
  `--events` 显式文件。
- **预检拒绝（exit 2、零注入）**：非 root（不调 iptables）、缺 dns pid、`dns_probe=fail`、
  `dns_failover=1`、`fail_open=1`、预检 audit 漂移、`dns.force_fb` 未过期、`dns.watch_restart` <4s、
  最近 `dns_proxy_start` <10s、`dns.restart_req` <3s、已有同 comment 规则（给出精确 -D、不改原规则）、
  已有其它 comment 的 lo→5353 DROP、`--events` 不存在、`--run` 预检失败释放锁、锁被占用。
- **参数校验**：`--help`；`--seconds 2/61/abc/018/缺值`、`--expect bogus`、`--comment` 非法/缺值/空、
  `--events` 缺值、未知选项、位置参数、`--keep-rule` → 全部 exit 2 且在 preflight 前退出（0 次 iptables 调用）。
- **`--run` 成功路径**（fake 时钟；时间线在 `dt=1` 写 fail/context/hint，`dt=2` restart，`dt=3` upfb；
  fake `-D` 模拟恢复：追加 `dns_probe_ok`、net.json ok、新 dns.pid）：
  - `context`（`--seconds 3`）：首败后 **1s 提前解除**、exit 0；摘要 fail=1/context=1/restart=0/fallback=0/
    recovery=1/hint=1、`recvq=0 (min=0 max=0)`、`ctx_pid`、`state=S`、`wchan=do_sys_poll`、
    `pid=before->after changed=yes`、`rule_cleanup=ok rule_count=0 audit=in_sync`、`result=0`。
  - `restart`（5s）：dt=2 提前解除、exit 0；restart=1 fallback=0；pid_ok=1。
  - `fallback`（5s）：dt=3 提前解除、exit 0；fallback=1；pid_ok=1。
  - 默认 `expect=all`（6s）：exit 0；fail=1/context=1/restart=1/fallback=1/recovery=1；恰好 1 次 `-I`、1 次精确 `-D`；
    fake 规则状态回 0；所有 iptables 调用仅允许 spec/只读 `-S`、全部 `-w 5`。
  - 自定义 `--comment ah-drill-x` + `--events FILE`：注入/删除/计数/摘要都跟随自定义 comment 与显式 events 文件。
- **失败路径/退出码**：只有 context 却 `expect=restart` → exit 1（restart=0、recovery=1、清理 ok）；
  无事件/无恢复 → exit 1（fail=0/context=0/recovery=0，等待 3s 等于 `PROBE_DRILL_RECOVER_TIMEOUT=3`）；
  期望命中但恢复超时 → exit 1（recovery=0）；恢复后 audit 漂移（`drift_after_first`）→ exit 1（audit=fail）；
  强制 `-D` 失败 → **exit 3**、`rule_cleanup=failed rule_count=1`、精确人工 `-D` 命令、主流程重试 5 次仍失败、
  worker 到点再试（同精确 spec，仍失败，规则保留等待人工）。
- **trap / detached（真实 sleep）**：TERM 中断 → exit 143、规则精确删除为 0、摘要 `result=143 rule_cleanup=ok`、
  恰好 1 次 `-I`/1 次 `-D`；`kill -9` → 瞬间规则仍在（trap 没跑）→ detached worker 在约 5s（`--seconds 3`+2）后
  按精确 spec 删除、日志 `armed delay=5s` → `deadline reached` → `delete attempt ...` → `rule count 0 (clean)`；
  kill -9 留下的 stale lock 在下一次 `--run` 被自动清理并成功（exit 0）。

### 7.2 回归（本轮实际执行）

| 命令 | 改前基线 | 改后 | 备注 |
| :--- | ---: | ---: | :--- |
| `sh tests/test_probe_fail_drill.sh`（新，Windows MSYS `sh`） | — | **264/0** | Git `dash` 亦 264/0 |
| `wsl -d Ubuntu -- bash -lc 'cd <worktree> && sh tests/test_probe_fail_drill.sh'`（新） | — | **264/0** | Ubuntu `sh`=dash、有 `setsid`；见 §6.1 的 fake-hook 跨 shell 修正 |
| `sh tests/test_drill_static.sh` | 75/0 | **75/0** | 未改 drill.sh / stability-test.sh |
| `sh tests/test_probe_context.sh` | 58/0 | **58/0** | 未改 stabilityd/context |
| `sh tests/test_netd.sh`（默认 PATH，后台用例跳过） | 185/0 | **185/0** | 未改 Go/ah-netd |
| `sh -n tools/probe-fail-drill.sh`、`sh -n tests/test_probe_fail_drill.sh` | — | **rc0** | `dash -n` 亦 rc0 |

未跑全量 `tests/run.sh`（按任务约束）；未改既有测试文件。

### 7.3 本轮执行结果

- `sh tests/test_probe_fail_drill.sh` → **264 通过, 0 失败**（rc 0；含真实 sleep 的 trap/kill -9/worker 等待；
  本机实测约 84–140s，受并行负载影响）。
- `dash tests/test_probe_fail_drill.sh` → **264 通过, 0 失败**（rc 0；`AH_TEST_SH=dash`）。
- `wsl -d Ubuntu -- bash -lc 'cd <worktree> && sh tests/test_probe_fail_drill.sh'` → **264 通过, 0 失败**
  （rc 0；Ubuntu `sh`=dash，`setsid` 存在）。
- `sh tests/test_drill_static.sh` → **75/0**；`sh tests/test_probe_context.sh` → **58/0**；
  `sh tests/test_netd.sh` → **185/0**（默认 PATH；宿主无 sleep 时后台用例跳过，与改前基线一致）。
- `sh -n` / `dash -n`：`tools/probe-fail-drill.sh`、`tests/test_probe_fail_drill.sh` 全部 rc 0。
- 真机 `--run` 由 lead 00:59 执行（见文末补记）；本子任务未 SSH。未跑 `tests/run.sh` 全量/manifest/smoke。

---

## 8. 风险 / 回退 / 未做

1. **真机覆盖有限**：lead 00:59 已真机跑通一次 `--run --seconds 18 --expect all`（exit 0、规则清理 0、audit
   in sync；见文末补记）。尚未真机覆盖：`--expect context/restart/fallback` 单独模式、exit 1/2/3 路径、
   TERM trap / `kill -9` detached / stale lock / 清理失败人工命令；`setsid` 在 Android toybox 的行为也未实测
   （无 setsid 时自动用后台子 shell）。真机上 `iptables -w 5` 的 xtables 锁等待、`/proc/<pid>/cmdline`
   可读性、`dns_proxy_start` 时区、`netctl audit` 耗时已由离线/单次真机部分覆盖，仍建议先以
   `--expect context --seconds 3` 做最小风险复验。
2. **时序依赖**：默认 18s / all 依据 lead 手动数据（约 2–3s 首败、+4s 重启、+8–10s fallback）。真机
   负载/上游慢、`DNS_PROBE_EVERY`/阈值被改、`DNS_RESTART_COOLDOWN` 内、grace/watch 窗口都会拉长或抑制
   事件，导致 exit 1。脚本**不改**这些配置；可加大 `--seconds`（≤60）或先 `--expect context`；不要在
   `dns.force_fb` 未过期/基线不干净时跑（预检会拒绝）。
3. **事件归因**：期望按“相对基线的增量”判断，不校验事件是否由本次规则引起；若演练窗口内恰有自然
   DNS 故障/重启，增量可能被误归因（或提前满足）。建议在基线稳定、无其它故障演练时运行，并核对
   `auto_hotspot.log`/事件时间与注入/解除时刻；脚本摘要打印新增计数与事件文件路径供对账。
4. **RTT/直连采样**：本机对 5353 的 RTT 查询也走 `lo`，持有窗口内会被丢；若同时跑 `dns-rtt`/soak
   分析，短窗口数据会缺失（不是客户端影响）。避开连续采样或记录演练时间。
5. **`dns.force_fb` 残留**：`--expect fallback/all` 成功后 `dns.force_fb=now+120` 仍在，5353 临时走
   223.5.5.5 上游；探针已恢复、`dns_failover` 回 0，但 TTL 到期前 netmon 不会切回隧道 DNS。属正常
   既有行为，脚本不清它；需要立即回主上游时可按既有运维方式等待 TTL 或重启 5353（不在本脚本范围）。
6. **`recvq`/context 字段**：`recvq=-`（ss 不可用/无匹配）或非 0 都不影响脚本退出码（只在摘要显示）；
   context 缺失时若模式含 context 则 exit 1。`dns_probe_fail_context` 仅首次计数失败写：grace 内或
   watchdog<4s 的失败不写。预检覆盖最近 watch_restart/restart_req/dns_proxy_start，但不能读内存态
   `DNS_GRACE_UNTIL`，故建议基线稳定 ≥10s 再跑。
7. **残余清理窗口**：`-I` 成功到 detached worker 启动之间若被 `kill -9`，可能留规则；预检会因同
   comment/lo→5353 DROP 拒绝下一次演练并给精确 `-D`；正常 INT/TERM/HUP 由 trap 覆盖。detached worker
   使用脚本自身路径与 PATH 里的 `iptables`/`sleep`，极端 PATH 变化可能让它失败（清理日志会记录）。
8. **不影响客户端**是规则匹配面（OUTPUT `-o lo`）与 lead 实测的结论；脚本本身不探测客户端 DNS/HTTP，
   也不修改/校验 DNAT。真机演练时仍建议在 PC 上做一次普通解析确认。
9. **并发**：`--run` 有 mkdir 锁；默认预检不加锁（只读）；`--run` 预检也看到同 comment 规则会拒绝。
   锁目录在 `AH_STATE_DIR` 父目录（默认 `/data/local/tmp`）；若 `kill -9` 留下 stale lock，下次自动清。
10. **回退**：删除 `tools/probe-fail-drill.sh`、`tests/test_probe_fail_drill.sh`、本文即可；不改任何
    既有代码/配置/状态 schema/事件格式/阈值；无迁移。`--run` 只临时写一条规则 + 两个辅助文件
    （锁/清理日志），正常结束不留规则、锁已释放，清理日志可保留供查。
11. **未做**：本子任务未 SSH；真机仅 lead 单次 `--run` 成功路径；未在真机验证 trap/kill -9/exit 1/2/3；
    未验证 `setsid` 分支在 Android toybox 的行为（没有 setsid 时自动用后台子 shell，行为相同）；未改
    版本/module.prop/manifest/README/docs 索引；未 commit；未跑全量 `tests/run.sh`。

---

## 9. 变更文件

- `tools/probe-fail-drill.sh`（新）：预检、`--run` 注入/持有/提前解除、精确清理（主流程/trap/detached
  worker）、事件计数与 context 摘要、期望/恢复/audit 判定、退出码 0/1/2/3/129/130/143、锁。
- `tests/test_probe_fail_drill.sh`（新）：静态契约 + 预检拒绝 + 参数校验 + fake 时间线成功/失败路径 +
  trap/kill -9/stale lock（**264** 断言；见 §7）。
- `docs/62-probe-fail-drill.md`（本文）。

未改：`src/`、`bin/`、`module.prop`、`config.conf`、`tools/stabilityd.sh`、`tools/netmon.sh`、`tools/netctl.sh`、
`tools/drill.sh`、`tools/state.sh`、`tests/test_*.sh`（既有）、`bin/ah-netd`、其它文档（docs/README 索引由 lead 集成时补）。

---

## 1.97 lead 真机运行补记（`probe-fail-drill.sh --run`）

2026-12-20 00:59:05–00:59:19 在 1.97 设备上实际执行 `sh tools/probe-fail-drill.sh --run --seconds 18 --expect all`（root）：
- 预检 PASS（root/iptables/stabilityd 27137/dns 29433 上游 198.19.255.254/无同 comment 规则/audit sync）。
- 注入 `iptables -w 5 -I OUTPUT 1 -o lo -p udp -m udp --dport 5353 -m comment --comment ah-drill-probe-fail -j DROP`；双保险 trap + detached pid 30904；**持有 11s 提前解除**（期望事件已达成），精确 `-D`，`同 comment OUTPUT 规则数 0`。
- 新事件：`dns_probe_fail=1 dns_probe_fail_context=1 dns_probe_fallback=1 dns_probe_restart=1 dns_upstream_fallback=1 dns_probe_ok=1`；`ctx: recvq=0 state=S wchan=do_sys_poll ctx_pid=29433`；dns pid `29433 → 3881`；恢复 1s；耗时 13s；audit in sync；**脚本退出码 0**；摘要 `result=0 fail=1 context=1 restart=1 fallback=1 recovery=1 hint=1 recvq=0 ... rule_cleanup=ok rule_count=0 audit=in_sync expect=all`。
- 结束后 force_fb 生效（`upstream=223.5.5.5`，`dns_alert=1`=force_fb 活动期），约 120s TTL 后回主（01:01 左右），PC ping/解析正常。
- → 脚本真机预检/注入/提前解除/trap/detached/摘要/退出码/清理/审计全部验证；**注意**：执行前事件基线 `fail=38 context=3 hint=38 restart=2 upstream_fallback=20 ok=56`（含当天多次演练），判断增量时以摘要 `new` 为准。
