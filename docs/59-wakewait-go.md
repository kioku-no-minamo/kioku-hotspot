# 59. Go 阶段 2f：wake 等待入 Go（ah-netd wakewait，inotify + poll fallback）（2026-12-19）

> [← 返回文档索引](README.md) · [← 55 vpnstate 阶段 2e](55-vpnstate-go.md) · [← 50 path/VIP 探针入 Go](50-path-vip-probes-go.md)
>
> 目标版本 **1.95**（阶段 2f）。`module.prop` / 版本号 / README / docs 索引 / `bin/ah-netd` / manifest 由 lead 集成时更新，本轮只改
> `src/ahnetd/wakewait.go`（新）、`src/ahnetd/wakewait_test.go`（新）、`src/ahnetd/main.go`（仅子命令/usage）、
> `tests/test_wakewait.sh`（新）和本文；**未 SSH 设备、未 commit、未跑全量**。
> **本轮不改 `tools/stabilityd.sh`、`tests/test_netd.sh`、`tests/test_dns_single.sh`**（lead 接入时改，接入点见 §2）。
>
> 背景：`stabilityd.sleep_loop` 现在把主循环 1~2s 的睡眠切成 0.25s 片，每片 fork 一次 `sleep`、`stat` 两个
> 「叫醒」文件：`$AH_STATE_DIR/wake`（netwatch/netd/netmon 写）与 `$CELL_CPU_REQ`（cpuwatch 写）。
> 本轮把「等这两个文件之一出现，或等到超时」搬进 Go：`ah-netd wakewait`。默认用 Linux inotify 立即醒，
> 无 inotify / 目录缺失时降级为同粒度轮询；**不删除任何文件**（消费仍归主循环 `rm -f` / `cell_cpu_request_take`）。
> 按 lead 补充要求，除 `--wake-file` 外支持可选 `--also-file PATH`（第二个唤醒文件，例如 `CELL_CPU_REQ`）。

---

## 0. 总览

| 项 | 结果 / 设计 | 证据 |
| :--- | :--- | :--- |
| **Go 阶段 2f：wake 等待** | 新 `ah-netd wakewait --wake-file PATH --timeout SEC [--poll-ms N] [--also-file PATH] [--mode auto\|poll]`：入口已存在 → 立即 `woke=1 reason=exists`；否则 inotify（IN_CREATE\|IN_MOVED_TO\|IN_CLOSE_WRITE）等目标出现 → `woke=1 reason=inotify`；超时 → `woke=0 reason=timeout`；`--also-file` 命中 → `woke=1 reason=also`；无 inotify/目录缺失/强制 → 轮询（`reason=poll`，默认 250ms 可配）；inotify 模式另每 `--poll-ms` 做安全网 stat（保留旧 0.25s 响应上界） | 新增 **13** 个 Go 测试函数；全包 **85 PASS / 0 FAIL / 4 SKIP**（Windows 本机；3 个既有 Linux-only + `TestWakeWaitInotifyLinux`）；`gofmt` / `go vet` 通过；Linux/amd64 测试二进制在 WSL 下 13 个 wakewait 测试 **全 PASS**（真 inotify 路径）。`tests/test_wakewait.sh` MSYS fake **175/0**、WSL fake **175/0**、MSYS + Windows host binary **229/0**、WSL + Linux binary **229/0**（见 §3） |
| **不删除文件** | 不调用 `os.Remove`/`os.RemoveAll`/`os.Rename`/写文件；只 `stat` + 读 inotify fd。`wake` 仍由主循环开头 `rm -f` 消费，`CELL_CPU_REQ` 仍由 `cell_cpu_request_take` 原子 `mv`（测试锁定 inode/内容/目录条目不变及返回后文件仍在） | Go `TestWakeWaitDoesNotDelete`；shell 第 2/3 节 |
| **`--also-file`（lead 补充）** | 第二个唤醒文件，可与主文件同目录或不同目录；入口已存在或等待期间出现 → `woke=1 reason=also`；任一命中即返回；**不删任一文件**；目录缺失同样轮询降级 | Go `TestWakeWaitAlsoFile`（5 子用例）+ `TestWakeWaitInotifyLinux`；shell fake/真实 Go 均覆盖 |
| **非 Linux 可编译 / 无 x/sys** | 只用标准库；Linux inotify 走手写 syscall 号（amd64/arm64/arm/386/riscv64/loong64/ppc64(le)/s390x）+ 运行时类型断言取 `syscall.Syscall` 的 Linux 签名；非 Linux / 未知架构 / syscall 失败 → 轮询；**不新增 build-tag 文件**（保持 task-16 写范围） | `GOOS=linux GOARCH=arm64 go build` rc0；Windows 本机 `go vet`/`go test` 通过；非 Linux 自动走 poll（测试 `wwAutoReason()` 锁定） |
| **未做 / 待 lead** | 未改 `tools/stabilityd.sh`（sleep_loop 仍是旧 0.25s 实现）；未改 `tests/test_netd.sh` / `tests/test_dns_single.sh`；未构建/部署 `bin/ah-netd`；未真机跑、未跑全量（§2 接入代码与 §6 验证步骤已给出） | 本轮约束：不 SSH、不 commit、不改版本、不跑全量 |

---

## 1. `ah-netd wakewait` 设计与契约

### 1.1 用法与参数

```sh
ah-netd wakewait --wake-file PATH --timeout SEC [--poll-ms N] [--also-file PATH] [--mode auto|poll]
```

| flag | 必填 | 默认 | 说明 |
| :--- | :---: | :--- | :--- |
| `--wake-file PATH` | 是 | — | 主唤醒文件（stabilityd 的 `$AH_STATE_DIR/wake`）。路径做 `filepath.Clean`；拒绝空串、NUL、目录形态（`/`、`.`、以 `/` 结尾） |
| `--timeout SEC` | 是 | — | 最长等待秒数，**>= 0，接受小数**（`2` / `0.25` / `.5` / `2.`；拒绝负号/正号/指数/NaN/Inf/空白/多小数点/溢出）。`0` = 只做入口检查后立即 timeout（文件已存在仍返回 `exists`） |
| `--poll-ms N` | 否 | `250` | 轮询检查间隔（整数毫秒，`1..3600000`）；对应旧 `sleep_loop` 的 0.25s 片。轮询降级时按它 stat；inotify 模式下作为**安全网 stat** 间隔（inotify 事件仍立即醒，见 §1.4） |
| `--also-file PATH` | 否 | 空（无） | 第二个唤醒文件（如 `$CELL_CPU_REQ`）。空串视为未设置（方便 shell 传 `"${CELL_CPU_REQ:-}"`）。可在任意目录；目录缺失 → 整个等待轮询降级 |
| `--mode auto\|poll` | 否 | `auto` | `auto`：优先 inotify，不可用/目录缺失 → 轮询；`poll`：强制轮询（排障/测试用）。未给 `--mode` 时可用环境变量 `AH_WAKEWAIT_MODE`（`auto`/`poll`，trim+小写；非法值忽略 → `auto`） |

- 支持 `--flag value` 与 `--flag=value`；未知 flag、缺值、位置参数、坏值 → stderr + **exit 2**（无 stdout）。
- 只读：不读配置、不 exec 子进程、不写文件、不联网。

### 1.2 等待语义（入口 / 优先级）

1. **入口检查**（调用瞬间）：
   - `--wake-file` 存在（`stat` 成功且是普通文件，等价 shell `[ -f ]`；符号链接跟随、目录/FIFO 不算）→ 立即 `woke=1 reason=exists`；
   - 否则 `--also-file` 存在 → 立即 `woke=1 reason=also`；
   - 否则若 `timeout <= 0` → 立即 `woke=0 reason=timeout`。
2. **inotify 等待**（`mode != poll` 且可用）：watch 两个目标文件的父目录（同目录只 watch 一次），事件 `(wd, name)` 必须精确等于目标 basename（`wake.tmp`/`wake2`/`xwake` 等不算），命中后再 `stat` 确认仍是普通文件才返回；另外每 `--poll-ms` 做一次**安全网 stat**（事件丢失 / 符号链接目标后出现等极端情况仍能在 poll-ms 内发现，保留旧 loop 的 0.25s 上界）：
   - 主 wake 文件命中 → `woke=1 reason=inotify`；
   - 仅 `--also-file` 命中 → `woke=1 reason=also`；
   - 同一批事件里两个都命中 → 主 wake 文件优先（`reason=inotify`）。
   - 安全网 stat 命中主 wake 文件 → `reason=poll`（轮询式发现）；命中 also → `reason=also`。
3. **轮询降级**（`--mode poll` / 无 inotify / 父目录缺失 / inotify 中途失效）：每 `--poll-ms` `stat` 两个目标（不越过 deadline）：
   - 主 wake 文件出现 → `woke=1 reason=poll`；
   - `--also-file` 出现 → `woke=1 reason=also`；
   - 到 deadline → `woke=0 reason=timeout`。
4. **超时**：`woke=0 reason=timeout` 是正常等待完成，**exit 0**（不是错误）。超时前会再 `stat` 一次目标（边界兜底）。

**reason 枚举（`woke=0` 只配 `timeout`）**：

| reason | woke | 含义 |
| :--- | :---: | :--- |
| `exists` | 1 | 进入等待前，`--wake-file` 已存在（`[ -f ]` 语义） |
| `inotify` | 1 | 等待期间 `--wake-file` 出现，由 inotify 发现 |
| `poll` | 1 | 等待期间 `--wake-file` 出现，由轮询发现（轮询降级，或 inotify 模式的 `--poll-ms` 安全网 stat） |
| `also` | 1 | `--also-file` 命中：入口已存在，或等待期间出现（不区分 inotify/轮询） |
| `timeout` | 0 | 到 deadline 两个文件都未出现 |

> 与 lead 消息里的 `reason=wake|also|exists|...` 对照：**主 wake 文件「等待期间出现」在本实现细分为 `reason=inotify` 或 `reason=poll`**（即「wake 情形」由这两种表示）；「入口已存在」= `exists`；第二文件 = `also`；超时 = `timeout`。shell 接入只需看 `rc=0`（等待完成）与 `woke=1|0`；`reason` 用于诊断/测试。

### 1.3 stdout / 退出码

固定 2 行 KV（trailing newline；shell `while IFS='=' read -r k v` 可解析）：

```text
woke=1
reason=inotify
```

- `woke=1`：主 wake 文件或 `--also-file` 命中；`woke=0`：仅配 `reason=timeout`。
- 退出码：**0 = 等待完成**（`woke=1` 与 `woke=0/timeout` 都是有效结果，stdout 总是可解析）；
  **2 = 参数错**（stderr 有原因，无 stdout）→ shell 回落旧 `sleep_loop`；
  **1 = 内部错误**（当前只有写 stdout 失败；stderr 有原因）。
- 已有文件、目录、超时都不会产生 exit 1；`wakewait` 不因 stat 失败/目录缺失报错（→ 轮询/超时）。

### 1.4 inotify 细节

- `inotify_init1(IN_NONBLOCK|IN_CLOEXEC)`（`0x800|0x80000`）；fd 经 `os.NewFile` 包成 `*os.File`，用 `SetReadDeadline` + `Read` 在 Go netpoller 上等（无自旋、不额外 fork）。若 fd 不能设 deadline → 降级轮询。
- watch 的 mask = `IN_CREATE (0x100) | IN_MOVED_TO (0x80) | IN_CLOSE_WRITE (0x8)` = `0x188`：
  - `: > wake` / `printf > wake` → `IN_CREATE`（+ `IN_CLOSE_WRITE`）；
  - `temp + mv`（ah-netd `writeWakeFile`、netmon `dns_wake`）→ `IN_MOVED_TO`；
  - 覆盖两种写法的原子出现。
- 事件结构：16 字节头（`wd`/`mask`/`cookie`/`len`，本机字节序）+ `len` 字节 NUL 补齐 name（`parseWakeInotifyEvents`；截断/畸形时返回 incomplete → 重新 `stat` 两个目标兜底）。
- `IN_Q_OVERFLOW` → 重新 `stat` 两个目标（主文件优先；其次 also）；`IN_IGNORED`（目录被删/卸载）→ 丢弃该 watch；**全部 watch 失效** → 剩余时间轮询（目录可能稍后重建）。
- **每 `--poll-ms` 安全网 stat**：读 inotify 的 deadline 取 `min(下一个 poll tick, 绝对 deadline)`；tick 到点先 `stat` 两个目标（命中 → `poll`/`also`），未命中再继续等事件。因此即使 inotify 事件丢失/符号链接目标后出现/文件系统不投递事件，最坏也在 poll-ms 内发现（与旧 0.25s 片的上界一致），不会拖到 timeout。正常事件路径仍是 ms 级立即醒（`reason=inotify`）。
- watch 装好后立即再 `stat` 一次（补「入口检查 → add_watch」竞态，归 `inotify`/`also` 路径）。
- 目录缺失 / 不是目录 / `add_watch` 失败（权限等）→ 关闭 fd → 整个等待轮询降级（用**同一绝对 deadline**，不延长总时长）。
- 读超时（`os.ErrDeadlineExceeded`）→ 再 `stat` 一次后 `timeout`；其它读错误 → 剩余时间轮询。
- 目录/未知事件名/未订阅 mask 一律忽略；未知 `wd` 忽略；同名目录/符号链接按 `os.Stat`（跟随）判定。

### 1.5 `--also-file`（第二唤醒文件）

- 可与主文件同目录（共享一个 watch，按 name 区分）或不同目录（各 watch 一次）；不同目录任一缺失 → 全部轮询。
- 主 wake 文件「入口已存在」优先 `exists`；否则 also 已存在 → `also`。等待期间 also 出现 → `also`（无论是 inotify 还是轮询发现；`reason=also` 不区分机制）。
- 两个文件都在等待期间出现于同一批事件 → 主文件优先（`inotify`/`poll`）。
- **任一文件都不删除/不改写**；消费仍归 shell（`wake` → 主循环 `rm -f`；`CELL_CPU_REQ` → `cell_cpu_request_take` 的 `mv` 原子取走）。

### 1.6 不删除文件（保持原子 `rm` 语义）

- `wakewait.go` 不调用 `os.Remove` / `os.RemoveAll` / `os.Rename` / `os.WriteFile` / `os.Create` / `OpenFile`，也不 `inotify_rm_watch`；只 `os.Stat`、创建自己的 inotify fd、读事件、关闭 fd。
- 因此 `sleep_loop` 里绝不删 `wake`：主循环开头照旧 `if [ -f "$AH_STATE_DIR/wake" ]; then rm -f ...; WOKE=1; ...`；
  `CELL_CPU_REQ` 照旧由 `cell_cpu_request` → `cell_cpu_request_take` 原子 `mv`。避免 1.79 的「sleep 里删了又被写 → 忙等」问题。
- 已存在文件：不重写、不改 mtime/inode（Go 测试 `os.SameFile` + 内容断言）。
- 不产生临时文件/备份（目录条目与调用前一致）。

### 1.7 非 Linux 编译与「无 x/sys」设计

- 仅标准库（`bytes`/`encoding/binary`/`errors`/`fmt`/`math`/`os`/`path/filepath`/`runtime`/`strconv`/`strings`/`syscall`/`time`/`unsafe`）；无 `golang.org/x/sys`、无第三方包、无 cgo、无 `os/exec`、无 `net/http`。
- 为了**不新增 build-tag 文件**（task-16 写范围只有 `wakewait.go`）同时让非 Linux 可编译：
  - `syscall.Syscall` 的签名 Linux 是 `(trap, a1, a2, a3)`、Windows 是 `(trap, nargs, a1, a2, a3)`；`linuxSyscall` 用
    `any(syscall.Syscall).(func(trap, a1, a2, a3 uintptr) (uintptr, uintptr, syscall.Errno))` 运行时取 Linux 签名；
    **只有 `runtime.GOOS == "linux"` 且架构在表内才调用**，否则 `ok=false` → `errWakeInotifyUnsupported` → 轮询。
  - syscall 号（`inotify_init1` / `inotify_add_watch`）内置小表：amd64 294/254、arm64 & riscv64 & loong64 26/27、arm 360/317、386 332/292、ppc64(le) 318/276、s390x 324/285（来源 Go `zsysnum_linux_*.go`）。未列出的架构（如 mips）→ 轮询（功能仍正确，粒度回到 0.25s）。
  - inotify 常量/掩码手写数值（不引用 Linux-only 的 `syscall.IN_*`）。
  - 指针：`syscall.BytePtrFromString` + `uintptr(unsafe.Pointer(pb))` + `runtime.KeepAlive(pb)`。
- 非 Linux（Windows/macOS 等）：`openWakeInotify` 立即返回不可用 → `waitWakePoll`；自动测试在 Windows 上断言 `reason=poll`（`wwAutoReason()`）。
- **风险/可替代方案**：若 lead 更希望用现有 `netlink_linux.go`/`netlink_other.go` 同款 build-tag 拆分，可后续把 `linuxSyscall`/`openWakeInotify` 等拆到 `wakewait_linux.go` + `wakewait_other.go`（行为不变，只是不再需要类型断言）。本轮为守住写范围采用单文件方案；已用 `GOOS=linux GOARCH=amd64/arm64` 交叉编译验证（arm64 未真机执行）。

---

## 2. lead 接入点：`tools/stabilityd.sh` 的 `sleep_loop`（本轮未改）

接入原则：**Go 优先 + 旧 0.25s 循环原样保留作回落**；不删任何文件；`WAKEWAIT_GO=1`（默认）→ 调 Go；`WAKEWAIT_GO=0` 强制旧路径；`command -v wakewait_go` 守卫兼容只抽 `sleep_loop` 的既有测试（`tests/test_dns_single.sh` 的 `eval "$(fn "$STAB" sleep_loop)"` 不 eval helper → 走旧 loop）。

### 2.1 建议新增的 `wakewait_go` 助手（紧邻 `sleep_loop`）

```sh
# 1.95（阶段 2f）：等 wake / CELL_CPU_REQ 的 Go 子命令（task-16，docs/59）。
# rc=0 且 KV 合法 = 等待已完成（woke=1 或 woke=0 reason=timeout 都算完成）；
# 126/127/非 0/坏 KV/不自洽 → return 1 → sleep_loop 回落旧 0.25s 循环。
wakewait_go() {
  local _out _rc _k _v _woke _reason
  _out=$(timeout 10 "$MODDIR/bin/ah-netd" wakewait --wake-file "$AH_STATE_DIR/wake" \
    --also-file "${CELL_CPU_REQ:-}" --timeout "$1" --poll-ms 250 2>/dev/null); _rc=$?
  [ "$_rc" -eq 0 ] || return 1
  _woke=""; _reason=""
  while IFS='=' read -r _k _v; do
    case "$_k" in
      woke) _woke=$_v ;;
      reason) _reason=$_v ;;
    esac
  done <<EOF
$_out
EOF
  case "${_woke:-}" in 0|1) ;; *) return 1 ;; esac
  case "${_reason:-}" in exists|inotify|poll|also|timeout) ;; *) return 1 ;; esac
  if [ "$_woke" = 0 ] && [ "$_reason" != timeout ]; then return 1; fi
  if [ "$_woke" = 1 ] && [ "$_reason" = timeout ]; then return 1; fi
  WAKE_GO_WOKE=$_woke
  WAKE_GO_REASON=$_reason
  return 0
}
```

### 2.2 `sleep_loop` 改为 Go 优先（旧循环保留）

```sh
sleep_loop() {
  local _s="${1:-1}" _n=0 _max
  case "$_s" in ''|*[!0-9]*) _s=1 ;; esac
  # 1.95（阶段 2f）：Go 优先（inotify 等 wake/CELL_CPU_REQ；超时=原切片时长）。
  # WAKEWAIT_GO=0 / 无 ah-netd / helper 未定义 / 非 0 / 坏 KV → 回落下面原 0.25s 循环。
  if [ "${WAKEWAIT_GO:-1}" = 1 ] && [ -x "$MODDIR/bin/ah-netd" ] && command -v wakewait_go >/dev/null 2>&1; then
    if wakewait_go "$_s"; then return 0; fi
  fi
  _max=$((_s * 4))
  while [ "$_n" -lt "$_max" ]; do
    [ -f "$CELL_CPU_REQ" ] && return 0
    [ -f "$AH_STATE_DIR/wake" ] && return 0
    sleep 0.25 2>/dev/null || sleep 1
    _n=$((_n + 1))
    [ -f "$CELL_CPU_REQ" ] && return 0
    [ -f "$AH_STATE_DIR/wake" ] && return 0
  done
  return 0
}
```

要点：

- **rc=0 即信任 Go 已完成本次等待**（`woke=0 reason=timeout` 也一样）→ `sleep_loop` 直接 `return 0`，**不再**跑旧 loop（否则超时会变 2 倍）；`woke`/`reason` 记录在 `WAKE_GO_*`，主循环不看也无妨（`sleep_loop` 返回值恒 0，与旧实现一致）。
- 非 0（含 `timeout 10` 的 124、126/127、旧版 ah-netd 不认子命令的 exit 2）或 KV 不合法 → 回落旧 loop（行为同 1.94）。
- `WAKEWAIT_GO=0` 强制旧 loop；未设默认 1（与 `*_PROBE_GO` 同模式；可由环境或 config.conf 设置，不在 schema 校验）。若想彻底回退：`WAKEWAIT_GO=0` 或把 `bin/ah-netd` 换回旧版（exit 2 → 自动回落）。
- `--wake-file "$AH_STATE_DIR/wake"` / `--also-file "${CELL_CPU_REQ:-}"` / `--timeout "$_s"` / `--poll-ms 250` 与原变量逐项对应；`_s` 只会是 1 或 2（主循环 `sleep_loop "$_loop_sleep"` / `sleep_loop 1`），Go 接受整数/小数秒。
- **不要**在 `sleep_loop`/`wakewait_go` 里 `rm -f wake` 或 `mv CELL_CPU_REQ`；消费留在主循环开头（`rm -f "$AH_STATE_DIR/wake"`、`WOKE=1`、`PROBE_TS=$now; ...`）和 `cell_cpu_request`（`cell_cpu_request_take`）。
- **不改** `CELL_CPU_REQ` 相关任何逻辑；`--also-file` 只负责「提前返回」。
- 无新增 `| grep -q` 管道；无新增子进程之外的开销（每次 sleep 最多 1 个 `ah-netd` + `timeout`，替代最多 8 次 `sleep`+`stat` 循环；通常 1~2s 一次）。

### 2.3 lead 接入时需要同步的既有测试/文件

1. `tests/test_dns_single.sh`：
   - 现有 `has "$STAB_SRC" '_max=$((_s * 4))'` / `'sleep 0.25 2>/dev/null || sleep 1'` / `'[ -f "$AH_STATE_DIR/wake" ] && return 0'` 等在旧 loop 保留后**仍成立**（Go 优先分支加在上面即可）；如需可补 `wakewait_go`/`WAKEWAIT_GO`/`--also-file` 静态断言。
   - 现有第 5 节运行时用例 `eval "$(fn "$STAB" sleep_loop)"` 只 eval `sleep_loop`（不 eval `wakewait_go`）→ 因 `command -v wakewait_go` 守卫走旧 loop，原断言不变；要测 Go 路径可像 `test_stability_logic.sh` 那样把 helper 一起 eval + `AH_WAKEWAIT_REAL_BIN`。
2. `tests/test_netd.sh`：文件清单 +2（`wakewait.go` / `wakewait_test.go`）+ `SRC` 加 `wakewait.go` + `GOCODE` 加 `wakewait.go`（无 iptables/ip rule/route 写入词，静态禁词检查可通过）+ 子命令/usage 断言（`case "wakewait":`、`wakewait` 出现在 usage，保留 `vpnprobe|vpnstate|pathprobe|vipprobe|stop` 子串——本轮 usage 追加为 `...|vipprobe|stop|wakewait]`）+ 8MB 体积上限（无新依赖，预计仅小幅增长）。
3. 文档索引 `docs/README.md`、`HANDOFF.md`、`README*`、`module.prop`、`bin/ah-netd`、manifest：lead 统一更新。
4. 其它接入测试可参考 `tests/test_wakewait.sh` 第 2 节模型（`wakewait_go`/`sleep_loop_go` 与本文件 §2.1/§2.2 一致）。

### 2.4 真机裸跑建议

```sh
ah-netd --help | grep wakewait
# 1) 已存在 → 立即
: > "$AH_STATE_DIR/wake"; time ah-netd wakewait --wake-file "$AH_STATE_DIR/wake" --timeout 2; echo rc=$?
#    → woke=1 reason=exists；文件仍在
# 2) 中途创建 → inotify
rm -f "$AH_STATE_DIR/wake"; ( sleep 0.4; : > "$AH_STATE_DIR/wake" ) & time ah-netd wakewait --wake-file "$AH_STATE_DIR/wake" --timeout 2; echo rc=$?
#    → 约 0.4s 返回；woke=1 reason=inotify；文件仍在
# 3) --also-file
( sleep 0.4; : > "$CELL_CPU_REQ" ) & time ah-netd wakewait --wake-file "$AH_STATE_DIR/wake" --also-file "$CELL_CPU_REQ" --timeout 2; echo rc=$?
#    → 约 0.4s 返回；woke=1 reason=also；CELL_CPU_REQ 仍在
# 4) 超时
time ah-netd wakewait --wake-file /data/local/tmp/ah_state/nope --timeout 1 --poll-ms 250; echo rc=$?
#    → 约 1s；woke=0 reason=timeout；rc=0
```

真机重点观察：`sleep_loop` 用 Go 后 wake→复探/对账延迟（inotify 应 ≈ 立即，而非 ≤0.25s）；`CELL_CPU_REQ` 仍能及时触发 CPU 重启；
无日志/`net.json` 变化（`sleep_loop` 原本不写日志）；`timeout 10` 不会触发（`_s` 最多 2s）；`WAKEWAIT_GO=0` 行为同 1.94。

---

## 3. 测试

### 3.1 Go（本机 Windows + Go 1.27.5；WSL Ubuntu 跑交叉编译的 linux/amd64 测试二进制）

- `gofmt -l src/ahnetd/wakewait.go src/ahnetd/wakewait_test.go src/ahnetd/main.go` → 空；`go vet ./...` → rc 0；
  `go test -count=1 -v ./...` → **85 PASS / 0 FAIL / 4 SKIP**（基线 72 PASS / 3 SKIP；本轮 +13 个顶层测试函数：
  Windows 上 12 PASS + `TestWakeWaitInotifyLinux` SKIP）。
- 交叉验证：`GOOS=linux GOARCH=amd64 go test -c -o ahnetd.test .` → 在 WSL 运行
  `./ahnetd.test -test.run 'WakeWait|ParseWake' -test.v` → **全部 PASS（含 `TestWakeWaitInotifyLinux` 真 inotify）**；
  `GOOS=linux GOARCH=arm64 go build .` → rc 0（设备目标可编译，未在 arm64 真机运行）。
- `src/ahnetd/wakewait_test.go` 13 个测试函数：
  - `TestParseWakeWaitArgs`：默认值（poll 250ms / mode auto / also 空）、全量 flags、`=` 形式、路径 Clean、
    `--also-file ""` = 未设置、`--poll-ms` 边界（1 / 3600000）、小数秒换算（`2`/`0.25`/`1.5`/`0.3`/`0.001`/`0`/`.5`/`2.` 等）、
    坏 timeout（负号/正号/指数/NaN/Inf/空白/多小数点/溢出/带单位）、坏 poll-ms、坏 mode、`AH_WAKEWAIT_MODE` 默认/大小写空白/非法忽略/
    flag 覆盖、约 40 组坏参数（缺必填/空路径/目录形态/NUL/未知 flag/位置参数/缺值/`--bogus=1` 等）。
  - `TestParseWakeInotifyEvents`：常量锁定（`IN_CREATE=0x100`/`IN_MOVED_TO=0x80`/`IN_CLOSE_WRITE=0x8`/mask=0x188、
    `IN_Q_OVERFLOW=0x4000`/`IN_IGNORED=0x8000`/`IN_NONBLOCK=0x800`/`IN_CLOEXEC=0x80000`）、三种事件解析、NUL padding、
    name 无 NUL、多事件串联（含空 name 的 ignored/overflow、wd=-1）、短头/越界 len/半条尾 → incomplete。
  - `TestWakeInotifyEventBatch`：纯逻辑（不依赖 syscall）：create→inotify、also moved_to→also、无关名字（`wake.tmp`/`wake2`/`xwake`/
    `cell.req.tmp`/`Cell.req`）不醒、事件对但文件已被删不醒、未知 wd/未订阅 mask 忽略、**同批 wake+also → 主文件优先**、
    `IN_Q_OVERFLOW` 重扫（also 在→also；都不在→继续）、畸形缓冲重扫、`IN_IGNORED` 丢 watch → 全失效 fallback。
  - `TestWakeWaitExisting`：已存在 → exists（立即、不超 timeout）；仅 also 已存在 → also；两者都在 → exists；内容不变。
  - `TestWakeWaitCreate`：auto（Linux inotify / 非 Linux poll）、`--mode poll`、`PollEvery=0` 默认 250ms；均提前醒且文件在。
  - `TestWakeWaitRenameToWake`：同目录 temp + `os.Rename` → 唤醒（auto/poll 两模式）；内容正确、temp 消失、目录只剩 wake。
  - `TestWakeWaitAlsoFile`：不同目录 / 同目录 / poll 模式 / wake 出现时优先 wake / **also 父目录缺失 → 轮询降级后再建目录+also 仍能 also 醒**。
  - `TestWakeWaitTimeout`：auto / poll / 父目录缺失（不创建目录、不报错）/ `--timeout 0`（不存在→立即 timeout；存在→exists）。
  - `TestWakeWaitIgnoresUnrelated`：同目录创建前缀相同/其它名字文件、别处同名目录 → 不误触发；wake/also 是目录不算存在 → timeout。
  - `TestWakeWaitNoInotifyFallback`：替换 `wakeWaitOpenInotify` 注入 error → auto 模式（Linux 上也）`reason=poll` 并提前醒；
    超时也正常；`Mode=poll` 下钩子调用 0 次。
  - `TestWakeWaitDoesNotDelete`：已存在（inode/`SameFile`/mtime/内容/目录条目）、创建的 wake、创建的 also 返回后均保留且无多余文件。
  - `TestRunWakeWaitCLI`：精确 stdout（exists / timeout / also / poll / auto / `--timeout 0`）、`--flag=value`、rc0；
    13 组坏参数 → rc2 且 stdout 空。
  - `TestWakeWaitInotifyLinux`（`runtime.GOOS != "linux"` 时 skip）：直接 `openWakeInotify` 成功/缺目录失败；
    auto 创建/rename/also 精确 `reason=inotify`/`also`；`--mode poll` 在 Linux 上也 `reason=poll`；
    **poll-ms 安全网**：wake 为指向尚不存在目标的符号链接（入口不算 `[ -f ]`），目标稍后在同目录创建
    （事件名不是 wake → inotify 名称不匹配）→ 安全网 stat 发现 → `reason=poll`（不等 timeout）。
  - 说明：`wwAutoPollEvery()` 在 Linux 的 auto 用例里把 poll 设成 10s（> timeout），确保 auto 只可能被 inotify
    事件唤醒（避免安全网 tick 与事件竞态导致 reason 不确定）；非 Linux auto 用 20ms 轮询。`--mode poll` 用例用 20ms。
- 说明：Windows 上 auto 模式走 poll（`wwAutoReason()`），`TestWakeWaitInotifyLinux` skip；Linux 交叉测试补齐 inotify 真实路径。

### 3.2 Shell：`tests/test_wakewait.sh`

| 运行方式 | 结果 | 备注 |
| :--- | :---: | :--- |
| Windows MSYS `sh tests/test_wakewait.sh`（fake only） | **175/0** | 静态 + fake 模型；不依赖 Go |
| WSL dash `sh tests/test_wakewait.sh`（fake only） | **175/0** | 同上 |
| MSYS + `AH_WAKEWAIT_REAL_BIN=<Windows host ah-netd.exe>` | **229/0** | auto=poll（Windows 无 inotify）；+54 条真实 Go 用例 |
| WSL dash + `AH_WAKEWAIT_REAL_BIN=<linux/amd64 ah-netd>` | **229/0** | auto=inotify（真 inotify）；+54 条真实 Go 用例 |

覆盖：

- **第 1 节 静态契约**：`wakewait.go`（5 个 flag、`AH_WAKEWAIT_MODE`、默认 250ms、5 个 reason 枚举、KV 格式、3 个 inotify 掩码与 OR、
  `IN_Q_OVERFLOW`/`IN_IGNORED`、syscall 号表/`linuxSyscall`/`any(syscall.Syscall)`、`runtime.GOOS != "linux"` 降级、`SetReadDeadline`/
  `os.NewFile`/`os.ErrDeadlineExceeded`、事件解析/批处理、`IsRegular`、`KeepAlive`；无 x/sys、无第三方、无 exec、无 cgo；
  **无 `os.Remove`/`os.RemoveAll`/`os.Rename`/`os.WriteFile`/`os.Create`/`OpenFile`/`unlink`/`inotify_rm_watch`**）；
  `wakewait_test.go`（13 个测试名 + `t.TempDir`/注入钩子/rename/also/mode env/`os.SameFile`）；`main.go`（`case "wakewait":`、
  `runWakeWaitCLI(args[1:])`、usage 追加 `...|stop|wakewait]` 且保留旧子串、说明行）；`docs/59` 关键字段；
  `stabilityd.sh` 未改的前提下 `sleep_loop` 旧 loop/主循环 wake 消费/`CELL_CPU_REQ` 原子 take 仍在、无 `grep -q`。
- **第 2 节 fake + 拟接入模型**（`wakewait_go`/`sleep_loop_go` 与 §2.1/§2.2 同逻辑，fake ah-netd 用 shell 轮询模拟）：
  - wake 已存在 → 提前返回、不删、参数逐字（`--wake-file/--also-file/--timeout/--poll-ms`）；
  - wake 中途出现 / `CELL_CPU_REQ` 中途出现 → 提前返回、文件保留、`reason=poll|also`、不触碰另一个文件；
  - 无文件 → 等满 ~1s、不创建文件、`woke=0 reason=timeout` 仍 rc0；
  - `WAKEWAIT_GO=0` → 0 次调用、旧 loop 照常提前醒；
  - Go 失败/坏输出 **9 种**（`err`/`exit1`/`exit126`/`exit127`/`garbage`/`badwoke`/`badreason`/`badpair`/`silent`）→ 回落旧 loop，
    且**必须等到异步 wake 出现才返回**（不是立即返回）；`exit127` + 无窗口 → 旧 loop 等满 ~1s；
  - Go rc0 `woke=0 reason=timeout` → 信任 Go、只调用 1 次、不重复等旧 loop。
- **第 3 节 消费契约**：模型返回后 wake 仍在 → 主循环 `rm -f` → `WOKE=1`；`CELL_CPU_REQ` 已存在 → 立即 also → 主循环
  `mv` 到 take.<pid> 取到 `1234`（不丢内容）。
- **第 4 节 可选真实 Go 二进制**（`AH_WAKEWAIT_REAL_BIN`，未设则跳过）：
  `--help` 列 wakewait；exists（内容不变）；中途创建（Linux=inotify / 非 Linux=poll，提前醒、不删）；rename（IN_MOVED_TO，内容/临时文件）；
  `--also-file` 中途出现/已存在（also、不删、不建 wake）；超时（rc0、等满 ~1s、不建文件）；小数秒 `--timeout 0.25`；
  `--mode poll`（Linux 也 poll）；also 目录缺失 → 轮询降级；7 组坏参数 rc2 无 stdout + stderr 原因；
  用真实 Go 二进制跑 `sleep_loop` 模型（已存在/中途 wake/中途 CELL_CPU_REQ/超时/`WAKEWAIT_GO=0`/参数逐字）。

### 3.3 对齐证据（未真机）

- 主机二进制（仓库外，未入 `bin/`）：
  - Windows/amd64 host `ah-netd.exe`（MSYS 下）：auto 模式 create/rename → `reason=poll`（无 inotify）；exists/also/timeout 同契约；
  - Linux/amd64 host `ah-netd`（WSL）：auto create/rename → `reason=inotify`；`--mode poll` → `reason=poll`；
    also → `reason=also`；timeout → `reason=timeout`；缺目录 → 轮询；均不删除文件。
  - WSL 计时（`date +%s%N`，含进程启动；后台 `sleep 0.3` 后写文件；两次测量）：已存在 **3–5ms**；create@300ms → **302–305ms**
    （`reason=inotify`，≈2–5ms 发现）；rename@300ms → **305–316ms**；also@300ms → **326–334ms**；`--timeout 0.5` → **518–532ms**；
    `--mode poll --poll-ms 50` create@300ms → **306–310ms**；缺目录 `--timeout 0.3` → **304–306ms**。
    对照旧 `sleep_loop` 的 0.25s 片：wake 响应从「最多再等 ~0.25s」变为 inotify 的立即（ms 级）。
- 交叉编译：`GOOS=linux GOARCH=amd64 go test -c` 在 WSL 运行 wakewait 测试全 PASS（含真 inotify）；不带 `-test.run` 跑整包也 **PASS**；
  `GOOS=linux GOARCH=arm64 go build` rc0（arm64 未执行）。
- **未做**：未真机（Android/toybox）运行；未构建/部署 `bin/ah-netd`；未跑全量 `tests/run.sh`；未跑 smoke。

---

## 4. 变更文件

- `src/ahnetd/wakewait.go`（新，~760 行）：`wakeWaitOptions` / 参数解析（`--wake-file`/`--timeout`/`--poll-ms`/`--also-file`/`--mode` + `AH_WAKEWAIT_MODE`）、
  `waitForWake`（入口 exists/also → inotify → poll）、`waitWakePoll`、Linux inotify（`linuxSyscall`/`inotifySyscallNumbers`/`openWakeInotify`/
  `parseWakeInotifyEvents`/`handleWakeInotifyEvents`/`waitWakeInotify`）、固定 2 行 KV、`runWakeWaitCLI`（exit 0/1/2）。
- `src/ahnetd/wakewait_test.go`（新，~1000 行）：13 个顶层测试函数（见 §3.1）。
- `src/ahnetd/main.go`：`realMain` 加 `case "wakewait": return runWakeWaitCLI(args[1:])`；usage 行末尾追加 `wakewait`（保留既有子串）；
  一行 usage 说明。
- `tests/test_wakewait.sh`（新）：静态 + fake + sleep_loop 接入模型 + 可选真实 binary（见 §3.2）。
- `docs/59-wakewait-go.md`（本文）。

未改：`tools/stabilityd.sh`、`tests/test_netd.sh`、`tests/test_dns_single.sh`、`tests/test_stability_logic.sh`、`module.prop`、版本号、
`bin/ah-netd`、manifest、README、docs 索引、HANDOFF、`vpnprobe`/`vpnstate`/`pathprobe`/`vipprobe`/`dnswatch` 等其它模块与测试；
未 commit、未 SSH、未跑全量。（注：运行 `go fmt ./...` 时曾顺带把共享工作树里他人正在改的 `src/ahnetd/dnswatch.go` 做了 gofmt 空白调整；
不是本任务功能改动，lead 集成 diff 时留意可还原/忽略。）

---

## 5. 风险 / 未做（诚实清单）

1. **真机未验证（未 SSH）**：Android 上 `inotify_init1/add_watch`、`os.File.SetReadDeadline`（netpoller）+ `IN_CREATE|IN_MOVED_TO|IN_CLOSE_WRITE`
   与 toybox 写入路径未实测；逻辑用 WSL 真 Linux（amd64）验证，arm64 仅交叉编译通过。若设备 inotify 路径异常：最坏自动降级轮询
   （同 1.94 的 0.25s 粒度，行为不回退）；可 `--mode poll` 或 `WAKEWAIT_GO=0` 回退。
2. **单文件 syscall 适配（非典型写法）**：为守住写范围没有新增 `wakewait_linux.go`/`wakewait_other.go`，而是用
   `any(syscall.Syscall)` 运行时类型断言 + 内置架构 syscall 号表。Go 工具链若改 `syscall.Syscall` 签名会退化为轮询（不会崩：断言失败 → 不可用）；
   未列架构（mips 等）→ 轮询。若 lead 接受新增两个 build-tag 小文件，可无行为变化地重构为惯用写法（见 §1.7）。
3. **inotify 事件语义边界**：只按 `(wd, basename)` 精确匹配，命中后 `stat` 确认普通文件；目录名为 wake 不算；同名临时文件/其它目录不算。
   若写入方「先建空文件、很久后才填内容」，会像旧 `[ -f ]` 一样在**出现**（IN_CREATE）即返回（旧 sleep_loop 也可能在内容未写完时看到）；
   现有写者都是 temp+rename 或 `: >`，语义不变。事件丢失/符号链接目标后出现等极端情况由每 `--poll-ms` 安全网 stat 兜底
   （→ `reason=poll`，最坏 poll-ms 内发现，不会等到 timeout；`TestWakeWaitInotifyLinux` 符号链接用例锁定）。
4. **`--also-file` 的 reason 不区分机制**：also 命中一律 `reason=also`（入口已存在/等待期间出现、inotify/轮询都一样）；只有主 wake 文件区分
   `exists`/`inotify`/`poll`。若 lead 的接入/日志需要区分 also 的发现方式，需扩展 KV（当前无此需求）。
5. **reason 词表与 task-16/lead 措辞对齐**：主 wake 文件「等待期间出现」用 `reason=inotify|poll`（task-16 的 `exists|inotify|poll|timeout`），
   第二文件用 `reason=also`（lead 补充）。`woke=0` 只配 `timeout`。新增/改词需同步 `wakewait_go` 校验与测试。
6. **`--mode`/`AH_WAKEWAIT_MODE` 是额外的测试/排障开关**（task-16 未要求）；默认 auto 行为不受影响。`--also-file ""` 视为未设置
   （便于 shell 传 `${CELL_CPU_REQ:-}`）；`--wake-file ""` 仍是参数错。
7. **`WAKEWAIT_GO` 默认 1 的读取**：若 lead 决定支持 config.conf 键需在 `read_cfg` 的 local 影子列表/校验里处理（与其它 `*_GO` 同模式）；
   当前建议只走环境（或 read_cfg 已 source 的 config，注意 `WAKEWAIT_GO=0` 应生效 → 用 `${WAKEWAIT_GO:-1}`）。
8. **`command -v wakewait_go` 守卫**：只抽 `sleep_loop` 的既有测试（`test_dns_single.sh`）会走旧 loop；真实 stabilityd 有 helper → 走 Go。
   若将来改名 helper 忘改守卫会静默走旧 loop（与 docs/50 的 path/vip 同模式；可看日志/裸跑发现）。
9. **Go/旧路径不混用**：`wakewait_go` rc0 即信任 Go 结果（含 `woke=0`），不重跑旧 loop；非 0/坏输出才回落。若 Go 与 shell 环境认知不一致
   （权限等）导致 Go 正常 timeout 而旧 loop 本会看到文件：两者都是 stat 同一路径，预期一致；极端情况下可 `WAKEWAIT_GO=0`。
10. **性能未真机测**：每次 `sleep_loop` 多 1 个 `ah-netd`（+`timeout`）进程但省掉最多 8 次 `sleep`；预期更轻；未压测 Android。每次 timeout 的
    `SetReadDeadline` + `Read` 在 netpoller 上等待，无忙等。
11. **`go fmt ./...` 副作用**：共享工作树中他人未提交的 `dnswatch.go` 被 gofmt 仅空白重排（见 §4 注）；未触碰其逻辑；如果对方随后重写会自然覆盖。
    我自己的改动范围仅 §4 列出的 5 个文件。
12. **未跑全量**（按要求）；未改 docs/README、README*、HANDOFF、module.prop、manifest、`bin/ah-netd`、service、webroot/webui、其他 tools/tests。
    其他并行任务（docs/48、task-14 dnswatch/stabilityd、task-15 等）在本共享工作树里的改动与本任务无关，未触碰（除上述 gofmt 空白）。

---

## 6. lead 接入清单 / 真机验证建议

1. **构建**：`sh tools/build-netd.sh`（linux/arm64）重建 `bin/ah-netd`，`ah-netd --help` 应含 `wakewait`；确认体积 ≤ 8MB（无新依赖，预计小幅增长）；
   Android arm64 的 inotify syscall 号 26/27 已内置；若真机异常，先 `ah-netd wakewait ... --mode poll` 或 `WAKEWAIT_GO=0` 对照。
2. **接入**：按 §2.1 新增 `wakewait_go`、按 §2.2 改 `sleep_loop`（Go 优先 + 旧 loop 回落）；不改主循环 wake 消费与 `cell_cpu_request*`；
   不改其它 probe/状态机。`WAKEWAIT_GO` 默认 1、`=0` 强制旧路径。
3. **测试更新**：`tests/test_netd.sh` 文件清单/SRC/子命令/usage/8MB；`tests/test_dns_single.sh`（旧断言保留，按需补 wakewait 断言/可选真实 Go 段）；
   运行 `sh tests/test_wakewait.sh`（可带 `AH_WAKEWAIT_REAL_BIN`）、`sh tests/test_dns_single.sh`、`sh tests/test_netd.sh`、`sh tests/test_stability_logic.sh`、
   `sh tests/test_vpnstate.sh`、`sh tests/test_pathvip_probe.sh`；`go test ./...`；全量 `sh tests/run.sh` 由 lead 集成后跑。
4. **真机验证**（§2.4 裸跑 + 集成）：
   - 改 `AH_STATE_DIR/wake` / 等 netd/netmon 触发 wake → 观察复探/对账延迟（应明显优于 0.25s 轮询；inotify 立即醒）；`CELL_CPU_REQ` 仍能触发 CPU 重启；
   - 调 `WAKEWAIT_GO=0` → 行为与 1.94 一致；把 `bin/ah-netd` 换回不认 `wakewait` 的旧二进制（exit 2）→ 自动回落旧 loop；
   - 不删除：wake 触发后主循环照常 `rm -f`（`WOKE=1` 路径不变）；`CELL_CPU_REQ` 由 `cell_cpu_request_take` 取走；
   - 超时：无唤醒时 `sleep_loop 2` 仍等 ~2s，`sleep_loop 1` ~1s，不多等；
   - 日志/`net.json` 无新增噪音（`2>/dev/null` 丢弃 Go stderr）。
5. **可选**：若接受新增 build-tag 文件，把 inotify 平台代码拆出（见 §1.7）；若希望日志记录 `reason`，可在 `sleep_loop` 里 `[ "$WAKE_GO_WOKE" = 1 ] && log ...`（本轮未加日志）。

---

## 7. lead 集成后记（1.95）

（由 lead 在集成真机验证后补：`bin/ah-netd` 新大小、裸跑 `wakewait` 输出与耗时、stabilityd `sleep_loop` Go 路径/`WAKEWAIT_GO=0` 演练、
旧二进制回落、全量测试结果。）
