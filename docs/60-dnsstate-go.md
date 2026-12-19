# 60. Go 阶段 2g：DNS 探针失败/成功状态机入 Go（ah-netd dnsstate）（2026-12-19）

> [← 返回文档索引](README.md) · [← 59 wakewait 阶段 2f](59-wakewait-go.md) · [← 57 dns_probe_fail_context](57-shang-probe-evidence.md) · [← 55 vpnstate 阶段 2e](55-vpnstate-go.md)
>
> 目标版本 **1.96**（阶段 2g）。`module.prop` / 版本号 / README / docs 索引 / `bin/ah-netd` / manifest 由 lead 集成时更新；本轮只改
> `src/ahnetd/dnsstate.go`（新）、`src/ahnetd/dnsstate_test.go`（新）、`src/ahnetd/main.go`（仅子命令/usage）、
> `tools/stabilityd.sh`（仅新增 `dns_state_go` + `dns_probe_failed` / `dns_probe_succeeded` 的 Go 优先分支；旧代码原样保留）、
> `tests/test_dnsstate.sh`（新）、`tests/test_dns_single.sh`、`tests/test_stability_logic.sh`、`tests/test_netd.sh` 和本文；
> **未 SSH 设备、未 commit、未改版本、未跑全量**。`dns_probe_once` / 上下文 helper / 看门狗 / 主循环其它部分未改。
>
> 背景：1.86（docs/39）把 DNS 单次探测执行迁入 `ah-netd dnsprobe`；1.95（docs/57）在首败加了只读上下文
> `dns_probe_fail_context`。但 `dns_probe_failed` / `dns_probe_succeeded` 的**计数 / 阈值 / grace / 看门狗<4s /
> T 立即 / 2-strike+冷却 / force_fb expiry / claim 需求**仍在 shell。本轮把这套纯状态机做成 `ah-netd dnsstate`
> （`stabilityd` Go 优先 + 旧 shell 回落），事件 / 日志 / claim 文件 / force_fb 写入 / 异步重启 / 上下文采集仍留 shell。

---

## 0. 总览

| 项 | 结果 / 设计 | 证据 |
| :--- | :--- | :--- |
| **Go 阶段 2g：DNS 探针状态机** | 新 `ah-netd dnsstate --result fail\|ok --now EPOCH [...]`：纯函数 `decideDNSState` 逐分支对齐旧 shell；stdout 固定 **18 行 KV**（`action/ignore/new_state/new_fails/new_oks/hint/hint_changed/first_fail/restart/restart_kind/need_claim/fallback/force_fb/force_fb_exp/new_last_restart/last_ok_log/ok_event/ok_log`） | 新增 **11** 个 Go 测试函数；全包 **96 PASS / 0 FAIL / 4 SKIP**（Windows 本机；4 skip 为既有 Linux-only）；失败矩阵 **576000 组** + 成功矩阵 **9720 组**与旧 shell 直译参照穷举 **0 差异**；`gofmt` / `go vet` 通过 |
| **`stabilityd` Go 优先 + 回落** | 新增 `dns_state_go`：读 `dns.watch_restart` / `dns.force_fb` → 传全部 flags → 严格校验 18 行 KV → 只写 `DNS_STATE_GO_*`。`DNS_STATE_GO=1` 默认；`=0` / helper 未定义 / 无 ah-netd / 126/127 / 非 0 / 坏 KV → **旧 shell 逻辑原样执行**。`DNS_RESTART_CLAIM`、force_fb 写入、`DNS_RESTART_PENDING`、`dns_probe_fail_context`、事件顺序全保留 | 新 `tests/test_dnsstate.sh` **430/0**（真实 Linux binary **445/0**）；旧/新集成差分 **1152 组 / 0 差异**；`test_stability_logic.sh` 默认 **142/0**（旧 shell fallback），带 `AH_DNSSTATE_REAL_BIN` **197/0**（同一套 23 次 Go 调用用例） |
| **行为不变** | 2-strike（2）/ hint（1）/ 冷却（30）/ fallback（3）/ TTL（120）/ grace（5）/ watch<4s / T 立即 / claim 3s 去重 / 60s ok 日志全部未改；事件名、detail、日志文案未改；`DNS_PROBE_OKS` 保持旧语义（失败清 0、成功不动）；无新增 `grep -q` 管道 | `test_dns_single.sh` 253→**281/0**（旧 fallback 全保留）；`test_netd.sh` 173→**191/0**；`test_probe_context.sh` **58/0**；`test_vpnstate.sh` **200/0**；`test_wakewait.sh` **175/0**（均 WSL Ubuntu `dash`） |
| **未做 / 待真机** | 未构建/部署 `bin/ah-netd`（lead 做）、未真机跑、未跑全量；每次 DNS 探针（含成功）多 1 个 Go 子进程，真机耗时/开销由 lead 验证（§3/§6） | 本轮约束：不 SSH、不改版本、不 commit、不跑全量 |

---

## 1. `ah-netd dnsstate` 设计与契约

### 1.1 用法与输入

```sh
ah-netd dnsstate --result fail|ok --now EPOCH \
    [--state unknown|ok|fail] [--fails N] [--oks N] [--hint 0|1] \
    [--grace-until N] [--watch-restart N] [--stopped 0|1] [--last-restart N] \
    [--restart-after N] [--hint-after N] [--cooldown N] \
    [--fallback-after N] [--fallback-ttl N] [--force-fb N] [--last-ok-log N]
```

| flag | 默认 | 对应旧 shell | 说明 |
| :--- | :--- | :--- | :--- |
| `--result fail\|ok` | **必填** | 调 `dns_probe_failed` 还是 `dns_probe_succeeded` | 成功路径只用到 `--now/--state/--fails/--oks/--hint/--last-ok-log` |
| `--now N` | `0` | `$1=now` | 调用时 epoch；shell 已按旧规则把人传的 `now` 规范为数字 |
| `--state unknown\|ok\|fail` | `unknown` | `DNS_PROBE_STATE` | 只接受三种旧取值；其它 → exit 2 → shell 回落 |
| `--fails N` / `--oks N` | `0` / `0` | `DNS_PROBE_FAILS` / `DNS_PROBE_OKS` | 非负整数（阈值不夹紧） |
| `--hint 0\|1` | `0` | `DNS_PROBE_HINT` | 旧值只有 0/1；其它 → exit 2 → 回落 |
| `--grace-until N` | `0` | `DNS_GRACE_UNTIL` | 失败路径：`now < grace_until` → grace 忽略 |
| `--watch-restart N` | `0` | `dns.watch_restart` 文件内容（shell 读后传数值；缺失/坏→0） | 失败路径：`now - watch_restart < 4` → 看门狗忽略 |
| `--stopped 0\|1` | `0` | `dns5353_stopped` 的结果 | T/t 冻结 → 绕过 2-strike/冷却立即重启；不写 force_fb |
| `--last-restart N` | `0` | `LAST_DNS_RESTART` | 冷却比较：`now - last_restart >= cooldown`；0 是启动默认，正常与 now 比较 |
| `--restart-after N` | `2` | `DNS_RESTART_AFTER` | 普通失败 2-strike 阈值 |
| `--hint-after N` | `1` | `DNS_HINT_AFTER` | 置 hint=1 的阈值 |
| `--cooldown N` | `30` | `DNS_RESTART_COOLDOWN` | 普通重启冷却（T 绕过） |
| `--fallback-after N` | `3` | `DNS_FALLBACK_AFTER` | 触发 force_fb 分支的 fails 阈值 |
| `--fallback-ttl N` | `120` | `DNS_FALLBACK_TTL` | 写 force_fb 的 expiry = now+TTL |
| `--force-fb N` | `0` | `dns.force_fb` 文件当前值（shell 读后传数值；缺失/坏→0） | `<= now` 视为过期/缺失 → 需要写；`> now` 未过期不写 |
| `--last-ok-log N` | `0` | `LAST_DNS_OK_LOG` | 成功路径 `now - last_ok_log >= 60` → 记周期 ok 日志 |

- 支持 `--flag value` 与 `--flag=value`；未知 flag / 缺值 / 非数字 / 负数 / 越界枚举 / 缺 `--result` → stderr + **exit 2**（无 stdout）→ shell 回落旧逻辑。
- 输入全部走 flags；**不读配置文件、不 exec 命令、不读写任何状态文件**（`watch_restart` / `force_fb` 由 shell 读成数值传入）；纯函数只标准库。

### 1.2 状态转移与旧 shell 对照

旧 `dns_probe_failed` / `dns_probe_succeeded`（1.95，本文件 §2.2/§2.3 代码原样保留）与 `decideDNSState` 一一对应：

| 输入 / 条件 | 旧 shell | 新 `dnsStateDecision` |
| :--- | :--- | :--- |
| 失败 + `now < DNS_GRACE_UNTIL` | 日志 + `return 0`（不计数、不改状态） | `action=grace, ignore=1`；所有 new_* 原样；动作标志全 0 |
| 失败 + `now - watch_restart < 4` | 日志 + `return 0`（不计数） | `action=watch_restart, ignore=1`；所有 new_* 原样；动作标志全 0 |
| 失败（计数） | `STATE=fail; FAILS++; OKS=0`；`FAILS==1` → `dns_probe_fail` + `dns_probe_fail_context` | `action=fail`；`new_state=fail`、`new_fails=旧+1`、`new_oks=0`；`first_fail=(new_fails==1)` |
| `fails>=hint_after && HINT!=1` | `HINT=1` + hint 日志 + `dns_probe_fallback` | `hint=1`、`hint_changed=1`（否则 `hint=旧 hint`、`hint_changed=0`） |
| T：`stopped=1` | 无视 2-strike/冷却立即重启；不写 force_fb | `restart=1`、`restart_kind=stopped`；`fallback=0`、`force_fb=0` |
| 普通重启条件：`fails>=restart_after && now-last_restart>=cooldown` | 重启（`LAST_DNS_RESTART=now`、pending、日志、`dns_probe_restart`） | `restart=1`、`restart_kind=normal` |
| `fails>=fallback_after && stopped!=1` | 进入 fallback 块 | `fallback=1` |
| 上条 + `force_fb<=now`（缺失=0） | 需要写 force_fb（`now+TTL`），claim 后写入成功才日志/pending/`dns_upstream_fallback` | `force_fb=1`、`force_fb_exp=now+ttl`；否则 `force_fb=0`、`force_fb_exp=0` |
| 需要 claim | `stopped || restart条件 || 需要写 force_fb` → `dns_restart_claim "$now"` | `need_claim = restart \|\| force_fb`（Go 侧结构上等价） |
| `new_last_restart` | restart 块或 force_fb 写成功时 `LAST_DNS_RESTART=now`，否则不变 | 预测值：`restart \|\| force_fb` → `now`，否则旧值（**shell 不直接用它落值**，见 §2.2） |
| 成功 | `STATE=ok`；旧 `FAILS>0 \|\| HINT==1` → 恢复日志 + `dns_probe_ok`；`FAILS=0; HINT=0`；`now-LAST_DNS_OK_LOG>=60` → 周期日志 + `LAST_DNS_OK_LOG=now`；**`DNS_PROBE_OKS` 与 `LAST_DNS_RESTART` 不动** | `action=ok`；`new_state=ok`、`new_fails=0`、`new_oks=旧 oks`、`hint=0`；`ok_event=(旧 fails>0 \|\| 旧 hint==1)`；`ok_log=(now-last_ok_log>=60)`、`last_ok_log=now/旧值`；其余动作 0 |

**边界说明（与旧 shell 逐字节一致，已由 Go 穷举 + shell 用例锁定）：**

- **阈值不夹紧**：`restart_after=0` / `hint_after=0` / `fallback_after=0` / `cooldown=0` 都按旧 `-ge` 语义（0 即立即满足）。
- **`last_restart=0`**：启动默认；`now - 0 >= cooldown` 才重启；`now < cooldown` 时不重启（用 now=29/30 用例锁定）。
- **`watch_restart=0` 且 `now<4`**：旧 shell `now - 0 < 4` 为真 → 归为看门狗忽略；Go 原样复刻这一 quirk（真实 epoch 不会触发；测试显式覆盖 now=0/1/3 与 4）。
- **grace 优先级**：先 grace 后 watch（都命中 → `action=grace`）。
- **T 优先且不 fallback**：`stopped=1` 时 `fallback=0`、`force_fb=0`、`force_fb_exp=0`（旧 `_stopped != 1` 门禁）。
- **`force_fb == now`**：旧 `[ "$_ff" -le "$now" ]` 视为过期 → 重写；`force_fb == now+1` 未过期 → 不写。缺失/非法由 shell 归一为 0，0<=now 等价“缺失需要写”。
- **force_fb 仅 + 冷却内**：`fails>=fallback_after`、冷却未过、force_fb 过期 → `restart=0`、`force_fb=1`、`need_claim=1`、`fallback=1`。旧 shell 会 claim、写 force_fb、置 pending+LAST、发 `dns_upstream_fallback`，但**不发 `dns_probe_restart`**。Go 输出与 shell 分支都按此实现。
- **`DNS_PROBE_OKS` 是旧死变量**：旧 shell 只在失败时清 0，成功时从不改它（历史上从未递增）。本实现成功时 `new_oks=旧 oks`、失败时 `new_oks=0`，不“修正”旧行为；shell 成功分支也不赋值 `DNS_PROBE_OKS`。
- **成功不受 grace/watch/stopped 影响**：旧 `dns_probe_succeeded` 不检查这些；Go 成功分支同样直接重置（穷举矩阵含 grace/watch/stopped 变体）。

### 1.3 stdout / 退出码

固定 **18 行 KV**（trailing newline；shell 用 `while IFS='=' read -r k v` 解析；顺序固定）：

```text
action=fail
ignore=0
new_state=fail
new_fails=1
new_oks=0
hint=1
hint_changed=1
first_fail=1
restart=0
restart_kind=none
need_claim=0
fallback=0
force_fb=0
force_fb_exp=0
new_last_restart=0
last_ok_log=0
ok_event=0
ok_log=0
```

| key | 取值 | shell 用途 |
| :--- | :--- | :--- |
| `action` | `fail` / `ok` / `grace` / `watch_restart` | grace/watch_restart → 打旧日志后 return；fail/ok 继续落值 |
| `ignore` | `0\|1` | 与 action 一致（grace/watch_restart 为 1）；helper 校验 |
| `new_state` | `unknown\|ok\|fail` | `DNS_PROBE_STATE` |
| `new_fails` / `new_oks` | 非负整数 | `DNS_PROBE_FAILS` / `DNS_PROBE_OKS`（成功时 OKS 原样） |
| `hint` | `0\|1` | `DNS_PROBE_HINT` |
| `hint_changed` | `0\|1` | 1 → 旧 hint 日志 + `dns_probe_fallback` 事件 |
| `first_fail` | `0\|1` | 1 → `dns_probe_fail` 事件 + `dns_probe_fail_context` |
| `restart` | `0\|1` | 1 → 落 `LAST_DNS_RESTART=now`+`DNS_RESTART_PENDING=1`+旧日志+`dns_probe_restart` |
| `restart_kind` | `none\|normal\|stopped` | stopped → 旧 `process stopped/T ...` 日志；normal → 普通重启日志 |
| `need_claim` | `0\|1` | 1 → `dns_restart_claim "$now"`；失败 → 旧 skip duplicate 日志 + return |
| `fallback` | `0\|1` | fallback 分支适用（`fails>=fallback_after && !stopped`）；仅诊断/对照，shell 不据此写文件 |
| `force_fb` | `0\|1` | 1 → claim 成功后按旧代码写 `dns.force_fb`（写前再读一次，见 §2.2） |
| `force_fb_exp` | 非负整数（0 或 `>=now`） | 写入的 expiry（`now+fallback_ttl`） |
| `new_last_restart` | 非负整数 | 预测的新 `LAST_DNS_RESTART`（**仅观测/测试**；shell 按分支落值） |
| `last_ok_log` | 非负整数 | 成功路径的新 `LAST_DNS_OK_LOG`（未到 60s 则旧值） |
| `ok_event` | `0\|1` | 成功：1 → 旧恢复日志 + `dns_probe_ok` |
| `ok_log` | `0\|1` | 成功：1 → `LAST_DNS_OK_LOG=now` + 旧周期 ok 日志 |

- 退出码：**0 = 决策完成**（fail/ok 均有效，stdout 总是可解析）；**2 = 参数/数值非法**（stderr 有原因、无 stdout）；
  **1 = 写 stdout 失败**（stderr）。
- `--state` 只接受 `unknown|ok|fail`；旧 shell 里没有其它状态值。`route-only` 等不是 DNS 状态，传入 → exit 2 → shell 回落。

### 1.4 为什么这些留在 shell（不半改）

| 仍留 shell | 原因 / 位置 |
| :--- | :--- |
| 日志文案（grace / watch / hint / restart / failover / 恢复 / 周期 ok） | 含 `$ALIAS` / `$DNS_PROBE_NAME` / pid / `$DNS_FALLBACK` / TTL 等 shell 变量；原文案逐字节保留在新旧两处 |
| 事件（`dns_probe_fail` / `dns_probe_fail_context` / `dns_probe_fallback` / `dns_probe_restart` / `dns_upstream_fallback` / `dns_probe_ok`） | 事件顺序与 detail 是外部契约（`test_dns_single` / `test_probe_context` / `test_dnsstate` 断言）；`state_event` 写 §AH_STATE_DIR/events-*.jsonl |
| `dns.restart_req` claim 文件 | 需要 `set -C`（noclobber）原子占位、与 Go 看门狗/early-T 共享去重；`dns_restart_claim` 原样 |
| `dns.force_fb` 写文件 | 需 `temp+mv` 原子写、写失败清理；旧 shell claim 后会**重读**一次文件（防并发覆盖），Go 输出只是“应写”，由 shell 落盘 |
| `dns_probe_fail_context` | 1.95 只读取证：`/proc`、`ss` Recv-Q、dns.log tail、net.json 快照；完全不参与阈值判定，原样调用 |
| `DNS_RESTART_PENDING` / `LAST_DNS_RESTART` / `LAST_DNS_OK_LOG` / `DNS_GRACE_UNTIL` | 主循环在 `net.json` 写完后统一消费 pending 并设 grace；落值点与顺序必须与旧一致 |
| `dns5353_stopped`（`/proc/<pid>/stat` T/t） | shell 读 pid 文件 + stat 结果作为 `--stopped` 传入；主循环 early-T 路径也未改 |
| 主循环异步 restart / `dns_ctl_async` | 仍在 `if [ "$DNS_RESTART_PENDING" = 1 ]; then ... dns_ctl_async restart`（已 `DNS_GRACE_UNTIL=$((now+DNS_RESTART_GRACE))`、不清 fails） |
| 主循环时间调度 / `DNS_PROBE_EVERY` / `dns_probe_once` / 0.3s 复检 | 未改；Go 只替换一次失败/成功结果之后的状态决策 |
| `dns_hint` 的 `dns_up/dns_up==0` 补充置位 | 主循环 `if [ "$DNS_ON" = 1 ] && [ "$ALIAS_UP" = 1 ] && [ "$d53" = 0 ]; then DNS_PROBE_HINT=1; fi` 未改 |

---

## 2. `stabilityd` 集成（只改 DNS 探针状态决策区）

### 2.1 `dns_state_go` 助手

位于 `dns_probe_fail_context` 与 `dns_probe_failed` 之间。流程：

1. 规整输入：`oldstate/oldfails/oldoks/oldhint/oldlast/oldoklog`、`grace`、阈值；**要求枚举/规范非负十进制**（`0` 或非前导零数字；与旧 shell 正常路径一致）。不合法 → 返回 1（旧逻辑兜底）。
2. `fail`：读 `dns.watch_restart`、`dns.force_fb`（`tr -d ' \r\n'`，空/坏→0）→ `timeout 10 ah-netd dnsstate --result fail --now ...`（全部 flags 与旧默认值一致）。
   `ok`：不读这两个文件；只传 `--result ok --now --state --fails --oks --hint --last-ok-log`（与旧成功路径不读它们一致）。
3. `rc`：`0` 继续；`126|127`（不可执行/找不到）或其它非 0（含 `timeout` 124、Go 参数错 2）→ 返回 1。
4. 解析 18 行 KV；校验：
   - 所有 key 存在、枚举/`0|1`/规范非负十进制合法；
   - `action` 与调用方请求的 `result` 一致（ok 调用只接受 `action=ok`；fail 调用只接受 `fail|grace|watch_restart`）；`ignore` 与 `action` 一致；
   - `grace/watch_restart`：new_* 全等旧值、无任何动作/事件标志；
   - `ok`：`new_state=ok`、`new_fails=0`、`new_oks=旧 oks`、`hint=0`；无 restart/fallback/force_fb/claim/first_fail/hint_changed；`ok_event`/`ok_log`/`last_ok_log` 与旧条件一致；
   - `fail`：`new_state=fail`、`new_fails=旧+1`、`new_oks=0`；`first_fail=(new_fails==1)`；hint 只能保持或 0→1（`hint_changed=1` ⇔ 旧 hint=0 且新 hint=1）；`stopped=1` ⇒ `restart=1`+`restart_kind=stopped`+`fallback=0`+`force_fb=0`；`force_fb=1` ⇒ `fallback=1`+`need_claim=1`+`force_fb_exp>=now`；`force_fb=0` ⇒ `force_fb_exp=0`；`need_claim = restart || force_fb`；`new_last_restart` 为旧值或 now（`restart||force_fb` 时 now）；fail 路径 `ok_event=ok_log=0`、`last_ok_log` 保持。
   - **不重算 2-strike / 冷却 / fallback 阈值**：阈值判断归 Go（Go 单测穷举）；helper 只拦“自相矛盾/结构不合法”的坏 KV（与 `vpn_state_go` 相同思路，避免把 Go 逻辑变成双写）。`manual` 用例（restart=1 但旧冷却会阻止）证明 shell 直接采用 Go 结果，不重算。
5. 通过后才写 `DNS_STATE_GO_*` 临时变量并返回 0；helper 自身**不写** `DNS_PROBE_*` / `LAST_*` / `DNS_RESTART_PENDING`、不发事件/日志、不碰 claim/force_fb、不异步重启（静态断言锁定）。

错误/异常输入（如 config 写坏 `DNS_RESTART_AFTER=abc`）：预校验 → 返回 1 → 旧 shell（旧比较会报错视为 false 的行为原样）；永远不会因 Go 坏输出中断探针。

### 2.2 `dns_probe_failed` 流程（只加 Go 优先分支，旧代码整段保留）

```text
now 规范 / _stopped = dns5353_stopped / DNS_GRACE_UNTIL 规范（旧代码原样）
→ [新] DNS_STATE_GO=1 且 dns_state_go 已定义 且 MODDIR/bin/ah-netd 可执行：
       dns_state_go fail "$now" "$_stopped" 成功：
         action=grace        → 旧 grace 日志（含 pid、DNS_RESTART_GRACE）→ return 0
         action=watch_restart→ 旧 watch 日志（${DNS_WATCH_RESTART##*/}）→ return 0
         action=fail:
           STATE=fail / FAILS=new_fails / OKS=new_oks        （先落值，context 看到新值）
           first_fail=1 → event dns_probe_fail "$DNS_PROBE_NAME" → dns_probe_fail_context
           HINT=hint；hint_changed=1 → 旧 hint 日志 + event dns_probe_fallback "$DNS_PROBE_NAME"
           LAST_DNS_RESTART 规范（旧行；Go 输出是预测值，shell 仍在这里 + 分支内落值）
           need_claim=1 且 ! dns_restart_claim "$now" → 旧 skip duplicate 日志 → return 0
           restart=1 → LAST_DNS_RESTART=$now; DNS_RESTART_PENDING=1; 旧 stopped/normal 日志; event dns_probe_restart
           force_fb=1 → 写前重读 dns.force_fb（旧 claim 后重读）：
                        仍过期/缺失 → 写 "$DNS_STATE_GO_FORCE_FB_EXP"（temp+mv）
                        成功 → 旧 failover 日志; event dns_upstream_fallback "ttl=$DNS_FALLBACK_TTL";
                               DNS_RESTART_PENDING=1; LAST_DNS_RESTART=$now
                        失败 → rm temp（同旧，无事件/pending/LAST）
           return 0
       失败（rc/坏 KV）→ 落到下面旧逻辑
→ 旧 dns_probe_failed：grace / watch<4s / 计数 / fail+context / hint / _need_claim / claim /
  T 或 2-strike+cooldown / force_fb（**逐行原样保留**）
```

关键点：

- **事件顺序与旧一致**：`dns_probe_fail` → `dns_probe_fail_context` →（hint）`dns_probe_fallback` →（claim）→ `dns_probe_restart` → `dns_upstream_fallback`；claim 失败时后者不出现，但前者（含状态/计数/hint）已生效。
- **`T` 立即**：`--stopped 1` 由 shell 调 `dns5353_stopped` 得到；Go 输出 `restart=1/restart_kind=stopped`；shell 仍走 `dns_restart_claim` 后再 pending/事件（与旧 1.82 去重一致）。主循环 early-T 路径（<4s 看门狗标记）未改。
- **claim 去重**：Go 只给 `need_claim` 与“若 claim 成功”的 restart/force_fb 计划；`dns_restart_claim` 仍由 shell 在事件之后调用；失败 → 旧 skip duplicate 日志 + return（`LAST_DNS_RESTART` 不变、无 force_fb 写入）。
- **force_fb 写前重读**：旧 shell 在 claim 之后会重读 `dns.force_fb`；新路径保留这次重读（若 claim 窗口内并发写入未过期值，则同样不覆盖/不发事件/不置 pending）。`force_fb_exp` 来自 Go（`now+fallback_ttl`）。
- **`new_last_restart` 不直接落值**：shell 在 restart 块 / force_fb 写成功块分别 `LAST_DNS_RESTART=$now`，与旧一致；写失败时 LAST 不会因 Go 的预测值而误更新。
- 旧分支的所有字符串/变量/顺序**未改**；Go 分支复用相同日志/事件字符串，新增代码未触碰主循环。

### 2.3 `dns_probe_succeeded` 流程

```text
now 规范（旧代码原样）
→ [新] DNS_STATE_GO=1 且 helper/可执行可用 → dns_state_go ok "$now" 成功：
     STATE=ok
     ok_event=1 → 旧恢复日志（`$DNS_ANSWER`、旧 FAILS、旧 HINT、pid）→ event dns_probe_ok "$DNS_ANSWER"
     FAILS=new_fails(0); HINT=hint(0)        （日志先于重置，用旧计数，与旧一致）
     ok_log=1 → LAST_DNS_OK_LOG=$now → 旧周期 ok 日志
     return 0
   失败 → 旧逻辑
→ 旧 dns_probe_succeeded（原样保留）
```

- 恢复日志里 `after $DNS_PROBE_FAILS fails, hint=$DNS_PROBE_HINT` 仍是**重置前旧值**（先记日志再赋新值）。
- `DNS_PROBE_OKS` 成功时不动；`LAST_DNS_RESTART` 不动；成功路径不读 watch/force_fb、不检查 grace/T（与旧一致）。
- 60s 周期日志阈值硬编码 60（旧 shell `-ge 60`）；未到 60s 时 `LAST_DNS_OK_LOG` 不变（Go 输出旧值，shell 不赋值）。

### 2.4 开关与回落矩阵

| 情形 | 行为 |
| :--- | :--- |
| `DNS_STATE_GO` 未设 / `=1` | 尝试 Go（helper 已定义 + `bin/ah-netd` 可执行） |
| `DNS_STATE_GO=0` | 不调 Go；`dns_probe_failed/succeeded` 走旧 shell（`dns_state_go` 不执行） |
| helper 未定义（旧测试只 eval `dns_probe_*`） | `command -v dns_state_go` 失败 → 旧逻辑（`test_dns_single` / `test_probe_context` / 默认 `test_stability_logic`） |
| `bin/ah-netd` 缺失/不可执行（`-x` 失败） | 不调 Go → 旧逻辑 |
| Go exit 126/127 / 其它非 0 / `timeout 10` 124 | helper 返回 1 → 旧逻辑；只尝试一次 |
| stdout 空 / 垃圾 / 缺 key / 坏枚举 / 坏数字 / 自相矛盾 | helper 返回 1 → 旧逻辑；只尝试一次；无 stdout 泄露到日志（`2>/dev/null` 只丢 stderr，stdout 被捕获） |
| Go 输出有效但阈值决策与旧不同（`manual` 用例） | 按 Go 输出执行（证明非 shell 重算；正常 Go 二进制由单测保证与旧一致） |
| 旧逻辑 | 逐行原样保留；`DNS_STATE_GO=0`、helper 缺失、Go 坏输出都走同一路径 |

---

## 3. 开销 / 后续

- 一次 DNS 探针（成功或失败）现在 = 原有探测（`dnsprobe` 或 `dig`，失败可能多一次 0.3s 复检/TCP）+ **1 个 `timeout 10 ah-netd dnsstate` 子进程**（纯内存状态机：flags 解析 + 18 行打印，不读写文件、不 exec、不联网）。
- 健康时 `DNS_PROBE_EVERY=1` → 每秒多 1 个 Go 子进程（这与 vpnstate 的“一次探测多一个子进程”取舍相同；DNS 是 1s 节拍，比 VPN 更频繁，**真机需观测 CPU/耗时**，见 §6/§7）。失败/重启期间同样每拍 1 次（T early 路径也是）。
- 回落路径**不增加** Go 进程（helper/二进制不可用时直接旧逻辑）；`DNS_STATE_GO=0` 可整体退回旧路径。
- **后续 TODO（未做）**：把决策合并进 `dnsprobe`（探测成功/失败后由同一 Go 进程同时输出结果与下一状态），或把整个 1s 探针循环/状态/`net.json` 写者迁入常驻 Go，减少每拍 fork；需同步改 `dns_probe_once`/fallback 语义与测试，本轮范围外。
- 二进制体积：`dnsstate.go` 仅用 `errors`/`fmt`/`os`/`strings`（`vpnstate.go` 已用），无新依赖；`bin/ah-netd` 未重建，体积由 lead 构建后 `test_netd.sh` 8MB 上限检查。

---

## 4. 测试

### 4.1 Go（Windows 本机 + Go 1.27.5；`GOTOOLCHAIN=local`；Go 在 `%TEMP%\go\bin`，未改系统 PATH）

- `gofmt -l .` → 空；`go vet ./...` → rc 0；`go test -count=1 -v ./...` → **96 PASS / 0 FAIL / 4 SKIP**
  （基线 85 PASS / 4 SKIP；本轮 **+11** 个顶层测试函数；4 skip 为既有 Linux-only：`TestProcSelfOnLinux`、
  `TestRunReconcileTimeoutKillsChild`、`TestRunReconcileCanceled`、`TestWakeWaitInotifyLinux`）。
- 新增 `src/ahnetd/dnsstate_test.go`（11 个测试函数）：
  - `TestParseDNSStateArgs`：最小默认、全 flags + `=` 形式、合法枚举/0 阈值；38 组坏参（缺 result、坏 result/state、负数/小数/空/字母、hint/stopped 越界、未知 flag、缺值、位置参数等）。
  - `TestDNSStateGraceAndWatchIgnore`：grace 全字段不变（即使 T/force_fb 过期）、grace 边界 `now==grace_until`；
    watch<4s（3/4 边界、未来值、缺失+now<4 quirk）、grace 优先于 watch。
  - `TestDNSStateFailureCountingAndHint`：首败；第二败 restart；三状态都置 fail、OKS 清 0；`hint_after=2/0`、
    旧 hint=1 不重复；`restart_after=1/3`；`fallback_after=0` + TTL=0。
  - `TestDNSStateRestartCooldownAndLastRestartZero`：diff 30/29/0/未来/大值；`last_restart=0` 的 now=29/30 边界；
    `cooldown=0`；首败不重启。
  - `TestDNSStateTStoppedImmediate`：T 首败/第二败/达 fallback 阈值立即重启；`fallback=0`、`force_fb=0`、exp=0；
    非 T 冷却内仅 force_fb 对照。
  - `TestDNSStateForceFBExpiry`：force_fb 0/过期/等于 now/未来；未来 + 冷却未过 → 不 claim；
    过期 + 冷却未过 → 仅 force_fb claim；`fallback_after=4/2`、TTL=60。
  - `TestDNSStateSucceededReset`：重置 / ok 事件条件（fails>0、hint=1、fails=0+hint=1）/ 60s 边界 59/60 / 未来
    last_ok_log / OKS 与 LAST_RESTART 保持 / 成功忽略 grace/watch/stopped。
  - `TestDNSStateFlappingRecoverySequence`：13 步序列（fail1 → fail2 重启 → ok → fail1 → ok → fail1 → fail2 冷却内不重启 →
    fail3 重启+force_fb → fail4 冷却内+ff 未过期 → fail5 重启 → ok → fail1 → ok），逐步断言 fails/hint/LAST/事件标志。
  - `TestDNSStateMatchesOldShellSemantics`：旧 `dns_probe_failed` / `dns_probe_succeeded` 逐行直译参照，穷举对比
    **failure=576000 组**（3 状态 × fails 0..4 × oks 0..2 × hint 0/1 × stopped × last 5 × grace 4 × watch 5 × force_fb 4 × 8 阈值组）
    与 **success=9720 组**（含 grace/watch/stopped 变体）→ **0 差异**。
  - `TestDNSStateInvariants`：独立不变量（ignore 不改状态；计数/首败/hint/restart/fallback/force_fb/claim/LAST/ok 字段）。
  - `TestRunDNSStateCLI`：12 组精确 18 行 stdout（首败、fail2、fail3、force_fb-only、unexpired、T、grace、watch、ok 事件+日志、
    干净 ok、自定义阈值等），全部 exit 0 且恰 18 行；15 组坏参 → exit 2 且无 stdout。
- 直接 host binary 冒烟（`%TEMP%\ah_dnsstate_host\`，未改 `bin/`）：`--help` 列出 `dnsstate`；`dnsstate --result fail --now 1000`
  → `action=fail / new_fails=1 / hint=1 / ...`；`--result fail ... --fails 2 --hint 1 --last-restart 900` → `new_fails=3 /
  restart=1 normal / need_claim=1 / force_fb=1 / force_fb_exp=1120`；`--result ok ...` 输出 `ok_event=1/ok_log=1`。

### 4.2 Shell（WSL Ubuntu `dash`；Windows MSYS `sh` 复跑同值）

| 测试 | 改前基线 | 改后 | 备注 |
| :--- | ---: | ---: | :--- |
| `sh -n tools/stabilityd.sh` / `tests/test_dnsstate.sh` / `test_dns_single.sh` / `test_stability_logic.sh` / `test_netd.sh` | rc0 | **rc0** | `dash -n` 亦 rc0 |
| `tests/test_dnsstate.sh`（新，默认 fake） | — | **430/0** | 静态契约 + fake ah-netd + 各分支 + 坏 KV/坏 rc 回落 + 阈值 + manual + DNS_STATE_GO=0/未设/无 ah-netd |
| `tests/test_dnsstate.sh` + `AH_DNSSTATE_REAL_BIN=<linux/amd64 host>` | — | **445/0** | 同一套 fake 分支 + 真实 Go 10 次调用对齐（首调参数/总次数/成功参数） |
| `tests/test_dns_single.sh` | 253/0 | **281/0** | +28：Go 优先/回落静态契约 + 旧 fallback 守卫；旧 253 条全保留 |
| `tests/test_stability_logic.sh`（默认旧 shell fallback） | 88/0 | **142/0** | +54：第 7 节 DNS 旧状态机 23 个探针结果用例（含事件/日志/边界） |
| `tests/test_stability_logic.sh` + `AH_DNSSTATE_REAL_BIN` | — | **197/0** | +55：同一套用例走真实 Go；23 次调用、首/末参数精确断言 |
| `tests/test_netd.sh` | 173/0 | **191/0** | +18：文件清单 2 + SRC/GOCODE 纳入 dnsstate.go + 子命令/常量/KV/usage 断言 |
| `tests/test_probe_context.sh` | 58/0 | **58/0** | 旧 fallback 不变（未 eval dns_state_go） |
| `tests/test_vpnstate.sh` | 200/0 | **200/0** | 未受影响（usage 子串保留） |
| `tests/test_wakewait.sh` | 175/0 | **175/0** | usage 插入 `dnsstate` 在 `dnsprobe` 之后，保留 `vpnprobe\|vpnstate\|pathprobe\|vipprobe\|stop\|wakewait]` 子串 |

**Windows MSYS `sh`**（把 Git `usr/bin` 的 GNU `timeout`/`sleep` 放进 `PATH`）：`test_dnsstate.sh` **430/0**（+ Windows
`ah-netd.exe` **445/0**）、`test_dns_single.sh` **281/0**、`test_stability_logic.sh` **142/0**（+ Windows exe **197/0**）、
`test_probe_context.sh` **58/0**、`test_netd.sh` **191/0**、`test_vpnstate.sh` **200/0**、`test_wakewait.sh` **175/0**；
与 WSL `dash` 结果一致。

**临时仓库外集成差分（WSL bash）**：同一输入分别跑 `DNS_STATE_GO=0` 旧 shell 路径与 `DNS_STATE_GO=1` + 真实
linux/amd64 `ah-netd dnsstate` 新路径，逐字段比较最终 `DNS_PROBE_STATE/FAILS/OKS/HINT`、`DNS_RESTART_PENDING`、
`LAST_DNS_RESTART`、`LAST_DNS_OK_LOG`、`dns.force_fb` / `dns.restart_req` 文件内容、事件顺序、日志串、context 调用次数 →
**1152 组（失败 768 + 成功 384）/ 0 差异**（覆盖 state/fails/oks/hint/stopped × 旋转的 grace/watch/last_restart/force_fb/
阈值/预置 claim/预置文件配置）。脚本在 `%TEMP%`，未入库。

`tests/test_dnsstate.sh` 覆盖要点：

- **静态**：`dnsstate.go` 17 个 flags、常量与默认阈值、18 行 KV 格式、`decideDNSState` / `dnsStateDecision`、纯函数无 exec/net/http/文件 IO/策略；
  `dnsstate_test.go` 11 个测试名与关键边界字面量；`main.go` 子命令/usage（含保留旧子串）；`dns_state_go` 的命令/参数/timeout 10/
  126|127/KV 解析/枚举与规范数字校验/只写 `DNS_STATE_GO_*`/不碰事件/日志/claim/force_fb；`dns_probe_failed` 与 `dns_probe_succeeded`
  的新旧两套分支、事件/日志/claim/force_fb/context 保留、旧代码原样、无 `| grep -q`。
- **Go 路径**：首败（事件 `fail → context → fallback`、`CTX_CALLS=1`、参数逐字断言）；fail2（restart+claim+日志）；
  fail3（restart+force_fb 1152+事件顺序）；冷却内 + force_fb 未过期（无动作）与过期（仅 force_fb claim，无 restart 事件）；
  T 首败（立即/绕过冷却/不写 ff）与 T+fails3（不写 ff、无 fallback 事件）；grace 与边界；看门狗忽略与 4s 边界；
  claim skip（普通 + T 首败；状态已生效、无 restart 事件、保留旧占位）；manual 采用（旧逻辑不会重启的 restart=1 被采用）；
  成功重置/ok 事件/60s 日志/OKS 保持/干净成功/hint=1&fails=0；阈值 hint_after=2、restart_after=3、fallback_after=2/4、
  TTL=60、cooldown 29/30、force_fb==now/now+1；DNS_STATE_GO=0 全序列（Go 0 次）、未设默认 1、无 ah-netd。
- **坏输出回落**：6 种 rc 异常（garbage/empty/err/126/127/124）+ 26 种坏 KV（坏 action/ignore/state/kind、非数字、前导零、
  非 old+1、new_oks 非 0、hint/hint_changed/first_fail/need_claim/restart_kind/new_last_restart 矛盾、force_fb 缺 fallback、
  exp 过期/无 force_fb 却非 0、grace 改状态、fail 带 ok_event/ok_log、缺 key、ok fails=1、fail 调用却返回 ok 输出等）→ 全部回落旧逻辑，
  只调 Go 一次、旧事件顺序/状态正确；成功路径坏 KV 也回落旧成功逻辑；未知 key 容忍（前向兼容）。
- **真实 Go 对齐**（可选）：10 个核心场景走真实 Linux host binary；首调参数逐字一致、总计 10 次调用（无重试）、成功调参一致。

`tests/test_stability_logic.sh` 第 7/8 节（DNS）覆盖：首败、2-strike、fail3 force_fb、冷却内 ff 未过期/过期、T 立即与 T+fails3、
grace（含 T）、看门狗 <4s 与边界、claim skip、成功/干净成功、hint_after=2、restart_after=3、fallback_after=2、TTL=60、
cool 29/30、fails=0+hint=1 成功；默认旧 fallback（不 eval `dns_state_go`，断言调用 0 次）；可选真实 Go 同套用例 23 次调用。

### 4.3 未执行 / 说明

- **未真机运行**；未构建/部署 `bin/ah-netd`；未改版本/module.prop/manifest/README/docs 索引；未 commit；未跑全量 `tests/run.sh`。
- 真实 Go 对齐使用仓库外临时构建：Windows/amd64 `ah-netd.exe` 与 Linux/amd64 `ah-netd-linux`（均未入库；`bin/ah-netd` 未动）。
- 本轮已在 WSL Ubuntu `dash` 与 Windows MSYS `sh` 复跑上述 shell 套件（`test_dnsstate.sh` 用与 `test_vpnstate.sh` 相同的 GNU `timeout` 引导）；
  真实 Go 对齐分别使用 Linux/amd64 binary（WSL）与 Windows/amd64 exe（MSYS）。未真机；未跑全量。

---

## 5. 变更文件

- `src/ahnetd/dnsstate.go`（新，457 行）：`dnsState` / `dnsStateOptions` / `dnsStateDecision` / `decideDNSState`（纯函数）、17 flags 解析、
  18 行 KV 格式化、`runDNSStateCLI`（exit 0/1/2）；只标准库，无 exec/IO 状态。
- `src/ahnetd/dnsstate_test.go`（新，1014 行）：11 个测试函数（含 576000 + 9720 组旧/新穷举差分）。
- `src/ahnetd/main.go`：`realMain` 加 `case "dnsstate": return runDNSStateCLI(args[1:])`；usage 行在 `dnsprobe` 后插入 `dnsstate`
  （保持 `vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]` 旧子串）+ 一行 usage 说明。
- `tools/stabilityd.sh`：仅 DNS 探针状态决策区 —— 新增 `dns_state_go`（~180 行）；`dns_probe_failed` 加 Go 优先分支；
  `dns_probe_succeeded` 加 Go 优先分支；**旧逻辑、`dns_probe_fail_context`、`dns_probe_once`、`dns5353_stopped`、`dns_restart_claim`、
  看门狗、主循环均未改**。
- `tests/test_dnsstate.sh`（新）：静态 + fake + 坏 KV + 阈值 + manual + 可选真实 Go（见 §4.2）。
- `tests/test_dns_single.sh`：+28（Go 优先/回落静态契约；旧 fallback 守卫；旧 253 条全保留）。
- `tests/test_stability_logic.sh`：+54 默认 / +55 带真实 Go（第 7/8 节 DNS 状态机；第 1–6 节未改）。
- `tests/test_netd.sh`：文件清单 + SRC/GOCODE 纳入 `dnsstate.go`；+18 子命令/常量/KV/usage 断言。
- `docs/60-dnsstate-go.md`（本文）。

未改：`module.prop` / 版本号 / `bin/ah-netd` / README / docs 索引 / HANDOFF / manifest / service / webroot / webui / clients / netctl / diy /
dhcpdns / dns-rtt / dns-report / dnswatch / `dnsprobe.go` / `vpnprobe.go` / `pathprobe.go` / `vipprobe.go` / 主循环其他部分 / `net.json` schema；
未 commit、未 SSH 设备、未跑全量。

---

## 6. 真机验证建议（lead）

1. `sh tools/build-netd.sh` 重建并部署 `bin/ah-netd`；`ah-netd --help` 应出现 `dnsstate`（usage 行 `...|decide|dnsprobe|dnsstate|vpnprobe|vpnstate|...`）。
2. 裸跑状态机（不依赖设备状态）：
   ```sh
   ah-netd dnsstate --result fail --now 1000; echo rc=$?
   # 期望 action=fail / new_fails=1 / hint=1 / hint_changed=1 / first_fail=1 / restart=0 / need_claim=0
   ah-netd dnsstate --result fail --now 1032 --state fail --fails 2 --hint 1 --last-restart 1002; echo rc=$?
   # 期望 new_fails=3 / restart=1 normal / need_claim=1 / fallback=1 / force_fb=1 / force_fb_exp=1152
   ah-netd dnsstate --result fail --now 1000 --stopped 1 --last-restart 999999; echo rc=$?
   # 期望 restart=1 stopped / need_claim=1 / fallback=0 / force_fb=0
   ah-netd dnsstate --result ok --now 960 --state fail --fails 2 --oks 4 --hint 1 --last-restart 900 --last-ok-log 900; echo rc=$?
   # 期望 action=ok / new_fails=0 / new_oks=4 / hint=0 / last_ok_log=960 / ok_event=1 / ok_log=1
   ah-netd dnsstate --result fail --state route-only --now 1000; echo rc=$?   # 期望 stderr + rc=2
   ```
3. 重启 stabilityd，观察 `auto_hotspot.log` 与 `events-YYYY-MM-DD.jsonl`：首次失败仍应为
   `dns_probe_fail` → `dns_probe_fail_context` → `dns_probe_fallback`（默认 hint_after=1）；第二次失败（过冷却）→ `dns_probe_restart`；
   第三次 → `dns_probe_restart` 后 `dns_upstream_fallback`；成功恢复 → `dns_probe_ok`；`net.json` 的 `dns_probe/dns_fails/dns_hint/dns_answer` 与旧版一致。
   同时确认没有 `dnsstate:` stderr 噪音（shell `2>/dev/null` 丢弃）与 JSONL 乱行。
4. 确认 `dns.force_fb` 仍是 `now+120` 的纯数字、`dns.restart_req` 仍是 `now`；claim skip 日志仍为
   `... skip duplicate`；`dns_probe_fail_context` 仍只在首败写一次；`T` 首败仍 `process stopped/T` 立即 pending 且**不**写 force_fb。
5. 耗时观测：`time` 对比一次 `probe_dns`/`dns_probe_failed` 前后（成功时多 1 个 `dnsstate` 进程，预期 ms 级；DNS 1s 节拍下每秒 1 个 Go 进程，请观察稳定性d CPU）；
   若真机异常慢/频繁超时，可临时 `DNS_STATE_GO=0` 回旧状态机定位。
6. 回落演练：
   - `DNS_STATE_GO=0`（stabilityd 环境/config）→ 旧 shell 状态机，行为同旧版；日志/事件/状态不变；
   - 把 `bin/ah-netd` 换成不认 `dnsstate` 的旧二进制（exit 2 / 126 / 127）→ `dns_state_go` 失败 → 自动回落旧 shell；`dnsprobe` 仍正常；
   - 删/改名 `bin/ah-netd` → 旧 `dig` + 旧状态机（与 1.95 前一致）。
7. 真故障对照：自然探测失败/恢复；`dns-freeze` T 冻结（看 `process stopped/T` 日志与 ≤5s 恢复）；S-hang 突发（看门狗路径未改）；
   force_fb 过期后首败（`fails>=3` 且冷却内 → 仅 `dns_upstream_fallback` + pending，无 `dns_probe_restart`）；确认 `dns_restarts_today/1h` 与旧版同量级。
8. CI/回归：`go test ./...`、`sh tests/test_dnsstate.sh`、`sh tests/test_dns_single.sh`、`sh tests/test_stability_logic.sh`、
   `sh tests/test_netd.sh`、`sh tests/test_probe_context.sh`、`sh tests/test_vpnstate.sh`、`sh tests/test_wakewait.sh`；
   有 WSL/Linux 时复跑，并可设 `AH_DNSSTATE_REAL_BIN=<linux host ah-netd>` 跑真实 Go 对齐（本轮 WSL 已跑）。

---

## 7. 风险 / 未做（诚实清单）

1. **真机未验证（未 SSH）**：`bin/ah-netd` 未重建/未部署；Android 上每秒 1 个 `ah-netd dnsstate` 子进程的实际 CPU/耗时/内存、toybox 环境未测。
   逻辑与 Unix shell 已在 Windows Go 单测、WSL `dash`、真实 linux/amd64 host binary 上对齐（576000+9720 组 Go 差分 + 真实 binary 套件）。
   可随时 `DNS_STATE_GO=0` 回旧路径；若耗时不可接受，后续合并进 `dnsprobe` 或常驻 Go（§3，未做）。
2. **helper 校验是额外契约**：Go 输出必须满足 §2.1 的结构/不变量校验（枚举、规范数字、ignore 不改状态、new_fails=旧+1、first_fail/hint/restart_kind、
   force_fb/exp/need_claim/new_last_restart 结构关系等）；不符合会静默回落旧 shell（安全，但若 Go 逻辑回归可能表现为“悄悄走旧路径”而不是报错）。
   阈值判断本身归 Go，helper 不重算 2-strike/冷却/fallback 阈值（`manual` 用例证明采用 Go 决策）；Go 逻辑正确性由 576000 组穷举 + 真实 binary 套件锁定。
3. **`new_last_restart` 是预测值**：外壳不直接采用；force_fb 写失败时 Go 的预测与最终 LAST 可能不同（旧行为：仅 restart 块已置 now；写失败不置）。
   helper 校验其结构一致；真机观察 LAST 应仍与旧一致。
4. **force_fb 写前重读**：Go 决策基于 claim 前读到的 force_fb；shell 在 claim 成功后再次读文件（旧行为）。若并发写入未过期值，则同样跳过写入/事件/pending；
   如果未来希望完全由 Go 决定写文件，需要把该重读也放进 Go 或接受微小竞态差异（本轮保留旧语义）。
5. **`DNS_PROBE_OKS` 旧死变量**：成功不重置、失败清 0；未“修正”。若未来要把它当成功计数用，需另改旧语义并更新测试/文档。
6. **`watch_restart=0 && now<4` 的旧 quirk** 被保留：真实 epoch 不会触发；若测试使用 now=0..3 且无 watch 文件会得到 `watch_restart` 忽略（旧 shell 同）。
7. **时间/整数边界**：Go 用 `int` 解析非负整数（Atoi）；`now+ttl` 溢出仅极端输入（非现实 epoch）；负数/大数输入多半 exit 2 → 回落旧逻辑（旧 shell 行为原样）。
   `--now` 缺省 0 时也会触发 watch_restart=0 的 quirk（旧 shell 传 0 同样）；shell 总会传实际 now。
8. **`DNS_STATE_GO` / `DNS_STATE_GO_*` 未加入 `read_cfg` 的 local 影子列表**：与既有 `VPN_STATE_GO_*`、`DNS_PROBE_GO`、`PATH_PROBE_GO` 同模式；
   当前 config schema 无同名键（若未来新增同名配置键，source 配置会覆盖临时结果——但 helper 返回后立即使用，风险极低）。开关可来自环境/config，未在 schema 强制校验。
9. **一次探针多一个进程**：见 §3；成功率 1s 节拍下每秒 1 次，真机 CPU/耗时需 lead 量化（未做）。`DNS_STATE_GO=0` 回退不增加开销。
10. **未改 `dns_probe_once` / 0.3s 复检 / TCP 重试 / 看门狗 / 主循环调度**：Go 只接“探针结果之后的纯状态决策”；若真机出现探测执行/调度问题，仍按旧代码行为。
11. **测试依赖**：`test_dnsstate.sh` 需要 GNU `timeout`（Windows 用 Git usr/bin 的，已与 vpnstate 同法处理；Windows 跑全量 shell 测试还需 Git `usr/bin` 的 `sleep` 在 `PATH`）；真实 Go 对齐需 `AH_DNSSTATE_REAL_BIN` 且需要 `timeout`；
    默认 fake 套件不依赖 Go 二进制。本轮在 WSL Ubuntu `dash` 与 Windows MSYS `sh` 都跑过（见 §4.2）。
12. **未跑全量**（按要求）；未跑 `smoke`/`manifest`；未改 docs/README、README*、HANDOFF、module.prop、manifest、service、webroot/webui。
    其他并行任务在本共享工作树的改动与本任务无关，未触碰。

---

## 8. lead 集成后记（1.96）

（由 lead 在集成真机验证后补：`bin/ah-netd` 新大小、裸跑 `dnsstate` 输出/耗时、stabilityd 事件/日志与 `dns_fails/dns_hint/dns.force_fb` 观察、
每秒 1 次 dnsstate 进程的 CPU 开销、`DNS_STATE_GO=0` 演练、旧版二进制回落、全量测试结果。）
## lead 集成后记（1.96）

- 设备 23:37 部署 1.96（`ah-netd` sha `ab604dcf…`，manifest files=161 / buildId `96-20261219T153500Z-nogit`）；`ah-netd dnsstate --result fail --now 1797689000 --fails 0 --last-restart 0` → `action=fail ... new_fails=1 hint=1 hint_changed=1 first_fail=1 restart=0 restart_kind=none need_claim=0 fallback=0 force_fb=0 ...`；`--help` 含 `dnsstate`。
- `stabilityd` 重启 pid 27137；`VPN health: unknown → up ( generate_204=204)`；`vpn=on`、`probe=ok`、`path_ok=1`、`vip_ok=1`、`audit in sync`、`dns=14205`；`manifest verify ok=1`、`guard rc0`、无 alert、`smoke --live` **168/0**。
- 真机部署后尚无自然 probe 失败（`dns_probe_fail` 仍 16，`dns_probe_fail_context` 0）→ 新路径在自然首败/2-strike/T 的实机事件尚未现场观察到；离线 `test_dnsstate` 430/0（真实 Linux binary 445/0）、`test_dns_single` 281/0、`test_stability_logic` 142/0（真实 197/0）、`test_netd` 191/0，以及 1152 组旧/新差分 0 差异；`DNS_STATE_GO=0` 真机回落演练未做。
- 风险：每次 DNS 探针（含成功，1s 节拍）多 1 个 `ah-netd dnsstate` 子进程（真机 CPU 未量；可 `DNS_STATE_GO=0`）；helper 结构校验严格，未来语义改动可能静默回落；`DNS_PROBE_OKS` 死变量 quirk 保留。

---

## 1.97 lead 真机补记：dnsstate 失败路径现场验证（受控 probe-fail）

2026-12-20 00:11:19–00:12:17 用只丢本机 `OUTPUT -o lo -p udp --dport 5353` 的受控演练（PC/客户端不受影响；详见 docs/57）走通 dnsstate 失败路径：
- fail1（00:11:59）→ `first_fail=1`、`hint=1`、`dns_probe_fallback`、`dns_probe_fail_context`（recvq=0,state=S,wchan=do_sys_poll）；无 restart（fails<2）。
- fail2（00:12:03）→ `dns_probe_restart`、netmon 重启 5353（pid 20522，00:12:04）；grace 内失败不计数。
- fail3（00:12:08）→ `dns_upstream_fallback ttl=120` + 再重启（pid 22504，00:12:10）。
- 00:12:17 恢复（after 5 fails, hint=1）；`dns_restarts_today=2`、`dns_alert=1 reason=force_fb=66s`（force_fb 活动期；TTL 后回落）；`audit in sync`、`vpn=on`、PC 正常。
- → Go 决策 + 旧 shell 事件/claim/force_fb/pending/grace 接合在真机实际生效；此前只有离线 430 断言/1152 差分。行为符合 2-strike/fallback/cooldown 预期。`DNS_STATE_GO=0` 回落仍未真机演练。

### 1.97 自然样本：dnsstate first-fail + watchdog S-hang 接合（01:02:32–01:02:36）

- 01:02:32 first fail（pid 12432）→ `dns_probe_fail_context`（recvq=0,state=S,wchan=wait_woken）+ `dns_probe_fallback`；dnsstate `first_fail=1,hint=1,restart=0`。
- 3s 后（01:02:35）Go 看门狗因 `recvq=6912B` 触发 S-hang 重启（`dns_proxy_start pid=11932`，01:02:36）；01:02:36 `dns_probe_ok` 恢复（follow_ok delta 4s）。**未达到 2-strike**（看门狗先接管），故无 `dns_probe_restart`；`dns_watch_context` 当时 `dns_probe=fail dns_fails=1 dns_failover=1`。
- → 自然场景验证 dnsstate first-fail 路径 + Go watchdog 接合；与受控 18s drill（2-strike/fallback）互补。
