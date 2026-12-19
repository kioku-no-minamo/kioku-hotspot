// src/ahnetd/wakewait.go —— 1.95（Go 阶段 2f）：等待 wake 文件入 Go（ah-netd wakewait）
//
// 背景：stabilityd 的 sleep_loop 把主循环 1~2s 的睡眠切成 0.25s 片，每片检查两个「叫醒」文件：
//
//	[ -f "$CELL_CPU_REQ" ] && return 0
//	[ -f "$AH_STATE_DIR/wake" ] && return 0
//	sleep 0.25 2>/dev/null || sleep 1
//
// 也就是每 0.25s fork 一次 sleep、stat 两个文件；wake 文件由主循环开头消费（rm -f），
// sleep_loop 自己不删（避免在探针前删掉后又立刻被写 → 忙等）。本子命令把「等两个文件之一
// 出现，或等到超时」这段搬进 Go：默认用 Linux inotify 立刻醒来，无 inotify/目录缺失时
// 降级为同粒度的轮询（和老 shell 一样），**不删除任何文件**（消费仍归 shell）。
//
// 用法：
//
//	ah-netd wakewait --wake-file PATH --timeout SEC [--poll-ms N]
//	                 [--also-file PATH] [--mode auto|poll]
//
//	  - --wake-file PATH（必填）：主唤醒文件（stabilityd 的 $AH_STATE_DIR/wake）。
//	  - --timeout SEC（必填）：最长等待秒数，>= 0，接受小数（如 2 / 0.25；0 = 只做入口检查）。
//	  - --poll-ms N：轮询降级时的检查间隔（毫秒，整数，默认 250 = 旧的 0.25s 片；1..3600000）。
//	  - --also-file PATH：可选的第二个唤醒文件（如 $CELL_CPU_REQ）；出现任一即返回，不删除。
//	    路径可为空串（= 未设置；方便 shell 传 "${CELL_CPU_REQ:-}"）。可在任意目录。
//	  - --mode auto|poll：auto（默认）优先 inotify、失败/不可用/目录缺失 → 轮询；
//	    poll 强制轮询（排障/测试用）。未给 --mode 时可被环境变量 AH_WAKEWAIT_MODE 覆盖
//	    （auto|poll；非法值忽略 → auto）。
//
// stdout 固定 2 行 KV（trailing newline；shell 用 while IFS='=' read -r k v 解析）：
//
//	woke=1
//	reason=inotify
//
// reason 取值（`woke=0` 只配 `timeout`）：
//
//	exists   --wake-file 在进入等待前就已存在（woke=1）
//	inotify  --wake-file 在等待期间出现，且由 inotify 发现（woke=1）
//	poll     --wake-file 在等待期间出现，且由轮询降级发现（woke=1）
//	also     --also-file 触发：进入时已存在，或在等待期间出现（woke=1；不区分 inotify/轮询）
//	timeout  截止时间到，两个文件都还没出现（woke=0）
//
// 入口优先级：--wake-file 已存在 → exists；否则 --also-file 已存在 → also。
// 等待期间同一批事件里若两个文件都命中，优先主 wake 文件（inotify/poll）。
// 也就是说：主 wake 文件「已存在」用 exists，「等待期间出现」用 inotify/poll；第二个文件一律 also。
//
// 退出码：
//
//	0  等待完成（woke=1 与 woke=0/timeout 都是有效结果，stdout 总是可解析）
//	2  参数错（stderr 有原因，无 stdout）→ shell 回落旧 sleep_loop
//	1  内部错误（当前只有写 stdout 失败；stderr 有原因）
//
// Linux inotify 细节：
//   - 只监听两个目标文件的父目录（同一目录只 watch 一次；两个文件可在不同目录）；
//   - mask = IN_CREATE | IN_MOVED_TO | IN_CLOSE_WRITE（0x100|0x80|0x8）：覆盖
//     `: > wake`、`printf > wake` 与「同目录 temp + rename」的原子写法；
//   - 除 inotify 事件外，每 --poll-ms（默认 250ms）做一次安全网 stat（保留旧 loop 的 0.25s
//     响应上界）：事件丢失/符号链接目标后出现等极端情况仍能在 poll-ms 内发现（reason=poll）；
//   - 事件按 (wd, name) 精确匹配目标 basename（不匹配前缀/别的文件），命中后再 stat 确认
//     是普通文件（与 shell 的 [ -f ] 一致；目录/坏名字不算）；每次命中前做一次入口 stat；
//   - watch 装好后再 stat 一次，补「入口检查 → add_watch」之间的竞态；
//   - IN_Q_OVERFLOW → 重新 stat 两个目标；IN_IGNORED（目录被删/卸载）→ 该 watch 作废，
//     全部作废则剩余时间降级轮询；读取超时 → 再 stat 一次后报 timeout；
//   - 缺父目录/父目录不是目录/无 inotify（非 Linux、未知架构、syscall 失败、fd 不能设
//     deadline）→ 整个等待降级为轮询（用同一绝对 deadline，不延长总时长）。
//
// 仅标准库 + Linux syscall 号；**不依赖 golang.org/x/sys**，非 Linux 平台也能编译：
//   - inotify 的 init1/add_watch 走 syscall.Syscall 的 Linux 签名（4 参数）；Windows 上
//     syscall.Syscall 是 5 参数，所以用 `any(syscall.Syscall).(func(...))` 运行时类型断言
//     取 Linux 签名——只有 runtime.GOOS=="linux" 且架构在 inotifySyscallNumbers 表里才调用；
//   - 为了不新增 build-tag 文件（保持 wakewait 单文件写范围），syscall 号与 inotify 常量
//     按 Linux asm-generic/x86/arm/ppc/s390 表内置（amd64/arm64/arm/386/riscv64/loong64/
//     ppc64(le)/s390x）；未列出的架构（如 mips）→ 直接轮询降级（行为仍正确，只是粒度 0.25s）；
//   - 非 Linux 编译/运行：openWakeInotify 立刻返回「inotify 不可用」→ 轮询。
//
// 不删除文件：本文件不调用 os.Remove / os.RemoveAll / os.Rename，也不 inotify_rm_watch；
// 只 stat、只读 inotify fd、只关闭自己的 fd。wake 文件仍由主循环开头 rm -f 消费，
// CELL_CPU_REQ 仍由 cell_cpu_request_take 原子 mv 消费（本轮不改 stabilityd）。
package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	// 轮询降级间隔：0.25s，与旧 sleep_loop 的 0.25s 片一致。
	defaultWakePollMS = 250
	// --poll-ms 上限（1h）：拦住明显手误；超过它的值按参数错处理。
	maxWakePollMS = 3600000

	wakeModeAuto = "auto"
	wakeModePoll = "poll"

	wakeReasonExists  = "exists"
	wakeReasonInotify = "inotify"
	wakeReasonPoll    = "poll"
	wakeReasonAlso    = "also"
	wakeReasonTimeout = "timeout"

	// Linux inotify(7) / fcntl 常量（手写一份，避免引用 Linux-only 的 syscall 常量；
	// 数值取 asm-generic + x86/arm/arm64/ppc64/s390x/riscv64/loong64 的公共值）。
	inotifyCreate     = 0x00000100 // IN_CREATE
	inotifyMovedTo    = 0x00000080 // IN_MOVED_TO
	inotifyCloseWrite = 0x00000008 // IN_CLOSE_WRITE
	inotifyQOverflow  = 0x00004000 // IN_Q_OVERFLOW
	inotifyIgnored    = 0x00008000 // IN_IGNORED
	inotifyWatchMask  = inotifyCreate | inotifyMovedTo | inotifyCloseWrite

	inotifyNonblock = 0x00000800 // O_NONBLOCK / IN_NONBLOCK
	inotifyCloexec  = 0x00080000 // O_CLOEXEC / IN_CLOEXEC

	wakeInotifyBufSize = 4096
)

// errWakeInotifyUnsupported 表示当前平台/架构/内核不可用 inotify；调用方据此轮询降级。
var errWakeInotifyUnsupported = errors.New("inotify unavailable")

// wakeWaitOptions 是 wakewait CLI 的全部输入（flags 解析结果；单测可直接构造）。
type wakeWaitOptions struct {
	WakeFile  string        // --wake-file（必填；filepath.Clean 后）
	AlsoFile  string        // --also-file（可选；"" = 无；filepath.Clean 后）
	Timeout   time.Duration // --timeout（>= 0；小数秒）
	PollEvery time.Duration // --poll-ms（轮询降级粒度；默认 250ms）
	Mode      string        // "auto"（默认）| "poll"
}

// wakeWaitResult 是等待结果，直接映射为 stdout 的 2 行 KV（woke/reason）。
type wakeWaitResult struct {
	Woke   bool
	Reason string
}

// wakeTarget 是一个被等待的文件（主 wake 文件或 --also-file）。
type wakeTarget struct {
	path   string
	base   string
	isAlso bool
}

// ---------------- 参数解析 ----------------

// parseWakeTimeout 解析 --timeout 的秒数：非负十进制（可带一个小数点），如 2 / 0.25 / .5 / 2.。
// 拒绝负号、正号、指数、空白、十六进制、NaN/Inf、多个小数点；溢出 time.Duration 也拒绝。
func parseWakeTimeout(s string) (time.Duration, error) {
	if s == "" {
		return 0, errors.New("empty value for --timeout")
	}
	digits, dots := 0, 0
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c >= '0' && c <= '9':
			digits++
		case c == '.':
			dots++
			if dots > 1 {
				return 0, fmt.Errorf("invalid --timeout %q (want seconds like 2 or 0.25)", s)
			}
		default:
			return 0, fmt.Errorf("invalid --timeout %q (want seconds like 2 or 0.25)", s)
		}
	}
	if digits == 0 {
		return 0, fmt.Errorf("invalid --timeout %q (want seconds like 2 or 0.25)", s)
	}
	f, err := strconv.ParseFloat(s, 64)
	if err != nil || math.IsNaN(f) || math.IsInf(f, 0) || f < 0 {
		return 0, fmt.Errorf("invalid --timeout %q (want non-negative seconds)", s)
	}
	ns := f * float64(time.Second)
	if ns > float64(math.MaxInt64) {
		return 0, fmt.Errorf("--timeout %q too large", s)
	}
	return time.Duration(math.Round(ns)), nil
}

// parseWakePollMS 解析 --poll-ms：十进制整数毫秒，1..maxWakePollMS。
func parseWakePollMS(s string) (time.Duration, error) {
	if s == "" {
		return 0, errors.New("empty value for --poll-ms")
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, fmt.Errorf("invalid --poll-ms %q (want integer milliseconds)", s)
		}
	}
	n, err := strconv.Atoi(s)
	if err != nil || n < 1 || n > maxWakePollMS {
		return 0, fmt.Errorf("invalid --poll-ms %q (want 1..%d)", s, maxWakePollMS)
	}
	return time.Duration(n) * time.Millisecond, nil
}

// parseWakeMode 解析 --mode：只接受 auto|poll（大小写敏感；环境变量另行 trim/lower）。
func parseWakeMode(s string) (string, error) {
	switch s {
	case wakeModeAuto, wakeModePoll:
		return s, nil
	}
	return "", fmt.Errorf("invalid --mode %q (want auto|poll)", s)
}

// defaultWakeWaitMode：--mode 未指定时的默认值；环境变量 AH_WAKEWAIT_MODE 可设 auto|poll
// （trim + 小写；非法/空值一律忽略 → auto，避免环境噪音让短命命令失败）。
func defaultWakeWaitMode() string {
	switch strings.ToLower(strings.TrimSpace(os.Getenv("AH_WAKEWAIT_MODE"))) {
	case wakeModePoll:
		return wakeModePoll
	}
	return wakeModeAuto
}

// cleanWakePath 校验并规范化一个目标文件路径。拒绝：空串、NUL、目录形态（以分隔符结尾、
// Clean 后为 "." 或根）、无法成为文件名的路径。注意：不检查文件当前是否存在。
func cleanWakePath(flag, s string) (string, error) {
	if s == "" {
		return "", fmt.Errorf("empty value for %s", flag)
	}
	if strings.IndexByte(s, 0) >= 0 {
		return "", fmt.Errorf("invalid %s: path contains NUL", flag)
	}
	if strings.HasSuffix(s, "/") || strings.HasSuffix(s, string(filepath.Separator)) {
		return "", fmt.Errorf("invalid %s %q: must name a file, not a directory", flag, s)
	}
	p := filepath.Clean(s)
	if p == "." || p == string(filepath.Separator) || filepath.Base(p) == "." || filepath.Base(p) == string(filepath.Separator) {
		return "", fmt.Errorf("invalid %s %q: must name a file", flag, s)
	}
	return p, nil
}

// parseWakeWaitArgs 解析 `ah-netd wakewait ...`；未知 flag / 缺值 / 坏值返回 error（CLI exit 2）。
// 支持 `--flag value` 与 `--flag=value`；--wake-file 与 --timeout 必填；--also-file "" 视为未设置。
func parseWakeWaitArgs(args []string) (wakeWaitOptions, error) {
	o := wakeWaitOptions{
		PollEvery: defaultWakePollMS * time.Millisecond,
		Mode:      defaultWakeWaitMode(),
	}
	wakeSet, timeoutSet := false, false
	for i := 0; i < len(args); i++ {
		a := args[i]
		name, inline := a, ""
		hasInline := false
		if j := strings.IndexByte(a, '='); j >= 0 && strings.HasPrefix(a, "--") {
			name, inline, hasInline = a[:j], a[j+1:], true
		}
		val := func() (string, error) {
			if hasInline {
				return inline, nil
			}
			if i+1 >= len(args) {
				return "", fmt.Errorf("missing value for %s", name)
			}
			i++
			return args[i], nil
		}
		switch name {
		case "--wake-file":
			v, err := val()
			if err != nil {
				return o, err
			}
			p, err := cleanWakePath("--wake-file", v)
			if err != nil {
				return o, err
			}
			o.WakeFile = p
			wakeSet = true
		case "--also-file":
			v, err := val()
			if err != nil {
				return o, err
			}
			if v == "" { // 方便 shell 传 "${CELL_CPU_REQ:-}"：空串 = 不启用第二个文件
				o.AlsoFile = ""
				continue
			}
			p, err := cleanWakePath("--also-file", v)
			if err != nil {
				return o, err
			}
			o.AlsoFile = p
		case "--timeout":
			v, err := val()
			if err != nil {
				return o, err
			}
			d, err := parseWakeTimeout(v)
			if err != nil {
				return o, err
			}
			o.Timeout = d
			timeoutSet = true
		case "--poll-ms":
			v, err := val()
			if err != nil {
				return o, err
			}
			d, err := parseWakePollMS(v)
			if err != nil {
				return o, err
			}
			o.PollEvery = d
		case "--mode":
			v, err := val()
			if err != nil {
				return o, err
			}
			m, err := parseWakeMode(v)
			if err != nil {
				return o, err
			}
			o.Mode = m
		default:
			return o, fmt.Errorf("unknown argument %q", a)
		}
	}
	if !wakeSet || o.WakeFile == "" {
		return o, errors.New("missing --wake-file PATH")
	}
	if !timeoutSet {
		return o, errors.New("missing --timeout SEC")
	}
	return o, nil
}

// formatWakeWaitResult 输出固定 2 行 KV（trailing newline）：
//
//	woke=<1|0>\nreason=<exists|inotify|poll|also|timeout>\n
func formatWakeWaitResult(r wakeWaitResult) string {
	woke := 0
	if r.Woke {
		woke = 1
	}
	return fmt.Sprintf("woke=%d\nreason=%s\n", woke, r.Reason)
}

// runWakeWaitCLI 处理 `ah-netd wakewait ...`：
//   - 0：等待完成（woke=1 或 timeout 都算完成），stdout 2 行 KV 总是可解析；
//   - 2：参数错（stderr 有原因，无 stdout）→ shell 回落旧 sleep_loop；
//   - 1：写 stdout 失败（stderr 有原因）。
func runWakeWaitCLI(args []string) int {
	o, err := parseWakeWaitArgs(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "wakewait: %v\n", err)
		return 2
	}
	res := waitForWake(o)
	if _, err := os.Stdout.WriteString(formatWakeWaitResult(res)); err != nil {
		fmt.Fprintf(os.Stderr, "wakewait: %v\n", err)
		return 1
	}
	return 0
}

// ---------------- 公共等待逻辑 ----------------

// wakeFilePresent 与 shell 的 `[ -f path ]` 对齐：存在且（跟随符号链接后）是普通文件。
// 目录、FIFO、设备等不算；stat 失败（含父目录缺失/无权限）按不存在处理。
func wakeFilePresent(path string) bool {
	if path == "" {
		return false
	}
	st, err := os.Stat(path)
	return err == nil && st.Mode().IsRegular()
}

func wakeTargetsFor(o wakeWaitOptions) []wakeTarget {
	targets := []wakeTarget{{path: o.WakeFile, base: filepath.Base(o.WakeFile)}}
	if o.AlsoFile != "" {
		targets = append(targets, wakeTarget{path: o.AlsoFile, base: filepath.Base(o.AlsoFile), isAlso: true})
	}
	return targets
}

// scanWakeTargets 重新 stat 两个目标（不删文件）。via 是主 wake 文件出现时的 reason
// （"inotify" 或 "poll"）；--also-file 命中一律 "also"；主文件检查优先。
func scanWakeTargets(targets []wakeTarget, via string) (wakeWaitResult, bool) {
	if len(targets) > 0 && wakeFilePresent(targets[0].path) {
		return wakeWaitResult{Woke: true, Reason: via}, true
	}
	if len(targets) > 1 && wakeFilePresent(targets[1].path) {
		return wakeWaitResult{Woke: true, Reason: wakeReasonAlso}, true
	}
	return wakeWaitResult{}, false
}

// wakeWaitOpenInotify 是 inotify 打开钩子（单测可替换以模拟「无 inotify」→ 轮询降级）。
var wakeWaitOpenInotify = openWakeInotify

// waitForWake 等待主 wake 文件或 also 文件出现，直到 deadline，或超时。
//
// 顺序：入口 stat（exists / also）→ inotify（仅在 mode != poll）→ 轮询降级。
// 不会删除/移动/改写任何文件；超时不是错误（woke=0 reason=timeout）。
func waitForWake(o wakeWaitOptions) wakeWaitResult {
	if o.PollEvery <= 0 {
		o.PollEvery = defaultWakePollMS * time.Millisecond
	}
	o.Mode = strings.ToLower(strings.TrimSpace(o.Mode))
	if o.Mode == "" {
		o.Mode = wakeModeAuto
	}
	if o.WakeFile == "" {
		return wakeWaitResult{Woke: false, Reason: wakeReasonTimeout}
	}
	targets := wakeTargetsFor(o)

	// 1) 入口检查：主 wake 文件优先；`exists` 只表示「调用时已经存在」。
	if wakeFilePresent(o.WakeFile) {
		return wakeWaitResult{Woke: true, Reason: wakeReasonExists}
	}
	if o.AlsoFile != "" && wakeFilePresent(o.AlsoFile) {
		return wakeWaitResult{Woke: true, Reason: wakeReasonAlso}
	}

	deadline := time.Now().Add(o.Timeout)
	if !time.Now().Before(deadline) { // --timeout 0：只做入口检查
		return wakeWaitResult{Woke: false, Reason: wakeReasonTimeout}
	}

	// 2) 优先 inotify；无 inotify / 目录缺失 / mode=poll → 落到轮询（同一绝对 deadline）。
	if o.Mode != wakeModePoll {
		if w, err := wakeWaitOpenInotify(targets); err == nil && w != nil {
			res, fallback := waitWakeInotify(w, targets, deadline, o.PollEvery)
			if !fallback {
				return res
			}
		}
	}

	// 3) 轮询降级：与旧 sleep_loop 相同的 0.25s 粒度（--poll-ms 可配）。
	return waitWakePoll(targets, deadline, o.PollEvery)
}

// waitWakePoll 是轮询降级：每 every 检查一次（最后一次用剩余时间，不超 deadline）。
func waitWakePoll(targets []wakeTarget, deadline time.Time, every time.Duration) wakeWaitResult {
	for {
		if res, ok := scanWakeTargets(targets, wakeReasonPoll); ok {
			return res
		}
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return wakeWaitResult{Woke: false, Reason: wakeReasonTimeout}
		}
		d := every
		if d <= 0 || d > remaining {
			d = remaining
		}
		time.Sleep(d)
	}
}

// ---------------- Linux inotify ----------------

// linuxSyscall 调一次 Linux 的 4 参数原始 syscall（trap, a1, a2, a3）。
//
// syscall.Syscall 的签名跨平台不同：Linux 是 (trap, a1, a2, a3)，Windows 是
// (trap, nargs, a1, a2, a3)。为了不在 wakewait 之外新增 build-tag 文件而保持非 Linux
// 可编译，这里用运行时类型断言取 Linux 签名；只有 runtime.GOOS=="linux" 时才会调用，
// 其他平台/未来签名变化时返回 ok=false（调用方 → 轮询降级）。
//
// 指针参数：调用方把 *byte 通过 unsafe.Pointer 转 uintptr 传入，并在调用后 runtime.KeepAlive
// 保持对象存活（syscall.Syscall 带有 go:uintptrkeepalive 语义，这里手动保证等价）。
func linuxSyscall(trap, a1, a2, a3 uintptr) (r1, r2 uintptr, errno int, ok bool) {
	fn, isLinuxSig := any(syscall.Syscall).(func(trap, a1, a2, a3 uintptr) (uintptr, uintptr, syscall.Errno))
	if !isLinuxSig {
		return 0, 0, 0, false
	}
	r1, r2, e := fn(trap, a1, a2, a3)
	return r1, r2, int(e), true
}

// inotifySyscallNumbers 返回各 Linux 架构的 inotify_init1 / inotify_add_watch syscall 号
// （来源：Go syscall zsysnum_linux_*.go；amd64 为 294/254，arm64/riscv64/loong64 为 26/27，
// arm 为 360/317，386 为 332/292，ppc64(le) 为 318/276，s390x 为 324/285）。
// 未列出的架构返回 ok=false → 轮询降级（功能不变，粒度回到 0.25s）。
func inotifySyscallNumbers() (init1, addWatch uintptr, ok bool) {
	switch runtime.GOARCH {
	case "amd64":
		return 294, 254, true
	case "arm64", "riscv64", "loong64":
		return 26, 27, true
	case "arm":
		return 360, 317, true
	case "386":
		return 332, 292, true
	case "ppc64", "ppc64le":
		return 318, 276, true
	case "s390x":
		return 324, 285, true
	}
	return 0, 0, false
}

// wakeDirWatch 是一个被 watch 的父目录：wd 为 inotify watch descriptor，
// targets 是落在该目录里的目标（主 wake 文件与/或 --also-file）。
type wakeDirWatch struct {
	dir     string
	wd      int32
	targets []wakeTarget
}

// wakeInotifyWatcher 持有 inotify fd（包成 *os.File 以使用 Go 的 deadline 轮询）与
// watch descriptor → 目标列表的映射。不负责删除文件。
type wakeInotifyWatcher struct {
	f    *os.File
	dirs []*wakeDirWatch
	byWD map[int32]*wakeDirWatch
}

func (w *wakeInotifyWatcher) close() {
	if w == nil || w.f == nil {
		return
	}
	_ = w.f.Close()
}

func (w *wakeInotifyWatcher) dropWatch(wd int32) {
	if w == nil || w.byWD == nil {
		return
	}
	delete(w.byWD, wd)
}

// openWakeInotify 建立 inotify 监听：先确认所有父目录存在且是目录，再 init1 + 每个目录
// add_watch（mask=IN_CREATE|IN_MOVED_TO|IN_CLOSE_WRITE），并把 fd 包成 *os.File（要求
// 支持 SetReadDeadline，否则降级轮询）。任何一步失败都返回 error → 调用方轮询。
func openWakeInotify(targets []wakeTarget) (*wakeInotifyWatcher, error) {
	if runtime.GOOS != "linux" {
		return nil, errWakeInotifyUnsupported
	}
	initNum, addNum, numsOK := inotifySyscallNumbers()
	if !numsOK {
		return nil, errWakeInotifyUnsupported
	}
	if len(targets) == 0 {
		return nil, errors.New("no wake targets")
	}

	// 父目录必须已存在；缺失（可能稍后才建）→ 整个等待轮询降级。
	dirOrder := make([]string, 0, len(targets))
	dirTargets := make(map[string][]wakeTarget, len(targets))
	for _, t := range targets {
		dir := filepath.Dir(t.path)
		if dir == "" {
			dir = "."
		}
		if _, seen := dirTargets[dir]; !seen {
			st, err := os.Stat(dir)
			if err != nil || !st.IsDir() {
				return nil, fmt.Errorf("wake dir %q unavailable", dir)
			}
			dirOrder = append(dirOrder, dir)
			dirTargets[dir] = nil
		}
		dirTargets[dir] = append(dirTargets[dir], t)
	}

	r1, _, errno, callOK := linuxSyscall(initNum, uintptr(inotifyNonblock|inotifyCloexec), 0, 0)
	if !callOK {
		return nil, errWakeInotifyUnsupported
	}
	if errno != 0 {
		return nil, fmt.Errorf("inotify_init1: errno %d", errno)
	}
	fd := int(r1)
	f := os.NewFile(uintptr(fd), "ah-netd-inotify")
	if f == nil {
		return nil, errors.New("inotify: invalid fd")
	}
	// 确认 fd 能进入 Go netpoller（能设 deadline）；不能则降级轮询（正常 Linux 一定可以）。
	if err := f.SetReadDeadline(time.Now().Add(time.Hour)); err != nil {
		_ = f.Close()
		return nil, fmt.Errorf("inotify: deadline unsupported: %v", err)
	}

	w := &wakeInotifyWatcher{f: f, byWD: make(map[int32]*wakeDirWatch, len(dirOrder))}
	for _, dir := range dirOrder {
		pathBytes, err := syscall.BytePtrFromString(dir)
		if err != nil {
			w.close()
			return nil, fmt.Errorf("inotify dir %q: %v", dir, err)
		}
		wr1, _, wErrno, wOK := linuxSyscall(addNum, uintptr(fd), uintptr(unsafe.Pointer(pathBytes)), uintptr(inotifyWatchMask))
		runtime.KeepAlive(pathBytes)
		if !wOK {
			w.close()
			return nil, errWakeInotifyUnsupported
		}
		if wErrno != 0 {
			w.close()
			return nil, fmt.Errorf("inotify_add_watch(%q): errno %d", dir, wErrno)
		}
		wd := int32(wr1)
		dw := &wakeDirWatch{dir: dir, wd: wd, targets: dirTargets[dir]}
		w.dirs = append(w.dirs, dw)
		w.byWD[wd] = dw
	}
	return w, nil
}

// wakeInotifyEvent 是解析后的一条 inotify 事件（name 不含尾部 NUL/padding）。
type wakeInotifyEvent struct {
	WD   int32
	Mask uint32
	Name string
}

// parseWakeInotifyEvents 解析 inotify(7) 的 struct inotify_event 流：
// 每条 = 16 字节头（wd/mask/cookie/len 各 4 字节，本机字节序）+ len 字节 name（NUL 补齐）。
// 返回 (events, complete)；截断/畸形时 complete=false（调用方会重新 stat 两个目标兜底）。
func parseWakeInotifyEvents(buf []byte) ([]wakeInotifyEvent, bool) {
	var out []wakeInotifyEvent
	off := 0
	for off < len(buf) {
		if len(buf)-off < 16 {
			return out, false
		}
		wd := int32(binary.NativeEndian.Uint32(buf[off:]))
		mask := binary.NativeEndian.Uint32(buf[off+4:])
		length := int(binary.NativeEndian.Uint32(buf[off+12:]))
		if length < 0 || length > len(buf)-off-16 {
			return out, false
		}
		nameBytes := buf[off+16 : off+16+length]
		if i := bytes.IndexByte(nameBytes, 0); i >= 0 {
			nameBytes = nameBytes[:i]
		}
		out = append(out, wakeInotifyEvent{WD: wd, Mask: mask, Name: string(nameBytes)})
		off += 16 + length
	}
	return out, true
}

// wakeEventAction 是 handleWakeInotifyEvents 的动作。
type wakeEventAction int

const (
	wakeEventContinue wakeEventAction = iota
	wakeEventDone
	wakeEventFallback
)

// handleWakeInotifyEvents 处理一次 read 拿到的整批事件：
//   - 只认 IN_CREATE|IN_MOVED_TO|IN_CLOSE_WRITE 且 (wd,name) 精确匹配目标的完整 basename；
//   - 命中后 stat 确认仍是普通文件（避免文件已被删掉的瞬态）；主 wake 文件优先于 also；
//   - IN_Q_OVERFLOW → 重新 stat 两个目标；IN_IGNORED → 移除该 watch，全没了 → 轮询降级；
//   - 畸形/截断缓冲 → 重新 stat 兜底。
func (w *wakeInotifyWatcher) handleWakeInotifyEvents(buf []byte, targets []wakeTarget) (wakeWaitResult, wakeEventAction) {
	events, complete := parseWakeInotifyEvents(buf)
	wakeSeen, alsoSeen, overflow := false, false, false
	for _, ev := range events {
		if ev.Mask&inotifyQOverflow != 0 {
			overflow = true
			continue
		}
		if ev.Mask&inotifyIgnored != 0 {
			w.dropWatch(ev.WD)
			continue
		}
		if ev.Mask&inotifyWatchMask == 0 {
			continue
		}
		dw := w.byWD[ev.WD]
		if dw == nil || ev.Name == "" {
			continue
		}
		for _, t := range dw.targets {
			if t.base != ev.Name {
				continue
			}
			if t.isAlso {
				alsoSeen = true
			} else {
				wakeSeen = true
			}
		}
	}
	if wakeSeen && len(targets) > 0 && wakeFilePresent(targets[0].path) {
		return wakeWaitResult{Woke: true, Reason: wakeReasonInotify}, wakeEventDone
	}
	if alsoSeen && len(targets) > 1 && wakeFilePresent(targets[1].path) {
		return wakeWaitResult{Woke: true, Reason: wakeReasonAlso}, wakeEventDone
	}
	if overflow || !complete {
		if res, ok := scanWakeTargets(targets, wakeReasonInotify); ok {
			return res, wakeEventDone
		}
	}
	if len(w.byWD) == 0 {
		// 全部 watch 都被移除（目录被删/卸载）→ 剩余时间交给轮询（目录可能稍后重建）。
		return wakeWaitResult{}, wakeEventFallback
	}
	return wakeWaitResult{}, wakeEventContinue
}

// waitWakeInotify 用已建立的 watcher 等到 deadline 或目标出现；同时每 every 做一次安全网 stat
// （inotify 立即醒；安全网保留旧 loop 的 0.25s 上界，事件丢失/符号链接目标后出现也不至于拖到
// timeout；安全网发现主文件时 reason=poll，命中 also 时 reason=also）。
// 返回 fallback=true 表示 inotify 不可继续（读错误/watch 全失效/deadline 不支持），
// 调用方应对剩余时间轮询降级（不延长 deadline）。总会关闭 watcher 的 fd。
func waitWakeInotify(w *wakeInotifyWatcher, targets []wakeTarget, deadline time.Time, every time.Duration) (wakeWaitResult, bool) {
	defer w.close()

	// 入口 stat → add_watch 之间的竞态：watch 装好后再查一次（此时算 inotify 路径）。
	if res, ok := scanWakeTargets(targets, wakeReasonInotify); ok {
		return res, false
	}
	if every <= 0 {
		every = defaultWakePollMS * time.Millisecond
	}

	buf := make([]byte, wakeInotifyBufSize)
	for {
		now := time.Now()
		remaining := deadline.Sub(now)
		if remaining <= 0 {
			// 到 deadline 的最终 stat（轮询式兜底）。
			if res, ok := scanWakeTargets(targets, wakeReasonPoll); ok {
				return res, false
			}
			return wakeWaitResult{Woke: false, Reason: wakeReasonTimeout}, false
		}
		// 等 inotify 事件；最多等到下一个安全网 tick（或 deadline）。
		wait := remaining
		if every < wait {
			wait = every
		}
		if err := w.f.SetReadDeadline(now.Add(wait)); err != nil {
			return wakeWaitResult{}, true
		}
		n, err := w.f.Read(buf)
		if n > 0 {
			res, action := w.handleWakeInotifyEvents(buf[:n], targets)
			switch action {
			case wakeEventDone:
				return res, false
			case wakeEventFallback:
				return wakeWaitResult{}, true
			}
			continue
		}
		if err != nil {
			if errors.Is(err, os.ErrDeadlineExceeded) || os.IsTimeout(err) {
				if !time.Now().Before(deadline) {
					// 到 deadline：最终 stat 后 timeout。
					if res, ok := scanWakeTargets(targets, wakeReasonPoll); ok {
						return res, false
					}
					return wakeWaitResult{Woke: false, Reason: wakeReasonTimeout}, false
				}
				// 安全网 tick：重新 stat 两个目标；命中 → poll/also，否则继续等 inotify。
				if res, ok := scanWakeTargets(targets, wakeReasonPoll); ok {
					return res, false
				}
				continue
			}
			// 其它读错误（EINTR 之外的意外）→ 剩余时间轮询，不把它当参数错。
			return wakeWaitResult{}, true
		}
	}
}
