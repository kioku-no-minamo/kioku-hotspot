package main

import (
	"context"
	"encoding/binary"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

// nlMsg 造一条只有 nlmsghdr（+可选 payload）的 netlink 消息，带 4 字节对齐 padding。
func nlMsg(mtype uint16, payload []byte) []byte {
	total := 16 + len(payload)
	padded := (total + 3) &^ 3
	b := make([]byte, padded)
	binary.NativeEndian.PutUint32(b[0:], uint32(total))
	binary.NativeEndian.PutUint16(b[4:], mtype)
	copy(b[16:], payload)
	return b
}

func joinMsgs(msgs ...[]byte) []byte {
	var out []byte
	for _, m := range msgs {
		out = append(out, m...)
	}
	return out
}

func TestSummarizeNetlinkKinds(t *testing.T) {
	cases := []struct {
		name  string
		buf   []byte
		bits  eventKind
		count int64
	}{
		{"link new+del", joinMsgs(nlMsg(rtmNewLink, nil), nlMsg(rtmDelLink, nil)), evLink, 2},
		{"addr new+del", joinMsgs(nlMsg(rtmNewAddr, nil), nlMsg(rtmDelAddr, nil)), evAddr, 2},
		{"route new+del", joinMsgs(nlMsg(rtmNewRoute, nil), nlMsg(rtmDelRoute, nil)), evRoute, 2},
		{"rule new+del", joinMsgs(nlMsg(rtmNewRule, nil), nlMsg(rtmDelRule, nil)), evRule, 2},
		{"mixed batch", joinMsgs(nlMsg(rtmNewLink, nil), nlMsg(rtmNewAddr, nil), nlMsg(rtmDelRoute, nil), nlMsg(rtmNewRule, nil)),
			evLink | evAddr | evRoute | evRule, 4},
		{"unknown type ignored", nlMsg(99, nil), 0, 0},
		{"noop ignored", nlMsg(nlmsgNoop, nil), 0, 0},
		{"done ignored", nlMsg(nlmsgDone, nil), 0, 0},
		{"overrun -> resync", nlMsg(nlmsgOverrun, nil), evResync, 1},
		{"ack error 0 ignored", nlMsg(nlmsgError, []byte{0, 0, 0, 0}), 0, 0},
		{"error errno -> resync", nlMsg(nlmsgError, []byte{0x97, 0xff, 0xff, 0xff}), evResync, 1},
		{"one-byte payload padded", nlMsg(rtmNewLink, []byte{7}), evLink, 1},
		{"truncated header", []byte{1, 2, 3}, evResync, 1},
		{"empty", nil, 0, 0},
	}
	for _, c := range cases {
		got := summarizeNetlink(c.buf)
		if got.bits != c.bits || got.count != c.count {
			t.Errorf("%s: got bits=%#x count=%d, want bits=%#x count=%d", c.name, got.bits, got.count, c.bits, c.count)
		}
	}

	// nlmsg_len 超过剩余字节 → 畸形，补 resync。
	hdr := make([]byte, 16)
	binary.NativeEndian.PutUint32(hdr[0:], 100)
	binary.NativeEndian.PutUint16(hdr[4:], rtmNewLink)
	got := summarizeNetlink(hdr)
	if got.bits != evResync || got.count != 1 {
		t.Errorf("oversized nlmsg_len: got bits=%#x count=%d", got.bits, got.count)
	}
}

func TestEventKindNames(t *testing.T) {
	cases := map[eventKind]string{
		0:                                  "none",
		evLink:                             "link",
		evAddr | evRoute:                   "addr+route",
		evLink | evAddr | evRoute | evRule: "link+addr+route+rule",
		evResync:                           "resync",
		evLink | evAddr | evResync:         "link+addr+resync",
	}
	for m, want := range cases {
		if got := m.names(); got != want {
			t.Errorf("names(%#x)=%q, want %q", m, got, want)
		}
	}
}

func TestParseUTCOffset(t *testing.T) {
	cases := []struct {
		in   string
		want int
		ok   bool
	}{
		{"+0800\n", 8 * 3600, true},
		{"+0800", 8 * 3600, true},
		{"-0530", -(5*3600 + 30*60), true},
		{"+0000", 0, true},
		{"-0000", 0, true},
		{"+0545", 5*3600 + 45*60, true},
		{"-1100", -11 * 3600, true},
		{"+1400", 14 * 3600, true},
		{"  +0900  ", 9 * 3600, true},
		{"", 0, false},
		{"UTC", 0, false},
		{"+08", 0, false},
		{"+08:00", 0, false},
		{"0800", 0, false},
		{"+08000", 0, false},
		{"+08a0", 0, false},
		{"+2400", 0, false},
		{"+0860", 0, false},
		{"+08 0", 0, false},
	}
	for _, c := range cases {
		got, ok := parseUTCOffset(c.in)
		if ok != c.ok || got != c.want {
			t.Errorf("parseUTCOffset(%q)=(%d,%v), want (%d,%v)", c.in, got, ok, c.want, c.ok)
		}
	}
}

func TestApplyLocalTimezoneAndLogPrefix(t *testing.T) {
	old := time.Local
	defer func() { time.Local = old }()

	// +0800 → time.Local 为固定 +08:00，不依赖宿主机 zoneinfo。
	time.Local = time.UTC
	if !applyLocalTimezoneFrom(func() ([]byte, error) { return []byte("+0800\n"), nil }) {
		t.Fatal("applyLocalTimezoneFrom(+0800) = false, want true")
	}
	if _, off := time.Now().Zone(); off != 8*3600 {
		t.Fatalf("time.Local offset=%d, want 28800", off)
	}

	// 日志时间戳必须是本地时区（与 date '+%m-%d %H:%M:%S' 一致），不是 UTC。
	path := filepath.Join(t.TempDir(), "netd.log")
	start := time.Now()
	(&logger{path: path}).printf("tz probe")
	end := time.Now()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read log: %v", err)
	}
	rest, ok := strings.CutPrefix(string(b), "[")
	if !ok {
		t.Fatalf("log line missing '[' prefix: %q", string(b))
	}
	stamp, _, ok := strings.Cut(rest, "] [netd] tz probe\n")
	if !ok {
		t.Fatalf("unexpected log line: %q", string(b))
	}
	matched := false
	for ts := start.Add(-2 * time.Second); !ts.After(end.Add(2 * time.Second)); ts = ts.Add(time.Second) {
		if stamp == ts.In(time.Local).Format("01-02 15:04:05") {
			matched = true
			break
		}
	}
	if !matched {
		t.Errorf("log timestamp=%q, want local time near %q (UTC would be %q)",
			stamp, start.In(time.Local).Format("01-02 15:04:05"), start.UTC().Format("01-02 15:04:05"))
	}

	// 失败 / 空 / 垃圾输出：保持原 time.Local 不变。
	keep := time.FixedZone("keep", 3600)
	time.Local = keep
	if applyLocalTimezoneFrom(func() ([]byte, error) { return nil, errors.New("date: not found") }) {
		t.Error("applyLocalTimezoneFrom(error) = true, want false")
	}
	if time.Local != keep {
		t.Errorf("time.Local changed on error: %v", time.Local)
	}
	if applyLocalTimezoneFrom(func() ([]byte, error) { return []byte("not-a-zone\n"), nil }) {
		t.Error("applyLocalTimezoneFrom(garbage) = true, want false")
	}
	if applyLocalTimezoneFrom(func() ([]byte, error) { return []byte(""), nil }) {
		t.Error("applyLocalTimezoneFrom(empty) = true, want false")
	}
	if time.Local != keep {
		t.Errorf("time.Local changed on bad output: %v", time.Local)
	}
}

func TestNextDueDebounce(t *testing.T) {
	base := time.Date(2026, 12, 17, 12, 0, 0, 0, time.UTC)
	zero := time.Time{}
	cases := []struct {
		name    string
		last    time.Time
		first   time.Time
		lastTrg time.Time
		want    time.Time
	}{
		{"quiet period", base, base, zero, base.Add(400 * time.Millisecond)},
		{"max delay caps continuous events", base, base.Add(-1200 * time.Millisecond), zero, base.Add(300 * time.Millisecond)},
		{"cooldown dominates", base, base, base.Add(-500 * time.Millisecond), base.Add(500 * time.Millisecond)},
		{"old trigger no effect", base, base, base.Add(-5 * time.Second), base.Add(400 * time.Millisecond)},
	}
	for _, c := range cases {
		got := nextDue(c.last, c.first, c.lastTrg, 400*time.Millisecond, 1500*time.Millisecond, time.Second)
		if !got.Equal(c.want) {
			t.Errorf("%s: nextDue=%v, want %v", c.name, got, c.want)
		}
	}
}

func TestWriteWakeFile(t *testing.T) {
	dir := t.TempDir()
	wake := filepath.Join(dir, "ah_state", "wake")
	if err := writeWakeFile(wake, 1765000000); err != nil {
		t.Fatalf("writeWakeFile: %v", err)
	}
	b, err := os.ReadFile(wake)
	if err != nil {
		t.Fatalf("read wake: %v", err)
	}
	if string(b) != "1765000000\n" {
		t.Errorf("wake content=%q, want epoch+newline", string(b))
	}
	if err := writeWakeFile(wake, 1765000001); err != nil {
		t.Fatalf("writeWakeFile second: %v", err)
	}
	b, _ = os.ReadFile(wake)
	if string(b) != "1765000001\n" {
		t.Errorf("wake content after update=%q", string(b))
	}
	entries, _ := os.ReadDir(filepath.Dir(wake))
	if len(entries) != 1 || entries[0].Name() != "wake" {
		t.Errorf("unexpected files after atomic wake update: %v", entries)
	}
}

func TestLoadConfigEnvPrecedence(t *testing.T) {
	for _, k := range []string{
		"AH_MODDIR", "AH_NETCTL", "AH_WAKE", "AH_STATE_DIR", "AH_LOG", "NETWATCH_LOG", "NETWATCH_PID",
		"AH_NETD_DEBOUNCE_MS", "AH_NETD_MAX_DELAY_MS", "AH_NETD_MIN_INTERVAL_MS", "AH_NETD_RECONCILE_TIMEOUT_S",
	} {
		t.Setenv(k, "")
	}

	t.Setenv("AH_MODDIR", "/tmp/ahmod")
	cfg := loadConfig()
	if cfg.modDir != "/tmp/ahmod" {
		t.Errorf("modDir=%q", cfg.modDir)
	}
	if want := filepath.Join("/tmp/ahmod", "tools", "netctl.sh"); cfg.netctl != want {
		t.Errorf("netctl=%q want %q", cfg.netctl, want)
	}
	if want := filepath.Join(defaultStateDir, "wake"); cfg.wake != want {
		t.Errorf("wake=%q want %q", cfg.wake, want)
	}
	if cfg.logPath != defaultLog || cfg.pidFile != defaultPIDFile {
		t.Errorf("default log/pid: %q %q", cfg.logPath, cfg.pidFile)
	}
	if cfg.debounce != 400*time.Millisecond || cfg.maxDelay != 1500*time.Millisecond ||
		cfg.minInterval != time.Second || cfg.reconcileTimeout != 60*time.Second {
		t.Errorf("default timing: %v %v %v %v", cfg.debounce, cfg.maxDelay, cfg.minInterval, cfg.reconcileTimeout)
	}

	t.Setenv("AH_WAKE", "/x/wake")
	t.Setenv("AH_STATE_DIR", "/x/state")
	t.Setenv("AH_NETCTL", "/x/netctl.sh")
	t.Setenv("NETWATCH_PID", "/x/netwatch.pid")
	t.Setenv("NETWATCH_LOG", "/x/netwatch.log")
	t.Setenv("AH_LOG", "/x/ah.log")
	t.Setenv("AH_NETD_DEBOUNCE_MS", "250")
	t.Setenv("AH_NETD_MAX_DELAY_MS", "200") // 小于 debounce → 夹到 debounce
	t.Setenv("AH_NETD_MIN_INTERVAL_MS", "0")
	t.Setenv("AH_NETD_RECONCILE_TIMEOUT_S", "5")
	cfg = loadConfig()
	if cfg.wake != "/x/wake" || cfg.netctl != "/x/netctl.sh" || cfg.pidFile != "/x/netwatch.pid" {
		t.Errorf("overrides: wake=%q netctl=%q pid=%q", cfg.wake, cfg.netctl, cfg.pidFile)
	}
	if cfg.logPath != "/x/netwatch.log" {
		t.Errorf("NETWATCH_LOG should win: %q", cfg.logPath)
	}
	if cfg.debounce != 250*time.Millisecond || cfg.maxDelay != 250*time.Millisecond ||
		cfg.minInterval != 0 || cfg.reconcileTimeout != 5*time.Second {
		t.Errorf("timing overrides: %v %v %v %v", cfg.debounce, cfg.maxDelay, cfg.minInterval, cfg.reconcileTimeout)
	}

	// AH_WAKE 为空时退回 AH_STATE_DIR/wake；NETWATCH_LOG 为空时退回 AH_LOG。
	t.Setenv("AH_WAKE", "")
	t.Setenv("AH_STATE_DIR", "/x/state")
	t.Setenv("NETWATCH_LOG", "")
	cfg = loadConfig()
	if want := filepath.Join("/x/state", "wake"); cfg.wake != want {
		t.Errorf("wake fallback=%q want %q", cfg.wake, want)
	}
	if cfg.logPath != "/x/ah.log" {
		t.Errorf("AH_LOG fallback=%q", cfg.logPath)
	}

	// 非法数值 → 默认值。
	t.Setenv("AH_NETD_DEBOUNCE_MS", "abc")
	t.Setenv("AH_NETD_MAX_DELAY_MS", "-1")
	cfg = loadConfig()
	if cfg.debounce != 400*time.Millisecond || cfg.maxDelay != 1500*time.Millisecond {
		t.Errorf("invalid env should fall back to defaults: %v %v", cfg.debounce, cfg.maxDelay)
	}
}

func TestIsWatcherCmdline(t *testing.T) {
	cases := map[string]bool{
		"/data/adb/modules/auto_hotspot/bin/ah-netd":               true,
		"sh /data/adb/modules/auto_hotspot/tools/netwatch.sh":      true,
		"/data/local/tmp/ahnetd":                                   true,
		"sh /data/adb/modules/auto_hotspot/tools/netwatch.sh stop": false,
		"/data/adb/modules/auto_hotspot/bin/ah-netd --check":       false,
		"/data/adb/modules/auto_hotspot/bin/ah-netd --version":     false,
		"/system/bin/sleep 10":                                     false,
		"":                                                         false,
	}
	for cmd, want := range cases {
		if got := isWatcherCmdline(cmd); got != want {
			t.Errorf("isWatcherCmdline(%q)=%v, want %v", cmd, got, want)
		}
	}
}

func TestPIDFileAtomicAndCleanup(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "netwatch.pid")
	if err := writePIDFile(path, 4242); err != nil {
		t.Fatalf("writePIDFile: %v", err)
	}
	if got := readPIDFile(path); got != 4242 {
		t.Errorf("readPIDFile=%d, want 4242", got)
	}
	if err := writePIDFile(path, 5252); err != nil {
		t.Fatalf("writePIDFile second: %v", err)
	}
	if got := readPIDFile(path); got != 5252 {
		t.Errorf("readPIDFile=%d, want 5252", got)
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 1 || entries[0].Name() != "netwatch.pid" {
		t.Errorf("temp files left behind: %v", entries)
	}
	removePIDFile(path, 4242) // 不匹配 → 不能删
	if got := readPIDFile(path); got != 5252 {
		t.Errorf("removePIDFile removed a pidfile that belongs to another pid: %q", got)
	}
	removePIDFile(path, 5252)
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Errorf("pid file still exists after matching remove: %v", err)
	}
	// 垃圾内容 → 0
	if err := os.WriteFile(path, []byte("not-a-pid\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if got := readPIDFile(path); got != 0 {
		t.Errorf("garbage pid file read as %d", got)
	}
}

func TestProcSelfOnLinux(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("/proc is Linux-only")
	}
	st, ok := readProcStat(os.Getpid())
	if !ok {
		t.Fatal("readProcStat(self) failed")
	}
	if procGone(st, ok) {
		t.Errorf("self state should be alive: %q", st.state)
	}
	if st.ppid != os.Getppid() {
		t.Errorf("ppid=%d, want %d", st.ppid, os.Getppid())
	}
	if cmd := procCmdline(os.Getpid()); !strings.Contains(cmd, ".test") {
		t.Errorf("procCmdline(self)=%q, expected test binary", cmd)
	}
}

// runFakeNetctl 写一个假 netctl 脚本：把参数记到 AH_NETD_TEST_OUT 并按 AH_NETD_TEST_RC 退出。
func writeFakeNetctl(t *testing.T, dir, body string) string {
	t.Helper()
	p := filepath.Join(dir, "fake-netctl.sh")
	if err := os.WriteFile(p, []byte(body), 0o755); err != nil {
		t.Fatalf("write fake netctl: %v", err)
	}
	return p
}

func TestRunReconcileInvocation(t *testing.T) {
	if _, err := exec.LookPath("sh"); err != nil {
		t.Skip("sh not found")
	}
	dir := t.TempDir()
	out := filepath.Join(dir, "args.txt")
	t.Setenv("AH_NETD_TEST_OUT", filepath.ToSlash(out))
	t.Setenv("AH_NETD_TEST_RC", "0")
	netctl := writeFakeNetctl(t, dir, "#!/bin/sh\nprintf '%s\\n' \"$*\" > \"$AH_NETD_TEST_OUT\"\nexit \"${AH_NETD_TEST_RC:-0}\"\n")
	cfg := &config{modDir: dir, netctl: filepath.ToSlash(netctl), reconcileTimeout: 15 * time.Second}

	rc, note := runReconcile(context.Background(), cfg)
	if rc != 0 || note != "" {
		t.Fatalf("runReconcile: rc=%d note=%q", rc, note)
	}
	b, err := os.ReadFile(out)
	if err != nil {
		t.Fatalf("read args: %v", err)
	}
	if got := strings.TrimSpace(string(b)); got != "reconcile --force" {
		t.Errorf("netctl args=%q, want %q", got, "reconcile --force")
	}

	t.Setenv("AH_NETD_TEST_RC", "3")
	if rc, note := runReconcile(context.Background(), cfg); rc != 3 || note != "" {
		t.Errorf("failure rc: got rc=%d note=%q, want rc=3", rc, note)
	}
}

func TestRunReconcileTimeoutKillsChild(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("process-group kill semantics verified on Linux")
	}
	if _, err := exec.LookPath("sh"); err != nil {
		t.Skip("sh not found")
	}
	dir := t.TempDir()
	netctl := writeFakeNetctl(t, dir, "#!/bin/sh\nsleep 5\n")
	cfg := &config{modDir: dir, netctl: filepath.ToSlash(netctl), reconcileTimeout: 250 * time.Millisecond}
	start := time.Now()
	rc, note := runReconcile(context.Background(), cfg)
	elapsed := time.Since(start)
	if rc != -1 || note != "timeout" {
		t.Errorf("timeout: rc=%d note=%q, want -1/timeout", rc, note)
	}
	if elapsed > 3000*time.Millisecond {
		t.Errorf("timeout took too long: %v", elapsed)
	}
}

func TestRunReconcileCanceled(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("process-group kill semantics verified on Linux")
	}
	if _, err := exec.LookPath("sh"); err != nil {
		t.Skip("sh not found")
	}
	dir := t.TempDir()
	netctl := writeFakeNetctl(t, dir, "#!/bin/sh\nsleep 5\n")
	cfg := &config{modDir: dir, netctl: filepath.ToSlash(netctl), reconcileTimeout: 10 * time.Second}
	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(150 * time.Millisecond)
		cancel()
	}()
	start := time.Now()
	rc, note := runReconcile(ctx, cfg)
	if rc != -1 || note != "canceled" {
		t.Errorf("cancel: rc=%d note=%q, want -1/canceled", rc, note)
	}
	if elapsed := time.Since(start); elapsed > 3*time.Second {
		t.Errorf("cancel took too long: %v", elapsed)
	}
}
