# 65. Go 阶段 3b：daemon 优先级/动作决策入 Go（ah-netd daphase）（2026-12-20）

> [← 返回文档索引](README.md) · [← 63 hotpolicy](63-hotpolicy-go.md) · [← 62 probe-fail 演练](62-probe-fail-drill.md) · [← 60 dnsstate](60-dnsstate-go.md)
>
> 目标版本 **1.99**（阶段 3b，daemon 优先级决策）。`module.prop` / 版本号 / README / docs 索引 / `bin/ah-netd` / manifest 由 lead 集成时更新；本轮改动：
> `src/ahnetd/daphase.go`（实现，已有）、`src/ahnetd/daphase_test.go`（新，单元/差分/CLI 测试）、`src/ahnetd/main.go`（`daphase` 子命令/usage，已有）、
> `daemon.sh`（`daphase_go` helper + 主循环 `daphase-begin..end` 决策段；由 lead/daphase-finish 接入）、
> `tests/test_daphase.sh`（新）、`tests/test_netd.sh`（文件清单/子命令/usage 断言）、本文。
> **本轮未 SSH 设备、未 commit、未改版本、未重建 `bin/ah-netd`、未跑全量 `tests/run.sh`。**
>
> 背景：`daemon.sh` 主循环在 `check_charging` / `check_temp` / `check_location` **之前** 有一段优先级/动作早退逻辑：
> 飞行模式守护（最高）→ 强制模式 → 空闲挂起 → 正常条件检查。本轮把它做成纯决策 `ah-netd daphase`：
> 输入是 shell 采集的 18 个布尔/枚举，输出 `phase=` + 15 个 `do_*` 标志（固定 16 行 KV）；`daemon.sh` 按输出执行**原动作/原日志**，
> 失败或坏 KV 时回落**原文保留**的旧 `airplane_guard` / force / suspend 分支。
>
> **重要更正：实际旧代码顺序是 `airplane > force > suspend > normal`，不是 `airplane > suspend > force > normal`。**
> 旧主循环先检查 `[ -f "$FORCE_FILE" ]`，之后才检查 `[ -f "$SUSPEND_FILE" ]`；force 存在时根本不会读 `SUSPEND_FILE`，
> 也不会清它。`SUSPEND_FILE` 的 `Discharging` 分支在删除文件后 `break` 出 `case`、落入**正常条件检查**（因为 force 早已检查过）。
> 本轮 Go 决策与测试（含 983040 组旧/新差分）以真实旧代码为准；`docs/63` 的 hotpolicy 不受影响。

---

## 0. 总览

| 项 | 结果 / 设计 | 证据 |
| :--- | :--- | :--- |
| **Go 阶段 3b：优先级/动作纯决策** | 新 `ah-netd daphase`：18 个输入 flags 全有默认值；纯函数 `decideDaphase` 输出 `phase ∈ {airplane,force,suspend_hold,normal}` + 15 个 `do_* ∈ {0,1}`（固定 16 行 KV）；exit 0 决策 / 2 参数或枚举非法（stderr、无 stdout）/ 1 写 stdout 失败 | 新增 **14** 个 Go 顶层测试函数（+75 子测试）；全包 **119 PASS / 0 FAIL / 4 SKIP**（既有 Linux-only skip）；`gofmt -l` 空、`go vet ./...` rc0、`go test ./... -count=1` ok；旧 shell 直译差分 **983040 组 / 0 差异**；独立不变量 **983040 组 / 0 违规** |
| **`daemon.sh` Go 优先 + 原样回落** | 新增 `daphase_go`（18 位置参）：`timeout 10 "${MODDIR:-}/bin/ah-netd" daphase ...`，严格校验 rc / 16 行顺序 KV / phase 枚举 / `do_* ∈ {0,1}` / 与输入**完全自洽**；只写 `DAPHASE_GO_PHASE` + 15 个 `DAPHASE_GO_DO_*`。门卫 `DAPHASE_GO` 默认 1；`=0`/非 1/无 bin/helper 未定义/126\|127/其它非 0/坏 KV/不自洽 → 旧 shell 原文块（`airplane_guard` / `[ -f "$FORCE_FILE" ]` / `[ -f "$SUSPEND_FILE" ]`）。Go 成功时仍由 daemon 调原 `airplane_snapshot` / `disable_hotspot` / `airplane_radio_off` / `airplane_restore` / `log_group` / `enable_hotspot` 与 force/normal 主体 | 新 `tests/test_daphase.sh`：fake 模式 **512/0**；`AH_DAPHASE_REAL_BIN=<linux/amd64 host>` **615/0**（24 行 Go 分支表 × 2 模式 + 12 行旧块回落表 + helper 直调 + 静态契约） |
| **行为不变** | 顺序 airplane > force > suspend > normal；airplane 接管 snapshot/disable/manual/radio 动作与日志同旧 `airplane_guard`；非 airplane 先清 `STATE_DIR/air` + `airplane_restore`；restore 关闭只 log；force 优先且不动 `SUSPEND_FILE`；suspend discharging → `rm`+log 后 normal；suspend hold 只在 `hotspot_on && owned` 时 `disable_hotspot`；`check_*`/`ensure_wifi_on`/enable/disable/force 主体/idle/share 后续/状态全部未改；无新增 `grep -q` | `daemon.sh` 静态计数：`grep -q` 仍为既有 **3** 处；`if airplane_guard; then` 仅旧回落 **1** 处；`test_hotpolicy` **430/0**、`test_netd` **259/0**、`test_ownership` 69/0、`test_log_archive` 141/0、`test_soak` 44/0、`test_supervisor` 19/0（WSL dash） |
| **未做 / 待真机** | 未构建/部署 `bin/ah-netd`（lead 做）、未真机跑、未跑全量；真机 `airplane`/force/suspend 切换、restore 实际动作、回落演练由 lead 验证（§6） | 本轮约束：不 SSH、不改版本、不 commit、不跑全量 |

---

## 1. `ah-netd daphase` 设计与契约

### 1.1 用法与 18 个输入 flags

```sh
ah-netd daphase \
  --airplane-on 0|1 --airplane-guard 0|1 \
  --airplane-off-hotspot 0|1 --airplane-off-wifi 0|1 --airplane-off-bt 0|1 --airplane-off-data 0|1 \
  --airplane-restore 0|1 --airplane-restore-hotspot 0|1 \
  --ap-state 0|1 --ap-owner off|manual|ours --ap-wifi 0|1 --ap-bt 0|1 --ap-data 0|1 \
  --force 0|1 --suspend 0|1 --battery-status discharging|charging|full|not-charging|unknown \
  --owned 0|1 --hotspot-on 0|1
```

| flag | 默认 | 对应旧 shell | 说明 |
| :--- | :--- | :--- | :--- |
| `--airplane-on` | `0` | `airplane_on`（`settings get global airplane_mode_on` / `cmd connectivity airplane-mode`） | 1 = 当前处于飞行模式 |
| `--airplane-guard` | `1` | `${AIRPLANE_GUARD:-1}` | 只认精确 `1`；daemon 把其它值归一为 `0` |
| `--airplane-off-hotspot` | `1` | `${AIRPLANE_OFF_HOTSPOT:-1}` | 飞行模式下是否关热点（另见 `owned`/`force`） |
| `--airplane-off-wifi` | `1` | `${AIRPLANE_OFF_WIFI:-1}` | 飞行模式是否关 Wi-Fi |
| `--airplane-off-bt` | `1` | `${AIRPLANE_OFF_BT:-1}` | 飞行模式是否关蓝牙 |
| `--airplane-off-data` | `1` | `${AIRPLANE_OFF_DATA:-1}` | 飞行模式是否关移动数据 |
| `--airplane-restore` | `1` | `${AIRPLANE_RESTORE:-1}` | 离开飞行模式是否恢复（`0` → 只 rm AP_STATE + log 后返回） |
| `--airplane-restore-hotspot` | `1` | `${AIRPLANE_RESTORE_HOTSPOT:-1}` | `owner=manual` 时是否补开热点 |
| `--ap-state` | `0` | `[ -f "$AP_STATE" ]` | 飞行模式快照文件是否存在（旧 `airplane_restore` 读它） |
| `--ap-owner` | `off` | AP_STATE `owner=`（`off\|manual\|ours`） | 非 manual 不补开热点；未知值 shell 归一为 `off` |
| `--ap-wifi` / `--ap-bt` / `--ap-data` | `0` | AP_STATE `wifi=`/`bt=`/`data=` 是否 `1` | 离开飞行模式时恢复哪些射频 |
| `--force` | `0` | `[ -f "$FORCE_FILE" ]` | 强制模式存在；**同时参与 airplane disable 条件**（旧代码在 airplane 分支现读 FORCE_FILE） |
| `--suspend` | `0` | `[ -f "$SUSPEND_FILE" ]` | 空闲关闭后的挂起标记 |
| `--battery-status` | `unknown` | `/sys/class/power_supply/battery/status` 归一 | 只认 `discharging` 才解除挂起；`charging`/`full`/`not-charging`/`unknown` 都按旧 `*)` 分支 hold |
| `--owned` | `0` | `[ -f "$OWNED" ]` | 热点由本脚本开启 |
| `--hotspot-on` | `0` | `is_hotspot_on` | 当前热点是否开启 |

- 支持 `--flag value` 与 `--flag=value`；重复 flag 后者生效；**不接受位置参数**。
- 未知 flag / 缺值 / 非 `0|1`（含空、`2`、`yes`、`true`、`-1`、前导零等）/ `--ap-owner` 非三枚举 / `--battery-status` 非五枚举（**大小写敏感**，`Discharging` 非法）→ stderr `daphase: ...`、**exit 2、无 stdout** → daemon 回落旧块。
- 输入全部走 flags：**不读文件、不 exec、不联网、不写状态**；纯函数只标准库（`fmt`/`os`/`strings`）。AP_STATE / 电池 / 热点 / OWNED 由 shell 读取后传布尔/枚举。
- `daemon.sh` 每次调用显式传全部 18 个参数，不依赖默认；默认值主要保证裸跑（`ah-netd daphase`）可解析且与旧初始值一致。

### 1.2 stdout / 退出码

固定 **16 行 KV**（trailing newline，顺序固定；`phase` 在首行，随后 15 个 `do_*` 全部输出 0/1）：

```text
phase=normal
do_clear_air=1
do_clear_suspend=0
do_snapshot=0
do_disable_hotspot=0
do_air_manual=0
do_radio_off_wifi=0
do_radio_off_bt=0
do_radio_off_data=0
do_restore=0
do_restore_disabled=0
do_radio_on_wifi=0
do_radio_on_bt=0
do_radio_on_data=0
do_restore_hotspot=0
do_restore_hotspot_already=0
```

- `phase`：`airplane | force | suspend_hold | normal`；`do_*`：只 `0|1`；无额外字段/无 `reason`。
- 退出码：**0 = 决策完成**（stdout 总是 16 行可解析）；**2 = 参数/枚举非法**（stderr 有原因、无 stdout）；**1 = 写 stdout 失败**。
- `daemon.sh` 的 `daphase_go` 用 `IFS= read -r line` 逐行读取，**顺序/行数/枚举/自洽**任一不符即判坏 KV → 回落旧块（见 §2.1）。

### 1.3 状态表（与旧 shell 逐分支一致）

`decideDaphase(daphaseState)`（纯函数）按**实际旧顺序**：

```text
1) airplane：AirplaneGuard==1 && AirplaneOn==1
     phase=airplane；do_snapshot=1
     HotspotOn=1：
       AirplaneOffHotspot || Owned || Force → do_disable_hotspot=1
       否则                                → do_air_manual=1
     do_radio_off_wifi=AirplaneOffWifi；do_radio_off_bt=AirplaneOffBTO；do_radio_off_data=AirplaneOffData
     （不再看 force/suspend/AP_STATE；不 clear_air、不 restore）
2) 非 airplane：do_clear_air=1；若 APState：
     do_restore=1
     AirplaneRestore==0 → do_restore_disabled=1
     否则：do_radio_on_wifi=APWifi；do_radio_on_bt=APBTO；do_radio_on_data=APData
           APOwner==manual && AirplaneRestoreHotspot：
             HotspotOn==1 → do_restore_hotspot_already=1
             否则         → do_restore_hotspot=1
3) Force==1 → phase=force（即使 Suspend 存在也不清、不 hold；restore 标志仍按上一步带出）
4) 非 force 且 Suspend==1：
     BatteryStatus==discharging → phase=normal；do_clear_suspend=1（旧 case 的 Discharging break 后落正常检查）
     否则                        → phase=suspend_hold；HotspotOn && Owned → do_disable_hotspot=1
5) 其它 → phase=normal（仅 do_clear_air 可能为 1）
```

完整枚举 / `do_*` 语义：

| phase | 条件 | `do_*` 置 1 的项 | 旧分支 / 落点 |
| :--- | :--- | :--- | :--- |
| `airplane` | `airplane_guard && airplane_on` | `do_snapshot`；`do_disable_hotspot`（`hotspot_on && (off_hotspot \|\| owned \|\| force)`）或 `do_air_manual`（`hotspot_on` 且上述三者皆否）；`do_radio_off_*` = 对应 `AIRPLANE_OFF_*` | 旧 `airplane_guard` 接管（`log_group air on` → `airplane_snapshot` → disable/manual → radio off → `return 0` → 主循环 `fail_count=0; write_daemon_state; poll_sleep; continue`） |
| `force` | 非 airplane 且 `force` | `do_clear_air`；若 `ap_state`：`do_restore` +（`do_restore_disabled` 或 `do_radio_on_*`/`do_restore_hotspot(_already)`） | 旧 `airplane_guard` 非接管（清 air + `airplane_restore`）→ 强制模式主体 |
| `suspend_hold` | 非 airplane、非 force、`suspend` 且 battery ≠ discharging | `do_clear_air`；若 `ap_state` 同上 restore 标志；`do_disable_hotspot`（`hotspot_on && owned`） | 旧 `airplane_guard` 非接管 → 跳 force → `SUSPEND_FILE` 的 `*)` 分支（disable 若 owned、log suspend、`stats_tick; netmon_tick; write_daemon_state; poll_sleep; continue`） |
| `normal` | 其余（含 `suspend` + discharging） | `do_clear_air`；若 `ap_state` 同上 restore 标志；若 `suspend && discharging` → `do_clear_suspend` | 旧 `airplane_guard` 非接管 → 跳 force →（Discharging：`rm SUSPEND_FILE` + log）→ 落入 `ok=1; check_* …` 正常检查 |

**边界 / quirk（与旧 shell 逐字节一致，Go 单测 + shell harness 锁定）：**

- **airplane 下 `force` 只参与 disable 条件**：`phase` 仍是 `airplane`，不会走 force 块；`do_air_manual=0`（因为 `force` 命中）。旧代码在 airplane 分支里直接 `[ -f "$FORCE_FILE" ]`，与 `Owned`/`AIRPLANE_OFF_HOTSPOT` 并列。
- **airplane 下 `AP_STATE` 不恢复**：Go 输出无 `do_restore`，`daemon.sh` 也不调用 `airplane_restore`；旧 `airplane_guard` 接管分支同样不碰 AP_STATE。
- **非 airplane 的 `do_clear_air` 恒为 1**：包括 `guard=0`（旧 `airplane_guard` 的 `return 1` 分支也会先 `rm STATE_DIR/air*`）、force、suspend、normal。
- **restore 先于 force/suspend**：非 airplane 且 AP_STATE 存在时，即使 force 也带出 restore 标志（旧 `airplane_guard` 的 `return 1` 分支先 `airplane_restore`，之后主循环才检查 FORCE_FILE）；Go 路径实际把 `[ "$DAPHASE_GO_DO_RESTORE" = "1" ] && airplane_restore` 放在 force 判断之前，顺序同旧。
- **force 先于 suspend**：`force` 存在时 `do_clear_suspend=0`、`do_disable_hotspot=0`、`phase=force`；`SUSPEND_FILE` 原样保留（无论电池是否 discharging）。旧代码 force 块在 suspend 块之前 `continue`。
- **suspend discharging → normal，不是 force**：force 已在第 3 步检查过；`do_clear_suspend=1` 时 `phase=normal`、`do_disable_hotspot=0`，`daemon.sh` 先 `rm SUSPEND_FILE` + log，再落入正常条件检查。
- **suspend hold 只在 `hotspot_on && owned` 时 disable**：manual 热点或热点已关都不会被 `do_disable_hotspot`；旧代码 `if is_hotspot_on && [ -f "$OWNED" ]; then disable_hotspot; fi`。
- **`do_restore_disabled` 与 `do_restore` 同为 1**：`AIRPLANE_RESTORE=0` 时仍需要 `rm AP_STATE` + 旧日志（由原 `airplane_restore` 完成），只是不恢复射频/热点。
- **`do_restore_hotspot*` 只看 `owner=manual`**：`ours`/`off` 都不补开热点；`AIRPLANE_RESTORE_HOTSPOT=0` 也不补开；`hotspot_on=1` 时只记 `already` 日志。
- **`do_restore` 与 force/suspend 组合**：`restore` 标志是「先做 restore 再进入 force/suspend/normal」；例如 `AP_STATE + suspend + discharging` → `normal + clear_suspend + restore + radio_on…`。
- **`do_clear_suspend` 只在** `!airplane && !force && suspend && battery==discharging` 时为 1；`force + suspend + discharging` 时为 0。
- **airplane manual（`do_air_manual`）与 `do_disable_hotspot` 互斥**；`do_restore_hotspot` 与 `do_restore_hotspot_already` 互斥；`do_restore_disabled` 不与任何 `do_radio_on_*`/`do_restore_hotspot*` 同时为 1（不变量测试锁定）。
- **`--battery-status` 大小写**：旧 sysfs 是 `Discharging`/`Charging`/`Full`/`Not charging`；daemon 归一成小写枚举（未知/缺失 → `unknown`）。Go CLI 只接受小写五枚举；`Discharging` 等原值直接传会 exit 2 → 回落旧块（行为仍同旧版，只是 Go 不生效）。
- **`--ap-owner` 归一**：daemon 把 AP_STATE 里非 `manual|ours` 的 owner 归一为 `off`；旧 `airplane_restore` 本身也只认精确 `manual`，行为一致（原值仍由旧 restore 日志原样回显）。

### 1.4 为什么这些留在 shell（不半改）

- **输入采集**：`airplane_on`（settings/connectivity）、`AIRPLANE_*` 环境/配置、`AP_STATE` 键值、`FORCE_FILE`/`SUSPEND_FILE`/`OWNED` 存在性、电池 sysfs、`is_hotspot_on` 全部由 `daemon.sh` 读取后传 18 个值；Go 不碰文件/环境/命令。
- **动作执行**：`airplane_snapshot`、`disable_hotspot`（含 `airplane` 参数）、`airplane_radio_off`、`airplane_radio_on`、`airplane_restore`（读 AP_STATE 并执行恢复/日志/`enable_hotspot`/`rm OWNED`）、`enable_hotspot`、force 主体、`log`/`log_group`、`write_daemon_state`、`poll_sleep` 全部留在 shell。
- **restore 不拆开复制**：Go 输出 `do_restore_disabled` / `do_radio_on_wifi/bt/data` / `do_restore_hotspot(_already)`，但 `daemon.sh` 只按 `do_restore` 调**原 `airplane_restore`**（它自己读 AP_STATE 并照旧执行 log/disable…）。这些细 flags 由 `daphase_go` 自洽校验 + Go 单测锁定，避免在 shell 里重写一份 restore 分支（见 §7 风险）。
- **条件检查/后续动作**：`ok=1; check_charging; check_temp; ensure_wifi_on; check_location; hotpolicy; idle 自动关闭; share_ifaces 后续; 通知/stats/netmon; 心跳` 全部在 daphase 段之外原样保留。

---

## 2. `daemon.sh` 集成

### 2.1 `daphase_go` 助手

位于 `hotpolicy_go` 之后、`# ---------------- 主循环 ----------------` 之前。18 个位置参数（顺序与 daemon 调用一致）：

```text
airplane_on airplane_guard airplane_off_hotspot airplane_off_wifi airplane_off_bt airplane_off_data
airplane_restore airplane_restore_hotspot ap_state ap_owner ap_wifi ap_bt ap_data
force suspend battery_status owned hotspot_on
```

1. **输入预校验**：16 个布尔参数 ∈ `{0,1}`；`ap_owner ∈ {off,manual,ours}`；`battery_status ∈ {discharging,charging,full,not-charging,unknown}`。否则直接返回 1（不调 Go → 旧块）。
2. `out=$(timeout 10 "${MODDIR:-}/bin/ah-netd" daphase --airplane-on "$a_on" --airplane-guard "$a_guard" ... --hotspot-on "$hs" 2>/dev/null); rc=$?`
   - 仅 `rc=0` 继续；`126|127`（不可执行/找不到）、`124`（timeout）、`2`（参数错）、`1`（写失败）及其它非 0 → 返回 1。
3. **按固定 16 行顺序严格解析**：`set -- phase do_clear_air do_clear_suspend do_snapshot do_disable_hotspot do_air_manual do_radio_off_wifi do_radio_off_bt do_radio_off_data do_restore do_restore_disabled do_radio_on_wifi do_radio_on_bt do_radio_on_data do_restore_hotspot do_restore_hotspot_already`；逐行 `IFS= read -r line`，要求行非空、key 等于当前位置期望 key、恰好 16 行（缺行/多行/换序/多余 key/空行/无 `=` 行 → 返回 1）。未知 key **不接受**（与 hotpolicy 的「未知 key 容忍」不同：daphase 固定 16 行位置校验）。
4. **枚举**：`phase ∈ {airplane,force,suspend_hold,normal}`；15 个 `do_*` 必须全 ∈ `{0,1}`。
5. **与输入完全自洽**（helper 用输入重算期望，任一不符 → 返回 1）：
   - `exp_phase`：`guard && on` → airplane；`fo=1` → force；`su=1 && bat != discharging` → suspend_hold；否则 normal；
   - airplane：`clear_air=0; snapshot=1; disable = hs && (offh || owned || fo); manual = hs && !(…); radio_off_* = 输入 AIRPLANE_OFF_*`；
   - 非 airplane：`clear_air=1; restore=ap; restore_disabled = ap && !rest; radio_on_* = ap && rest && 快照; restore_hotspot(_already) = ap && rest && owner=manual && resth && (hs 已开/未开)`；
   - force：除上述外全 0；suspend_hold：`disable = hs && owned && !airplane`；normal（`suspend && discharging`）：`clear_suspend=1`；否则全 0；
   - 16 项逐一比对（`[ "$p" = "$exp_phase" ] && [ "$c_air" = "$exp_air" ] && … || return 1`）。
6. 全部通过后才写 **`DAPHASE_GO_PHASE`** 与 15 个 **`DAPHASE_GO_DO_*`**（`CLEAR_AIR`/`CLEAR_SUSPEND`/`SNAPSHOT`/`DISABLE_HOTSPOT`/`AIR_MANUAL`/`RADIO_OFF_WIFI`/`RADIO_OFF_BT`/`RADIO_OFF_DATA`/`RESTORE`/`RESTORE_DISABLED`/`RADIO_ON_WIFI`/`RADIO_ON_BT`/`RADIO_ON_DATA`/`RESTORE_HOTSPOT`/`RESTORE_HOTSPOT_ALREADY`）并返回 0；**失败时不写任何结果变量**（harness 用 STALE 哨兵验证）。
7. helper 自身**不写日志/不发事件/不做动作/不碰状态文件/不读热点/不 sleep**（静态断言）；`timeout 10` 只包住 Go 调用。

> 与 hotpolicy 的差别：daphase 多了「位置/顺序严格 16 行」与「18 输入全量自洽」。代价同样是未来改 Go 规则必须同步改 helper 的期望（否则新决策被判不自洽 → 静默回落旧块，安全但退回旧行为；见 §7）。

### 2.2 主循环流程（`# daphase-begin` … `# daphase-end`）

```text
[每轮循环顶部：log_rotate; write_daemon_state（未改）]
# daphase-begin
_dp_go=0
若 DAPHASE_GO 未设/空/1，且 daphase_go 已定义，且 "${MODDIR:-}/bin/ah-netd" 可执行：
    _dp_air_on = airplane_on ? 1 : 0
    _dp_ag/_dp_offh/_dp_offw/_dp_offb/_dp_offd/_dp_rest/_dp_resth = AIRPLANE_* 是否 ==1（默认 1）
    AP_STATE 存在 → _dp_ap=1；逐行读 owner/wifi/bt/data；owner 归一 off|manual|ours；wifi/bt/data 为 1 才 1
    _dp_fo = [ -f FORCE_FILE ]; _dp_su = [ -f SUSPEND_FILE ]
    _dp_bat = 电池 sysfs 归一（Discharging/Charging/Full/"Not charging"/其它→unknown）
    _dp_hs = is_hotspot_on; _dp_owned = [ -f OWNED ]
    daphase_go 18 参成功 → _dp_go=1
_dp_air=0
若 _dp_go=1：
    phase=airplane → _dp_air=1
        log_group air on；DO_SNAPSHOT→airplane_snapshot；
        DO_DISABLE_HOTSPOT→log "→ airplane mode: disabling hotspot…" + disable_hotspot airplane；
        否则 DO_AIR_MANUAL→log_group air manual；
        DO_RADIO_OFF_WIFI/BT/DATA→airplane_radio_off wifi/bt/data
    否则（非 airplane）：
        DO_CLEAR_AIR → [ -f "$STATE_DIR/air" ] && rm -f "$STATE_DIR/air" "$STATE_DIR/air.msg"
        DO_RESTORE   → airplane_restore（原函数）
否则（_dp_go=0）：
    if airplane_guard; then _dp_air=1; fi        # 旧块原文（恢复/接管/日志全在函数内）
若 _dp_air=1 → fail_count=0; write_daemon_state; poll_sleep; continue
dhcp_dns_guard; vip_guard
_dp_force=0
    若 _dp_go=1：phase=force → _dp_force=1
    否则：[ -f "$FORCE_FILE" ] → _dp_force=1
若 _dp_force=1 → 原 force 块（未改）：fail_count=0; softap_no_idle_off; log_group act force;
                 ensure_wifi_on; is_hotspot_on ? apply_alias/refresh_forced_channel/ensure_firewall/
                 clients_apply/portfwd_apply/vpn_ensure : (log + enable_hotspot);
                 share_ifaces → …; stats_tick; netmon_tick; i++; write_daemon_state; poll_sleep; continue
若 _dp_go=1：
    phase=suspend_hold → DO_DISABLE_HOTSPOT→disable_hotspot；log_group act suspend；stats_tick; netmon_tick;
                         write_daemon_state; poll_sleep; continue
    DO_CLEAR_SUSPEND  → rm -f SUSPEND_FILE; log "idle suspend cleared (charger removed)"
否则（_dp_go=0）：
    if [ -f "$SUSPEND_FILE" ]; then 原 case（Discharging→rm+log；*→disable if on+owned; log suspend; …; continue）fi
# daphase-end
[后续：ok=1; check_charging; check_temp; ensure_wifi_on; check_location; hotpolicy; idle；… 全部未改]
```

关键点：

- **旧块原文保留**：`airplane_guard()` / `airplane_restore()` / `airplane_snapshot()` / `airplane_radio_on/off()` 函数体未改；旧 `if airplane_guard; then …`、`[ -f "$FORCE_FILE" ]`、`[ -f "$SUSPEND_FILE" ]` 判定与 force/suspend 主体均保留在 `_dp_go=0` 分支/原位置；`test_hotpolicy.sh` 的静态断言（`if airplane_guard; then` / `if [ -f "$SUSPEND_FILE" ]; then`）仍通过（430/0）。
- **Go 成功时执行的是原动作函数/原文案**：`airplane_snapshot`、`disable_hotspot airplane`、`airplane_radio_off *`、`airplane_restore`、`enable_hotspot`、`log_group` 文案逐字来自旧 `airplane_guard`/force 块；`log`（disable 提示、suspend cleared）文案一致；`fail_count=0`、`write_daemon_state`、`poll_sleep`、`continue` 顺序同旧。
- **非 airplane 的 restore 顺序**：`clear_air` → `airplane_restore`（原函数）→ `dhcp_dns_guard` → `vip_guard` → force/suspend/normal，与旧 `airplane_guard` 非接管分支一致。
- **`do_restore_disabled` / `do_radio_on_*` / `do_restore_hotspot(_already)` 不在主循环单独执行**：它们只用于 helper 自洽 + Go 单测锁定；实际动作由原 `airplane_restore` 按 AP_STATE 完成（`do_restore` 驱动）。见 §7。
- **airplane 接管下不调用 `airplane_guard`**：原函数保留用于回落；Go 路径把其动作/日志在 `phase=airplane` 分支逐项复刻（测试用 trace 锁定顺序）。
- **gate 通过但 Go 失败**：输入采集已经读过 airplane_on/is_hotspot_on/AP_STATE/电池（只读）；随后旧 `airplane_guard` 会再读一次（`airplane_on`、`airplane_guard` 内部 `is_hotspot_on`/`airplane_restore` 等），旧 force/suspend 也会再读文件；只多少量只读操作，行为同旧。`DAPHASE_GO=0`/无 bin/helper 未定义时不会预采集，零额外读取。
- **`_dp_air` / `_dp_force` 变量**：`_dp_air=0` 在 airplane 段前初始化；`_dp_force=0` 在 `dhcp_dns_guard; vip_guard` 之后初始化（airplane 早退时未赋值，harness 视作 0）。
- **每实例首次决策观测行（lead 集成时追加，位于 `# daphase-end` 之后、抽取块之外）**：`_dp_logged` 默认 0；每进程首次决策后记一行 `log "· daphase: Go path active (phase=$DAPHASE_GO_PHASE)"`（Go 路径）或 `log "· daphase: shell fallback"`（回落），随后 `_dp_logged=1`。只写日志、不参与决策/动作；`tests/test_daphase.sh` 的 `daphase-begin..end` harness 不包含该段（不影响 24 行分支/12 行回落断言），静态断言不锁定它。

### 2.3 开关与回落矩阵

| 情形 | 行为 |
| :--- | :--- |
| `DAPHASE_GO` 未设 / 空 / `=1` | 尝试 Go（门卫：`command -v daphase_go` + `[ -x "${MODDIR:-}/bin/ah-netd" ]`） |
| `DAPHASE_GO=0`（或 `=2` 等非 `1`） | 不调 Go；直接旧 `airplane_guard` / `[ -f "$FORCE_FILE" ]` / `[ -f "$SUSPEND_FILE" ]` |
| helper 未定义（只 eval 旧块/旧测试） | `command -v` 失败 → 旧块 |
| `bin/ah-netd` 缺失/不可执行 | `[ -x ]` 失败 → 旧块，不调 Go |
| Go exit 126/127 / 124(timeout) / 2 / 1 / 其它非 0 | `daphase_go` 返回 1 → 旧块；只尝试一次 |
| stdout 空/截断/多行/换序/未知 key/坏 phase/非 0\|1/与 18 输入任何不自洽 | 返回 1 → 旧块；只尝试一次；stderr 丢弃、stdout 被捕获 |
| Go 输出合法（16 行） | 按 `DAPHASE_GO_PHASE` + `do_*` 执行原动作；helper 已校验自洽 |
| 旧逻辑 | 原文保留；`DAPHASE_GO=0`、无 bin、helper 缺失、Go 坏输出走同一路径 |

### 2.4 未改清单（明确边界）

- `airplane_guard` / `airplane_restore` / `airplane_snapshot` / `airplane_on` / `airplane_radio_on` / `airplane_radio_off` 函数体；
- force 块主体（`softap_no_idle_off` / `log_group act force` / `ensure_wifi_on` / `apply_alias` / `refresh_forced_channel` / `ensure_firewall` / `clients_apply` / `portfwd_apply` / `vpn_ensure` / `enable_hotspot` / `share_ifaces` / `stats_tick` / `netmon_tick` / `write_daemon_state` / `poll_sleep`）；
- 旧 `SUSPEND_FILE` case（`Discharging` rm+log；`*` disable-if-owned + log_group suspend + stats/netmon/write/poll/continue）；
- `check_charging` / `check_temp` / `ensure_wifi_on` / `check_location`；
- hotpolicy 决策段与 `hotpolicy_go`；
- idle 自动关闭块（`ok=1 && is_hotspot_on && OWNED && limit_on IDLE_OFF_MIN`）、share 后的别名/防火墙/客户端/端口/VPN/DHCP/VIP、通知/stats/netmon/心跳/banner；
- `CLOSE_CONFIRM` 默认值、`POLL_INTERVAL`、`poll_sleep`。

---

## 3. 开销 / 后续

- **每轮多 1 个 Go 子进程**：`daemon` 主循环默认 `POLL_INTERVAL=30s`（~2 次/分钟），`ah-netd daphase` 是 flags 解析 + 纯内存决策 + 16 行输出，毫秒级；helper 额外做 18 入参校验 + 16 行 shell 自洽校验（无 fork，除 `command -v`/`[ -x ]`/`timeout`）。真机耗时由 lead `time` 量化（§6）。
- **回落不增加 Go 进程**：`DAPHASE_GO=0`/无 bin/helper 缺失直接旧块；异常回落（Go 失败）只多一次只读输入采集。
- **后续 TODO（未做）**：把 `airplane_on`/AP_STATE/电池等采集也做成 Go 输出，或把整段优先级逻辑搬进常驻 Go；当前只接纯决策，避免半改 shell 动作。
- 二进制体积：`daphase.go` 只用 `fmt`/`os`/`strings`，无新依赖；`bin/ah-netd` 本轮未重建（由 lead 构建后 `test_netd.sh` 大小上限检查）。

---

## 4. 测试

### 4.1 Go（Windows 本机 + Go 1.27.5；`GOTOOLCHAIN=local`；Go 在 `%TEMP%\go\bin`，未改系统 PATH）

- `gofmt -l src/ahnetd/daphase_test.go src/ahnetd/daphase.go` → 空；`go vet ./...` → rc 0；`go test ./... -count=1` → **ok ahnetd**（约 5.5s）。
- 全包 `-v` 统计：**119 PASS / 0 FAIL / 4 SKIP**（基线 105 PASS / 4 SKIP；本轮 +14 个顶层测试；4 skip 为既有 Linux-only：`TestProcSelfOnLinux`、`TestRunReconcileTimeoutKillsChild`、`TestRunReconcileCanceled`、`TestWakeWaitInotifyLinux`）。
- 新增 `src/ahnetd/daphase_test.go`（14 个顶层函数 + 75 个子测试）：
  - `TestParseDaphaseArgs`：空 args 默认值全等、完整 18 flags（空格形式）、`--flag=value` 形式、全部 owner/battery 枚举、重复 flag 后者生效；**45 组坏参**（各 bool 的 `2`/`-1`/`yes`/`true`/空/缺值、inline 坏值、坏 owner 含大小写、坏 battery 含 `Discharging`/`not_charging`/`unknown `、未知 flag、位置参数、`--force --owned` 缺值等）。
  - `TestDaphaseDefaults`：`AirplaneGuard/AirplaneOff*/AirplaneRestore/AirplaneRestoreHotspot=true`、其余 false、owner=off、battery=unknown；默认决策 = `normal + do_clear_air`；仅 `--airplane-on 1` → `airplane + snapshot + 三射频 off`。
  - `TestDaphaseAirplaneGuard`（14 分支）：guard+on 接管（热点开/关）、`off_hotspot=0` 手开保留、`owned`/`force` 触发 disable、射频各旗标、全 0、force+suspend+discharging 仍 airplane、AP_STATE 存在不 restore、guard=0、on=0、guard=0+force、guard=0+AP_STATE 非接管恢复。
  - `TestDaphaseAirplaneRestore`（13 分支）：AP_STATE 不存在 no-op；manual 三射频+重开；已开 already；RESTORE_HOTSPOT=0；owner=ours/off；快照全 0；RESTORE=0（热点开/关）；restore+force；restore+force+disabled；restore+suspend discharging（clear→normal）；restore+suspend hold。
  - `TestDaphaseForcePriority`（9 分支）：force+suspend charging/full/unknown/discharging、force 单独、force+owned 热点、airplane 优先于 force、guard=0+force 等。
  - `TestDaphaseSuspend`（10 分支）：discharging 清→normal（owned/manual）、charging hold+disable/不 disable、热点关、full/not-charging/unknown、suspend=0+discharging/charging。
  - `TestDaphaseNormal`（4 分支）：默认、热点开 owned、discharging 无 suspend、全旗标关。
  - `TestDaphaseStateTable`（6 行速查）：airplane>force>suspend>normal 主路径。
  - `TestDaphaseMatchesOldShellSemantics`：`oldShellDaphaseRef` 逐分支直译旧 `airplane_guard`/`airplane_restore`/`FORCE_FILE`/`SUSPEND_FILE`；穷举 **16 个 bool^2^16 × 3 owner × 5 battery = 983040 组** → **0 差异**（日志：`daphase old/new differential: 983040 cases, 0 diffs`）。
  - `TestDaphaseInvariants`：同一 983040 组独立不变量（phase 枚举与优先级、clear_air/snapshot/clear_suspend 公式、disable/manual 条件、restore/radio_on/restore_hotspot 条件、互斥/组合约束）→ **0 违规**。
  - `TestFormatDaphaseResult`：全 1 决策的 16 行逐字期望；全 0 的 16 行顺序；15 个字段逐个单 true 防错位；4 种 phase 前缀；trailing newline 恰好 1 个。
  - `TestDaphaseEnumCovered`：全矩阵里 4 phase 均出现、15 个 `do_*` 都能为 1、key 集合恰为 15 个。
  - `TestRunDaphaseCLI`：19 组精确 stdout（含默认/airplane 接管/手开/射频混合/force 优先/suspend 清除/suspend hold disable/manual/off/unknown/restore manual/already/disabled/force/guard=0/restore_hotspot=0/owner=ours/inline 全量）；16 行结构校验（key 顺序、值 0|1、phase 枚举、单个 trailing newline）；**32 组坏参** → exit 2 且 stdout 空。
  - `TestDaphaseMainDispatch`：`realMain(["daphase","--force","1"])` → rc0 + 16 行；坏参 → rc2 无 stdout；`--help` 含 daphase 描述并保留 hotpolicy/dnsstate/vpnstate/wakewait。
- 临时 host binary（Linux/amd64，仓库外 `/tmp/ah-netd-daphase`，未改 `bin/`）：`--help` 含 `daphase`；`daphase --force 1` → `phase=force` 16 行；`--airplane-on 2`/`--ap-owner root`/`--battery-status Charging` → exit 2 无 stdout。

### 4.2 Shell（WSL Ubuntu `dash`；`tests/test_daphase.sh` 以 fake ah-netd 为主 + 可选真实 binary）

| 测试 | 改前基线 | 改后 | 备注 |
| :--- | ---: | ---: | :--- |
| `sh -n daemon.sh` / `tests/test_daphase.sh` / `tests/test_netd.sh` | rc0 | **rc0** | `dash -n`；`test_daphase.sh` 内含 `dash -n` 自检 |
| `tests/test_daphase.sh`（新，fake） | — | **512/0** | 静态契约 + helper 直调 + 24 行 Go 主循环分支表 + 12 行旧块回落 + 门卫 + 坏 KV/坏 rc；不依赖 Go 二进制 |
| `tests/test_daphase.sh` + `AH_DAPHASE_REAL_BIN=/tmp/ah-netd-daphase` | — | **615/0** | 同一张 24 行 Go 分支表走真实 linux/amd64 二进制 + 裸 CLI 契约（--help/force/airplane/force 优先/suspend clear/restore already/坏参 exit2） |
| `tests/test_netd.sh` | 212/0 | **259/0** | +47：文件清单 2 + SRC/GOCODE 纳入 daphase.go + 子命令/结构/4 phase/16 KV/18 flags/usage |
| `tests/test_hotpolicy.sh` | 430/0 | **430/0** | 旧块/门卫/hotpolicy 静态断言未回归（含 `if [ -f "$SUSPEND_FILE" ]; then`） |
| `tests/test_dnsstate.sh` | 430/0 | **430/0** | main.go usage 保留旧子串 |
| `tests/test_wakewait.sh` | 175/0 | **175/0** | main.go usage 保留 `...|wakewait]` |
| `tests/test_vpnstate.sh` | 200/0 | **200/0** | main.go usage 保留 `vpnprobe|vpnstate|pathprobe|vipprobe|stop` |
| `tests/test_pathvip_probe.sh` | 278/0 | **278/0** | main.go usage 保留 `pathprobe|vipprobe|stop` |
| `tests/test_ownership.sh` | 69/0 | **69/0** | daemon 写入边界未变 |
| `tests/test_log_archive.sh` | 141/0 | **141/0** | log_rotate 未动 |
| `tests/test_soak.sh` / `tests/test_supervisor.sh` | 44/0 / 19/0 | **44/0 / 19/0** | 未受影响 |

> 以上为 WSL Ubuntu `dash` 实跑值；另在 Windows MSYS（Git `sh`）复跑 `tests/test_daphase.sh` 默认套件亦 **512/0**。`tests/test_daphase.sh` 的 `sleep` 只由系统 `timeout`/harness 间接使用。

`tests/test_daphase.sh` 覆盖要点：

- **静态**：`daphase.go` 18 flags / 4 phase 常量 / 5 battery + 3 owner 枚举 / 默认值（去空白逐项）/ 分支条件（airplane guard 与 restore 全分支、force 先于 suspend 的行号顺序）/ 16 KV 逐 key + `fmt.Fprintf` 行号递增顺序 / 退出码 / 纯函数无 exec/网络/文件 IO/策略/第三方包；`daphase_test.go` 14 个测试名 + 差分/不变量/`1<<16` 等关键字面量；`main.go` 子命令 + usage（保留旧子串）；`test_netd.sh` 引用；`daemon.sh`：`daphase_go` 18 入参逐项、`timeout 10`、16 行 set 顺序、key 对位、恰好 16、phase/do 枚举、自洽公式（phase/airplane/restore/suspend）、16 个结果变量、helper 不调动作/日志/不 grep；门卫行、`_dp_go=1`、各 phase 派发与 `DAPHASE_GO_DO_*` 使用、原动作函数名、原日志文案、旧块关键行原文、`airplane_guard`/`airplane_restore` 原文、hotpolicy 回归标记、`check_*`/idle 保留、`grep -q` 仍 3 处、决策段无 grep。
- **helper 直调**（抽取 `daphase_go` 单独调用，STALE 哨兵断言失败不写变量）：9 组合法（normal/airplane/manual/suspend_hold disable/suspend discharging/force/restore manual/restore disabled/restore already）逐字断言 16 结果变量与 fake 收到的 18 参；18 个位置逐一传坏值 → rc1、结果保持 STALE、不调 Go；坏 KV 20 组（空、缺行、多行、换序、未知 key、空行、坏 phase、坏 bool、空 bool、phase 不符、clear_air/snapshot/clear_suspend/disable/restore/radio_off 不符）+ rc 1/2/42/124/126/127 → rc1、STALE、只调 Go 一次；无结尾换行合法输出仍采用（前向兼容）。
- **主循环 harness**：`sed` 抽取 `# daphase-begin`..`# daphase-end`，桩掉所有动作/日志/状态/sleep 函数并记录 trace（`airplane_guard` 桩按 `HP_OLD_GUARD_RC` 返回）；仅测试用把块内电池 sysfs 路径重定向到 fixture 文件（逻辑不变）；`while` 包裹把 `continue` 转成 iter 计数（1=落入正常，2=早退 continue）。
  - **24 行 Go 分支表**：airplane 接管（默认 disable / 热点关 / manual / 射频混合 / force 触发 disable / airplane 优先于 force+suspend）、normal（clear_air）、guard=0+on、restore（manual / already / 关闭 / ours / +force / +suspend discharging / +suspend hold）、force（关→enable / 开 owned→apply_alias… / 优先于 suspend charging / 优先于 suspend discharging）、suspend hold（owned disable / manual 不 disable / 热点关 / not-charging / 未知）、suspend discharging（clear→normal）、DAPHASE_GO 未设默认走 Go。每行断言 `STATE`（phase/fail_count/dp_air/dp_force/dp_go/iter）、动作/日志 trace、Go 参数逐字一致/恰好 1 次；关键行附带 `SUSPEND_FILE`/`STATE_DIR/air` 等文件清理断言。
  - **12 行旧块回落**：`DAPHASE_GO=0` 的 airplane/force/suspend hold/suspend clear/normal、坏 KV+force、坏 KV+airplane、rc=126+force、`DAPHASE_GO=2`、无 bin、helper 未定义、`DAPHASE_GO=0 + force+suspend+discharging`（旧 force 优先不清 suspend）；断言 `_dp_go=0` 的 STATE、旧块 trace（`airplane_guard` 调用、`[ -f FORCE_FILE ]`、旧 suspend disable/log）、Go 调用次数（坏 KV/rc 为 1 次，门卫失败为 0 次）。
  - **真实 binary（可选）**：裸 CLI 8 项 + 同一 24 行 Go 表（Go 参数/trace/STATE 三断言）在真实 linux/amd64 二进制上复跑；真实输出若被 helper 判不自洽会回落旧 trace → 立即失败。

### 4.3 未执行 / 说明

- **未真机运行**；未构建/部署 `bin/ah-netd`；未改版本/module.prop/manifest/README/docs 索引；未 commit；未跑全量 `tests/run.sh`。
- 真实 binary 对齐用仓库外临时构建：Linux/amd64 `/tmp/ah-netd-daphase`（WSL），`bin/ah-netd` 未动；Windows/amd64 exe 亦可作为 `AH_DAPHASE_REAL_BIN`（MSYS 下）。
- `tests/test_daphase.sh` 需要 GNU/coreutils `timeout`（Windows 用 Git `usr/bin/timeout` 引导，同 `test_hotpolicy.sh`）；默认 fake 套件不依赖 Go 工具链。
- harness 中 `airplane_restore`、`airplane_snapshot`、`airplane_radio_off/on`、`disable_hotspot`、`enable_hotspot` 等为桩（记录调用，不执行真实系统动作）；原函数体未改，依赖既有测试/真机验证（§6）。电池 sysfs 路径仅在测试副本中被 sed 重定向。
- `daphase-end` 之后 lead 追加的 `_dp_logged` 首次观测日志（`· daphase: Go path active (phase=…)` / `· daphase: shell fallback`）不在 `daphase-begin..end` 抽取块内，未纳入 harness 或静态断言（只写日志、不参与决策；见 §2.2/§6）。
- 未跑全量；并行任务对 `daemon.sh`/`src/ahnetd` 的其它改动以最终集成 diff 为准。

---

## 5. 变更文件

- `src/ahnetd/daphase_test.go`（新，~1600 行）：14 个顶层测试 / 75 子测试（含 983040 组旧/新穷举差分 + 983040 组不变量 + 19 组 CLI 精确 stdout + 32 组坏参 + 45 组参数解析坏参）。
- `tests/test_daphase.sh`（新）：静态契约 + helper 直调 + 主循环 harness（24 行 Go 分支 + 12 行旧块回落）+ 可选真实 binary（fake 512/0、real 615/0）。
- `tests/test_netd.sh`：文件清单加 `src/ahnetd/daphase.go src/ahnetd/daphase_test.go`；SRC/GOCODE 纳入 `daphase.go`；+47 条 daphase 子命令/结构/4 phase/16 KV/18 flags/usage 断言（212→259/0）。
- `docs/65-daphase-go.md`（本文）。
- 未由本子任务改动：`src/ahnetd/daphase.go`、`src/ahnetd/main.go`、`daemon.sh`（由 lead/daphase-finish 实现，本子任务只写测试/文档并按最终版验证）、版本、`bin/ah-netd`、manifest、README/docs 索引。

---

## 6. 真机验证建议（lead）

1. `sh tools/build-netd.sh` 重建并部署 `bin/ah-netd`；`ah-netd --help` 应列出 `daphase`（usage `... [daphase|--version|--check|decide|hotpolicy|...]`）。裸跑：
   ```sh
   ah-netd daphase; echo rc=$?
   # 期望 16 行：phase=normal / do_clear_air=1 / 其余 0
   ah-netd daphase --airplane-on 1 --hotspot-on 1; echo rc=$?
   # 期望 phase=airplane / do_snapshot=1 / do_disable_hotspot=1 / do_radio_off_{wifi,bt,data}=1
   ah-netd daphase --force 1 --suspend 1 --battery-status discharging; echo rc=$?
   # 期望 phase=force / do_clear_air=1 / do_clear_suspend=0（force 优先）
   ah-netd daphase --suspend 1 --battery-status discharging; echo rc=$?
   # 期望 phase=normal / do_clear_air=1 / do_clear_suspend=1
   ah-netd daphase --ap-state 1 --ap-owner manual --ap-wifi 1 --hotspot-on 1; echo rc=$?
   # 期望 phase=normal / do_restore=1 / do_radio_on_wifi=1 / do_restore_hotspot_already=1
   ah-netd daphase --airplane-on 2; echo rc=$?   # 期望 stderr + rc=2、无 stdout
   ```
2. 重启 daemon（`tools/killdaemon.sh` + 服务/supervisor 拉起，按 lead 常规流程）；确认 `auto_hotspot.log` 无 `daphase:` stderr 噪音、`daemon.json` 快照/心跳同旧格式；`daphase_go` 在正常路径应返回 0（若无误，旧 `airplane_guard` 不再被直接调用）。每实例首次决策后应见一行观测日志 `· daphase: Go path active (phase=…)`（Go 路径）或 `· daphase: shell fallback`（回落），之后不再重复（`_dp_logged`）。
3. **airplane 真机**（最高风险，优先）：记录进入前 `AP_STATE`/热点/`AIRPLANE_OFF_*`/`OWNED`/`FORCE_FILE` 状态 → 打开飞行模式，等 daemon 下一拍（30s）：
   - 日志应逐字同旧：`· ✈ airplane mode on: hotspot held off, radios released` → snapshot →（热点开且默认）`→ airplane mode: disabling hotspot (force mode overridden)` + disable_hotspot airplane；三射频按 `AIRPLANE_OFF_*` 关闭；
   - 核对 `AP_STATE` 内容与旧一致（owner/force/wifi/bt/data）；`STATE_DIR/air` 不应被清（airplane 接管不清）；`fail_count` 归 0；
   - `AIRPLANE_OFF_HOTSPOT=0` 且手动热点（无 owned、无 force）→ 应只 `log_group air manual`、热点保留；
   - `force` 存在时仍 airplane 接管且热点被 disable（`force` 参与 disable 条件）。
4. **离开飞行模式 / restore 真机**：关闭飞行模式，等下一拍：
   - `AP_STATE` 存在 → `· ✈ left airplane mode, restoring: hotspot=… force=… wifi=… bt=… data=…`；按快照恢复 wifi/bt/data（`airplane_radio_on` 日志）；owner=manual + RESTORE_HOTSPOT=1 时，热点关 → `· restoring the manually-opened hotspot` + enable_hotspot + rm OWNED；热点已开 → `· hotspot is already back on`；`AIRPLANE_RESTORE=0` → `· restore disabled (AIRPLANE_RESTORE=0)`（只 rm AP_STATE）；owner=ours/off 不补开；
   - `STATE_DIR/air` 去重标记应被清掉（下次进飞行模式还能重新记日志）；
   - `AP_STATE + force` 同时存在 → 先 restore 日志/动作，再进 force 块（`force mode …`）。
5. **force 真机**：`touch FORCE_FILE`（建议强制热点关/开各一次）→ 日志 `· force mode (ignoring charge/temperature/location conditions)` → `ensure_wifi_on` →（关时）`→ force mode: hotspot is off, enabling again` + enable；开时 apply_alias/refresh/ensure_firewall/clients_apply/portfwd/vpn_ensure；`fail_count` 归 0；`SUSPEND_FILE` 存在时也不应被清/不 hold/不 disable。
6. **suspend 真机**：准备 `SUSPEND_FILE`（可按既有 soak/idle 流程或用 `touch` 模拟）：
   - 电池 `Charging/Full/Not charging` → 日志 `· idle-off suspended, waiting for the charger to be removed`；仅当 `hotspot_on && OWNED` 时 `disable_hotspot`（manual 热点不关）；`SUSPEND_FILE` 保留；
   - 拔掉充电器（`Discharging`）→ 下一拍 `idle suspend cleared (charger removed)`、`SUSPEND_FILE` 删除、**落入正常检查**（随后若条件满足会重新 enable）；`fail_count` 语义同旧；
   - `force + suspend + discharging` → force 优先，`SUSPEND_FILE` 仍在、日志不应出现 `idle suspend cleared`。
7. **normal 真机**：无 force/suspend/airplane 时 `STATE_DIR/air` 若存在应被清除；条件检查/hotpolicy/idle 流程不应有任何变化（对照 1.98 日志）。
8. **回落演练**：
   - `DAPHASE_GO=0`（环境/配置）→ 行为应同 1.98 旧代码：`airplane_guard`/force/suspend 旧路径，Go 不被调用（无 `daphase:` stderr、无额外耗时）；恢复后 Go 生效；
   - 用不认 `daphase` 的旧二进制（exit 2）/把 `bin/ah-netd` 换成坏输出 wrapper（exit 126/127 或坏 KV）→ 自动回落旧块，`airplane`/force/suspend 行为/日志同旧；观察无动作丢失、无重复 disable、无重复/缺失日志；
   - helper 自洽失败时最多多一次只读采集；观察无明显延迟。
9. **耗时观测**：`time ah-netd daphase ...`（预期 ms 级）；连续观察 `daemon.sh` 每轮耗时/CPU（30s 轮询 + 1 Go 子进程）；异常慢可 `DAPHASE_GO=0` 回旧块定位；确认 `bin/ah-netd` 大小仍在 `test_netd.sh` 上限内。
10. **回归/CI**：`go test ./...`、`sh tests/test_daphase.sh`（可设 `AH_DAPHASE_REAL_BIN=<linux host ah-netd>`）、`sh tests/test_netd.sh`、`sh tests/test_hotpolicy.sh`、`sh tests/test_dnsstate.sh`、`sh tests/test_wakewait.sh`、`sh tests/test_vpnstate.sh`、`sh tests/test_pathvip_probe.sh`、`sh tests/test_soak.sh`、`sh tests/test_supervisor.sh`、`sh tests/test_ownership.sh`、`sh tests/test_log_archive.sh`；`sh -n daemon.sh`。

---

## 7. 风险 / 未做（诚实清单）

1. **真机未验证（未 SSH）**：未构建/部署 `bin/ah-netd`；Android toybox 下 `timeout 10 ah-netd daphase` 耗时、mksh 的 `local`/`read`/`${10}` 行为未在设备实测。逻辑已在 Go 单测（983040 组差分 + 983040 组不变量）、WSL dash harness（512 断言 fake；615 断言真实 linux/amd64 二进制）上对齐；可随时 `DAPHASE_GO=0` 回旧块。
2. **airplane 动作在 Go 路径是「主循环复刻」而非调用旧 `airplane_guard`**：旧 `airplane_guard()` 函数保留仅用于回落；Go 成功时由 `phase=airplane` 分支逐项调用 `airplane_snapshot`/`disable_hotspot airplane`/`airplane_radio_off *`/`log_group`/`log`。若未来只改旧 `airplane_guard` 不改 Go 分支，两条路径可能漂移；`tests/test_daphase.sh` 的 trace/文案/动作顺序断言与 `test_hotpolicy` 静态断言会提醒。当前顺序/文案/参数与旧函数逐项一致。
3. **restore 细 flags 不单独执行**：`do_restore_disabled` / `do_radio_on_wifi|bt|data` / `do_restore_hotspot(_already)` 由 helper 自洽 + Go 单测锁定，但主循环只按 `do_restore` 调用**原 `airplane_restore`**（它重读 AP_STATE 并执行原逻辑）。若 AP_STATE 在 Go 决策与 `airplane_restore` 调用之间被外部改写，实际恢复按调用时文件内容执行（旧代码也是调用时读文件；窗口在单轮循环内，极小）。这也是避免在 shell 重写 restore 的取舍。
4. **helper 是全量自洽校验**：18 入参全部重算期望 16 项并与 Go 输出逐项比对。好处是坏 KV/误判不会错误关热点、关射频、清 `SUSPEND_FILE` 或误 `restore`；代价是**未来若改 Go 决策规则，必须同步改 helper**，否则新决策会被判不自洽 → 静默回落旧块（安全但退回旧行为）。当前规则由 983040 组差分 + harness 24 行锁定。
5. **旧块原文保留但多了一层分支包裹**：`if airplane_guard; then _dp_air=1; fi` 在 `_dp_go=0` 的 `else` 内；force 判定变成 `_dp_force`（回落分支仍是 `[ -f "$FORCE_FILE" ]`）；旧 suspend 块在 `if [ "$_dp_go" = "1" ] … else … fi` 的 `else` 内。旧行/文案未改；`test_daphase.sh` 静态断言 + `test_hotpolicy.sh` 430/0 锁定。
6. **回落异常路径多一次只读采集**：门卫通过但 helper 失败时，先为 Go 读 `airplane_on`/AP_STATE/电池/`is_hotspot_on`/FORCE/SUSPEND/OWNED，随后旧 `airplane_guard`/force/suspend 再读（只读）；`DAPHASE_GO=0`/无 bin/helper 未定义路径无此额外读取。仅罕见异常路径，未为此改旧块。
7. **电池/owner 归一假设**：daemon 只把 `Discharging`→discharging、`Charging`→charging、`Full`→full、`Not charging`→not-charging、其它/缺失→unknown；`AP_STATE` owner 非 `manual|ours` → `off`。旧代码对其它值的行为（suspend `*)`→hold；restore owner 非 manual→不补开）与之一致。若厂商 sysfs 出现 `Not charging` 的不同空格/大小写，两边都会归 unknown → hold（旧 `case` 也只匹配 `Discharging`，所以行为仍一致）。
8. **`DAPHASE_GO` 未加入 `read_cfg` / config schema**：同 `HOTPOLICY_GO`/`DNS_STATE_GO`/`VPN_STATE_GO` 模式；开关可来自环境或配置；`DAPHASE_GO` 未设或空 → 默认 1；`=0`/`=2` 等非 1 → 旧路径；若配置出现同名键会覆盖环境。
9. **`do_clear_air` 依赖 `[ -f "$STATE_DIR/air" ]`**：Go 输出 `do_clear_air=1` 时主循环仍按旧语义仅当标记存在才 `rm -f "$STATE_DIR/air" "$STATE_DIR/air.msg"`；airplane 接管不产生 clear_air。测试覆盖文件存在/保留。
10. **`airplane_on` 在 Go 路径只调一次**：旧路径中 `airplane_guard` 内部再调 `airplane_on`；Go 路径用采集值 `_dp_air_on` 传给决策。若在单轮内飞行模式开/关切换，下一轮（30s 后）才生效，与旧代码单轮内读取时机的差异可忽略（旧代码在 `airplane_guard` 时读、紧接着判断；Go 路径在采集时读、紧接着判断）。
11. **测试 harness 仅覆盖纯决策段 + 桩**：`airplane_snapshot`/`airplane_restore`/`airplane_radio_*`/`disable_hotspot`/`enable_hotspot`/`log_group`/`is_hotspot_on` 在 harness 中为桩；它们自身未改，依赖既有测试与真机（§6）。电池 sysfs 路径仅在测试副本中被 sed 重定向到 fixture（真实路径未改）。
12. **测试依赖**：`tests/test_daphase.sh` 需要 GNU/coreutils `timeout`（Windows 用 Git `usr/bin/timeout` 引导，同 `test_hotpolicy.sh`）；真实 Go 对齐需 `AH_DAPHASE_REAL_BIN`。默认 fake 套件不依赖 Go 二进制；WSL dash 已跑（§4.2）。
13. **未跑全量 / 工作树并行改动**：按要求未跑 `tests/run.sh` 全量；未 commit、未改版本/module.prop/manifest/README/docs 索引；`daemon.sh` 的最终接入以 lead/daphase-finish 定稿为准。本测试/文档最终按 **75006 字节 / 2026-12-20 17:20:56** 版复跑通过（该版在 17:08:23 的 helper+决策段定稿之上，仅在 `daphase-end` 之后追加了 `_dp_logged` 首次观测日志，未改决策/动作/文案；fake 512/0、real 615/0、test_hotpolicy 430/0、test_netd 259/0）。

---

## 8. lead 集成后记（1.99）【§lead 待补】

（由 lead 在集成/真机验证后补：`bin/ah-netd` 新大小与 sha、裸跑 `daphase` 输出/耗时、airplane 真机进入/离开/restore 日志与 `AP_STATE`/`STATE_DIR/air`、force 优先/suspend hold/discharging 现场、`DAPHASE_GO=0`/旧二进制/坏 KV 回落演练、全量或相关测试完成结果、风险复核与遗留项。）

**lead 真机待补占位（§lead）**：

- [ ] `bin/ah-netd` 构建/部署 sha、manifest/buildId、`ah-netd --help` 含 daphase
- [ ] `ah-netd daphase` 裸跑 16 行/退出码/耗时（ms）
- [ ] airplane 进入：`airplane_guard` 等价的日志/snapshot/disable/radio off、`AP_STATE`、`STATE_DIR/air` 保留
- [ ] 离开 airplane：restore（manual/已开/disabled/ours）、`STATE_DIR/air` 清除、force 情形
- [ ] force 优先于 suspend（charging/discharging 两种）现场日志与 `SUSPEND_FILE` 保留
- [ ] suspend hold（owned disable / manual 不 disable）与 discharging 清除→normal 现场
- [ ] `DAPHASE_GO=0`、旧二进制（exit2）、坏 KV/126 回落旧块现场
- [ ] 相关测试/全量结果与 `daemon.json`/smoke 观察

---

## 8. lead 真机后记（1.99）

设备 2026-12-20 17:22 部署 1.99（`ah-netd` sha `edff90cf…`、manifest files=167 / buildId `99-20261220T092500Z-nogit`；`smoke --live` 163/0——重启后 VPN absent，部分检查项减少），`ah-netd --help` 出现 daphase，`bin/ah-netd daphase --force 1 --owned 1 --hotspot-on 1` 输出 phase=force + 15 个 do_*。
- **默认 Go 路径（force 模式，17:23 起）**：启动日志 `· decision: hotpolicy=1 daphase=1 (1=Go, 0=shell fallback)`；`· daphase: Go path active (phase=force)`（17:27:01 / 17:31:23 / 17:33:31 三次重启后均出现）；force 分支/热点/PC 正常；daemon 29492。→ `_dp_force` 由 Go phase 驱动、helper 返回成功。
- **HOTPOLICY_GO=0 回落**（17:30:06）：临时新行追加 `HOTPOLICY_GO=0`（注意 config 末尾无换行，必须 `printf '\nHOTPOLICY_GO=0\n'`；否则粘到 `NETCTL_EVERY=4` 导致校验 error）；启动日志 `hotpolicy=0 daphase=1`；移 force 一拍：`✗ no charger connected` → `(1/2, charge), hotspot kept`（旧 hotpolicy shell 块）；`daphase: Go path active (phase=normal)`；还原后 `hotpolicy=1 daphase=1`、config 113/0/0、force=1、audit sync。
- **DAPHASE_GO=0 回落**（17:30:57）：追加 `DAPHASE_GO=0`；启动 `hotpolicy=1 daphase=0`；移 force 一拍：`(1/2, charge), hotspot kept` + `· daphase: shell fallback`；还原 `daphase=1`、config 113/0/0、audit sync；PC 正常。
- **suspend**（17:33:57–17:34:57）：检查发现 `/sys/class/power_supply/battery/status` 是 **0444 只读**，`dumpsys battery set` 改不了 daemon 读的 sysfs 状态 → 无法在真机造出 `suspend && 非 Discharging` 的 `suspend_hold`。两次（owned 缺/有）创建 SUSPEND_FILE + 移 force 时真实 status=Discharging → Go 输出 `normal + do_clear_suspend=1`：真机日志 `idle suspend cleared (charger removed)`（17:34:24、17:34:54）→ 随后 `(1/2, charge)` debounce；热点保持；还原 force/owned/suspend、audit sync。→ **suspend clear 真机路径**；`suspend_hold`（含 disable）仅 Go 表/离线 harness 覆盖。
- **airplane**：真机未演练（会切飞行模式/射频、断网）；Go 表 + `test_daphase` harness 覆盖全部 airplane 分支；`AIRPLANE_GUARD=0`/`AIRPLANE_OFF_*`/restore 未真机。
- 其它：两次重启后外部 VPN 未自动重连（vpn=absent/no tun）、upstream 223.5.5.5 fail-open；hotspot 网段变化（10.119.89→172.26.197→10.127.74），SSH 用 `192.168.1.1`。详见 docs/66。

### 1.99 夜补记（21:16–21:19）：keep-manual 与 airplane 真机

- **keep-manual**（hotpolicy）21:17:35：dumpsys 模拟充电（wireless 1 / status 2 / level 80 → `on charger (2), battery 80% > 50% (8.46W)`）；移 force+owned（OWNED 缺失）→ 等 action 日志再还原（教训：若在 charge 日志后立刻 touch OWNED，daemon 尚未走到 hotpolicy 会看到 OWNED → 误成 keep-ours；首轮 21:17:05 即如此）；正确一轮：`conditions met, hotspot was opened manually, leaving it alone`；热点保持、audit sync、PC 正常。→ **hotpolicy 7 个 action 真机全覆盖**：enable/keep-ours/keep-manual/debounce/disable/skip-manual/idle-off。
- **airplane**（daphase Go 路径）21:17:59–21:18:47：用 **settings-only** `settings put global airplane_mode_on 1`（不触发系统飞行广播；airplane_on() 读 settings；避免切基带/系统 UI）→ 21:18:01 `· ✈ airplane mode on` + `snapshot before airplane mode: hotspot=ours force=1 wifi=1 bt=1 data=1` + `→ airplane mode: disabling hotspot (force mode overridden)`；21:18:02–04 hotspot disabled、`turning Wi-Fi/Bluetooth/mobile data off`（hs=3, wifi=disabled, data=0, bt=0；PC ping=0）；21:18:06 settings=0 → 21:18:31 `· ✈ left airplane mode, restoring: hotspot=ours force=1 wifi=1 bt=1 data=1` + restoring Wi-Fi/Bluetooth/mobile data；21:18:34 `→ force mode: hotspot is off, enabling again`；21:18:39 hotspot enabled；21:18:47 PC ping 恢复；end `airplane=0 force=1 owned=1 hs=7 ap=1 audit in sync`；`/data/local/tmp/auto_hotspot.airplane`（AP_STATE）快照清理、`/data/local/tmp/auto_hotspot.state/air*` 去重清；`wifi=enabled, data=1, bt=1` 还原。→ **daphase phase=airplane 真机**（snapshot→disable→radio off→清状态→restore→force 重开）；`daphase: Go path active (phase=airplane)` 首次观测行因 `_dp_logged` 已在本实例 force 时记过未再出现；行为/日志与 Go 分支一致（airplane 动作复刻旧 airplane_guard）。
- **suspend_hold**：21:15 曾 sysfs=Charging，21:16 又 Discharging；只在充电瞬间可测；至 21:19 sysfs 仍 Discharging → 未真机；`suspend_clear` 真机两次（17:34）；hold 由 Go 表/离线 harness 覆盖。
- 21:18 结束状态：airplane=0、force=1、owned=1、hs=7、ap=1、PC ping；VPN 短暂 `partial`（airplane 后恢复中）、alert 由 restarts_1h 触发（airplane 断线重启）；manifest verify ok、no integrity alert、audit sync。
