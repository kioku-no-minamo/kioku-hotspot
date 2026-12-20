# 63. Go 阶段 3a：热点条件决策/防抖/关闭动作入 Go（ah-netd hotpolicy）（2026-12-20）

> [← 返回文档索引](README.md) · [← 62 probe-fail 演练](62-probe-fail-drill.md) · [← 60 dnsstate](60-dnsstate-go.md) · [← 55 vpnstate](55-vpnstate-go.md)
>
> 目标版本 **1.98**（阶段 3a，daemon 决策首块）。`module.prop` / 版本号 / README / docs 索引 / `bin/ah-netd` / manifest 由 lead 集成时更新；本轮只改
> `src/ahnetd/hotpolicy.go`（新）、`src/ahnetd/hotpolicy_test.go`（新）、`src/ahnetd/main.go`（仅子命令/usage）、
> `daemon.sh`（仅新增 `hotpolicy_go` helper + 替换主循环「纯决策」段；旧块原文保留）、
> `tests/test_hotpolicy.sh`（新）、`tests/test_netd.sh`（文件清单/子命令/usage）和本文；
> **未 SSH 设备、未 commit、未改版本、未重建 `bin/ah-netd`、未跑全量**。条件采集、动作执行、日志/事件/状态、force/airplane/suspend/idle 均未改。
>
> 背景：`daemon.sh` 每轮先跑 `check_charging` / `check_temp` / `check_location` 得到 `ok/reason`，随后有一段**纯决策**：
> `fail_count` 自增/清零 → `should_close`（temp 立即，其它看 `CLOSE_CONFIRM`）→ 按 `ok`/`is_hotspot_on`/`[ -f "$OWNED" ]`/`should_close`
> 选出 `enable|disable|keep-ours|keep-manual|debounce|skip-manual|idle-off`。本轮把这套纯决策做成 `ah-netd hotpolicy`
> （`daemon.sh` Go 优先 + 旧 shell 块原样回落），为阶段 3（daemon 主循环入 Go）打第一块基础。

---

## 0. 总览

| 项 | 结果 / 设计 | 证据 |
| :--- | :--- | :--- |
| **Go 阶段 3a：热点条件纯决策** | 新 `ah-netd hotpolicy --ok 0\|1 [--reason R] --fail-count N --close-confirm N --hotspot-on 0\|1 --owned 0\|1`：纯函数 `decideHotPolicy` 逐分支对齐旧 shell；stdout 固定 **4 行 KV**（`new_fail_count=` / `should_close=` / `action=` / `reason=`）；exit 0 决策 / 2 参数错 / 1 写失败 | 新增 **9** 个 Go 测试函数；全包 **105 PASS / 0 FAIL / 4 SKIP**（Windows 本机 Go 1.27.5；4 skip 为既有 Linux-only）；`gofmt` / `go vet` 通过；旧 shell 直译差分 **2352 组 / 0 差异**；独立不变量矩阵 1200 组 |
| **`daemon.sh` Go 优先 + 原样回落** | 新增 `hotpolicy_go`：`timeout 10 "${MODDIR:-}/bin/ah-netd" hotpolicy ...`，严格校验 rc / 4 行 KV / 7 动作枚举 / 规范数字 / reason 回显 / `new_fail_count` / `should_close` / `action` 与输入自洽；只写 `HOTPOLICY_GO_NEW_FAIL_COUNT` / `HOTPOLICY_GO_SHOULD_CLOSE` / `HOTPOLICY_GO_ACTION`。`HOTPOLICY_GO=1` 默认；`=0` / 无 bin / helper 缺失 / 126\|127 / 其它非 0 / 坏 KV → 下方**原文保留**的旧 shell 决策块。Go 成功时仍由 daemon 执行原 `enable_hotspot` / `disable_hotspot` / `log_group`（文案逐字一致） | 新 `tests/test_hotpolicy.sh` 默认 **430/0**，真实 Linux host binary **494/0**（WSL dash）；抽取决策段 + helper 的 harness 跑 20 分支 × Go/旧两条路径、坏输出/坏 rc/门卫/helper 参数校验 |
| **行为不变** | `fail_count` 自增在 `should_close` 之前；`temp` 不看 `CLOSE_CONFIRM`；`ok=1` → `fail_count=0`、`should_close=0`；debounce 日志 `($fail_count/${CLOSE_CONFIRM}, $reason)` 保持；`check_charg*/check_temp/check_location`、`ensure_wifi_on`、`enable_hotspot`/`disable_hotspot`、force/airplane/suspend、idle 自动关闭、日志/事件/状态全部不动；无新增 `grep -q` 管道 | `test_netd.sh` 191→**212/0**；相关 usage 测试 `test_dnsstate` 430/0、`test_wakewait` 175/0、`test_vpnstate` 200/0、`test_pathvip_probe` 278/0；`test_ownership` 69/0、`test_log_archive` 141/0、`test_soak` 44/0、`test_supervisor` 19/0（WSL dash） |
| **未做 / 待真机** | 未构建/部署 `bin/ah-netd`（lead 做）、未真机跑、未跑全量；真机条件→动作/防抖/降温/手动热点/回落演练由 lead 验证（§6） | 本轮约束：不 SSH、不改版本、不 commit、不跑全量 |

---

## 1. `ah-netd hotpolicy` 设计与契约

### 1.1 用法与输入

```sh
ah-netd hotpolicy --ok 0|1 [--reason R] --fail-count N --close-confirm N \
                  --hotspot-on 0|1 --owned 0|1
```

| flag | 默认 | 对应旧 shell | 说明 |
| :--- | :--- | :--- | :--- |
| `--ok 0\|1` | **必填** | `ok`（`check_charging`/`check_temp`/`check_location` 汇总） | 1 = 条件全部满足；0 = 至少一项不满足 |
| `--reason R` | `""` | `reason` | 空串（ok=1 的旧默认）或安全标识符：字母开头，后接字母/数字/`_`/`-`/`.`，≤32 字符。旧值 `charge`/`temp`/`geo` 均合法；其它非 `temp` 值一律按 `CLOSE_CONFIRM` 判阈 |
| `--fail-count N` | `0` | `fail_count` | 当前连续失败轮数（非负整数；阈值不夹紧） |
| `--close-confirm N` | `2` | `CLOSE_CONFIRM` | 连续失败关闭阈值（对齐 `: "${CLOSE_CONFIRM:=2}"`；0/1 也接受） |
| `--hotspot-on 0\|1` | `0` | `is_hotspot_on` | 本轮热点是否在开 |
| `--owned 0\|1` | `0` | `[ -f "$OWNED" ]` | 热点是否由本脚本开启（仅热点开着时有意义） |

- 支持 `--flag value` 与 `--flag=value`；未知 flag / 缺值 / 非数字 / 负数 / `0|1` 越界 / 空 `--ok` / 非法 reason / 缺 `--ok` → stderr + **exit 2**（无 stdout）→ daemon 回落旧块。
- 输入全部走 flags；**不读配置文件、不 exec 命令、不读写任何状态文件**（`is_hotspot_on` 与 `OWNED` 由 shell 读取后作为布尔传入）；纯函数只标准库。
- 只有 `--ok` 必填；其余有默认值（与旧 shell 初始值对齐）。`daemon.sh` 每次调用都显式传全部 6 个值，不依赖默认。

### 1.2 状态表（与旧 shell 逐分支一致）

旧 `daemon.sh` 纯决策段（docs/63 落地后仍在 `if [ "$_hp_go" = "0" ]` 中**原文保留**）：

```sh
if [ "$ok" = "1" ]; then fail_count=0; else fail_count=$((fail_count + 1)); fi
should_close=0
if [ "$ok" = "0" ]; then
  case "$reason" in
    temp) should_close=1 ;;
    *)    [ "$fail_count" -ge "$CLOSE_CONFIRM" ] && should_close=1 ;;
  esac
fi
# ok=1: on ? (owned ? keep-ours : keep-manual) : enable
# ok=0: on ? (owned ? (should_close ? disable : debounce) : skip-manual) : idle-off
```

`decideHotPolicy(hotPolicyState)` 与旧逻辑一一对应：

| 输入 / 条件 | `new_fail_count` | `should_close` | `action` | 旧分支 / 日志 |
| :--- | :--- | :---: | :--- | :--- |
| `ok=1`，热点 off | `0` | `0` | `enable` | `enable_hotspot`（旧代码不看 owned） |
| `ok=1`，热点 on，owned | `0` | `0` | `keep-ours` | `log_group act "keep-ours" "· conditions met, hotspot kept (opened by this script)"` |
| `ok=1`，热点 on，manual | `0` | `0` | `keep-manual` | `log_group act "keep-manual" "· conditions met, hotspot was opened manually, leaving it alone"` |
| `ok=0`，`reason=temp`（任意阈值/旧计数） | 旧+1 | **`1`** | 热点 on+owned → `disable`；on+manual → `skip-manual`；off → `idle-off` | `temp` 不看 `CLOSE_CONFIRM`；manual/off 也不关闭 |
| `ok=0`，非 temp，`新 fail_count < CLOSE_CONFIRM`，on+owned | 旧+1 | `0` | `debounce` | `log_group act "debounce" "· conditions not met yet ($fail_count/${CLOSE_CONFIRM}, $reason), hotspot kept, waiting for next round"`（N 是**自增后**值） |
| `ok=0`，非 temp，`新 fail_count >= CLOSE_CONFIRM`，on+owned | 旧+1 | `1` | `disable` | `disable_hotspot` |
| `ok=0`，热点 on，manual（任意 should_close） | 旧+1 | 按 `temp`/阈值计算 | `skip-manual` | `log_group act "skip-manual" "· conditions not met, but hotspot was opened manually, not closing it"` |
| `ok=0`，热点 off（任意 owned/should_close） | 旧+1 | 按 `temp`/阈值计算 | `idle-off` | `log_group act "idle-off" "· conditions not met, hotspot stays off"` |

**边界 / quirk（都与旧 shell 逐字节一致，Go 单测 + shell harness 锁定）：**

- **自增顺序**：`fail_count` 在 `should_close` 之前自增；debounce 日志里的 `N` 是自增后的值（首败默认 2 → `1/2`）。
- **`temp` 不看阈值**：`reason=temp` 时即使 `fail_count=1 < CLOSE_CONFIRM=99` 也 `should_close=1`；但动作仍按热点 off/manual/owned 分流（manual 仍 `skip-manual`、off 仍 `idle-off`）。
- **阈值不夹紧**：`CLOSE_CONFIRM=0` 或 `1` 时首败（非 temp）即 `should_close=1`；`fail_count` 超阈值仍继续自增并保持 `should_close=1`。
- **`ok=1` 恒重置**：无论旧 `fail_count` 多大、`reason` 传什么（包括 `temp`），都 `new_fail_count=0`、`should_close=0`；`ok=1` 时 reason 不影响决策。
- **`owned` 仅在热点 on 时有意义**：热点 off 时 `owned=1` 仍 `enable`（ok=1）或 `idle-off`（ok=0）；manual（on+owned=0）时 `should_close` 仍照算（temp/阈值），只是动作为 `skip-manual`。
- **未知 reason**：`wifi` 等非 `temp` 安全 token 走 `CLOSE_CONFIRM` 阈值；非法字符（空格/`=`/换行/`;`/非 ASCII/过长/非字母开头）→ Go exit 2 → daemon 整体回落旧块（旧块接受任意字符串）。
- **`fail_count` 旧值**：只有 `ok=0` 时旧+1；旧值来自 daemon 循环变量（启动 0；airplane/force 早退会清零，idle 挂起不清）。Go 不持久化状态，完全由输入决定。

### 1.3 stdout / 退出码

固定 **4 行 KV**（trailing newline；shell 用 `IFS= read -r line` + `k=${line%%=*}` / `v=${line#*=}` 解析；顺序固定）：

```text
new_fail_count=1
should_close=0
action=debounce
reason=charge
```

- `new_fail_count` 为规范非负十进制（`0` 或非前导零）；`should_close` 为 `0|1`；`action` 为 7 枚举之一；`reason` 原样回显输入（空串时输出 `reason=`）。
- 退出码：**0 = 决策完成**（stdout 总是可解析）；**2 = 参数/数值非法**（stderr 有原因、无 stdout）；**1 = 写 stdout 失败**（stderr）。
- `reason=` 行「可带」：Go 总是输出；helper 容忍缺省（前向兼容），若存在则必须等于输入 reason。未知 KV key 容忍；重复 key / 空 key / 无 `=` 行 / 缺必需 key / 空行均判坏 KV。

### 1.4 为什么这些留在 shell（不半改）

- **条件采集**：`check_charging` / `check_temp` / `check_location` 要读内核节点、温度、定位与网络状态；`ensure_wifi_on` 还会开 Wi-Fi 射频。它们继续在 Go 调用之前按原顺序执行，结论只体现为 `ok/reason`。
- **状态读取**：`is_hotspot_on`（`ap_iface` + `dumpsys tethering` 兜底）与 `[ -f "$OWNED" ]` 由 daemon 读取成 0/1 传入 Go。
- **动作执行**：`enable_hotspot` / `disable_hotspot` 会跑 tether 命令、等待热点状态、写 `OWNED`/日志/事件/状态；Go 只返回动作名，仍由 daemon 执行。
- **日志/事件/状态**：`log_group act <key> "<message>"` 的 key、文案、去重逻辑与 `write_daemon_state` 保持；Go 不写日志、不发事件、不碰 `state.sh`/`daemon.json`。
- **force / airplane / suspend / idle**：这些早退/后续块的位置和逻辑全部未动；Go 决策只替换 `ok/reason` 之后、idle 自动关闭之前的那段纯判定。
- **`enable`/`disable` 动作日志**：与旧代码相同，函数内部自己记录；Go 决策段不额外加日志。

---

## 2. `daemon.sh` 集成（只改纯决策段）

### 2.1 `hotpolicy_go` 助手

位于 `airplane_guard` 之后、`# ---------------- 主循环 ----------------` 之前。参数为 `ok reason fail_count close_confirm hotspot_on owned`：

1. **输入预校验**：`ok/on/owned ∈ {0,1}`；`fail_count`/`close_confirm` 必须是规范非负十进制（`0` 或 `[1-9][0-9]*`，拒绝空、负数、前导零、小数、字母）。否则直接返回 1（旧块兜底；旧块对坏 `CLOSE_CONFIRM` 的 `[ ... ]` 报错行为原样保留）。
2. `out=$(timeout 10 "${MODDIR:-}/bin/ah-netd" hotpolicy --ok "$ok" --reason "$reason" --fail-count "$fc" --close-confirm "$cc" --hotspot-on "$on" --owned "$owned" 2>/dev/null); rc=$?`
   - `rc=0` 继续；`126|127`（不可执行/找不到）或其它非 0（含 `timeout` 124、Go 参数错 2、写失败 1）→ 返回 1。
3. **解析 4 行 KV**（`while IFS= read -r line`；`new_fail_count/should_close/action/reason`；空 key/无 `=` 行/重复 key/缺必需 key → 返回 1；未知 key 容忍）。
4. **枚举 / 规范数字**：`new_fail_count` 规范非负；`should_close ∈ {0,1}`；`action ∈ 7 枚举`；若带 `reason` 行必须等于输入 reason。
5. **一致性校验（与输入自洽；任一不符 → 返回 1）**：
   - `expected_fc = 0`（ok=1）或 `旧 fail_count + 1`（ok=0）；`new_fail_count` 必须相等；
   - `expected_sc = 0`（ok=1）或 `reason=temp || expected_fc >= close_confirm`（ok=0）；`should_close` 必须相等；
   - `expected_action`：ok=1 → off?`enable`:owned?`keep-ours`:`keep-manual`；ok=0 → off?`idle-off`:manual?`skip-manual`:should_close?`disable`:`debounce`；`action` 必须相等。
6. 通过后才写 `HOTPOLICY_GO_NEW_FAIL_COUNT` / `HOTPOLICY_GO_SHOULD_CLOSE` / `HOTPOLICY_GO_ACTION` 并返回 0；helper 自身**不写** `fail_count`/`should_close`/`OWNED`/状态文件，不调动作/日志/事件/检查（静态断言锁定）。

> 与 dnsstate 的差别：hotpolicy 决策表很小且伴随**关闭热点**的动作，helper 多做一步「should_close/action 与输入自洽」校验，避免 Go 输出坏 KV 时误关/漏关；因此不存在「shell 直接采用一个与旧规则不同的 Go 决策」的 manual 用例。代价是未来若修改 Go 规则，**必须同步改 helper 的一致性校验**，否则新决策会被当作不自洽而静默回落旧块（安全但会退回旧行为；见 §7）。

### 2.2 主循环流程（决策段）

```text
check_charging / check_temp / ensure_wifi_on / check_location（原样，得 ok/reason）
→ [新] _hp_go=0
     若 HOTPOLICY_GO 未设或 =1，且 hotpolicy_go 已定义，且 "${MODDIR:-}/bin/ah-netd" 可执行：
        _hp_on    = is_hotspot_on ? 1 : 0
        _hp_owned = [ -f "$OWNED" ] ? 1 : 0
        hotpolicy_go "$ok" "$reason" "$fail_count" "$CLOSE_CONFIRM" "$_hp_on" "$_hp_owned" 成功 → _hp_go=1
→ [新] 若 _hp_go=1：
        fail_count=$HOTPOLICY_GO_NEW_FAIL_COUNT
        should_close=$HOTPOLICY_GO_SHOULD_CLOSE
        case "$HOTPOLICY_GO_ACTION" in
          enable)      enable_hotspot ;;
          disable)     disable_hotspot ;;
          keep-ours)   log_group act "keep-ours"   "<原文案>" ;;
          keep-manual) log_group act "keep-manual" "<原文案>" ;;
          debounce)    log_group act "debounce"    "· conditions not met yet ($fail_count/${CLOSE_CONFIRM}, $reason), hotspot kept, waiting for next round" ;;
          skip-manual) log_group act "skip-manual" "<原文案>" ;;
          idle-off)    log_group act "idle-off"    "<原文案>" ;;
        esac
→ [原] 若 _hp_go=0（HOTPOLICY_GO=0 / 无 bin / helper 缺失 / 126|127 / 非 0 / 坏 KV）：
        if [ "$ok" = "1" ]; then ... fi …（旧 shell 决策块**原文保留**，仅多一层 if 包裹；日志/动作逐行原样）
→ [原] idle 自动关闭块；share_ifaces 后续；stats/netmon；写状态；poll_sleep（全部未动）
```

关键点：

- **旧块原文保留**：旧 shell 决策块位于 `if [ "$_hp_go" = "0" ]; then` 内，旧代码行（缩进/文案/分支/变量）未改；Go 成功时不执行旧块。`fail_count` 自增、`temp` 特判、`CLOSE_CONFIRM` 比较、debounce 日志在旧块中仍各只有 1 处（静态计数锁定），Go 动作派发复用同一批日志原文（`keep-ours` 等各 2 处：派发 + 旧块）。
- **防抖日志**：Go 分支先把 `fail_count` 落为 `new_fail_count`、`should_close` 落为 Go 结果，再在 `debounce` 派发中复用原字符串 `($fail_count/${CLOSE_CONFIRM}, $reason)`；故显示 `1/2, charge` 等与旧完全一致，`CLOSE_CONFIRM` 仍直接取 shell 变量（helper 已校验其规范数字）。
- **动作执行不变**：`enable`/`disable` 直接调用原函数；`keep-ours`/`keep-manual`/`debounce`/`skip-manual`/`idle-off` 直接调用原 `log_group`，日志组/去重/`write_daemon_state` 不变。
- **输入读取**：Go 分支用 `_hp_on`/`_hp_owned` 缓存；`is_hotspot_on` 在 Go 路径每轮 1 次（与旧块一致）。回落异常路径（门卫通过但 Go 失败）会先为 Go 读一次、旧块再读一次 → 多一次 `is_hotspot_on`（只读，见 §7）。
- **仅纯决策**：`check_*`、`ensure_wifi_on`、force/airplane/suspend 早退、idle 自动关闭、share_ifaces 后续、通知/stats/netmon/状态写入、`poll_sleep` **全部在决策段之外原样保留**。

### 2.3 开关与回落矩阵

| 情形 | 行为 |
| :--- | :--- |
| `HOTPOLICY_GO` 未设 / `=1` | 尝试 Go（helper 已定义 + `bin/ah-netd` 可执行） |
| `HOTPOLICY_GO=0`（或 `=2` 等非 `1`） | 不调 Go；直接旧 shell 决策块（`_hp_go=0`） |
| helper 未定义（只 eval 旧块/旧测试） | `command -v hotpolicy_go` 失败 → 旧块 |
| `bin/ah-netd` 缺失/不可执行（`-x` 失败） | 不调 Go → 旧块 |
| Go exit 126/127 / 其它非 0 / `timeout 10` 124 | helper 返回 1 → 旧块；只尝试一次 |
| stdout 空 / 垃圾 / 无 `=` 行 / 缺 key / 重复 key / 坏枚举 / 坏数字 / 前导零 / 非旧+1 / should_close 或不自洽 / action 不自洽 / reason 回显不一致 | helper 返回 1 → 旧块；只尝试一次；stderr 被 `2>/dev/null` 丢弃，stdout 被捕获，不泄露日志 |
| Go 输出合法（含未知 key、无 reason 行、无结尾换行） | 采用 Go 的 `new_fail_count`/`should_close`/`action` 执行（helper 已验证与输入自洽；正常 Go 由单测保证与旧一致） |
| 旧逻辑 | 原文保留；`HOTPOLICY_GO=0`、无 bin、helper 缺失、Go 坏输出都走同一路径 |

### 2.4 未改清单（明确边界）

- `check_charging` / `check_temp` / `check_location` / `ensure_wifi_on`；
- `force`（`FORCE_FILE`）块、`airplane_guard`、`SUSPEND_FILE` 挂起块；
- `enable_hotspot` / `disable_hotspot` 函数体与调用语义；
- `IDLE_OFF_MIN` 自动关闭块（仍在 Go 决策之后、按原条件 `ok=1 && is_hotspot_on && [ -f "$OWNED" ] && limit_on "$IDLE_OFF_MIN"`）；
- `share_ifaces` 后的别名/防火墙/客户端/端口/VPN/DHCP/VIP 及 `vpn_teardown`；
- 日志/事件/状态写入、`stats_tick`/`netmon_tick`、心跳/banner；
- `CLOSE_CONFIRM` 默认值（2）、`POLL_INTERVAL` 默认与 `poll_sleep`；
- 主循环之外所有函数（`hotpolicy_go` 为唯一新增函数）。

---

## 3. 开销 / 后续

- **每轮多 1 个 Go 子进程**：`daemon` 主循环默认 `POLL_INTERVAL=30s`（30 分钟=60 次/小时；不是 1s 级），一次 `ah-netd hotpolicy` 是 flags 解析 + 纯内存决策 + 4 行输出，成本毫秒级；另加 helper 的 shell 校验（几行 `case`/`[`，无 fork，除 `command -v`/`[ -x ]`）。相比旧块，正常 Go 路径的额外成本可忽略；真机耗时由 lead 用 `time` 量化（§6）。
- **回落不增加 Go 进程**：`HOTPOLICY_GO=0`/无 bin/helper 缺失时直接旧块；异常回落（Go 失败）只多上述一次 `is_hotspot_on` 读取。
- **后续 TODO（未做）**：把条件采集（充电/温度/定位）也做成 Go 子命令输出 `ok/reason`，或把整段 daemon 主循环/状态采集迁入常驻 Go；当前 Go 只接 `ok/reason` 之后的决策，避免把 shell 条件、命令依赖（dumpsys/iw/tether）与动作半改。二进制体积：`hotpolicy.go` 只用 `errors`/`fmt`/`os`/`strings`（均已被现有文件使用），无新依赖；`bin/ah-netd` 本轮未重建，大小由 lead 构建后 `test_netd.sh` 上限检查。

---

## 4. 测试

### 4.1 Go（Windows 本机 + Go 1.27.5；`GOTOOLCHAIN=local`；Go 在 `%TEMP%\go\bin`，未改系统 PATH）

- `gofmt -l .` → 空；`go vet ./...` → rc 0；`go test -count=1 -v ./...` → **105 PASS / 0 FAIL / 4 SKIP**
  （基线 96 PASS / 4 SKIP；本轮 **+9** 个顶层测试函数；4 skip 为既有 Linux-only：`TestProcSelfOnLinux`、`TestRunReconcileTimeoutKillsChild`、`TestRunReconcileCanceled`、`TestWakeWaitInotifyLinux`）。
- 新增 `src/ahnetd/hotpolicy_test.go`（9 个测试函数）：
  - `TestParseHotPolicyArgs`：最小默认（`--ok 1` → `CloseConfirm=2` 等）、全 flags、`--flag=value` 形式、合法 reason（空/temp/geo/wifi/`a-b.c`/32 字符）、0 阈值；35 组坏参（缺 `--ok`、缺值、坏 `0|1`、负数/小数/字母/空/带空格、非法 reason、未知 flag、位置参数等）。
  - `TestHotPolicyStateTable`：19 个显式分支（ok 三动作 + 残留 owned、ok=1 带 reason=temp、fail charge debounce/disable/超阈值、close_confirm=1/0、geo、temp 绕过 99、temp+manual、temp+off、manual 未达/达阈值、off 未达/达阈值、未知 reason wifi debounce/disable）。
  - `TestHotPolicyTempBypassesCloseConfirm`：`close_confirm ∈ {0,1,2,3,10,99,1000}` × `fail_count 0..3` × on × owned（112 组）→ temp 恒 `should_close=1`、动作按 off/manual/owned 分流。
  - `TestHotPolicyFailCountIncrementAndRecoverySequence`：首败 debounce→第二败 disable；ok 从 0/1/2/5/100 均清零；7 步序列（ok→fail1→fail2→fail3→ok→temp→ok）；manual 热点 temp/fail 均 skip-manual 且 `should_close` 照算。
  - `TestHotPolicyMatchesOldShellSemantics`：`oldShellHotPolicyRef` 逐行直译旧 shell，穷举 **2352 组**（2 ok × 6 reason[`""`,charge,temp,geo,wifi,network_down] × 7 fail_count[0..6] × 7 close_confirm[0..5,99] × 2 on × 2 owned）→ **0 差异**（含 reason 回显）。
  - `TestHotPolicyInvariants`：1200 组独立不变量（ok 恒 0/0 且动作对应；fail 先自增；should_close 公式；动作与 off/manual/owned/should_close 的对应；action 枚举合法；reason 回显）。
  - `TestFormatHotPolicyResult`：3 组精确 4 行 KV（含空 reason、`reason=temp`、末尾换行）。
  - `TestRunHotPolicyCLI`：12 组精确 stdout（最小默认 enable、keep-ours/keep-manual、debounce N=1、geo 达阈 disable、temp 绕过 99、temp+manual、temp+off、off+owned 残留、inline flags/close_confirm=0、wifi 阈值/达阈）；18 组坏参 → exit 2 且无 stdout。
  - `TestHotPolicyActionEnumCovered`：穷举矩阵里 7 个动作均出现（常量/分支未丢）。
- 临时 host binary 冒烟（`%TEMP%\ah_hotpolicy_bin\`，未改 `bin/`）：`--help` 列出 `hotpolicy`；`hotpolicy --ok 1` → `enable`；`--ok 0 --reason temp --fail-count 0 --close-confirm 99 --hotspot-on 1 --owned 1` → `new_fail_count=1/should_close=1/action=disable/reason=temp`；`--ok 2` → exit 2 无 stdout。

### 4.2 Shell（WSL Ubuntu `dash`；Windows MSYS `sh` 复跑）

| 测试 | 改前基线 | 改后 | 备注 |
| :--- | ---: | ---: | :--- |
| `sh -n daemon.sh` / `tests/test_hotpolicy.sh` / `tests/test_netd.sh` | rc0 | **rc0** | `dash -n` 亦 rc0 |
| `tests/test_hotpolicy.sh`（新，默认 fake） | — | **430/0** | 静态契约 + 20 分支 × Go/旧 + 坏输出/坏 rc + 门卫 + helper 直调 + 20 分支真实 Go（可选） |
| `tests/test_hotpolicy.sh` + `AH_HOTPOLICY_REAL_BIN=<linux/amd64 host>` | — | **494/0** | 同一套 + 真实 Go 20 分支（状态/动作/参数逐字）+ 裸 CLI（--help/enable/temp/参数错 exit 2） |
| `tests/test_netd.sh` | 191/0 | **212/0** | +21：文件清单 2 + SRC/GOCODE 纳入 hotpolicy.go + 子命令/常量/KV/usage 断言 |
| `tests/test_dnsstate.sh` | 430/0 | **430/0** | usage 断言未回归（`dnsprobe|dnsstate|...|wakewait]` 子串保留） |
| `tests/test_wakewait.sh` | 175/0 | **175/0** | usage 保留 `vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]` |
| `tests/test_vpnstate.sh` | 200/0 | **200/0** | usage 保留 `vpnprobe|vpnstate|pathprobe|vipprobe|stop` |
| `tests/test_pathvip_probe.sh` | 278/0 | **278/0** | usage 保留 `pathprobe|vipprobe|stop` |
| `tests/test_ownership.sh` | 69/0 | **69/0** | daemon 仍只写 LAN plumbing；新增 tests 脚本不算 writer；未新增非 test `.sh` |
| `tests/test_log_archive.sh` | 141/0 | **141/0** | `daemon.sh` `log_rotate` 两处调用/包装未动 |
| `tests/test_soak.sh` / `tests/test_supervisor.sh` | 44/0 / 19/0 | **44/0 / 19/0** | 未受影响 |

> 以上为 WSL Ubuntu `dash` 实跑值（`AH_TEST_SH` 未设时测试内部用 `sh`，WSL 的 `sh` 即 dash；`daemon.sh` 另用 `dash -n` 单独确认）。`tests/test_hotpolicy.sh` 的 `sleep` 只由系统 `timeout`/harness 间接使用；`test_netd.sh` 第 4 节依赖 `sleep`。

`tests/test_hotpolicy.sh` 覆盖要点：

- **静态**：`hotpolicy.go` 6 flags / 7 动作常量 / 默认 `CLOSE_CONFIRM=2` / temp 常量 / 4 行 KV 格式 / 纯函数（无 `os/exec`、`net/http`、文件 IO、策略、第三方包）；`hotpolicy_test.go` 9 个测试名与关键边界字面量；`main.go` 子命令 + usage（`hotpolicy` 插在 `decide` 与 `dnsprobe` 之间，保留旧断言子串）；`daemon.sh` helper 调用/6 入参/timeout 10/126|127/KV 解析/重复 key/枚举/规范数字/reason 回显/三条一致性校验/只写 3 个 `HOTPOLICY_GO_*`/不调动作/日志/检查/无 grep；决策段门卫、`_hp_on/_hp_owned` 采集、3 个结果变量落值、7 动作派发与原文案；旧块保留的关键行 counts（`fail_count` 自增 1 处、`temp) should_close=1` 1 处、debounce 日志 2 处等）；`check_*`/`ensure_wifi_on`/force/airplane/suspend/idle 仍在段外；`CLOSE_CONFIRM` 默认 2。
- **harness**：`sed` 抽取 `hotpolicy-begin..end` 决策段 + `hotpolicy_go` 函数，与桩函数（`is_hotspot_on`/`enable_hotspot`/`disable_hotspot`/`log_group`）组合成只跑决策段的临时脚本（不执行真实 daemon 主循环/命令）。`ah-netd` fake 记录参数并回放可控 stdout/rc。
- **Go 路径**：20 分支逐项断言 `STATE|ok|reason|new_fail_count|should_close|0`、`ACTION|...`、动作/日志记录（`enable`/`disable`/`keep-ours`/`keep-manual`/`debounce` 精确文案含 `1/2, charge`、`skip-manual`、`idle-off`）以及 fake 收到的参数逐字一致、恰好 1 次。
- **旧路径**：`HOTPOLICY_GO=0` 下同 20 分支逐项断言状态/动作与旧块，`Go 调用 0 次`。
- **前向兼容**：无 `reason` 行、带未知 key、无结尾换行仍采用 Go 输出（3 组 × 3 断言）。
- **坏输出 / 坏 rc**：空、垃圾文本、缺 3 种必需 key、坏 action、bad should_close（2/yes）、new_fail_count（abc/-1/01/空/错误值 2）、should_close 与输入不自洽、action 与 should_close/ok/on/owned 不自洽、reason 回显不一致、重复 action/reason/new_fail_count、空 key 行、无等号行、temp 漏 should_close、达阈值却 debounce；rc=1/2/42/124/126/127 → 全部回落旧块并保持正确旧结果，且只尝试 Go 一次（25+ 组 × 3 断言）。
- **门卫**：`HOTPOLICY_GO=0`、`=2`、无 `bin/ah-netd`、helper 未定义 → 不调 Go、旧块；`HOTPOLICY_GO` 未设 → 默认 1 并调 Go（3 断言 + 未设 3 断言）。
- **helper 直调**：15 组坏输入（ok=2/yes/空、owned=2/yes、on=2/-1、fail_count=-1/01/abc/空、close_confirm=-1/02/abc/空）→ 返回 1、不写结果变量、不调 Go；正向 2 组（`0 charge 0 2 1 1` → `0|1|0|debounce`；`1 "" 3 2 1 0` → `0|0|0|keep-manual`）逐字断言参数/结果；直调重复 key/缺 action → 1 且只调 Go 一次。
- **真实 Go 对齐**（可选，`AH_HOTPOLICY_REAL_BIN`）：裸 CLI 4 项（`--help` 含 hotpolicy、`--ok 1` → enable 4 行 KV、temp cc=99 → disable、`--ok 2`/坏 `--close-confirm` → exit 2 无 stdout）+ 20 分支表走真实 Go（状态/动作/参数 3 断言/行）；真实 Linux binary（WSL）与 Windows exe（MSYS）均可跑（见 §4.3）。

### 4.3 未执行 / 说明

- **未真机运行**；未构建/部署 `bin/ah-netd`；未改版本/module.prop/manifest/README/docs 索引；未 commit；未跑全量 `tests/run.sh`。
- 真实 Go 对齐使用仓库外临时构建：Windows/amd64 `ah-netd.exe` 与 Linux/amd64 `ah-netd-linux`（均未入库；`bin/ah-netd` 未动）。WSL dash 下真实 Linux binary `test_hotpolicy.sh` **494/0**；Windows MSYS `sh` 下默认 **430/0**、真实 Windows exe **494/0**（若环境缺 GNU `timeout`，测试会用 Git `usr/bin/timeout` 引导，同 `test_dnsstate.sh`）。
- 未真机；未跑全量。`tools/soak.sh` 等并行任务工作区改动与本次无关（未触碰）。

---

## 5. 变更文件

- `src/ahnetd/hotpolicy.go`（新，~330 行）：`hotPolicyState` / `hotPolicyOptions` / `hotPolicyDecision` / `decideHotPolicy`（纯函数）、6 flags 解析、4 行 KV 格式化、`runHotPolicyCLI`（exit 0/1/2）；只标准库，无 exec/IO 状态。
- `src/ahnetd/hotpolicy_test.go`（新，~640 行）：9 个测试函数（含 2352 组旧/新穷举差分 + 1200 组不变量）。
- `src/ahnetd/main.go`：`realMain` 加 `case "hotpolicy": return runHotPolicyCLI(args[1:])`；usage 行在 `decide` 后插入 `hotpolicy`（保持 `dnsprobe|dnsstate|vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]` 等旧子串）+ 一行 usage 说明。
- `daemon.sh`：仅纯决策段 —— 新增 `hotpolicy_go` helper（~60 行）；主循环 `check_location` 之后、idle 自动关闭之前：Go 门卫/输入采集/调用、Go 结果落值 + 7 动作派发、`if [ "$_hp_go" = "0" ]` 包裹的**旧 shell 决策块原文**。其余（检查/动作/日志/事件/状态/force/airplane/suspend/idle/主循环其它）未改；无新增 grep 管道。
- `tests/test_hotpolicy.sh`（新）：静态 + harness + 20 分支 Go/旧 + 坏输出/坏 rc + 门卫 + helper 直调 + 可选真实 Go（见 §4.2）。
- `tests/test_netd.sh`：文件清单 + SRC/GOCODE 纳入 `hotpolicy.go`；+21 子命令/常量/KV/usage 断言。
- `docs/63-hotpolicy-go.md`（本文）。

未改：`module.prop` / 版本号 / `bin/ah-netd` / README / docs 索引 / HANDOFF / manifest / service / webroot / webui / clients / netctl / diy / dhcpdns / dns-rtt / dns-report / shang-correlate / probe-fail-drill / dnswatch / stabilityd / vpnstate / dnsstate / wakewait / 主循环其它部分；未 commit、未 SSH 设备、未跑全量。

---

## 6. 真机验证建议（lead）

1. `sh tools/build-netd.sh` 重建并部署 `bin/ah-netd`；`ah-netd --help` 应出现 `hotpolicy`（usage 行 `...|decide|hotpolicy|dnsprobe|dnsstate|...`）。裸跑：
   ```sh
   ah-netd hotpolicy --ok 1; echo rc=$?
   # 期望 new_fail_count=0 / should_close=0 / action=enable / reason=
   ah-netd hotpolicy --ok 0 --reason charge --fail-count 0 --close-confirm 2 --hotspot-on 1 --owned 1; echo rc=$?
   # 期望 new_fail_count=1 / should_close=0 / action=debounce / reason=charge
   ah-netd hotpolicy --ok 0 --reason temp --fail-count 0 --close-confirm 99 --hotspot-on 1 --owned 1; echo rc=$?
   # 期望 new_fail_count=1 / should_close=1 / action=disable / reason=temp
   ah-netd hotpolicy --ok 2; echo rc=$?   # 期望 stderr + rc=2
   ```
2. 重启 daemon（`tools/killdaemon.sh` + 服务/supervisor 拉起，按 lead 常规流程）；确认 `auto_hotspot.log` 无 `hotpolicy:` stderr 噪音、`daemon.json` 的 `act` 快照/心跳/状态与旧版同格式。正常状态日志应仍为 `keep-ours`（脚本自开）或 `keep-manual`（手开）。
3. **防抖/关闭**：热点由脚本开启、充电中（ok=1）→ 拔掉充电器（`reason=charge`，通常还有 `MIN_BATTERY_LEVEL`；按实际条件）：
   - 第 1 轮失败应见 `· conditions not met yet (1/2, charge), hotspot kept, waiting for next round`，热点保持；
   - 第 2 轮应 `disable_hotspot`（无 debounce 日志，`act` 快照回到关闭/idle 文案），`fail_count` 自增 1→2；
   - 重新插回（ok=1）后 `fail_count` 应归 0，热点重新 `enable`（或按 force/手动状态），下一轮失败重新从 `1/2` 开始；
   - 可在配置备份后临时把 `CLOSE_CONFIRM` 改 3，观察 `1/3`、`2/3`、第 3 轮关闭，再恢复 2；确认 `daemon.json`/日志中的 `N/CLOSE_CONFIRM` 是自增后的 N。
4. **温度立即关闭**：在备份配置后临时把某一温度上限（如 `MAX_SKIN_TEMP_C`）调到当前值以下（或在安全可控范围制造一次 temp 失败）；第一轮失败就应关闭（即使 `CLOSE_CONFIRM` 很大），日志动作应为 `disable_hotspot` 而非 debounce；恢复配置后下一轮 `ok=1` 恢复开启。确认 `reason=temp` 时 `should_close=1` 且不等待 `CLOSE_CONFIRM`。
5. **手动热点 / off**：先让条件不满足（如拔充电器），用快捷设置手动开热点；应见 `· conditions not met, but hotspot was opened manually, not closing it`，热点保持；条件满足时应 `keep-manual`；再让热点处于 off 且条件不满足，应 `idle-off`（不动作）。确认 manual 热点即使 `temp` 也不被关闭（只 skip-manual）。
6. **force/airplane/suspend/idle 未改回归**：
   - 建 `FORCE_FILE` → 仍进 force 块，热点强制保持/开启，不走 hotpolicy；
   - 飞行模式守护仍最高优先，`airplane_guard` 行为不动；
   - 空闲 `IDLE_OFF_MIN` 到期仍关闭并写 `SUSPEND_FILE`，拔充电器解除后恢复；`idle-off suspended` 文案不动；
   - `SUSPEND_FILE` 期间不动作；挂起块后 `fail_count` 语义不变。
7. **回落演练**：
   - `HOTPOLICY_GO=0`（配置/环境；或临时改 `bin/ah-netd` 权限/改名）→ 行为应同 1.97 旧块，Go 不被调用（`ah-netd hotpolicy` 无 stderr/额外日志）；恢复后正常；
   - 用不认 `hotpolicy` 的旧二进制（exit 2）/把 `bin/ah-netd` 换成坏输出 wrapper（exit 126/127 或输出坏 KV）→ 自动回落旧块，动作/日志与旧一致；观察无动作丢失、无重复关闭、无 `hotpolicy:` stderr；
   - helper 校验异常时最多多一次 `is_hotspot_on`（只读），观察无明显延迟。
8. **耗时观测**：`time ah-netd hotpolicy ...`（预期 ms 级）；连续观察 `daemon.sh` 每轮耗时/CPU（POLL_INTERVAL=30s 下新增 1 个 Go 子进程）；若异常慢可 `HOTPOLICY_GO=0` 回旧块定位。确认 `bin/ah-netd` 大小仍 ≤8MB（`test_netd.sh` 断言）。
9. **CI/回归**：`go test ./...`、`sh tests/test_hotpolicy.sh`（可设 `AH_HOTPOLICY_REAL_BIN=<linux host ah-netd>`）、`sh tests/test_netd.sh`、`sh tests/test_log_archive.sh`、`sh tests/test_ownership.sh`、`sh tests/test_dnsstate.sh`、`sh tests/test_wakewait.sh`、`sh tests/test_vpnstate.sh`、`sh tests/test_pathvip_probe.sh`；`sh -n daemon.sh`。

---

## 7. 风险 / 未做（诚实清单）

1. **真机未验证（未 SSH）**：`bin/ah-netd` 未重建/未部署；Android toybox 环境下 `timeout 10 ah-netd hotpolicy` 的耗时/进程开销、mksh `local`/`read` 行为未在设备实测。逻辑已在 Go 单测（2352 组差分 + 1200 组不变量）、WSL dash harness（430/0；真实 linux binary 494/0）、Windows MSYS sh（见 §4.3）上对齐；可随时 `HOTPOLICY_GO=0` 回旧块。
2. **helper 是完整一致性校验（比 dnsstate 严格）**：会在 shell 侧再算一次 `new_fail_count`/`should_close`/`action` 并核对 Go 输出。好处是坏 KV/误判不会错误关闭或漏关热点；代价是**未来若改 Go 决策规则，必须同步改 helper**，否则会被判不自洽并静默回落旧块（退回旧行为）；阈值判断本身的生产决策仍由 Go 给出（单测穷举锁定）。
3. **回落异常路径多一次 `is_hotspot_on`**：门卫通过但 helper 失败时，先为 Go 输入读一次热点状态，旧块再读一次（只读；`dumpsys tethering` 等成本）；正常 Go 路径和 `HOTPOLICY_GO=0`/无 bin 路径无额外读取。属罕见异常路径，未为此改旧块。
4. **reason 白名单**：Go 只接受空串或安全 token（字母开头，≤32，`[A-Za-z0-9_.-]`）。旧 shell 只会产生 `charge`/`temp`/`geo`；若未来新增 reason 含空格/`=`/中文等，Go 会 exit 2 → 每轮失败回落旧块（行为仍同旧版，只是 Go 不再生效）。届时放宽 `validHotPolicyReason` 并同步 helper 即可。
5. **异常 `CLOSE_CONFIRM`/`fail_count` 值**：helper 要求规范非负十进制；配置写坏（非数字/负数/前导零如 `02`）会回落旧块，旧 shell 对坏值的 `[ ... ]` 报错行为原样保留（不会因 Go 参数错而中断）。`CLOSE_CONFIRM` 缺省/空仍由 `: "${CLOSE_CONFIRM:=2}"` 归一为 2；`CLOSE_CONFIRM=0` 合法且非 temp 首败即关（与旧 `-ge` 一致）。
6. **`HOTPOLICY_GO` 未加入 `read_cfg` / config schema**：与 `DNS_STATE_GO`、`VPN_STATE_GO` 同模式；开关可来自环境或配置，未在 schema 强制校验；若配置出现同名键会覆盖环境。`HOTPOLICY_GO=0` 整段退旧路径；`=2` 等非 `1` 也视为关闭（测试锁定）。
7. **`owned`/`hotspot_on` 是调用时快照**：Go 决策基于本轮 `is_hotspot_on`/`[ -f "$OWNED" ]` 读取；`enable`/`disable` 动作期间热点/OWNED 变化仍由原函数按旧逻辑处理（与原 shell 相同）。`should_close` 在 manual/off 时仅作计算结果，不触发关闭；已测试。
8. **`ok=1` 时 reason 非空**：Go 允许并回显，`should_close` 恒 0、动作只看 on/owned（测试 `ok-reason-temp`）；旧 daemon 不会传非空 reason。`--ok` 是唯一必填 flag，其它默认值与旧变量初值一致；daemon 每次显式传 6 参。
9. **一次决策多一个 Go 子进程**：默认 30s 轮询下频率低（~2 次/分钟）；若真机 CPU/耗时异常可 `HOTPOLICY_GO=0` 回退。未合并进常驻 Go/dnsprobe 等（§3 后续）。
10. **旧块原文保留但多了一层 `if` 包裹**：旧代码行（含缩进）未改；测试用静态计数锁定关键行/文案（`fail_count` 自增、temp、debounce 等各 1 处；动作日志 2 处 = Go 派发 + 旧块）。若未来同时改两边，需要同步更新 `tests/test_hotpolicy.sh`。
11. **测试 harness 只覆盖纯决策段**：`check_*`、`enable_hotspot`/`disable_hotspot`、`log_group`、`is_hotspot_on` 在 harness 中用桩替代；它们本身未改，依赖既有测试/真机验证（§6）。未真机、未跑全量；`bin/ah-netd` 未重建。
12. **测试依赖**：`tests/test_hotpolicy.sh` 需要 GNU/coreutils `timeout`（Windows 用 Git `usr/bin/timeout` 引导，同 `test_dnsstate.sh`）；真实 Go 对齐需 `AH_HOTPOLICY_REAL_BIN`。默认 fake 套件不依赖 Go 二进制；WSL 与 MSYS 均跑过（§4.2/§4.3）。
13. **未跑全量 / 工作树并行改动**：按要求未跑 `tests/run.sh` 全量；`tools/soak.sh`、`tests/test_soak_rollover.sh` 等并行任务改动与本任务无关，未触碰；未 commit、未改版本/module.prop/manifest/README/docs 索引。

---

## 8. lead 集成后记（1.98）

（由 lead 在集成/真机验证后补：`bin/ah-netd` 新大小与 sha、裸跑 `hotpolicy` 输出/耗时、daemon 自然条件→防抖/关闭/恢复日志与 `daemon.json` 观察、temp 立即关闭、manual 热点 skips、`HOTPOLICY_GO=0`/旧二进制/坏 KV 回落演练、全量/相关测试结果、风险复核。）

---

## lead 集成后记（1.98）

- 设备 14:03 部署 1.98（`ah-netd` sha `67e4146b…`，manifest files=165 / buildId `98-20261220T060500Z-nogit`）；`hotpolicy` CLI：
  - `--ok 0 --reason charge --fail-count 0 --close-confirm 2 --hotspot-on 1 --owned 1` → `new_fail_count=1 should_close=0 action=debounce reason=charge`；
  - `--ok 0 --reason temp --fail-count 0 --close-confirm 99 --hotspot-on 1 --owned 1` → `new_fail_count=1 should_close=1 action=disable reason=temp`（temp 首败即关、不看 close_confirm）。
- `manifest verify ok=1`、`guard rc0`、无 alert、`smoke --live` **169/0**；`daemon` 重启 pid **28045**（`supervisor` slot）；`daemon state`：`force=1 owned=1 ap_up=1 ap_iface=wlan2 act="force mode ..."`；PC ping/解析正常；`vpn=on`、`probe=ok`、`path/vip ok`、`tether=stopped`、`hijack=on`、`audit in sync`、`dns=10641`。
- **重要限制**：当前设备处于 **force 模式**（`/data/local/tmp/auto_hotspot.force`），daemon 主循环在 force 分支 `continue`，**不会走到 hotpolicy 条件决策分支** → 真机只验证了 Go CLI、daemon 重启/force 正常；条件模式（charge/temp/geo 防抖/关闭动作）真机未走，全部由离线 430 断言/494 真实 binary/2352 差分覆盖。待机/非 force 时再验证（或 `HOTPOLICY_GO=0` 对照）。
- 测试：Go 顶层 **109**（Win 105 PASS/4 SKIP；Linux 109/0 见下）；`test_hotpolicy` 430/0、`test_netd` 212/0、`test_soak` 44/0、`test_soak_rollover` 22/0；其余不回归。
- 风险：每轮 daemon 多 1 个 Go 子进程（30s 轮询）；`HOTPOLICY_GO` 未入 config schema；未来 reason 需在 validHotPolicyReason 同步；helper 严格一致性校验失败会回落旧块（安全）。

### 1.98 真机条件模式（hotpolicy Go 路径）现场

- 14:07:11 备份并临时移走 `/data/local/tmp/auto_hotspot.force`（detached 25s 自动放回兜底），等 daemon 下一拍（14:07:18）：
  - 日志：`✗ no charger connected (status=3)` → `· conditions not met yet (1/2, charge), hotspot kept, waiting for next round`；
  - 即 hotpolicy：`ok=0 fail_count 0→1, should_close=0, action=debounce`，`HOTPOLICY_GO=1` 默认走 Go；**热点未关**（仍 `hotspot=1 ap=1`）；
  - 14:07:19 立即 `touch auto_hotspot.force`；`force exists=1`、`hotspot=1`、`ap=1`、PC ping 正常；state `vpn=on/probe=ok/tether=stopped/hijack=on/audit sync`；安全进程已 kill。
- 局限：只现场走了 **charge 首败 debounce(1/2)**；第二败 `disable_hotspot`（CLOSE_CONFIRM=2）、temp 首败立即关、geo、manual skip、idle-off 等仍靠离线 430/494/2352 覆盖；强制模式正常路径（force 分支）已重启验证。
