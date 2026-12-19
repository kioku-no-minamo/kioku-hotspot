# 55. Go 阶段 2e：VPN 健康状态机入 Go（ah-netd vpnstate）（2026-12-19）

> [← 返回文档索引](README.md) · [← 50 path/VIP 探针入 Go](50-path-vip-probes-go.md) · [← 45 vpnprobe 阶段 2c](45-vpnprobe-phase2c.md)
>
> 目标版本 **1.94**（阶段 2e）。`module.prop` / 版本号 / README / docs 索引 / `bin/ah-netd` / manifest 由 lead 集成时更新，本轮只改
> `src/ahnetd/vpnstate.go`（新）、`src/ahnetd/vpnstate_test.go`（新）、`src/ahnetd/main.go`（仅子命令/usage）、
> `tools/stabilityd.sh`（仅 `probe_vpn` 状态转移区：新增 `vpn_state_go` + 状态转移 Go 优先）、
> `tests/test_vpnstate.sh`（新）、`tests/test_stability_logic.sh`、`tests/test_vpnprobe.sh`（经 lead 同意，仅两处 `go_calls` 改为 `vpnprobe_calls`）、
> `tests/test_netd.sh` 和本文；**未 SSH 设备、未 commit、未跑全量**。`vpnprobe` / `pathprobe` / `vipprobe` / `dnswatch` 行为未改。
>
> 背景：阶段 2c（docs/45）把 `probe_vpn` 的 HTTP 2-URL 探测执行迁入 `ah-netd vpnprobe`；阶段 2d（docs/50）把 path/VIP 探针执行迁入
> Go。`probe_vpn` 里 HTTP 结果之后的 `FAILS` / `OKS` / `EDGE_OKS` / `HEALTH_STATE` **状态转移**仍在 shell。本轮把它做成
> 纯状态机 `ah-netd vpnstate`（`stabilityd` Go 优先 + 旧 shell 回落），为「探针状态机入 Go」补上 VPN 这一块；`iface link` /
> uid 路由 / `absent` / `route-only` 早退仍留 shell（见 §2.3，刻意不半改）。

---

## 0. 总览

| 项 | 结果 / 设计 | 证据 |
| :--- | :--- | :--- |
| **Go 阶段 2e：VPN 健康状态机** | 新 `ah-netd vpnstate --state ... --fails N --oks N --ok 0\|1 [--edge-oks N] [--fail-threshold N]`：纯函数 `vpnStateTransition` 逐分支对齐旧 shell；stdout 固定 3 行 KV（`health_state` / `fails` / `oks`） | 新增 7 个 Go 测试函数；全包 **72 PASS / 0 FAIL / 3 SKIP**（Windows 本机；3 skip 为既有 Linux-only）；`gofmt` / `go vet` 通过；真实 Linux host binary 与旧 shell 公式 **768 组穷举差分 0 差异** |
| **`stabilityd.probe_vpn`** | HTTP 探测之后：`got=1`（HTTP 由 Go 完成）时优先 `vpn_state_go`（`VPN_STATE_GO=1` 默认；`=0`/不可执行 126/127/非 0/坏输出回落旧 shell 状态机）。`HEALTH_CODE/WHY/TS`、`PROBE_TS`、iface/route 检查、`absent`/`route-only` 早退、事件/日志/restart **全部保持 shell** | 新 `tests/test_vpnstate.sh` **200/0**（MSYS + WSL dash） |
| **一次探测两个 Go 子进程** | 成功探测 = `ah-netd vpnprobe` + `ah-netd vpnstate` 各一次（各带 `timeout 10`）；`VPN_PROBE_GO=0`/vpnprobe 失败走 curl 时状态机也走旧 shell（不混用）。开销评估与合并 TODO 见 §3 | `test_vpnprobe.sh` 118/0（2 处 `go_calls` 断言按 lead 同意改为 `vpnprobe_calls`）；`test_vpnstate.sh` 断言调用顺序与总次数 `1 vpnprobe + 1 vpnstate = 2` |
| **旧 shell fallback 仍覆盖** | `test_stability_logic.sh` 只 eval `probe_vpn`（不 eval helper）→ `command -v vpn_state_go` 守卫走旧状态机；新增 `AH_VPNSTATE_REAL_BIN=<host ah-netd>` 可选段用真实 Go 二进制跑同一套 28 条断言 | 默认 **88/0**（原 57 + 新 31）；带真实 Windows / Linux host binary 均 **119/0**（18 次 `vpnstate` 调用） |
| **未做 / 待真机** | 未构建/部署 `bin/ah-netd`（lead 做）、未真机跑、未跑全量；真机 Android 子进程开销/耗时由 lead 验证（§6） | 本轮约束：不要 SSH 设备 |

---

## 1. `ah-netd vpnstate` 设计与契约

### 1.1 用法与输入

```sh
ah-netd vpnstate --state up|down|unknown|absent --fails N --oks N --ok 0|1 \
                 [--edge-oks N] [--fail-threshold N]
```

- `--state`（默认 `unknown`）= 当前 `HEALTH_STATE`；只接受 `up|down|unknown|absent`
  （`route-only` **不是** `HEALTH_STATE`，只是 `HEALTH_WHY` 文案，见 §1.3/§2.3）。
- `--fails`（默认 0）/ `--oks`（默认 0）= 当前 `FAILS` / `OKS`。
- `--ok`（**必填**，`0|1`）= 本次 HTTP 探测是否成功（`vpn_probe_http_go` 的 `ok` 或旧 curl 循环的 `ok`）。
- `--edge-oks`（默认 2）= `EDGE_OKS`；`--fail-threshold`（默认 2）= `SB_PATH_PROBE_FAILS`。
- 支持 `--flag value` 与 `--flag=value`；未知 flag / 缺值 / 非数字 / 负数 / 越界状态 / 缺 `--ok` → stderr + **exit 2**（无 stdout）。
- 输入全部走 flags；不读配置文件、不 exec 命令、不读写任何状态文件（纯函数 + CLI）。

### 1.2 状态转移（与旧 shell 逐分支一致）

旧 `probe_vpn` 的核心（docs/45 §2）迁入 `vpnStateTransition(cur, httpOK, edgeOKS, failThreshold)`：

| 旧 `HEALTH_STATE` | `ok` | 条件 | 新 `HEALTH_STATE` | `FAILS` | `OKS` |
| :--- | :---: | :--- | :--- | :--- | :--- |
| `up` / `unknown` / `absent` | 1 | — | `up` | 0 | 0 |
| `down` | 1 | `OKS+1 < EDGE_OKS` | `down`（保持） | 0 | `OKS+1`（=1..EDGE_OKS-1） |
| `down` | 1 | `OKS+1 >= EDGE_OKS` | `up` | 0 | `OKS+1`（保持递增值，如 2） |
| `up` / `unknown` / `absent` | 0 | `FAILS+1 < SB_PATH_PROBE_FAILS` | **原样保持**（`unknown`/`absent` 不会被误改） | `FAILS+1` | 0 |
| 任意（含 `down`） | 0 | `FAILS+1 >= SB_PATH_PROBE_FAILS` | `down` | `FAILS+1` | 0 |

即：

```text
ok=1: FAILS=0；旧 down → OKS++，OKS>=EDGE_OKS 才 up（否则仍 down）；非 down → up 且 OKS=0。
ok=0: OKS=0；FAILS++；FAILS>=threshold 才 down（否则 HEALTH_STATE 保持原值）。
```

- **恢复迟滞**：`EDGE_OKS=2`（默认）时 down 后第一次成功 `OKS=1` 仍 down；第二次成功 `OKS=2` → up，`OKS` 保持 2；
  之后 up 状态再成功才 `OKS=0`（与旧 shell `[ "$OKS" -ge "$EDGE_OKS" ] && HEALTH_STATE=up` 之后不复位 OKS 一致）。
- **up/down 抖动**：`up + fail` → 只 `FAILS=1` 仍 up；`up + fail ×2` → down；失败后成功（未到阈值）→ `FAILS=0` 仍 up；
  down 后成功→失败→成功：`OKS` 会从 1 开始重新累计（`ok=0` 清 `OKS=0`）。
- **unknown→up/down**：启动默认 `unknown`；成功→up；失败未达阈值保持 `unknown`；FAILS 达阈值→down。
- **absent 保留**：`absent` 失败未达阈值保持 `absent`（只 `FAILS++`、`OKS=0`）；成功→up；达阈值→down。
- **阈值不夹紧**：与旧 shell `-ge` 一致；`EDGE_OKS=0` 时 down 后首次成功即 up；`fail-threshold=0` 时首次失败即 down
  （真实配置由 `read_cfg` 保证 `SB_PATH_PROBE_FAILS>=1`，`EDGE_OKS` 默认 2）。

### 1.3 `route-only` / `absent` 为什么不在 Go 里

- `absent`：`probe_vpn` 在 `VIF` 为空 / `nl_iface_up` 失败 / uid 路由不经 VIF 时**早退**，且三分支对 `FAILS`/`OKS` 的处理不同
  （iface down 保留计数；路由不对清 0）；这些检查依赖 shell 的 `nl_iface_up`、`ip route get` 与 `SB_UID`，留在 shell。
- `route-only` 不是 `HEALTH_STATE`：`SB_PATH_PROBE!=1` 与 `no curl` 两个分支直接把 `HEALTH_STATE=up`、`HEALTH_WHY="route-only"` /
  `"no curl, route-only"` 并 `FAILS=OKS=0` 后 `return 0`，**在调用 `vpnstate` 之前返回**，不会进入状态机。
- 因此 Go CLI 的 `--state` 只接受 `up|down|unknown|absent`；传 `route-only` → exit 2 → shell 回落（`route-only` 也不会被 shell 传进来）。
- Go 的 `unknown`/`absent` 保留语义已被单测（`TestVPNStateUnknownAndAbsentPreserved`）与 shell 运行时测试（§4.2）锁定。

### 1.4 stdout / 退出码

固定 3 行 KV（trailing newline；shell 用 `while IFS='=' read -r k v` 解析）：

```text
health_state=up
fails=0
oks=2
```

- 退出码：**0 = 转移完成**（`ok=1`/`ok=0` 都是有效结果，stdout 总是可解析）；**2 = 参数/数值非法**（stderr 有原因、无 stdout）；
  **1 = 写 stdout 失败**（stderr）。
- `health_state` 输出总是 `up|down|unknown|absent` 之一；`fails`/`oks` 为规范非负十进制。
- **`HEALTH_CODE` / `HEALTH_WHY` 不经过 Go**：仍由 shell 在 `probe_vpn` 里 `HEALTH_CODE=$code; HEALTH_WHY=$why` 落值，
  避免把含空格/`=` 的 `why` 在 flags/KV 间往返，保证与旧实现逐字节一致。`HEALTH_TS` / `PROBE_TS` 也仍由 shell 在函数开头取 `date +%s`。

---

## 2. `stabilityd` 集成（只改 `probe_vpn` 状态转移区）

### 2.1 `vpn_state_go` 助手

`probe_vpn` 之前新增（紧邻 `vpn_probe_http_go`）：

```sh
vpn_state_go() {
  out=$(timeout 10 "$MODDIR/bin/ah-netd" vpnstate --state "${HEALTH_STATE:-unknown}" \
    --fails "${FAILS:-0}" --oks "${OKS:-0}" --ok "$1" \
    --edge-oks "${EDGE_OKS:-2}" --fail-threshold "${SB_PATH_PROBE_FAILS:-2}" 2>/dev/null); rc=$?
  case "$rc" in 0) ;; 126|127) return 1 ;; *) return 1 ;; esac
  while IFS='=' read -r k v; do
    case "$k" in health_state) st=$v ;; fails) fails=$v ;; oks) oks=$v ;; esac
  done <<EOF
$out
EOF
  case "$st" in up|down|unknown|absent) ;; *) return 1 ;; esac
  case "$fails" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  case "$oks" in 0) ;; ''|0*|*[!0-9]*) return 1 ;; esac
  if [ "$1" = 1 ]; then
    [ "$fails" = 0 ] || return 1
    case "$st" in up|down) ;; *) return 1 ;; esac
  else
    [ "$oks" = 0 ] || return 1
    [ "$fails" -ge 1 ] 2>/dev/null || return 1
  fi
  VPN_STATE_GO_STATE=$st; VPN_STATE_GO_FAILS=$fails; VPN_STATE_GO_OKS=$oks
  return 0
}
```

- 只写临时变量 `VPN_STATE_GO_STATE/FAILS/OKS`，**不碰** `HEALTH_STATE`/`FAILS`/`OKS`/`HEALTH_CODE`/`HEALTH_WHY`/`HEALTH_TS`/`PROBE_TS`，
  不调用 `log`/`event`/`maybe_restart_proxy`（静态断言锁住）。
- KV 校验（任一不合法 → 返回 1 → 旧 shell 状态机）：
  1. `rc` 必须 0（126/127 不可执行、其他非 0、`timeout 10` 超时 124 都回落）；
  2. `health_state ∈ {up,down,unknown,absent}`；
  3. `fails`/`oks` 必须是**规范非负十进制**：拒绝空、负数、小数、非数字、前导零（避免 dash 把 `08` 当八进制）；
  4. 与旧 shell 不变量自洽：`ok=1` 必 `fails=0` 且状态为 `up|down`（成功不会停在 `unknown`/`absent`）；`ok=0` 必 `oks=0` 且 `fails>=1`。
- 输出缺任一 key（如缺 `oks`）→ 对应变量为空 → 校验失败 → 回落。
- 万一 `VPN_STATE_GO=0` 强制旧路径：`probe_vpn` 条件里的 `${VPN_STATE_GO:-1}` 不成立，不调用助手（`VPN_STATE_GO` 未设默认 1）。

### 2.2 `probe_vpn` 流程（只改状态转移段）

```text
now/PROBE_TS/HEALTH_TS
→ VIF 为空 / nl_iface_up 失败 → absent / "no <vif>"（保留 FAILS/OKS）           [shell，未改]
→ SB_PATH_CHECK=1：ip route get 1.1.1.1 uid $SB_UID → 不经 $VIF → absent，FAILS=OKS=0  [shell，未改]
→ SB_PATH_PROBE!=1 → up / route-only，FAILS=OKS=0                              [shell，未改]
→ [Go 优先] bin/ah-netd 可执行 且 VPN_PROBE_GO=1：vpn_probe_http_go
→ 否则/Go 失败：旧 curl 循环（原样）；无 curl → up / no curl, route-only        [shell，未改]
→ HEALTH_CODE=$code; HEALTH_WHY=$why                                          [shell，未改]
→ [新] got=1 且 bin 可执行 且 VPN_STATE_GO=1 且 command -v vpn_state_go：
       vpn_state_go "$ok" → HEALTH_STATE/FAILS/OKS = VPN_STATE_GO_*; return 0
       失败 → 落到下面旧 shell 状态机（原样保留）
→ 旧 shell 状态机：ok=1 FAILS=0 / down OKS++>=EDGE_OKS→up / 否则 up+OKS=0；
                   ok=0 OKS=0 FAILS++ / >=SB_PATH_PROBE_FAILS→down              [原样保留]
```

关键点：

- **只把「HTTP 探测之后的状态转移」交给 Go**。`got=1` 表示本次 HTTP 由 Go `vpnprobe` 完成；只有这时才尝试 Go 状态机。
  - `got=0`（`VPN_PROBE_GO=0`、无 ah-netd、vpnprobe 失败/坏输出 → curl 回落）→ 状态机也走旧 shell，**Go 路径 / 旧路径不混用**。
  - `VPN_STATE_GO=0` 时即使 `got=1` 也走旧 shell 状态机（强制 fallback）。
  - `got=1` 但 `vpnstate` 不可执行/非 0/坏输出 → 回落旧 shell 状态机；HTTP 结果（`ok/code/why`）仍用 Go 的，**不会重跑 curl**。
- `HEALTH_CODE/HEALTH_WHY`（来自 Go vpnprobe 或 curl）、`HEALTH_TS`/`PROBE_TS` 的赋值位置与内容**完全没动**。
- 事件/日志/restart 在主循环（`if [ "$HEALTH_STATE" != "$LAST_HEALTH" ] ... event "vpn_$HEALTH_STATE"`、`log "VPN health: ..."`、
  `maybe_restart_proxy`）未改；`net.json` 写者未改。
- `vpn_probe_http_go`（阶段 2c）未改，`VPN_PROBE_GO` 语义未改。
- 未新增 `| grep -q` 管道（`pipe_bad=0` 门禁不受影响）。

### 2.3 为什么 iface link / uid route / `SB_PATH_CHECK` 仍留 shell

按 task 的「若安全可纳入则更好；否则保留 shell，只做状态转移；不要半改」评估后选择**不动**：

1. `nl_iface_up` 是 shell 函数（netlib，依赖 `/sys/class/net` / `ip link`）；`uid route` 是 `ip route get 1.1.1.1 uid "$probe_uid" | head -1`
   的 shell 管道；`SB_UID` 规范、`SB_PATH_CHECK`/`SB_PATH_PROBE` 开关也在 shell 配置/状态里。
2. 早退分支对计数语义不同：iface down → `absent` 且**保留** `FAILS/OKS`；路由不对 → `absent` 且**清 0**；`SB_PATH_PROBE=0` → `up/route-only`
   且清 0；`no curl` → `up/no curl, route-only` 且清 0。把它们塞进 Go 需要搬运这些分支 + 所有错误文案，容易半改。
3. 既有 `test_vpnprobe.sh` 用 shell 函数 `nl_iface_up`、`ip` 桩覆盖这些检查；迁走会大改回归面，收益不抵风险。
4. 结果是清晰的边界：**Go = HTTP 结果之后的纯状态转移；shell = 探针编排/早退/落值/日志/事件**。后续若继续迁，建议整段
   「iface link + uid route + SB_PATH_CHECK + SB_PATH_PROBE + absent/route-only + 状态机」一次性入 Go，而不是再拆一半。

---

## 3. 开销 / 后续：一次探测两个 Go 子进程

- 阶段 2c 之后一次成功 VPN 探测 = `timeout 10 ah-netd vpnprobe --timeout 3s`（1 个 Go 进程）。
- 阶段 2e 之后一次成功 VPN 探测 = 上述 **+** `timeout 10 ah-netd vpnstate ...`（**再多 1 个 Go 进程 + 1 个 timeout**）；
  即 `test_vpnstate.sh` 断言的 `1 vpnprobe + 1 vpnstate = 2` 个 Go 子进程。
- `vpnstate` 是纯内存状态机：不读文件、不 exec、不联网，进程启动后只做一次 KV 输出；预期开销远小于 `vpnprobe` 的 HTTP 往返
  （默认 1–2s 量级，最坏 2×3s）。**未在真机测耗时**；Linux host 上 768 次差分调用（含进程启动）可正常完成（见 §4.3）。
- 回落路径（Go 不可用/vpnprobe 失败走 curl）**不增加**第三个进程：状态机走旧 shell。
- **后续 TODO（未做，避免本轮扩大范围）**：
  1. 合并进 `vpnprobe`：给 `vpnprobe` 增加 `--state/--fails/--oks/--edge-oks/--fail-threshold`，让一次 `ah-netd vpnprobe`
     同时输出 `ok/code/why` 与新 `health_state/fails/oks`，把每次探测的 Go 子进程从 2 个降回 1 个（需同步改
     `vpn_probe_http_go`/`probe_vpn`/测试与 `VPN_PROBE_GO` 语义；本轮保持 `vpnprobe` 行为不变）；
  2. 更远：整个 `probe_vpn`（含 iface/route/HTTP/状态机）并入常驻 Go 探针循环（需解决状态单一写者与 fallback）；
     本轮不触碰。
- 二进制大小：`vpnstate.go` 只增加 `strconv`/`strings` 等标准库（`fmt`/`os` 已被其他文件使用），无新依赖，对 `bin/ah-netd`
  体积影响可忽略（仍由 lead 重建后 `test_netd.sh` 8MB 上限检查）。

---

## 4. 测试

### 4.1 Go（本机 Windows + Go 1.27.5；`GOTOOLCHAIN=local`；Go 在 `%TEMP%\go\bin`，未改系统 PATH）

- `gofmt -l .` → 空；`go vet ./...` → rc 0；`go test -count=1 -v ./...` → **72 PASS / 0 FAIL / 3 SKIP**
  （基线 65 PASS；本轮 **+7** 个顶层测试函数；3 skip 为既有 Linux-only：`TestProcSelfOnLinux`、
  `TestRunReconcileTimeoutKillsChild`、`TestRunReconcileCanceled`）。
- 新增 `src/ahnetd/vpnstate_test.go` 7 个测试函数：
  - `TestParseVPNStateArgs`：默认值（unknown/0/0/2/2、`--ok` 必填）、全部 flags、`=` 形式、四种合法状态、阈值 0；
    坏参（缺 `--ok`、`--ok 2/true/空`、`--state route-only/bogus/UP`、负数/小数/空/非数字、未知 flag、缺值、位置参数等 26 组）。
  - `TestVPNStateTransitionMatrix`：25 项矩阵 —— unknown→up/down、up/down 抖动、down 恢复迟滞（OKS=1→2）、
    恢复后 OKS 保持/清 0、EDGE_OKS=1/2/3/0、FAILS 阈值 1/2/3/0、absent 保留/成功/达阈值、absent+ok 清残留 OKS、down+失败累计等。
  - `TestVPNStateFlappingAndRecoverySequence`：13 步抖动序列（up→fail→ok→fail×2→down→fail→ok→fail→ok→ok→up→ok→fail×2→down）。
  - `TestVPNStateUnknownAndAbsentPreserved`：unknown/absent 未达阈值保留、达阈值 down、成功→up；absent 成功清残留 OKS。
  - `TestVPNStateMatchesOldShellSemantics`：旧 shell 状态机逐行直译 `shellTransitionRef`，对 4 状态 × FAILS 0..4 × OKS 0..4 ×
    EDGE_OKS {0,1,2,3} × threshold {0,1,2,3} × ok {false,true} = **3200 组**穷举一致。
  - `TestVPNStateInvariants`：独立不变量（ok 清 FAILS；down+ok 递增 OKS 且按阈值；非 down+ok 必 up/OKS=0；fail 清 OKS、FAILS+1、
    达阈值必 down、未达阈值保持非 down 原状态）穷举 4 状态 × 3 计数 × 3×3 阈值。
  - `TestRunVPNStateCLI`：13 组精确 stdout（含默认值、down+ok 迟滞、未知/absent 保留、阈值 1/3、`--flag=value`），
    全部 exit 0；15 组坏参 → exit 2 且无 stdout。
- 直接 host 二进制冒烟：`ah-netd --help` 列出 `vpnstate`；`vpnstate --state down --fails 0 --oks 1 --ok 1 --edge-oks 2 --fail-threshold 2`
  → `health_state=up / fails=0 / oks=2` rc0；`--state route-only --ok 1` → rc2。

### 4.2 Shell（Windows MSYS `sh` 与 WSL Ubuntu `dash` 都跑）

| 测试 | Windows MSYS `sh` | WSL Ubuntu `dash` | 备注 |
| :--- | :---: | :---: | :--- |
| `sh -n tools/stabilityd.sh` / `tests/test_vpnstate.sh` / `tests/test_vpnprobe.sh` / `tests/test_stability_logic.sh` / `tests/test_netd.sh` | rc0 | rc0 | |
| `tests/test_vpnstate.sh`（新） | **200/0** | **200/0** | 静态契约 + fake ah-netd/curl + 状态机各分支 + 坏输出回落 + absent/route-only |
| `tests/test_vpnprobe.sh`（仅 2 处断言改 `vpnprobe_calls`） | **118/0**（原 118） | **118/0** | 行为/其他断言未变；成功探测总 Go 调用 = 2（1 vpnprobe + 1 vpnstate） |
| `tests/test_stability_logic.sh`（默认：旧 shell fallback） | **88/0**（原 57 + 新 31） | **88/0** | 只 eval `probe_vpn`，不 eval `vpn_state_go` → `command -v` 守卫走旧状态机；`VPN_MOD_CALLS=0` |
| `tests/test_stability_logic.sh` + `AH_VPNSTATE_REAL_BIN=<host ah-netd>` | **119/0**（Windows host exe） | **119/0**（linux/amd64 host） | 同一套 28 条断言走真实 Go 状态机；`vpnstate` 调用 **18** 次，首/第 10 次参数精确断言 |
| `tests/test_netd.sh` | **155/0**（原 148；+7） | **161/0**（docs/50 基线 154；+7） | +2 文件清单 +5 vpnstate 断言；WSL 多 6 条为既有 readelf/sleep 用例 |
| 真实 host binary 差分（临时脚本，WSL dash） | — | **768 组 / 0 差异** | 4 状态 × FAILS 0..3 × OKS 0..3 × EDGE_OKS 1..3 × threshold 1..2 × ok 0..1；真实 linux/amd64 `ah-netd vpnstate` vs 旧 shell 公式 |

`tests/test_vpnstate.sh` 覆盖要点：

- **静态**：vpnstate.go（6 个 flags、`vpnStateTransition`、4 个状态常量、3 行 KV、`runVPNStateCLI`、默认阈值 2/2、纯函数无 `os/exec`/`net/http`/`iptables`/第三方库）、
  vpnstate_test.go 7 个测试名与关键边界字面量、main.go（`case "vpnstate":`、`runVPNStateCLI`、usage 行 `vpnprobe|vpnstate|pathprobe|vipprobe|stop` 且保留 `pathprobe|vipprobe|stop` 子串、usage 说明）、
  `vpn_state_go`（命令/参数/timeout 10/126|127/KV 解析/枚举校验/只写 `VPN_STATE_GO_*`/不碰 HEALTH_*/事件/日志/restart）、
  `probe_vpn`（`vpn_state_go "$ok"`、`VPN_STATE_GO:-1`、`command -v` 守卫、`[ "$got" = 1 ]`、Go 结果落值、`vpn_probe_http_go` 保持、
  CODE/WHY/TS 仍 shell、旧状态机 4 行仍在、iface/route/absent/route-only/no curl 早退仍在、无 `| grep -q`）。
- **Go 路径**：`1 vpnprobe + 1 vpnstate = 2` 个 Go 子进程、顺序与完整参数逐字断言（`--state down --fails 0 --oks 1 --ok 1 --edge-oks 2 --fail-threshold 2`）；
  `manual` 模式证明 shell 原样落值 Go 输出（不重算；含 ok=0 时 `absent` 被保留）；FAILS/OKS 原样传入；`PROBE_TS`/`HEALTH_TS` 由 shell 更新。
- **状态机各分支（fake auto 与 Go 同语义）**：unknown→up/down、up/down 抖动、down 恢复 `EDGE_OKS=2`、`EDGE_OKS=3`（OKS 1/2/3）、`EDGE_OKS=1`、
  `SB_PATH_PROBE_FAILS=1`、absent 保留/成功/down、up+ok 清 FAILS/OKS、down+ok 序列；全程 curl 0 次。
- **坏输出/失败回落（25 组）**：ok=1 16 种（`garbage`/`empty`/`badstate`/`badfails`/`badoks`/`leadingzero`/`leadingzerooks`/`missingfails`/`missingoks`/`missingstate`/
  `ok1nonzero`/`ok1absent`/`err`/`exec1`/`exec126`/`exec127`）+ ok=0 9 种（`garbage`/`badstate`/`badoks`/`missingfails`/`ok0oksnonzero`/`ok0fails0`/`err`/`exec126`/`exec127`），
  全部回落旧 shell 状态机并得到旧语义；`vpnstate` 只尝试 1 次、不回落 curl（`curl_calls=0`）。
- **fallback 开关**：`VPN_STATE_GO=0`（不调 vpnstate、旧状态机完整序列 down/ok 迟滞/失败）；`VPN_STATE_GO` 未设 → 默认 1（Go 生效）；
  `VPN_PROBE_GO=0`（curl + 旧状态机，0 Go 调用、不混用）；vpnprobe `err`/`bad` → curl + 旧状态机（vpnstate 0 次）；无 ah-netd → curl + 旧状态机。
- **absent / route-only 保留**：VIF down（保留 FAILS/OKS）、VIF 空、路由不经 VIF（FAILS/OKS 清 0 + 路由用 SB_UID=1017）、
  路由正确继续 Go、`SB_PATH_CHECK=0` 跳过路由仍 Go、`SB_PATH_PROBE=0` → `up||route-only|0|0`（不调 Go）、
  `no curl, route-only`（PATH 去掉 curl，`VPN_PROBE_GO=0`）→ `up||no curl, route-only|0|0`；以上早退均不调用 HTTP 探测/Go 状态机。

`tests/test_stability_logic.sh` 新增：

- 顶部 eval `probe_vpn`；第 5 节：只 eval `probe_vpn`（helper 未 eval）→ 断言 `vpn_state_go` 未定义 + 旧 shell 状态机 28 条用例
  （unknown/up/down 抖动、EDGE_OKS=2/3、threshold=1、absent 保留、iface/route/route-only 早退等），以及 `VPN_MOD_CALLS`/`VPN_MOD_ALL` 为 0；
- 第 6 节（可选，环境变量 `AH_VPNSTATE_REAL_BIN` 指向 host `ah-netd`）：把同一套 28 条用例再跑一遍真实 Go 状态机，
  并用日志包装累计确认 `vpnstate` 调用 18 次、首/第 10 次参数精确匹配；未设环境变量时完全跳过（设备/CI 不依赖 Go）。
- 第 1–4 节（dns_answer_ok / probe_path / cell CPU / VIP）保持只 eval 旧函数 → 继续覆盖各自 old fallback；全文件 57 → 88（默认）/119（真实 Go）。

`tests/test_vpnprobe.sh`：经 lead 同意仅改两处 `go_calls` 断言（L189/L268 附近）→ `vpnprobe_calls`（awk 按首字段 `vpnprobe` 计数）；
新增注释说明一次成功探测另有 1 次 `vpnstate` 调用；**未改**任何行为断言/其它断言；结果 118/0（与改前一致）。`go_calls` 仍保留但不再用于那两处；
`test_vpnstate.sh` 单独断言总 Go 调用为 2。

### 4.3 对齐证据（未真机）

- 在仓库外 `%TEMP%\ah_vpnstate_host\` 用当前源码构建 host 二进制：Windows/amd64（`ah-netd.exe`，9.4MB 未 strip）与 Linux/amd64
  （`ah-netd-linux`，10.3MB 未 strip）；未改 `bin/ah-netd`、未入库。
- 同一份 `tests/test_stability_logic.sh` 默认（旧 shell fallback）与 `AH_VPNSTATE_REAL_BIN=...`（真实 Go 状态机）在
  Windows MSYS sh（9.4MB exe 经 wrapper 执行）与 WSL Ubuntu dash（linux/amd64 ELF）均通过；旧/新两套用例逐条一致（119/0）。
- WSL 临时差分脚本：768 组输入直接调用真实 `ah-netd-linux vpnstate` 与旧 shell 公式逐字节对比 → 0 差异。
- WSL 还复跑 `test_vpnstate.sh` 200/0、`test_vpnprobe.sh` 118/0、`test_netd.sh` 161/0。
- **未做**：未真机运行；未跑全量 `tests/run.sh`；未跑 `smoke`（按要求）。

---

## 5. 变更文件

- `src/ahnetd/vpnstate.go`（新，~280 行）：`vpnState` / `vpnStateTransition`（纯函数，4 状态 + 阈值规则）、flags 解析（`--state/--fails/--oks/--ok/--edge-oks/--fail-threshold`）、
  3 行 KV 格式化、`runVPNStateCLI`（exit 0/1/2）；只标准库，无 exec/IO 状态。
- `src/ahnetd/vpnstate_test.go`（新，~385 行）：7 个测试函数（见 §4.1）。
- `src/ahnetd/main.go`：`realMain` 加 `case "vpnstate": return runVPNStateCLI(args[1:])`；usage 行加 `vpnstate`（放在 `vpnprobe` 之后、`pathprobe` 之前，
  保留 `pathprobe|vipprobe|stop` 子串）+ 一行说明。
- `tools/stabilityd.sh`：仅 `probe_vpn` 区域 —— 更新头部注释、新增 `vpn_state_go`、`probe_vpn` 在 `HEALTH_CODE/WHY` 之后加 Go 状态机优先 + 旧状态机 fallback；
  旧状态机、iface/route/absent/route-only/no-curl 早退、`vpn_probe_http_go`、主循环均未改。
- `tests/test_vpnstate.sh`（新）：静态 + fake 运行时，200 条断言。
- `tests/test_stability_logic.sh`：顶部 eval `probe_vpn`；新增第 5 节旧 shell fallback 状态机 + 第 6 节可选真实 host Go 对齐（+31 默认 / +31 Go）。
- `tests/test_vpnprobe.sh`：仅两处 `go_calls` → `vpnprobe_calls`（+ 辅助函数/注释），经 lead 同意。
- `tests/test_netd.sh`：+2 文件清单（vpnstate.go / vpnstate_test.go）、SRC 加 vpnstate.go、+5 子命令/KV/usage 断言、GOCODE 加 vpnstate.go（验证无内核策略词）。
- `docs/55-vpnstate-go.md`（本文）。

未改：`module.prop` / 版本号 / `bin/ah-netd` / README / docs 索引 / HANDOFF / manifest / service / webroot / webui / clients / netctl / diy /
dhcpdns / dns-rtt / dns-report / dnswatch / `vpnprobe.go` / `pathprobe.go` / `vipprobe.go` / 主循环 / `net.json` schema；未 commit、未 SSH 设备、未跑全量。

---

## 6. 真机验证建议（lead）

1. `sh tools/build-netd.sh` 重建并部署 `bin/ah-netd`；`ah-netd --help` 应出现 `vpnstate`（usage 行 `...vpnprobe|vpnstate|pathprobe|vipprobe|stop`）。
2. 裸跑状态机（不依赖网络/设备状态）：
   ```sh
   ah-netd vpnstate --state down --fails 0 --oks 1 --ok 1 --edge-oks 2 --fail-threshold 2; echo rc=$?
   # 期望 health_state=up / fails=0 / oks=2；rc=0
   ah-netd vpnstate --state absent --fails 0 --oks 0 --ok 0; echo rc=$?
   # 期望 health_state=absent / fails=1 / oks=0；rc=0
   ah-netd vpnstate --state up --ok 0; echo rc=$?           # 期望 health_state=up/fails=1/oks=0；rc=0
   ah-netd vpnstate --state route-only --ok 1; echo rc=$?   # 期望 stderr + rc=2
   ```
3. 重启 stabilityd，观察 `VPN health:` 日志、`net.json` 的 `vpn/vpn_code/vpn_why/vpn_fails`：与旧版 2-strike / EDGE_OKS=2 的行为一致；
   正常 up 时 `vpn_fails=0`，假死 2 次失败后 `vpn=down`，恢复需连续 2 次成功（期间日志里 `VPN health: down → up` 的时机同旧版）。
   同时确认无 `vpnstate:` stderr 噪音（shell `2>/dev/null` 丢弃）。
4. 耗时观测：`time` 对比一次 `probe_vpn` 的耗时（成功时多 1 个 `vpnstate` 进程，预期 ms 级，相对 `vpnprobe` 的 HTTP 往返可忽略）；
   若真机异常慢/频繁超时，可临时 `VPN_STATE_GO=0` 回旧状态机定位。
5. 回落演练：
   - `VPN_STATE_GO=0`（stabilityd 环境/config）→ 旧 shell 状态机，行为同旧版；日志/状态不变；
   - 把 `bin/ah-netd` 换成不认 `vpnstate` 的旧二进制（exit 2）→ `vpn_state_go` 失败 → 自动回落旧 shell 状态机；`vpnprobe` 仍可正常；
   - 删/改名 `bin/ah-netd` → 旧 curl + 旧状态机（与 1.92 前一致）。
6. 真故障对照：断开 VPN / 制造假死：`vpn_fails` 2 次后 down、fail-open 延迟与旧版一致；恢复连续 2 次成功才 up（`EDGE_OKS=2`）；
   切换过程不出现 `vpnstate:` 报错、`curl` 不重复调用（Go 成功时 `test_vpnstate` 已断言 curl 0 次）。
7. CI/回归：`go test ./...`、`sh tests/test_vpnstate.sh`、`sh tests/test_vpnprobe.sh`、`sh tests/test_stability_logic.sh`、
   `sh tests/test_netd.sh`；有 WSL/Linux 时复跑（本轮 WSL 已跑上述 4 个 + 真实 Linux host 对齐）。全量 `sh tests/run.sh` 由 lead 集成后跑。

---

## 7. 风险 / 未做（诚实清单）

1. **真机未验证（未 SSH）**：`bin/ah-netd` 未重建/未部署；Android 上两个 Go 子进程的实际耗时/内存、toybox 环境未测。逻辑与 Unix shell
   已在 Windows MSYS sh + WSL dash + 真实 linux/amd64 host binary 上对齐（含 768 组差分）。可随时 `VPN_STATE_GO=0` 回旧路径。
2. **一次探测两个 Go 子进程**（见 §3）：比 1.93 多 1 次 `ah-netd vpnstate` + `timeout` fork；纯状态机预期开销很小但**未在设备上测**。
   这是本轮的设计取舍（独立子命令可单独测试/回退，不必改 `vpnprobe` 行为）；后续可合并进 `vpnprobe` 或常驻 Go 探针循环（TODO，未做）。
3. **Go/旧路径不混用**：只有 HTTP 由 Go 完成（`got=1`）时才使用 Go 状态机；`VPN_PROBE_GO=0` 或 vpnprobe 回落到 curl 时，状态机也走旧 shell
   （`VPN_STATE_GO=1` 不会单独对 curl 结果用 Go 状态机）。这保证回退是整段旧路径、没有半 Go 半 shell；若未来想让 curl + Go 状态机混用，
   需要另行评估（当前无此需求）。
4. **iface link / uid route / `SB_PATH_CHECK` / `SB_PATH_PROBE` / absent / route-only / no-curl 仍留 shell**（见 §2.3）：本轮只迁「HTTP 之后的状态转移」，
   不是整个探针状态机。若真机发现这些路径的问题，仍按旧代码行为；后续整段迁移可再议。
5. **helper 校验是额外契约**：Go 输出必须满足 §2.1 的 4 条（枚举、规范非负十进制、ok=1⇒fails=0/up|down、ok=0⇒oks=0/fails≥1）。
   不符合（含未来 Go 新增状态/计数语义）会静默回落旧 shell（保证安全），但若 Go 逻辑本身回归，可能表现为「悄悄走旧路径」而不是报错；
   真机/测试需留意（`test_vpnstate.sh` 静态 + fake + 真实 Go 对齐已覆盖当前契约）。新状态词（如未来要保留 `route-only` 作为状态）需同步 shell 校验与文档。
6. **`test_vpnprobe.sh` 的修改**：仅在 lead 同意下把两处 `go_calls` 断言改为 `vpnprobe_calls`（成功探测现有 2 个 Go 子进程，原断言 1 必失败），
   未改其它断言与行为；118/0 与改前一致。如果回退本任务，需同时恢复这两处断言。
7. **阈值输入**：`EDGE_OKS` 若被环境/config 设为非数字/负数，旧 shell 的 `[ "$OKS" -ge "$EDGE_OKS" ]` 会报错视为 false；新路径 Go 会 exit 2 →
   回落旧 shell，最终行为同旧（无回归）。`SB_PATH_PROBE_FAILS` 由 `read_cfg` 规范为 >=1；Go 接受 0（按旧 `-ge 0` 语义）。
8. **`HEALTH_CODE`/`HEALTH_WHY` 不经 Go**：`vpnstate` 只输出状态三元组；code/why 仍由 shell 赋值以保证含空格/`=` 的 why 逐字节不变。
   若期望「整个 probe_vpn 输出都来自 Go」，这是后续合并 `vpnprobe` 时的范围。
9. **`bin/ah-netd` 未构建、体积未量**：本轮没有新第三方依赖，预计体积仅小幅变化（`strconv`/`strings` 已在其他文件使用）；由 lead 构建后
   `test_netd.sh` 的 8MB 上限验证。
10. **未跑全量**（按要求）；未跑 `smoke`/`manifest`；未改 docs/README、README*、HANDOFF、module.prop、manifest、service、webroot/webui。
    其他并行任务（witness/cache-webui 等）在本共享工作树里的改动与本任务无关，未触碰。
11. **`test_stability_logic.sh` 的可选真实 Go 段**依赖 `AH_VPNSTATE_REAL_BIN` 与 GNU timeout；默认（设备/CI）不触发、不依赖 Go。
    Windows 上复用 Git 的 GNU timeout 临时 shim；若宿主机既无 Go 二进制也无 GNU timeout，会打印一条 `t_ok` 跳过，不影响旧 fallback 断言。
12. **`test_vpnstate.sh` 的无 curl 用例**通过把 PATH 收窄为只有 `date` 桩（且 `SB_PATH_CHECK=0`）模拟 `command -v curl` 失败；
    这对 shell 环境有一定假设（MSYS/dash 已过）；设备上 toybox 有 curl 时不走该分支，静态断言仍覆盖 `no curl, route-only` 文案。
13. **临时变量未加入 `read_cfg` 的 local 影子列表**：`VPN_STATE_GO_STATE/FAILS/OKS` 与既有 `VPN_HTTP_*`/`PATH_GO_*`/`VIP_GO_*` 一样
    未列入 `read_cfg`；当前 config schema 无同名键（若未来新增同名键，source 配置会覆盖临时结果——但只在 helper 返回后立刻使用，风险极低）。
    `VPN_STATE_GO` 开关与 `VPN_PROBE_GO`/`PATH_PROBE_GO` 同模式，可来自 stabilityd 环境或 config.conf，不在 config schema 中强制校验。

---

## 8. lead 集成后记（1.94）

（由 lead 在集成真机验证后补：`bin/ah-netd` 新大小、裸跑 `vpnstate` 输出/耗时、stabilityd 日志 `VPN health` 与 `vpn_fails` 观察、
`VPN_STATE_GO=0` 演练、旧版二进制回落、全量测试结果。）
