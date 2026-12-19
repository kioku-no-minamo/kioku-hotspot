package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"testing"
	"time"
)

// ---------------- 测试助手（ww 前缀，避免与其它 *_test.go 冲突） ----------------

// wwAutoReason 是 auto 模式下「等待期间主 wake 文件出现」应得的 reason：
// Linux 走 inotify；Windows/其它平台 inotify 不可用 → 轮询降级 → poll。
func wwAutoReason() string {
	if runtime.GOOS == "linux" {
		return wakeReasonInotify
	}
	return wakeReasonPoll
}

// wwAutoPollEvery 是 auto 模式用例的 poll 参数：Linux 上设得比 timeout 大，让 auto 只能被
// inotify 事件唤醒（避免 250ms 安全网 tick 在事件竞态中先命中 → reason 不确定）；非 Linux
// 没有 inotify，用 20ms 让轮询降级快速发现文件。
func wwAutoPollEvery() time.Duration {
	if runtime.GOOS == "linux" {
		return 10 * time.Second
	}
	return 20 * time.Millisecond
}

func wwWrite(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("MkdirAll(%q): %v", filepath.Dir(path), err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatalf("WriteFile(%q): %v", path, err)
	}
}

func wwRead(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("ReadFile(%q): %v", path, err)
	}
	return string(b)
}

func wwExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// wwRun 执行 waitForWake 并返回结果与耗时。
func wwRun(t *testing.T, o wakeWaitOptions) (wakeWaitResult, time.Duration) {
	t.Helper()
	start := time.Now()
	res := waitForWake(o)
	return res, time.Since(start)
}

// wwAfter 在 delay 后于后台执行 fn；返回的 channel 在 fn 完成后关闭。
// 调用方必须在 waitForWake 返回后 <-done，避免后台 goroutine 与 t.TempDir 清理竞态。
func wwAfter(delay time.Duration, fn func()) <-chan struct{} {
	done := make(chan struct{})
	go func() {
		defer close(done)
		time.Sleep(delay)
		fn()
	}()
	return done
}

// wwDirNames 返回目录下条目名（排序后逗号连接），用于断言 wakewait 不产生/不删除任何文件。
func wwDirNames(t *testing.T, dir string) string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("ReadDir(%q): %v", dir, err)
	}
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		names = append(names, e.Name())
	}
	sort.Strings(names)
	return strings.Join(names, ",")
}

// wwInotifyBytes 造一条 inotify(7) struct inotify_event 字节（16 字节头 + NUL 补齐的 name）。
// name 为空 → len=0（IN_IGNORED/IN_Q_OVERFLOW 就是这样）。
func wwInotifyBytes(wd int32, mask uint32, name string) []byte {
	var nameField []byte
	if name != "" {
		nameField = append([]byte(name), 0)
		for len(nameField)%4 != 0 {
			nameField = append(nameField, 0)
		}
	}
	b := make([]byte, 16+len(nameField))
	binary.NativeEndian.PutUint32(b[0:], uint32(wd))
	binary.NativeEndian.PutUint32(b[4:], mask)
	binary.NativeEndian.PutUint32(b[8:], 0) // cookie
	binary.NativeEndian.PutUint32(b[12:], uint32(len(nameField)))
	copy(b[16:], nameField)
	return b
}

// ---------------- 参数解析 ----------------

func TestParseWakeWaitArgs(t *testing.T) {
	t.Setenv("AH_WAKEWAIT_MODE", "")
	stateWake := filepath.Join("state", "wake")
	netCell := filepath.Join("net", "cell.req")
	netReq := filepath.Join("net", "req")

	// 最小合法参数 + 默认值。
	o, err := parseWakeWaitArgs([]string{"--wake-file", "state/wake", "--timeout", "2"})
	if err != nil {
		t.Fatalf("minimal args: %v", err)
	}
	if o.WakeFile != stateWake || o.AlsoFile != "" || o.Timeout != 2*time.Second ||
		o.PollEvery != 250*time.Millisecond || o.Mode != wakeModeAuto {
		t.Fatalf("minimal defaults = %+v", o)
	}

	// 全量 flags（含路径 Clean、小数秒、--also-file、--poll-ms、--mode）。
	o, err = parseWakeWaitArgs([]string{
		"--wake-file", "./state/../state/wake",
		"--also-file", "net/cell.req",
		"--timeout", "0.25",
		"--poll-ms", "40",
		"--mode", "poll",
	})
	if err != nil {
		t.Fatalf("full args: %v", err)
	}
	if o.WakeFile != stateWake || o.AlsoFile != netCell || o.Timeout != 250*time.Millisecond ||
		o.PollEvery != 40*time.Millisecond || o.Mode != wakeModePoll {
		t.Fatalf("full flags = %+v", o)
	}

	// --flag=value 形式。
	o, err = parseWakeWaitArgs([]string{
		"--wake-file=state/wake", "--timeout=.5", "--poll-ms=100", "--also-file=net/req", "--mode=auto",
	})
	if err != nil {
		t.Fatalf("inline args: %v", err)
	}
	if o.WakeFile != stateWake || o.AlsoFile != netReq || o.Timeout != 500*time.Millisecond ||
		o.PollEvery != 100*time.Millisecond || o.Mode != wakeModeAuto {
		t.Fatalf("inline flags = %+v", o)
	}

	// --also-file "" = 未设置第二个文件（方便 shell 传 "${CELL_CPU_REQ:-}"）。
	o, err = parseWakeWaitArgs([]string{"--wake-file", "wake", "--timeout", "1", "--also-file", ""})
	if err != nil {
		t.Fatalf("empty --also-file should be accepted as unset: %v", err)
	}
	if o.AlsoFile != "" {
		t.Fatalf("empty --also-file = %q, want empty", o.AlsoFile)
	}

	// --poll-ms 边界：1 与 maxWakePollMS 合法。
	o, err = parseWakeWaitArgs([]string{"--wake-file", "wake", "--timeout", "1", "--poll-ms", "1"})
	if err != nil || o.PollEvery != time.Millisecond {
		t.Fatalf("--poll-ms 1: %+v, %v", o, err)
	}
	o, err = parseWakeWaitArgs([]string{"--wake-file", "wake", "--timeout", "1", "--poll-ms", "3600000"})
	if err != nil || o.PollEvery != time.Hour {
		t.Fatalf("--poll-ms 3600000: %+v, %v", o, err)
	}

	// 小数秒：合法形式与精确换算（math.Round 到 ns）。
	timeoutOK := []struct {
		in   string
		want time.Duration
	}{
		{"2", 2 * time.Second},
		{"0.25", 250 * time.Millisecond},
		{"1.5", 1500 * time.Millisecond},
		{"0.3", 300 * time.Millisecond},
		{"0.001", time.Millisecond},
		{"0", 0},
		{"0.0", 0},
		{".5", 500 * time.Millisecond},
		{"2.", 2 * time.Second},
		{"10", 10 * time.Second},
		{"0.000000001", time.Nanosecond},
	}
	for _, c := range timeoutOK {
		got, err := parseWakeTimeout(c.in)
		if err != nil || got != c.want {
			t.Errorf("parseWakeTimeout(%q) = %v, %v; want %v", c.in, got, err, c.want)
		}
	}

	// 坏 --timeout。
	timeoutBad := []string{
		"", "-1", "-0.5", "+1", "1e3", "1E3", "NaN", "Inf", "+Inf", "abc", "1.2.3", ".",
		" 1", "1 ", "0x10", "1,5", "1s", "1ms", "99999999999999999999999999",
	}
	for _, in := range timeoutBad {
		if d, err := parseWakeTimeout(in); err == nil {
			t.Errorf("parseWakeTimeout(%q) = %v, want error", in, d)
		}
	}

	// 环境变量 AH_WAKEWAIT_MODE：poll / 大小写空白 / 非法忽略保持 auto / flag 覆盖 env。
	t.Setenv("AH_WAKEWAIT_MODE", "poll")
	o, err = parseWakeWaitArgs([]string{"--wake-file", "wake", "--timeout", "1"})
	if err != nil || o.Mode != wakeModePoll {
		t.Errorf("env AH_WAKEWAIT_MODE=poll: mode=%q err=%v", o.Mode, err)
	}
	o, err = parseWakeWaitArgs([]string{"--wake-file", "wake", "--timeout", "1", "--mode", "auto"})
	if err != nil || o.Mode != wakeModeAuto {
		t.Errorf("explicit --mode auto should override env: mode=%q err=%v", o.Mode, err)
	}
	t.Setenv("AH_WAKEWAIT_MODE", " POLL ")
	o, err = parseWakeWaitArgs([]string{"--wake-file", "wake", "--timeout", "1"})
	if err != nil || o.Mode != wakeModePoll {
		t.Errorf("env ' POLL ' should trim/lower to poll: mode=%q err=%v", o.Mode, err)
	}
	t.Setenv("AH_WAKEWAIT_MODE", "bogus")
	o, err = parseWakeWaitArgs([]string{"--wake-file", "wake", "--timeout", "1"})
	if err != nil || o.Mode != wakeModeAuto {
		t.Errorf("invalid env should be ignored -> auto: mode=%q err=%v", o.Mode, err)
	}

	// 坏参数（缺必填 / 坏值 / 未知 flag / 位置参数 / 缺值 / 空路径 / 目录形态）。
	bad := [][]string{
		{},
		{"--wake-file", "wake"},
		{"--timeout", "1"},
		{"--wake-file", "", "--timeout", "1"},
		{"--wake-file=", "--timeout", "1"},
		{"--wake-file", ".", "--timeout", "1"},
		{"--wake-file", "/", "--timeout", "1"},
		{"--wake-file", "dir/", "--timeout", "1"},
		{"--wake-file", "wake\x00x", "--timeout", "1"},
		{"--wake-file", "wake", "--timeout"},
		{"--wake-file", "wake", "--timeout", ""},
		{"--wake-file", "wake", "--timeout", "abc"},
		{"--wake-file", "wake", "--timeout", "-1"},
		{"--wake-file", "wake", "--timeout", "NaN"},
		{"--wake-file", "wake", "--timeout", "Inf"},
		{"--wake-file", "wake", "--timeout", "1e2"},
		{"--wake-file", "wake", "--timeout", "1.2.3"},
		{"--wake-file", "wake", "--timeout", "."},
		{"--wake-file", "wake", "--timeout", "99999999999999999999999999"},
		{"--wake-file", "wake", "--timeout", "1", "--poll-ms"},
		{"--wake-file", "wake", "--timeout", "1", "--poll-ms", ""},
		{"--wake-file", "wake", "--timeout", "1", "--poll-ms", "0"},
		{"--wake-file", "wake", "--timeout", "1", "--poll-ms", "-1"},
		{"--wake-file", "wake", "--timeout", "1", "--poll-ms", "1.5"},
		{"--wake-file", "wake", "--timeout", "1", "--poll-ms", "abc"},
		{"--wake-file", "wake", "--timeout", "1", "--poll-ms", "250ms"},
		{"--wake-file", "wake", "--timeout", "1", "--poll-ms", "3600001"},
		{"--wake-file", "wake", "--timeout", "1", "--mode"},
		{"--wake-file", "wake", "--timeout", "1", "--mode", ""},
		{"--wake-file", "wake", "--timeout", "1", "--mode", "inotify"},
		{"--wake-file", "wake", "--timeout", "1", "--mode", "AUTO"},
		{"--wake-file", "wake", "--timeout", "1", "--mode", "poll "},
		{"--wake-file", "wake", "--timeout", "1", "--also-file"},
		{"--wake-file", "wake", "--timeout", "1", "--also-file", "/"},
		{"--wake-file", "wake", "--timeout", "1", "--also-file", "dir/"},
		{"--wake-file", "wake", "--timeout", "1", "--bogus"},
		{"--wake-file", "wake", "--timeout", "1", "--bogus=1"},
		{"--wake-file", "wake", "--timeout", "1", "extra"},
		{"--wake-file", "wake", "--timeout", "1", "--"},
		{"--timeout=1"},
	}
	for _, args := range bad {
		if o, err := parseWakeWaitArgs(args); err == nil {
			t.Errorf("parseWakeWaitArgs(%q) = %+v, want error", args, o)
		}
	}
}

// ---------------- inotify 事件解析 / 批处理逻辑（纯逻辑，跨平台） ----------------

func TestParseWakeInotifyEvents(t *testing.T) {
	// 常量锁定：与 Linux inotify(7) 一致（IN_CREATE|IN_MOVED_TO|IN_CLOSE_WRITE）。
	if inotifyCreate != 0x100 || inotifyMovedTo != 0x80 || inotifyCloseWrite != 0x8 || inotifyWatchMask != 0x188 {
		t.Fatalf("inotify mask constants = create:%#x moved:%#x close:%#x watch:%#x",
			inotifyCreate, inotifyMovedTo, inotifyCloseWrite, inotifyWatchMask)
	}
	if inotifyQOverflow != 0x4000 || inotifyIgnored != 0x8000 || inotifyNonblock != 0x800 || inotifyCloexec != 0x80000 {
		t.Fatalf("inotify flag constants = overflow:%#x ignored:%#x nonblock:%#x cloexec:%#x",
			inotifyQOverflow, inotifyIgnored, inotifyNonblock, inotifyCloexec)
	}

	// 单条：IN_CREATE / IN_MOVED_TO / IN_CLOSE_WRITE，带 NUL padding 的名字。
	for _, c := range []struct {
		wantMask uint32
		wantName string
	}{
		{inotifyCreate, "wake"},
		{inotifyMovedTo, "wake"},
		{inotifyCloseWrite, "wake"},
		{inotifyCreate, "cell.req"},
	} {
		buf := wwInotifyBytes(7, c.wantMask, c.wantName)
		evs, complete := parseWakeInotifyEvents(buf)
		if !complete || len(evs) != 1 {
			t.Fatalf("parse(%q): complete=%v n=%d", c.wantName, complete, len(evs))
		}
		if evs[0].WD != 7 || evs[0].Mask != c.wantMask || evs[0].Name != c.wantName {
			t.Fatalf("parse(%q) = %+v", c.wantName, evs[0])
		}
	}

	// 多条事件串联（含空 name 的 IN_IGNORED / IN_Q_OVERFLOW、wd=-1、非 0 cookie）。
	buf := append(wwInotifyBytes(3, inotifyCreate, "wake"), wwInotifyBytes(4, inotifyMovedTo, "cell.req")...)
	buf = append(buf, wwInotifyBytes(3, inotifyIgnored, "")...)
	buf = append(buf, wwInotifyBytes(-1, inotifyQOverflow, "")...)
	evs, complete := parseWakeInotifyEvents(buf)
	if !complete || len(evs) != 4 {
		t.Fatalf("multi parse: complete=%v n=%d", complete, len(evs))
	}
	if evs[0].WD != 3 || evs[0].Name != "wake" || evs[1].WD != 4 || evs[1].Name != "cell.req" ||
		evs[2].Mask != inotifyIgnored || evs[2].Name != "" || evs[3].WD != -1 || evs[3].Mask != inotifyQOverflow {
		t.Fatalf("multi events = %+v", evs)
	}

	// name 没有 NUL 结尾（len 恰好等于 name 长度）→ 原样取出。
	raw := make([]byte, 16+4)
	binary.NativeEndian.PutUint32(raw[0:], 5)
	binary.NativeEndian.PutUint32(raw[4:], inotifyCloseWrite)
	binary.NativeEndian.PutUint32(raw[12:], 4)
	copy(raw[16:], "wake")
	evs, complete = parseWakeInotifyEvents(raw)
	if !complete || len(evs) != 1 || evs[0].Name != "wake" {
		t.Fatalf("no-NUL parse = %+v complete=%v", evs, complete)
	}

	// 截断/畸形：短头、payload 越界、合法事件后跟半条。
	if evs, complete = parseWakeInotifyEvents(make([]byte, 10)); complete || len(evs) != 0 {
		t.Fatalf("short header should be incomplete: %+v complete=%v", evs, complete)
	}
	badLen := wwInotifyBytes(1, inotifyCreate, "wake")
	binary.NativeEndian.PutUint32(badLen[12:], 9999)
	if evs, complete = parseWakeInotifyEvents(badLen); complete || len(evs) != 0 {
		t.Fatalf("oversized payload should be incomplete: %+v complete=%v", evs, complete)
	}
	partial := append(wwInotifyBytes(1, inotifyCreate, "wake"), []byte{1, 2, 3}...)
	evs, complete = parseWakeInotifyEvents(partial)
	if complete || len(evs) != 1 || evs[0].Name != "wake" {
		t.Fatalf("partial parse = %+v complete=%v", evs, complete)
	}
	if evs, complete = parseWakeInotifyEvents(nil); !complete || len(evs) != 0 {
		t.Fatalf("empty parse = %+v complete=%v", evs, complete)
	}
}

func TestWakeInotifyEventBatch(t *testing.T) {
	dir := t.TempDir()
	wake := filepath.Join(dir, "wake")
	also := filepath.Join(dir, "cell.req")
	targets := []wakeTarget{
		{path: wake, base: "wake"},
		{path: also, base: "cell.req", isAlso: true},
	}
	mk := func() *wakeInotifyWatcher {
		return &wakeInotifyWatcher{
			byWD: map[int32]*wakeDirWatch{
				3: {dir: dir, wd: 3, targets: targets},
			},
		}
	}

	// 主 wake 文件出现（IN_CREATE）→ inotify / done。
	wwWrite(t, wake, "x\n")
	res, action := mk().handleWakeInotifyEvents(wwInotifyBytes(3, inotifyCreate, "wake"), targets)
	if action != wakeEventDone || !res.Woke || res.Reason != wakeReasonInotify {
		t.Fatalf("create event: res=%+v action=%v", res, action)
	}
	os.Remove(wake)

	// --also-file 通过 IN_MOVED_TO 出现 → also / done。
	wwWrite(t, also, "cell\n")
	res, action = mk().handleWakeInotifyEvents(wwInotifyBytes(3, inotifyMovedTo, "cell.req"), targets)
	if action != wakeEventDone || !res.Woke || res.Reason != wakeReasonAlso {
		t.Fatalf("also moved_to event: res=%+v action=%v", res, action)
	}
	os.Remove(also)

	// 无关文件名（含前缀相同的 wake.tmp / wake2）→ 继续等待，不误报。
	wwWrite(t, wake, "x\n")
	for _, name := range []string{"wake.tmp", "wake2", "xwake", "cell.req.tmp", "Cell.req"} {
		if res, action = mk().handleWakeInotifyEvents(wwInotifyBytes(3, inotifyCreate, name), targets); action != wakeEventContinue || res.Woke {
			t.Fatalf("unrelated name %q should not wake: res=%+v action=%v", name, res, action)
		}
	}
	// 事件 name 对但文件已不存在（被删的瞬态）→ 不误报。
	os.Remove(wake)
	if res, action = mk().handleWakeInotifyEvents(wwInotifyBytes(3, inotifyCreate, "wake"), targets); action != wakeEventContinue || res.Woke {
		t.Fatalf("stale event without file should not wake: res=%+v action=%v", res, action)
	}
	// 未知 wd → 忽略；没有 watch 的 mask 位（IN_ACCESS）→ 忽略。
	if res, action = mk().handleWakeInotifyEvents(wwInotifyBytes(99, inotifyCreate, "wake"), targets); action != wakeEventContinue || res.Woke {
		t.Fatalf("unknown wd should not wake: res=%+v action=%v", res, action)
	}
	wwWrite(t, wake, "x\n")
	if res, action = mk().handleWakeInotifyEvents(wwInotifyBytes(3, 0x1, "wake"), targets); action != wakeEventContinue || res.Woke {
		t.Fatalf("unwatched mask should not wake: res=%+v action=%v", res, action)
	}

	// 同批事件里 wake 与 also 都命中 → 主 wake 文件优先（inotify）。
	wwWrite(t, also, "cell\n")
	batch := append(wwInotifyBytes(3, inotifyCreate, "cell.req"), wwInotifyBytes(3, inotifyCreate, "wake")...)
	res, action = mk().handleWakeInotifyEvents(batch, targets)
	if action != wakeEventDone || !res.Woke || res.Reason != wakeReasonInotify {
		t.Fatalf("both in one batch should prefer wake: res=%+v action=%v", res, action)
	}
	os.Remove(wake)

	// IN_Q_OVERFLOW（wd=-1、空 name）→ 重新 stat 兜底：also 在则 another；都不在则继续。
	buf := wwInotifyBytes(-1, inotifyQOverflow, "")
	res, action = mk().handleWakeInotifyEvents(buf, targets)
	if action != wakeEventDone || !res.Woke || res.Reason != wakeReasonAlso {
		t.Fatalf("overflow rescan should find also: res=%+v action=%v", res, action)
	}
	os.Remove(also)
	if res, action = mk().handleWakeInotifyEvents(buf, targets); action != wakeEventContinue || res.Woke {
		t.Fatalf("overflow with no files should continue: res=%+v action=%v", res, action)
	}

	// 畸形缓冲 → 重新 stat 兜底（wake 在 → inotify）。
	wwWrite(t, wake, "x\n")
	if res, action = mk().handleWakeInotifyEvents([]byte{1, 2, 3}, targets); action != wakeEventDone || !res.Woke || res.Reason != wakeReasonInotify {
		t.Fatalf("truncated buffer rescan should find wake: res=%+v action=%v", res, action)
	}

	// IN_IGNORED：watch 被移除；全部移除 → 剩余时间交给轮询（fallback）。
	w := mk()
	if res, action = w.handleWakeInotifyEvents(wwInotifyBytes(3, inotifyIgnored, ""), targets); action != wakeEventFallback || res.Woke {
		t.Fatalf("IN_IGNORED last watch should fallback: res=%+v action=%v", res, action)
	}
	if len(w.byWD) != 0 {
		t.Fatalf("IN_IGNORED should drop watch: %v", w.byWD)
	}
}

// ---------------- 等待行为（t.TempDir；Windows 走 poll，Linux 走 inotify） ----------------

func TestWakeWaitExisting(t *testing.T) {
	dir := t.TempDir()
	wake := filepath.Join(dir, "wake")
	wwWrite(t, wake, "1700000000\n")

	// 入口已存在 → 立即 exists，耗时远小于 timeout；文件内容/存在性不变。
	res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, Timeout: 2 * time.Second, PollEvery: 20 * time.Millisecond})
	if !res.Woke || res.Reason != wakeReasonExists {
		t.Fatalf("existing wake: res=%+v, want woke=1 reason=exists", res)
	}
	if el >= time.Second {
		t.Fatalf("existing wake should return immediately, elapsed=%v", el)
	}
	if got := wwRead(t, wake); got != "1700000000\n" {
		t.Fatalf("existing wake content changed: %q", got)
	}

	// --also-file 已存在（主 wake 不存在）→ woke=1 reason=also。
	dir2 := t.TempDir()
	wake2 := filepath.Join(dir2, "state", "wake")
	also2 := filepath.Join(dir2, "net", "dns-cell.cpu-restart")
	wwWrite(t, also2, "1234\n")
	res, el = wwRun(t, wakeWaitOptions{WakeFile: wake2, AlsoFile: also2, Timeout: 2 * time.Second, PollEvery: 20 * time.Millisecond})
	if !res.Woke || res.Reason != wakeReasonAlso {
		t.Fatalf("existing also: res=%+v, want woke=1 reason=also", res)
	}
	if el >= time.Second {
		t.Fatalf("existing also should return immediately, elapsed=%v", el)
	}
	if wwExists(wake2) {
		t.Fatalf("wake file should not be created by wakewait")
	}
	if got := wwRead(t, also2); got != "1234\n" {
		t.Fatalf("also content changed: %q", got)
	}

	// 两个都已在：主 wake 文件优先 → exists。
	wwWrite(t, wake2, "w\n")
	res, _ = wwRun(t, wakeWaitOptions{WakeFile: wake2, AlsoFile: also2, Timeout: 2 * time.Second, PollEvery: 20 * time.Millisecond})
	if !res.Woke || res.Reason != wakeReasonExists {
		t.Fatalf("both existing: res=%+v, want exists", res)
	}
}

func TestWakeWaitCreate(t *testing.T) {
	// auto：Linux 走 inotify，非 Linux 轮询降级；都在 100ms 后出现后很快返回（远小于 3s timeout）。
	dir := t.TempDir()
	wake := filepath.Join(dir, "wake")
	done := wwAfter(100*time.Millisecond, func() { wwWrite(t, wake, "wake\n") })
	res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, Timeout: 3 * time.Second, PollEvery: wwAutoPollEvery()})
	<-done
	if !res.Woke || res.Reason != wwAutoReason() {
		t.Fatalf("auto create: res=%+v, want woke=1 reason=%s", res, wwAutoReason())
	}
	if el >= 1500*time.Millisecond {
		t.Fatalf("auto create should wake early (not wait timeout), elapsed=%v", el)
	}
	if got := wwRead(t, wake); got != "wake\n" {
		t.Fatalf("created wake content = %q", got)
	}

	// --mode poll 强制轮询 → reason=poll（Linux 上也是 poll）。
	dir2 := t.TempDir()
	wake2 := filepath.Join(dir2, "wake")
	done = wwAfter(100*time.Millisecond, func() { wwWrite(t, wake2, "wake2\n") })
	res, el = wwRun(t, wakeWaitOptions{WakeFile: wake2, Timeout: 3 * time.Second, PollEvery: 20 * time.Millisecond, Mode: wakeModePoll})
	<-done
	if !res.Woke || res.Reason != wakeReasonPoll {
		t.Fatalf("poll create: res=%+v, want woke=1 reason=poll", res)
	}
	if el >= 1500*time.Millisecond {
		t.Fatalf("poll create should wake early, elapsed=%v", el)
	}

	// PollEvery=0 → 使用默认 250ms 粒度；仍应在 timeout 前醒来（最多 ~250ms）。
	dir3 := t.TempDir()
	wake3 := filepath.Join(dir3, "wake")
	done = wwAfter(80*time.Millisecond, func() { wwWrite(t, wake3, "wake3\n") })
	res, el = wwRun(t, wakeWaitOptions{WakeFile: wake3, Timeout: 3 * time.Second, Mode: wakeModePoll})
	<-done
	if !res.Woke || res.Reason != wakeReasonPoll {
		t.Fatalf("default poll interval create: res=%+v", res)
	}
	if el >= 1500*time.Millisecond {
		t.Fatalf("default poll interval should wake early, elapsed=%v", el)
	}
}

func TestWakeWaitRenameToWake(t *testing.T) {
	// 同目录 temp + rename（ah-netd 写 wake / netmon dns_wake 的原子写法）→ IN_MOVED_TO。
	for _, mode := range []string{wakeModeAuto, wakeModePoll} {
		dir := t.TempDir()
		wake := filepath.Join(dir, "wake")
		tmp := filepath.Join(dir, "wake.tmp.1")
		wwWrite(t, tmp, "1700000001\n")
		done := wwAfter(100*time.Millisecond, func() {
			if err := os.Rename(tmp, wake); err != nil {
				t.Errorf("rename: %v", err)
			}
		})
		poll := 20 * time.Millisecond
		if mode == wakeModeAuto {
			poll = wwAutoPollEvery()
		}
		res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, Timeout: 3 * time.Second, PollEvery: poll, Mode: mode})
		<-done
		want := wwAutoReason()
		if mode == wakeModePoll {
			want = wakeReasonPoll
		}
		if !res.Woke || res.Reason != want {
			t.Fatalf("%s rename: res=%+v, want woke=1 reason=%s", mode, res, want)
		}
		if el >= 1500*time.Millisecond {
			t.Fatalf("%s rename should wake early, elapsed=%v", mode, el)
		}
		if got := wwRead(t, wake); got != "1700000001\n" {
			t.Fatalf("%s rename wake content = %q", mode, got)
		}
		if wwExists(tmp) {
			t.Fatalf("%s rename: temp should be gone (renamed by test)", mode)
		}
		if names := wwDirNames(t, dir); names != "wake" {
			t.Fatalf("%s rename: dir entries = %q, want only wake", mode, names)
		}
	}
}

func TestWakeWaitAlsoFile(t *testing.T) {
	// also 在不同目录，等待期间出现 → reason=also；主 wake 不存在；两个目录都监听。
	t.Run("different dir", func(t *testing.T) {
		dir := t.TempDir()
		wake := filepath.Join(dir, "state", "wake")
		also := filepath.Join(dir, "net", "dns-cell.cpu-restart")
		// 父目录需在等待开始前存在；否则按设计整段降级轮询（Linux auto 用例 poll 设得很大 → 会等满 timeout）。
		if err := os.MkdirAll(filepath.Dir(wake), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Dir(also), 0o755); err != nil {
			t.Fatal(err)
		}
		done := wwAfter(100*time.Millisecond, func() { wwWrite(t, also, "1234\n") })
		res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, AlsoFile: also, Timeout: 3 * time.Second, PollEvery: wwAutoPollEvery()})
		<-done
		if !res.Woke || res.Reason != wakeReasonAlso {
			t.Fatalf("also different dir: res=%+v, want woke=1 reason=also", res)
		}
		if el >= 1500*time.Millisecond {
			t.Fatalf("also different dir should wake early, elapsed=%v", el)
		}
		if wwExists(wake) {
			t.Fatalf("wake should not exist")
		}
		if got := wwRead(t, also); got != "1234\n" {
			t.Fatalf("also content = %q", got)
		}
	})

	// 同一目录（共享 watch）：also 出现 → also。
	t.Run("same dir", func(t *testing.T) {
		dir := t.TempDir()
		wake := filepath.Join(dir, "wake")
		also := filepath.Join(dir, "cell.req")
		done := wwAfter(100*time.Millisecond, func() { wwWrite(t, also, "1\n") })
		res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, AlsoFile: also, Timeout: 3 * time.Second, PollEvery: wwAutoPollEvery()})
		<-done
		if !res.Woke || res.Reason != wakeReasonAlso || el >= 1500*time.Millisecond {
			t.Fatalf("also same dir: res=%+v elapsed=%v", res, el)
		}
	})

	// poll 模式 also 出现 → 仍是 also（reason 不区分机制）。
	t.Run("poll mode", func(t *testing.T) {
		dir := t.TempDir()
		wake := filepath.Join(dir, "wake")
		also := filepath.Join(dir, "cell.req")
		done := wwAfter(100*time.Millisecond, func() { wwWrite(t, also, "1\n") })
		res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, AlsoFile: also, Timeout: 3 * time.Second, PollEvery: 20 * time.Millisecond, Mode: wakeModePoll})
		<-done
		if !res.Woke || res.Reason != wakeReasonAlso || el >= 1500*time.Millisecond {
			t.Fatalf("also poll mode: res=%+v elapsed=%v", res, el)
		}
	})

	// 两个文件都可触发时，主 wake 文件出现 → inotify/poll（不是 also）。
	t.Run("wake wins when it appears", func(t *testing.T) {
		dir := t.TempDir()
		wake := filepath.Join(dir, "wake")
		also := filepath.Join(dir, "cell.req")
		done := wwAfter(100*time.Millisecond, func() { wwWrite(t, wake, "w\n") })
		res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, AlsoFile: also, Timeout: 3 * time.Second, PollEvery: wwAutoPollEvery()})
		<-done
		if !res.Woke || res.Reason != wwAutoReason() || el >= 1500*time.Millisecond {
			t.Fatalf("wake with also configured: res=%+v elapsed=%v, want reason=%s", res, el, wwAutoReason())
		}
	})

	// also 的父目录一开始不存在 → 整个等待降级轮询；目录稍后建好并写 also → 仍能 also 醒来。
	t.Run("also dir missing -> poll fallback", func(t *testing.T) {
		dir := t.TempDir()
		wake := filepath.Join(dir, "state", "wake")
		also := filepath.Join(dir, "late", "nested", "cell.req")
		done := wwAfter(120*time.Millisecond, func() { wwWrite(t, also, "9\n") })
		res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, AlsoFile: also, Timeout: 3 * time.Second, PollEvery: 20 * time.Millisecond})
		<-done
		if !res.Woke || res.Reason != wakeReasonAlso {
			t.Fatalf("also dir missing fallback: res=%+v, want also", res)
		}
		if el >= 1500*time.Millisecond {
			t.Fatalf("also dir missing fallback should wake early, elapsed=%v", el)
		}
		if got := wwRead(t, also); got != "9\n" {
			t.Fatalf("also content = %q", got)
		}
	})
}

func TestWakeWaitTimeout(t *testing.T) {
	dir := t.TempDir()
	wake := filepath.Join(dir, "wake")

	// auto 模式：没有文件 → timeout；耗时确认真的等了 ~timeout。
	res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, Timeout: 120 * time.Millisecond, PollEvery: 20 * time.Millisecond})
	if res.Woke || res.Reason != wakeReasonTimeout {
		t.Fatalf("auto timeout: res=%+v, want woke=0 reason=timeout", res)
	}
	if el < 100*time.Millisecond || el > 2*time.Second {
		t.Fatalf("auto timeout elapsed = %v, want ~120ms", el)
	}
	if wwExists(wake) {
		t.Fatalf("timeout must not create wake file")
	}

	// poll 模式：同上。
	res, el = wwRun(t, wakeWaitOptions{WakeFile: wake, Timeout: 120 * time.Millisecond, PollEvery: 20 * time.Millisecond, Mode: wakeModePoll})
	if res.Woke || res.Reason != wakeReasonTimeout {
		t.Fatalf("poll timeout: res=%+v", res)
	}
	if el < 100*time.Millisecond || el > 2*time.Second {
		t.Fatalf("poll timeout elapsed = %v, want ~120ms", el)
	}

	// 父目录缺失：不报错、不创建目录；轮询降级后超时（woke=0 reason=timeout，exit 0）。
	missing := filepath.Join(dir, "no-such-dir", "wake")
	res, el = wwRun(t, wakeWaitOptions{WakeFile: missing, Timeout: 120 * time.Millisecond, PollEvery: 20 * time.Millisecond})
	if res.Woke || res.Reason != wakeReasonTimeout {
		t.Fatalf("missing dir timeout: res=%+v", res)
	}
	if el < 100*time.Millisecond || el > 2*time.Second {
		t.Fatalf("missing dir timeout elapsed = %v", el)
	}
	if wwExists(filepath.Join(dir, "no-such-dir")) {
		t.Fatalf("wakewait must not create the missing parent dir")
	}

	// --timeout 0：只做入口检查；文件不存在 → 立即 timeout（不等待）。
	start := time.Now()
	res = waitForWake(wakeWaitOptions{WakeFile: wake, Timeout: 0})
	if res.Woke || res.Reason != wakeReasonTimeout {
		t.Fatalf("zero timeout absent: res=%+v", res)
	}
	if time.Since(start) > 500*time.Millisecond {
		t.Fatalf("zero timeout should return immediately, elapsed=%v", time.Since(start))
	}

	// --timeout 0 但文件已存在 → exists（入口检查仍生效）。
	wwWrite(t, wake, "w\n")
	res = waitForWake(wakeWaitOptions{WakeFile: wake, Timeout: 0})
	if !res.Woke || res.Reason != wakeReasonExists {
		t.Fatalf("zero timeout existing: res=%+v, want exists", res)
	}
}

func TestWakeWaitIgnoresUnrelated(t *testing.T) {
	// 同目录出现无关文件（名字前缀相同/其它名字/同名目录在别处）不应误触发；目录本身不算 [ -f ]。
	dir := t.TempDir()
	wake := filepath.Join(dir, "wake")
	also := filepath.Join(dir, "cell.req")
	done := wwAfter(60*time.Millisecond, func() {
		wwWrite(t, filepath.Join(dir, "wake.tmp"), "tmp\n")
		wwWrite(t, filepath.Join(dir, "wake.tmp.1"), "tmp\n")
		wwWrite(t, filepath.Join(dir, "wake2"), "tmp\n")
		wwWrite(t, filepath.Join(dir, "xwake"), "tmp\n")
		wwWrite(t, filepath.Join(dir, "cell.req.tmp"), "tmp\n")
		_ = os.MkdirAll(filepath.Join(dir, "other", "wake"), 0o755) // 别的目录里的同名目录
	})
	res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, AlsoFile: also, Timeout: 250 * time.Millisecond, PollEvery: 20 * time.Millisecond})
	<-done
	if res.Woke || res.Reason != wakeReasonTimeout {
		t.Fatalf("unrelated files should not wake: res=%+v", res)
	}
	if el < 200*time.Millisecond {
		t.Fatalf("unrelated files: returned too early (%v)", el)
	}

	// 目标路径本身是目录（wake / also 都是目录）→ 与 [ -f ] 一致，不算存在 → timeout。
	dir2 := t.TempDir()
	wd := filepath.Join(dir2, "wake")
	ad := filepath.Join(dir2, "cell.req")
	if err := os.MkdirAll(wd, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(ad, 0o755); err != nil {
		t.Fatal(err)
	}
	if got := wakeFilePresent(wd); got {
		t.Fatalf("directory at wake path should not count as present")
	}
	res, _ = wwRun(t, wakeWaitOptions{WakeFile: wd, AlsoFile: ad, Timeout: 120 * time.Millisecond, PollEvery: 20 * time.Millisecond})
	if res.Woke || res.Reason != wakeReasonTimeout {
		t.Fatalf("directory targets should not wake: res=%+v", res)
	}
	if st, err := os.Stat(wd); err != nil || !st.IsDir() {
		t.Fatalf("wake directory should be untouched: %v %v", st, err)
	}
}

func TestWakeWaitNoInotifyFallback(t *testing.T) {
	// 注入「无 inotify」：auto 模式必须降级轮询并在文件出现时 reason=poll（Linux 上也一样）。
	old := wakeWaitOpenInotify
	t.Cleanup(func() { wakeWaitOpenInotify = old })
	calls := 0
	wakeWaitOpenInotify = func(targets []wakeTarget) (*wakeInotifyWatcher, error) {
		calls++
		return nil, errors.New("injected: no inotify")
	}

	dir := t.TempDir()
	wake := filepath.Join(dir, "wake")
	done := wwAfter(80*time.Millisecond, func() { wwWrite(t, wake, "wake\n") })
	res, el := wwRun(t, wakeWaitOptions{WakeFile: wake, Timeout: 3 * time.Second, PollEvery: 20 * time.Millisecond})
	<-done
	if !res.Woke || res.Reason != wakeReasonPoll {
		t.Fatalf("injected no-inotify: res=%+v, want woke=1 reason=poll", res)
	}
	if el >= 1500*time.Millisecond {
		t.Fatalf("fallback should wake early, elapsed=%v", el)
	}
	if calls != 1 {
		t.Fatalf("auto mode should try inotify once, calls=%d", calls)
	}
	if got := wwRead(t, wake); got != "wake\n" {
		t.Fatalf("fallback wake content = %q", got)
	}

	// 注入后超时也正常：woke=0 reason=timeout，且确实尝试过 inotify。
	dir2 := t.TempDir()
	calls = 0
	res, el = wwRun(t, wakeWaitOptions{WakeFile: filepath.Join(dir2, "wake"), Timeout: 120 * time.Millisecond, PollEvery: 20 * time.Millisecond})
	if res.Woke || res.Reason != wakeReasonTimeout {
		t.Fatalf("injected no-inotify timeout: res=%+v", res)
	}
	if el < 100*time.Millisecond || el > 2*time.Second {
		t.Fatalf("injected no-inotify timeout elapsed=%v", el)
	}
	if calls != 1 {
		t.Fatalf("auto timeout should try inotify once, calls=%d", calls)
	}

	// Mode=poll：根本不调 inotify 钩子（即使它在 Linux 上可用）。
	calls = 0
	dir3 := t.TempDir()
	wake3 := filepath.Join(dir3, "wake")
	done = wwAfter(60*time.Millisecond, func() { wwWrite(t, wake3, "x\n") })
	res, _ = wwRun(t, wakeWaitOptions{WakeFile: wake3, Timeout: 2 * time.Second, PollEvery: 20 * time.Millisecond, Mode: wakeModePoll})
	<-done
	if !res.Woke || res.Reason != wakeReasonPoll {
		t.Fatalf("mode=poll: res=%+v", res)
	}
	if calls != 0 {
		t.Fatalf("mode=poll must not open inotify, calls=%d", calls)
	}
}

func TestWakeWaitDoesNotDelete(t *testing.T) {
	// 1) 已存在：内容、inode（SameFile）、mtime 都不变；目录里没有多余文件。
	dir := t.TempDir()
	wake := filepath.Join(dir, "wake")
	also := filepath.Join(dir, "cell.req")
	wwWrite(t, wake, "keep-wake\n")
	wwWrite(t, also, "keep-also\n")
	beforeW, err := os.Stat(wake)
	if err != nil {
		t.Fatal(err)
	}
	beforeA, err := os.Stat(also)
	if err != nil {
		t.Fatal(err)
	}
	res, _ := wwRun(t, wakeWaitOptions{WakeFile: wake, AlsoFile: also, Timeout: time.Second, PollEvery: 20 * time.Millisecond})
	if !res.Woke || res.Reason != wakeReasonExists {
		t.Fatalf("preexisting both: res=%+v", res)
	}
	afterW, err := os.Stat(wake)
	if err != nil {
		t.Fatalf("wake was deleted: %v", err)
	}
	afterA, err := os.Stat(also)
	if err != nil {
		t.Fatalf("also was deleted: %v", err)
	}
	if !os.SameFile(beforeW, afterW) || !beforeW.ModTime().Equal(afterW.ModTime()) {
		t.Fatalf("preexisting wake was replaced/touched")
	}
	if !os.SameFile(beforeA, afterA) || !beforeA.ModTime().Equal(afterA.ModTime()) {
		t.Fatalf("preexisting also was replaced/touched")
	}
	if got := wwRead(t, wake); got != "keep-wake\n" {
		t.Fatalf("wake content = %q", got)
	}
	if got := wwRead(t, also); got != "keep-also\n" {
		t.Fatalf("also content = %q", got)
	}
	if names := wwDirNames(t, dir); names != "cell.req,wake" {
		t.Fatalf("dir entries after exists = %q", names)
	}

	// 2) 等待期间出现的主 wake 文件：返回后仍存在，内容不变，目录里只有它。
	dir2 := t.TempDir()
	wake2 := filepath.Join(dir2, "state", "wake")
	wwWrite(t, filepath.Join(dir2, "state", "unrelated"), "x")
	done := wwAfter(80*time.Millisecond, func() { wwWrite(t, wake2, "fresh-wake\n") })
	res, _ = wwRun(t, wakeWaitOptions{WakeFile: wake2, Timeout: 2 * time.Second, PollEvery: wwAutoPollEvery()})
	<-done
	if !res.Woke || res.Reason != wwAutoReason() {
		t.Fatalf("created wake: res=%+v", res)
	}
	if got := wwRead(t, wake2); got != "fresh-wake\n" {
		t.Fatalf("created wake content after return = %q", got)
	}
	if names := wwDirNames(t, filepath.Join(dir2, "state")); names != "unrelated,wake" {
		t.Fatalf("state dir entries after create = %q", names)
	}

	// 3) 等待期间出现的 also 文件：返回后仍存在、内容不变，wake 仍不存在，目录里只有它。
	dir3 := t.TempDir()
	wake3 := filepath.Join(dir3, "state", "wake")
	also3 := filepath.Join(dir3, "net", "cell.req")
	if err := os.MkdirAll(filepath.Dir(wake3), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(also3), 0o755); err != nil {
		t.Fatal(err)
	}
	done = wwAfter(80*time.Millisecond, func() { wwWrite(t, also3, "fresh-also\n") })
	res, _ = wwRun(t, wakeWaitOptions{WakeFile: wake3, AlsoFile: also3, Timeout: 2 * time.Second, PollEvery: wwAutoPollEvery()})
	<-done
	if !res.Woke || res.Reason != wakeReasonAlso {
		t.Fatalf("created also: res=%+v", res)
	}
	if got := wwRead(t, also3); got != "fresh-also\n" {
		t.Fatalf("created also content after return = %q", got)
	}
	if wwExists(wake3) {
		t.Fatalf("wake must not be created when only also appeared")
	}
	if names := wwDirNames(t, filepath.Join(dir3, "net")); names != "cell.req" {
		t.Fatalf("net dir entries after create = %q", names)
	}
}

// ---------------- CLI（stdout/退出码） ----------------

func TestRunWakeWaitCLI(t *testing.T) {
	dir := t.TempDir()
	wake := filepath.Join(dir, "wake")
	missing := filepath.Join(dir, "nope")
	also := filepath.Join(dir, "cell.req")

	// 已存在：精确 2 行 KV，rc 0；文件仍在。
	wwWrite(t, wake, "1\n")
	var rc int
	out := captureProbeStdout(t, func() { rc = runWakeWaitCLI([]string{"--wake-file", wake, "--timeout", "2"}) })
	if rc != 0 || out != "woke=1\nreason=exists\n" {
		t.Fatalf("exists CLI: rc=%d out=%q", rc, out)
	}
	if got := wwRead(t, wake); got != "1\n" {
		t.Fatalf("exists CLI deleted/changed wake: %q", got)
	}
	// --flag=value 形式。
	rc = 0
	out = captureProbeStdout(t, func() { rc = runWakeWaitCLI([]string{"--wake-file=" + wake, "--timeout=1"}) })
	if rc != 0 || out != "woke=1\nreason=exists\n" {
		t.Fatalf("exists CLI inline: rc=%d out=%q", rc, out)
	}
	os.Remove(wake)

	// 超时：woke=0 reason=timeout，rc 仍是 0；耗时约 timeout。
	start := time.Now()
	rc = 0
	out = captureProbeStdout(t, func() {
		rc = runWakeWaitCLI([]string{"--wake-file", missing, "--timeout", "0.08", "--poll-ms", "10"})
	})
	el := time.Since(start)
	if rc != 0 || out != "woke=0\nreason=timeout\n" {
		t.Fatalf("timeout CLI: rc=%d out=%q", rc, out)
	}
	if el < 50*time.Millisecond || el > 2*time.Second {
		t.Fatalf("timeout CLI elapsed = %v, want ~80ms", el)
	}
	if wwExists(missing) {
		t.Fatalf("timeout CLI must not create wake")
	}

	// --also-file 已存在（主 wake 不存在）→ also；不删除 also。
	wwWrite(t, also, "42\n")
	rc = 0
	out = captureProbeStdout(t, func() {
		rc = runWakeWaitCLI([]string{"--wake-file", missing, "--also-file", also, "--timeout", "1", "--poll-ms", "10"})
	})
	if rc != 0 || out != "woke=1\nreason=also\n" {
		t.Fatalf("also CLI: rc=%d out=%q", rc, out)
	}
	if got := wwRead(t, also); got != "42\n" {
		t.Fatalf("also CLI deleted/changed also: %q", got)
	}
	os.Remove(also)

	// --mode poll：等待期间创建 → woke=1 reason=poll（Linux 上也是 poll）。
	wakePoll := filepath.Join(dir, "wake-poll")
	done := wwAfter(80*time.Millisecond, func() { wwWrite(t, wakePoll, "p\n") })
	rc = 0
	out = captureProbeStdout(t, func() {
		rc = runWakeWaitCLI([]string{"--wake-file", wakePoll, "--timeout", "2", "--poll-ms", "20", "--mode", "poll"})
	})
	<-done
	if rc != 0 || out != "woke=1\nreason=poll\n" {
		t.Fatalf("poll CLI: rc=%d out=%q", rc, out)
	}
	if got := wwRead(t, wakePoll); got != "p\n" {
		t.Fatalf("poll CLI wake content = %q", got)
	}

	// auto：等待期间创建 → Linux inotify / 非 Linux poll。
	wakeAuto := filepath.Join(dir, "wake-auto")
	autoPollMS := "20"
	if runtime.GOOS == "linux" {
		autoPollMS = "3600000" // Linux auto 用 inotify；poll-ms 设大避免安全网 tick 与事件竞态
	}
	done = wwAfter(80*time.Millisecond, func() { wwWrite(t, wakeAuto, "a\n") })
	rc = 0
	out = captureProbeStdout(t, func() {
		rc = runWakeWaitCLI([]string{"--wake-file", wakeAuto, "--timeout", "2", "--poll-ms", autoPollMS})
	})
	<-done
	wantAuto := fmt.Sprintf("woke=1\nreason=%s\n", wwAutoReason())
	if rc != 0 || out != wantAuto {
		t.Fatalf("auto CLI: rc=%d out=%q want %q", rc, out, wantAuto)
	}

	// --timeout 0：不存在 → 立即 timeout；存在 → exists。
	rc = 0
	out = captureProbeStdout(t, func() {
		rc = runWakeWaitCLI([]string{"--wake-file", filepath.Join(dir, "none"), "--timeout", "0"})
	})
	if rc != 0 || out != "woke=0\nreason=timeout\n" {
		t.Fatalf("zero timeout CLI: rc=%d out=%q", rc, out)
	}

	// 坏参数 → rc 2 且无 stdout（shell 据此回落旧 sleep_loop）。
	bad := [][]string{
		{},
		{"--wake-file", wake},
		{"--timeout", "1"},
		{"--wake-file", wake, "--timeout", "abc"},
		{"--wake-file", wake, "--timeout", "-1"},
		{"--wake-file", wake, "--timeout", "1", "--poll-ms", "0"},
		{"--wake-file", wake, "--timeout", "1", "--poll-ms", "abc"},
		{"--wake-file", wake, "--timeout", "1", "--mode", "bogus"},
		{"--wake-file", wake, "--timeout", "1", "--bogus"},
		{"--wake-file", wake, "--timeout", "1", "extra"},
		{"--wake-file", wake, "--timeout"},
		{"--wake-file", ".", "--timeout", "1"},
		{"--wake-file", wake, "--timeout", "1", "--also-file"},
	}
	for _, args := range bad {
		rc = 0
		out = captureProbeStdout(t, func() { rc = runWakeWaitCLI(args) })
		if rc != 2 || out != "" {
			t.Errorf("bad CLI args %q: rc=%d out=%q; want rc=2, empty stdout", args, rc, out)
		}
	}
}

// ---------------- Linux 真 inotify ----------------

func TestWakeWaitInotifyLinux(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("linux inotify only（Windows 上 auto 走 poll 降级，已由上面跨平台用例覆盖）")
	}
	if _, _, ok := inotifySyscallNumbers(); !ok {
		t.Skipf("no inotify syscall numbers for %s", runtime.GOARCH)
	}

	// 直接打开 watcher：父目录存在 → 成功；缺失 → error（调用方会轮询降级）。
	dir := t.TempDir()
	wake := filepath.Join(dir, "wake")
	w, err := openWakeInotify([]wakeTarget{{path: wake, base: "wake"}})
	if err != nil {
		t.Fatalf("openWakeInotify existing dir: %v", err)
	}
	if w == nil || w.f == nil || len(w.byWD) != 1 {
		t.Fatalf("watcher = %+v", w)
	}
	w.close()

	if _, err := openWakeInotify([]wakeTarget{{path: filepath.Join(dir, "missing", "wake"), base: "wake"}}); err == nil {
		t.Fatalf("openWakeInotify missing dir should error")
	}

	// auto 模式：创建 / rename / also 都走 inotify（reason 精确）。
	dir2 := t.TempDir()
	wake2 := filepath.Join(dir2, "state", "wake")
	also2 := filepath.Join(dir2, "net", "cell.req")
	// 父目录需在等待开始前就存在（目录缺失会按设计降级轮询 → reason=poll）。
	if err := os.MkdirAll(filepath.Dir(wake2), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(also2), 0o755); err != nil {
		t.Fatal(err)
	}
	done := wwAfter(80*time.Millisecond, func() { wwWrite(t, wake2, "w\n") })
	res, el := wwRun(t, wakeWaitOptions{WakeFile: wake2, AlsoFile: also2, Timeout: 3 * time.Second, PollEvery: wwAutoPollEvery()})
	<-done
	if !res.Woke || res.Reason != wakeReasonInotify {
		t.Fatalf("linux inotify create: res=%+v", res)
	}
	if el >= time.Second {
		t.Fatalf("linux inotify create should be prompt, elapsed=%v", el)
	}
	os.Remove(wake2)

	// 先写好 temp，再等 80ms rename 到 wake。
	tmp := filepath.Join(dir2, "state", "wake.tmp.9")
	wwWrite(t, tmp, "moved\n")
	done = wwAfter(80*time.Millisecond, func() { _ = os.Rename(tmp, wake2) })
	res, _ = wwRun(t, wakeWaitOptions{WakeFile: wake2, AlsoFile: also2, Timeout: 3 * time.Second, PollEvery: wwAutoPollEvery()})
	<-done
	if !res.Woke || res.Reason != wakeReasonInotify {
		t.Fatalf("linux inotify rename: res=%+v", res)
	}
	if got := wwRead(t, wake2); got != "moved\n" {
		t.Fatalf("linux inotify renamed content = %q", got)
	}
	os.Remove(wake2)

	done = wwAfter(80*time.Millisecond, func() { wwWrite(t, also2, "cell\n") })
	res, _ = wwRun(t, wakeWaitOptions{WakeFile: wake2, AlsoFile: also2, Timeout: 3 * time.Second, PollEvery: wwAutoPollEvery()})
	<-done
	if !res.Woke || res.Reason != wakeReasonAlso {
		t.Fatalf("linux inotify also: res=%+v", res)
	}

	// --mode poll 在 Linux 上强制轮询：创建 → reason=poll。
	dir3 := t.TempDir()
	wake3 := filepath.Join(dir3, "wake")
	done = wwAfter(80*time.Millisecond, func() { wwWrite(t, wake3, "p\n") })
	res, _ = wwRun(t, wakeWaitOptions{WakeFile: wake3, Timeout: 3 * time.Second, PollEvery: 20 * time.Millisecond, Mode: wakeModePoll})
	<-done
	if !res.Woke || res.Reason != wakeReasonPoll {
		t.Fatalf("linux mode poll: res=%+v", res)
	}

	// poll-ms 安全网：wake 先是指向不存在目标的符号链接（入口 os.Stat 跟随 → 不算 [ -f ]）；
	// 80ms 后目标在同一目录创建（事件名是 target，不是 wake → 不匹配），由安全网 tick stat 发现
	// → reason=poll（不是等到 timeout）。
	dir4 := t.TempDir()
	wake4 := filepath.Join(dir4, "wake")
	target4 := filepath.Join(dir4, "wake.target")
	if err := os.Symlink(target4, wake4); err != nil {
		t.Logf("skip symlink safety-net subtest (symlink unavailable): %v", err)
	} else {
		done = wwAfter(80*time.Millisecond, func() { wwWrite(t, target4, "linked\n") })
		res, el = wwRun(t, wakeWaitOptions{WakeFile: wake4, Timeout: 3 * time.Second, PollEvery: 60 * time.Millisecond})
		<-done
		if !res.Woke || res.Reason != wakeReasonPoll {
			t.Fatalf("inotify safety-net stat: res=%+v, want woke=1 reason=poll", res)
		}
		if el >= 1500*time.Millisecond {
			t.Fatalf("inotify safety-net stat should be prompt, elapsed=%v", el)
		}
		if got := wwRead(t, wake4); got != "linked\n" {
			t.Fatalf("safety-net wake content = %q", got)
		}
	}
}
