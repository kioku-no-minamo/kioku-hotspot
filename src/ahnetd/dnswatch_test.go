package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func wfile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func watchTestCfg(t *testing.T) (dnsWatchConfig, string, string, string) {
	t.Helper()
	root := t.TempDir()
	netDir := filepath.Join(root, "ah_net")
	stateDir := filepath.Join(root, "ah_state")
	procRoot := filepath.Join(root, "proc")
	for _, d := range []string{netDir, stateDir, procRoot} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	cfg := dnsWatchConfig{
		enabled: true, modDir: root, netDir: netDir, stateDir: stateDir,
		logPath: filepath.Join(root, "auto_hotspot.log"), configPath: filepath.Join(root, "config.conf"),
		netmon: filepath.Join(root, "netmon.sh"), dhcpdns: filepath.Join(root, "dhcpdns.sh"),
		inhibitPath:  filepath.Join(netDir, "native"),
		heartbeat:    filepath.Join(netDir, "dns.watch_go"),
		restartReq:   filepath.Join(netDir, "dns.restart_req"),
		watchRestart: filepath.Join(netDir, "dns.watch_restart"),
		forceFb:      filepath.Join(netDir, "dns.force_fb"),
		fallbackTTL:  120,
		fallbackDNS:  "223.5.5.5",
		procRoot:     procRoot,
		netmonOn:     false, netmonDNS: false,
		qBytes: 512, qChecks: 4, guardEvery: 8, tick: 20 * time.Millisecond,
	}
	return cfg, netDir, stateDir, procRoot
}

type watchTestEvent struct {
	V      int    `json:"v"`
	TS     int64  `json:"ts"`
	Event  string `json:"event"`
	Detail string `json:"detail"`
}

// readWatchEvents 按 JSONL 逐行解析 events-*.jsonl（1.92 起一次触发可能写多条事件）。
func readWatchEvents(t *testing.T, stateDir string) []watchTestEvent {
	t.Helper()
	files, _ := filepath.Glob(filepath.Join(stateDir, "events-*.jsonl"))
	var out []watchTestEvent
	for _, f := range files {
		b, err := os.ReadFile(f)
		if err != nil {
			t.Fatalf("read event file %s: %v", f, err)
		}
		for i, line := range strings.Split(string(b), "\n") {
			if strings.TrimSpace(line) == "" {
				continue
			}
			var ev watchTestEvent
			if err := json.Unmarshal([]byte(line), &ev); err != nil {
				t.Fatalf("event JSON invalid %s:%d: %v (%q)", f, i+1, err, line)
			}
			out = append(out, ev)
		}
	}
	return out
}

func findWatchEvents(evs []watchTestEvent, name string) []watchTestEvent {
	var out []watchTestEvent
	for _, ev := range evs {
		if ev.Event == name {
			out = append(out, ev)
		}
	}
	return out
}

func TestParseUDPRecvQ(t *testing.T) {
	// 设备实测行格式（缩略）：local=192.168.1.1:5353（0101A8C0:14E9），rx_queue=0x200=512。
	data := "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops\n" +
		"   0: 00000000:0035 00000000:0000 07 00000000:00000000 00:00000000 00000000     0        0 100 2 0 0\n" +
		" 6187: 0101A8C0:14E9 00000000:0000 07 00000000:00000200 00:00000000 00000000     0        0 50494271 2 0 0\n"
	if got := parseUDPRecvQ(data, 5353); got != 512 {
		t.Fatalf("parseUDPRecvQ 5353 = %d, want 512", got)
	}
	if got := parseUDPRecvQ(data, 5354); got != 0 {
		t.Fatalf("parseUDPRecvQ 5354 = %d, want 0", got)
	}
	if got := parseUDPRecvQ("", 5353); got != 0 {
		t.Fatalf("empty = %d, want 0", got)
	}
	if got := parseUDPRecvQ("garbage\n x:y\n", 5353); got != 0 {
		t.Fatalf("garbage = %d, want 0", got)
	}
	// 多行同端口取最大（正常只有一行）；十六进制大值。
	multi := " 1: 0101A8C0:14E9 0:0 07 00000000:00000400 0 0 0 0 0 0 0\n" +
		" 2: 0101A8C0:14E9 0:0 07 00000000:0000a000 0 0 0 0 0 0 0\n"
	if got := parseUDPRecvQ(multi, 5353); got != 0xa000 {
		t.Fatalf("multi = %d, want %d", got, 0xa000)
	}
}

// 1.95：dnslog_tail 口径（与 stabilityd dns_ctx_dnslog_tail 一致）：最后 1–3 条非空 query/reply 行，
// 空白压 "_"、"|" 连接；forwarded/cached/started 不收录；>160 字节只保留末尾（最新）160 字节。
func TestDNSLogTailTokens(t *testing.T) {
	data := "dnsmasq: started, version 2.93\n" +
		"dnsmasq: query[A] first.example from 192.168.1.1\n" +
		"dnsmasq: reply first.example is 1.1.1.1\n" +
		"\n" +
		"dnsmasq: forwarded second.example to 198.19.255.254\n" +
		"dnsmasq: cached second.example is 2.2.2.2\n" +
		"dnsmasq: query[A]\tsecond.example   from 192.168.1.1\n" +
		"dnsmasq[42]: reply second.example is 2.2.2.2\n" +
		"dnsmasq: query[AAAA] third.example from 192.168.1.1\r\n"
	want := "dnsmasq:_query[A]_second.example_from_192.168.1.1|dnsmasq[42]:_reply_second.example_is_2.2.2.2|dnsmasq:_query[AAAA]_third.example_from_192.168.1.1"
	if got := dnsLogTailTokens(data, dnsWatchLogTailLines, dnsWatchLogTailMax); got != want {
		t.Fatalf("dnsLogTailTokens = %q want %q", got, want)
	}
	// 空 / 无 query/reply → ""（detail 经 dashIfEmpty 输出 "-"）。
	for _, s := range []string{
		"",
		"dnsmasq: started\ndnsmasq: cached a.example is 1.2.3.4\n",
		"dnsmasq: forwarded a.example to 198.19.255.254\n",
	} {
		if got := dnsLogTailTokens(s, dnsWatchLogTailLines, dnsWatchLogTailMax); got != "" {
			t.Fatalf("no query/reply should yield empty, got %q for %q", got, s)
		}
	}
	// 单条 query：不截断、不加 "|"；CRLF 的 \r 不进入 token。
	if got := dnsLogTailTokens("dnsmasq: query[A] solo.example from 192.168.1.1\r\n", dnsWatchLogTailLines, dnsWatchLogTailMax); got != "dnsmasq:_query[A]_solo.example_from_192.168.1.1" {
		t.Fatalf("single query tail = %q", got)
	}
	// 超过 160 字节：只保留末尾（最新）160 字节，仍为单 token。
	a := strings.Repeat("a", 120)
	b := strings.Repeat("b", 120)
	long := "dnsmasq: query[A] " + a + ".example from 192.168.1.1\n" +
		"dnsmasq: reply " + b + ".example is 1.2.3.4\n"
	full := "dnsmasq:_query[A]_" + a + ".example_from_192.168.1.1|dnsmasq:_reply_" + b + ".example_is_1.2.3.4"
	got := dnsLogTailTokens(long, dnsWatchLogTailLines, dnsWatchLogTailMax)
	if len(full) <= dnsWatchLogTailMax {
		t.Fatalf("long fixture len=%d should exceed %d", len(full), dnsWatchLogTailMax)
	}
	if len(got) != dnsWatchLogTailMax || got != full[len(full)-dnsWatchLogTailMax:] {
		t.Fatalf("long tail len=%d got=%q want suffix %q", len(got), got, full[len(full)-dnsWatchLogTailMax:])
	}
	if strings.ContainsAny(got, " \t\r\n") {
		t.Fatalf("truncated tail must stay a single token: %q", got)
	}
	// 读文件：缺失 → ""；存在 → 同口径。
	dir := t.TempDir()
	if got := readDNSLogTailFrom(filepath.Join(dir, "nope.log")); got != "" {
		t.Fatalf("missing dns.log should yield empty, got %q", got)
	}
	p := filepath.Join(dir, "dns.log")
	wfile(t, p, data)
	if got := readDNSLogTailFrom(p); got != want {
		t.Fatalf("readDNSLogTailFrom = %q want %q", got, want)
	}
}

func TestReadProcStateFrom(t *testing.T) {
	root := t.TempDir()
	wfile(t, filepath.Join(root, "4242", "stat"), "4242 (dnsmasq) T 1 4242 4242 0 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n")
	wfile(t, filepath.Join(root, "4243", "stat"), "4243 (dns m) S 1 4243 4243 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 124 0 0\n")
	if st, ok := readProcStateFrom(root, 4242); !ok || st != "T" {
		t.Fatalf("state 4242 = %q,%v want T,true", st, ok)
	}
	if st, ok := readProcStateFrom(root, 4243); !ok || st != "S" {
		t.Fatalf("state 4243 = %q,%v want S,true", st, ok)
	}
	if _, ok := readProcStateFrom(root, 9999); ok {
		t.Fatal("missing pid should not be ok")
	}
	if _, ok := readProcStateFrom(root, 0); ok {
		t.Fatal("pid 0 should not be ok")
	}
}

func TestLoadDNSWatchConfig(t *testing.T) {
	root := t.TempDir()
	modDir := filepath.Join(root, "mod")
	cfgPath := filepath.Join(modDir, "config.conf")
	wfile(t, cfgPath, "# comment\nNETMON=0\nNETMON_DNS=0\nDNS_WATCH_Q_BYTES=1024\nDNS_WATCH_Q_CHECKS=6\nDNS_TETHER_GUARD_EVERY=10\n")
	t.Setenv("AH_CONFIG", cfgPath)
	t.Setenv("AH_NET_DIR", filepath.Join(root, "net"))
	t.Setenv("AH_STATE_DIR", filepath.Join(root, "state"))
	t.Setenv("AH_DNS_WATCH_PROC", filepath.Join(root, "proc"))
	t.Setenv("AH_DNS_WATCH", "")
	base := &config{modDir: modDir, logPath: filepath.Join(root, "log")}
	c := loadDNSWatchConfig(base)
	if !c.enabled {
		t.Fatal("default enabled=true")
	}
	if c.netmonOn || c.netmonDNS {
		t.Fatalf("NETMON=0/NETMON_DNS=0 not honored: %v/%v", c.netmonOn, c.netmonDNS)
	}
	if c.qBytes != 1024 || c.qChecks != 6 || c.guardEvery != 10 {
		t.Fatalf("config integer thresholds not loaded: %d/%d/%d", c.qBytes, c.qChecks, c.guardEvery)
	}
	if c.netDir != filepath.Join(root, "net") || c.procRoot != filepath.Join(root, "proc") {
		t.Fatalf("env paths not honored: %q %q", c.netDir, c.procRoot)
	}
	if c.heartbeat != filepath.Join(root, "net", "dns.watch_go") {
		t.Fatalf("heartbeat path = %q", c.heartbeat)
	}
	if c.netmon != filepath.Join(modDir, "tools", "netmon.sh") || c.dhcpdns != filepath.Join(modDir, "tools", "dhcpdns.sh") {
		t.Fatalf("tool paths = %q %q", c.netmon, c.dhcpdns)
	}
	t.Setenv("AH_DNS_WATCH", "0")
	if loadDNSWatchConfig(base).enabled {
		t.Fatal("AH_DNS_WATCH=0 must disable Go watchdog")
	}
	t.Setenv("AH_DNS_WATCH", "1")
	t.Setenv("AH_DNS_WATCH_Q_BYTES", "2048")
	t.Setenv("AH_DNS_WATCH_Q_CHECKS", "9")
	t.Setenv("AH_DNS_WATCH_GUARD_EVERY", "3")
	c = loadDNSWatchConfig(base)
	if c.qBytes != 2048 || c.qChecks != 9 || c.guardEvery != 3 {
		t.Fatalf("env thresholds = %d/%d/%d", c.qBytes, c.qChecks, c.guardEvery)
	}
	// 缺失 config → 默认 NETMON/NETMON_DNS 视为 1。
	t.Setenv("AH_DNS_WATCH_Q_BYTES", "")
	t.Setenv("AH_DNS_WATCH_Q_CHECKS", "")
	t.Setenv("AH_DNS_WATCH_GUARD_EVERY", "")
	t.Setenv("AH_CONFIG", filepath.Join(root, "nope.conf"))
	c = loadDNSWatchConfig(base)
	if !c.netmonOn || !c.netmonDNS || c.qBytes != 512 || c.qChecks != 4 || c.guardEvery != 8 {
		t.Fatalf("defaults = on:%v/%v q:%d/%d guard:%d", c.netmonOn, c.netmonDNS, c.qBytes, c.qChecks, c.guardEvery)
	}
}

func TestClaimDNSRestartDedupe(t *testing.T) {
	root := t.TempDir()
	req := filepath.Join(root, "ah_net", "dns.restart_req")
	if !claimDNSRestart(req, 1000) {
		t.Fatal("first claim should succeed")
	}
	b, _ := os.ReadFile(req)
	if strings.TrimSpace(string(b)) != "1000" {
		t.Fatalf("req content = %q", string(b))
	}
	if claimDNSRestart(req, 1001) || claimDNSRestart(req, 1002) {
		t.Fatal("claims inside 3s window must fail")
	}
	if !claimDNSRestart(req, 1003) {
		t.Fatal("claim at +3s should succeed")
	}
	// 陈旧占位（>3s）允许抢占；损坏内容也允许。
	wfile(t, req, "not-a-number\n")
	if !claimDNSRestart(req, 2000) {
		t.Fatal("corrupt stale claim should be replaceable")
	}
	wfile(t, req, "1\n")
	if !claimDNSRestart(req, 2000) {
		t.Fatal("very old claim should be replaceable")
	}
}

func TestWatchT(t *testing.T) {
	cfg, netDir, stateDir, procRoot := watchTestCfg(t)
	wfile(t, filepath.Join(netDir, "dns.pid"), "4242\n")
	wfile(t, filepath.Join(procRoot, "4242", "stat"), "4242 (dnsmasq) T 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0\n")
	w := newDNSWatch(cfg, nil)
	spawns := 0
	w.spawnRestart = func() { spawns++ }
	var logs []string
	w.logWatch = func(msg string) { logs = append(logs, msg) }
	rt := &dnsWatchRuntime{}

	w.step(rt, 1000)
	if spawns != 1 {
		t.Fatalf("T trigger spawns=%d want 1", spawns)
	}
	b, err := os.ReadFile(cfg.watchRestart)
	if err != nil || strings.TrimSpace(string(b)) != "1000" {
		t.Fatalf("dns.watch_restart = %q err=%v", string(b), err)
	}
	if len(logs) == 0 || !strings.Contains(logs[0], "dnsstop-watch: 5353 pid=4242 state=T → netmon dns restart") {
		t.Fatalf("T log = %v", logs)
	}
	// 1.92：每次触发 = dns_stopped_watch（旧 detail 不变）+ dns_watch_context（新事件，同 ts）。
	if len(logs) < 2 || !strings.HasPrefix(logs[1], "⚠ dnsstop-watch: ctx pid=4242 state=T ") {
		t.Fatalf("T context log missing: %v", logs)
	}
	evs := readWatchEvents(t, stateDir)
	if len(evs) != 2 {
		t.Fatalf("events after first T = %+v want stopped_watch+context", evs)
	}
	if evs[0].V != 1 || evs[0].TS != 1000 || evs[0].Event != "dns_stopped_watch" || evs[0].Detail != "state=T pid=4242" {
		t.Fatalf("event[0] = %+v want unchanged dns_stopped_watch detail", evs[0])
	}
	if evs[1].V != 1 || evs[1].TS != 1000 || evs[1].Event != "dns_watch_context" ||
		!strings.HasPrefix(evs[1].Detail, "pid=4242 state=T ") {
		t.Fatalf("event[1] = %+v want dns_watch_context", evs[1])
	}
	// 本测试未造 wchan/io/loadavg/meminfo/dns.log/net.json → 全部 "-"（容错，不影响触发）。
	if !strings.Contains(evs[1].Detail, "wchan=- rchar=- wchar=- syscr=- syscw=- ") ||
		!strings.Contains(evs[1].Detail, "load1=- load5=- load15=- memavail=- dnslog=- dns_probe=-") {
		t.Fatalf("missing-fields context = %q", evs[1].Detail)
	}
	if !strings.HasSuffix(evs[1].Detail, " dnslog_tail=-") {
		t.Fatalf("dnslog_tail must be appended as the last field with '-' when dns.log is missing: %q", evs[1].Detail)
	}

	// 2s 内不重复。
	w.step(rt, 1001)
	if spawns != 1 {
		t.Fatalf("T second tick inside 2s spawns=%d want 1", spawns)
	}
	if got := len(readWatchEvents(t, stateDir)); got != 2 {
		t.Fatalf("no context event may be written without an actual trigger: %d events", got)
	}
	// 2s 到点但 3s claim 窗口仍挡住 → skip duplicate 日志、不 spawn。
	w.step(rt, 1002)
	if spawns != 1 {
		t.Fatalf("T claim dedupe failed: spawns=%d want 1", spawns)
	}
	if len(logs) < 2 || !strings.Contains(logs[len(logs)-1], "skip duplicate (state=T)") {
		t.Fatalf("dedupe log missing: %v", logs)
	}
	if got := len(readWatchEvents(t, stateDir)); got != 2 {
		t.Fatalf("claim dedupe must not write context event: %d events", got)
	}
	// 4s 后 >3s → 新 claim + 新 spawn。
	w.step(rt, 1004)
	if spawns != 2 {
		t.Fatalf("T after claim window spawns=%d want 2", spawns)
	}
	if got := len(findWatchEvents(readWatchEvents(t, stateDir), "dns_watch_context")); got != 2 {
		t.Fatalf("dns_watch_context events after 2 T triggers = %d want 2", got)
	}
	// S 状态（非 T）不清零也不触发 T。
	wfile(t, filepath.Join(procRoot, "4242", "stat"), "4242 (dnsmasq) S 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0\n")
	w.step(rt, 1006)
	if spawns != 2 {
		t.Fatalf("S state must not trigger T: spawns=%d", spawns)
	}
	if got := len(readWatchEvents(t, stateDir)); got != 4 {
		t.Fatalf("events after 2 T triggers = %d want 4 (stopped+context each)", got)
	}
}

func TestWatchSHang(t *testing.T) {
	cfg, netDir, stateDir, procRoot := watchTestCfg(t)
	cfg.qBytes = 512
	cfg.qChecks = 4
	wfile(t, filepath.Join(netDir, "dns.pid"), "4242\n")
	wfile(t, filepath.Join(procRoot, "4242", "stat"), "4242 (dnsmasq) S 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0\n")
	udp := "  sl  local_address rem_address   st tx_queue rx_queue ...\n" +
		" 1: 0101A8C0:14E9 00000000:0000 07 00000000:00000200 00 0 0 0 0 0 0 0\n"
	wfile(t, filepath.Join(procRoot, "net", "udp"), udp)
	w := newDNSWatch(cfg, nil)
	spawns := 0
	w.spawnRestart = func() { spawns++ }
	var logs []string
	w.logWatch = func(msg string) { logs = append(logs, msg) }
	rt := &dnsWatchRuntime{}
	// i=1..8：偶数拍读 4 次；第 8 拍 hi=4 且距 last=0 足够 → 触发。
	for i := int64(1); i <= 8; i++ {
		w.step(rt, 2000+i)
		if i < 8 && spawns != 0 {
			t.Fatalf("early S-hang trigger at tick %d", i)
		}
	}
	if spawns != 1 {
		t.Fatalf("S-hang spawns=%d want 1", spawns)
	}
	if len(logs) == 0 || !strings.Contains(logs[0], "recvq=512B/4checks (S-hang?) → netmon dns restart") {
		t.Fatalf("S-hang log = %v", logs)
	}
	if len(logs) < 2 || !strings.Contains(logs[1], "⚠ dnsstop-watch: ctx pid=4242 state=S ") {
		t.Fatalf("S-hang context log = %v", logs)
	}
	// 旧事件 detail 不变；新 dns_watch_context 紧随其后、同 ts、pid/state 一致。
	evs := readWatchEvents(t, stateDir)
	if len(evs) != 2 {
		t.Fatalf("S-hang events = %+v want 2", evs)
	}
	if evs[0].Event != "dns_stopped_watch" || evs[0].TS != 2008 || evs[0].Detail != "recvq=512B/4checks (S-hang?) pid=4242" {
		t.Fatalf("S-hang dns_stopped_watch = %+v", evs[0])
	}
	if evs[1].Event != "dns_watch_context" || evs[1].TS != 2008 ||
		!strings.HasPrefix(evs[1].Detail, "pid=4242 state=S ") {
		t.Fatalf("S-hang dns_watch_context = %+v", evs[1])
	}
	// 阈值以下（511）不得累计：再走 8 拍也不触发。
	wfile(t, filepath.Join(procRoot, "net", "udp"), strings.ReplaceAll(udp, "00000200", "000001ff"))
	for i := int64(9); i <= 16; i++ {
		w.step(rt, 2000+i)
	}
	if spawns != 1 {
		t.Fatalf("below-threshold rx must not trigger (spawns=%d)", spawns)
	}
	if got := len(readWatchEvents(t, stateDir)); got != 2 {
		t.Fatalf("below-threshold ticks must not write events: %d", got)
	}
}

// 1.92：S-hang 触发时（重启前）抓完整上下文：fake procRoot + fake netDir/dns.log + fake stateDir/net.json。
// 断言日志行、事件 detail、事件顺序（旧 dns_stopped_watch 前、新 dns_watch_context 后，同 ts）与
// “单个 S-hang 不写 force_fb”（未改变突发升级语义）。
func TestWatchContextCapture(t *testing.T) {
	cfg, netDir, stateDir, procRoot := watchTestCfg(t)
	cfg.qBytes = 512
	cfg.qChecks = 4
	wfile(t, filepath.Join(netDir, "dns.pid"), "4242\n")
	wfile(t, filepath.Join(procRoot, "4242", "stat"), "4242 (dnsmasq) S 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0\n")
	wfile(t, filepath.Join(procRoot, "4242", "wchan"), "ep_poll\n")
	wfile(t, filepath.Join(procRoot, "4242", "io"), "rchar: 111\nwchar: 222\nsyscr: 3\nsyscw: 4\nread_bytes: 99\nwrite_bytes: 88\n")
	wfile(t, filepath.Join(procRoot, "loadavg"), "9.10 8.20 7.30 2/1234 5678\n")
	wfile(t, filepath.Join(procRoot, "meminfo"), "MemTotal: 8000000 kB\nMemFree: 100000 kB\nMemAvailable: 5123456 kB\n")
	// 1.95：dnslog_tail 取最后 3 条非空 query/reply 行（跳过 started/forwarded/cached；空白压 "_"、"|" 连接）。
	dnsLog := "dnsmasq: started, version 2.93\n" +
		"dnsmasq: query[A] one.one.one.one from 192.168.1.1\n" +
		"dnsmasq: forwarded one.one.one.one to 198.19.255.254\n" +
		"dnsmasq: reply one.one.one.one is 1.1.1.1\n" +
		"dnsmasq: query[A]   a.example   from 192.168.1.1\n" +
		"dnsmasq[999]: reply a.example is 1.2.3.4\n" +
		"dnsmasq: cached a.example is 1.2.3.4\n" +
		"dnsmasq: query[AAAA] b.example from 192.168.1.1\n"
	wfile(t, filepath.Join(netDir, "dns.log"), dnsLog)
	wfile(t, filepath.Join(stateDir, "net.json"),
		`{"v":1,"ts":1797664200,"dns_probe":"fail","dns_fails":"2","dns_up":"0","fail_open":"0","dns_failover":"1","vpn":"up","probe_ts":1797664199}`)
	wfile(t, filepath.Join(procRoot, "net", "udp"),
		"  sl  local_address rem_address   st tx_queue rx_queue ...\n"+
			" 1: 0101A8C0:14E9 00000000:0000 07 00000000:00000200 00 0 0 0 0 0 0 0\n")
	w := newDNSWatch(cfg, nil)
	spawns := 0
	w.spawnRestart = func() { spawns++ }
	var logs []string
	w.logWatch = func(msg string) { logs = append(logs, msg) }
	rt := &dnsWatchRuntime{}
	for i := int64(1); i <= 8; i++ {
		w.step(rt, 5000+i)
	}
	if spawns != 1 {
		t.Fatalf("S-hang spawns=%d want 1", spawns)
	}
	if fileExists(cfg.forceFb) {
		t.Fatal("single S-hang must not write dns.force_fb (burst escalation unchanged)")
	}
	if b, err := os.ReadFile(cfg.watchRestart); err != nil || strings.TrimSpace(string(b)) != "5008" {
		t.Fatalf("dns.watch_restart = %q err=%v want 5008", string(b), err)
	}
	// 1.95：既有字段/顺序不变，dnslog_tail 追加在末尾（与 stabilityd dns_probe_fail_context 同口径）。
	wantTail := "dnsmasq:_query[A]_a.example_from_192.168.1.1|dnsmasq[999]:_reply_a.example_is_1.2.3.4|dnsmasq:_query[AAAA]_b.example_from_192.168.1.1"
	wantDetail := fmt.Sprintf("pid=4242 state=S wchan=ep_poll rchar=111 wchar=222 syscr=3 syscw=4 "+
		"load1=9.10 load5=8.20 load15=7.30 memavail=5123456 dnslog=%d "+
		"dns_probe=fail dns_fails=2 dns_up=0 fail_open=0 dns_failover=1 vpn=up probe_ts=1797664199 dnslog_tail=%s",
		len(dnsLog), wantTail)
	wantLogs := []string{
		"⚠ dnsstop-watch: 5353 pid=4242 recvq=512B/4checks (S-hang?) → netmon dns restart (independent of main-loop probes)",
		"⚠ dnsstop-watch: ctx " + wantDetail,
	}
	if len(logs) != len(wantLogs) {
		t.Fatalf("logs = %v want trigger+ctx only", logs)
	}
	for i := range wantLogs {
		if logs[i] != wantLogs[i] {
			t.Fatalf("logs[%d] = %q want %q", i, logs[i], wantLogs[i])
		}
	}
	evs := readWatchEvents(t, stateDir)
	if len(evs) != 2 {
		t.Fatalf("events = %+v want 2", evs)
	}
	if evs[0].V != 1 || evs[0].TS != 5008 || evs[0].Event != "dns_stopped_watch" ||
		evs[0].Detail != "recvq=512B/4checks (S-hang?) pid=4242" {
		t.Fatalf("dns_stopped_watch = %+v (legacy detail must stay unchanged)", evs[0])
	}
	if evs[1].V != 1 || evs[1].TS != 5008 || evs[1].Event != "dns_watch_context" || evs[1].Detail != wantDetail {
		t.Fatalf("dns_watch_context = %+v want detail %q", evs[1], wantDetail)
	}
}

// 1.92：上下文读取全部容错（缺文件/空 wchan/坏 loadavg/无 MemAvailable/坏 net.json/无 dns.log），
// 全部回退 "-"，T 仍立即触发（spawn=1）、旧事件 detail 不变，日志/事件仍各一行一个新事件。
func TestWatchContextMissingAndPartial(t *testing.T) {
	cfg, netDir, stateDir, procRoot := watchTestCfg(t)
	wfile(t, filepath.Join(netDir, "dns.pid"), "4242\n")
	wfile(t, filepath.Join(procRoot, "4242", "stat"), "4242 (dnsmasq) T 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0\n")
	// io 部分可读：wchar 有效；rchar/syscr/syscw 缺失或非法 → "-"。
	wfile(t, filepath.Join(procRoot, "4242", "io"), "wchar: 55\nsyscr: bad\n")
	wfile(t, filepath.Join(procRoot, "4242", "wchan"), "\n")
	wfile(t, filepath.Join(procRoot, "loadavg"), "garbage\n")
	wfile(t, filepath.Join(procRoot, "meminfo"), "MemTotal: 1 kB\nMemFree: 2 kB\n")
	wfile(t, filepath.Join(stateDir, "net.json"), "{not json\n")
	w := newDNSWatch(cfg, nil)
	spawns := 0
	w.spawnRestart = func() { spawns++ }
	var logs []string
	w.logWatch = func(msg string) { logs = append(logs, msg) }
	rt := &dnsWatchRuntime{}
	w.step(rt, 7000) // T 立即触发（第一条，不受上下文读取影响）
	if spawns != 1 {
		t.Fatalf("T immediate trigger spawns=%d want 1", spawns)
	}
	wantDetail := "pid=4242 state=T wchan=- rchar=- wchar=55 syscr=- syscw=- " +
		"load1=- load5=- load15=- memavail=- dnslog=- " +
		"dns_probe=- dns_fails=- dns_up=- fail_open=- dns_failover=- vpn=- probe_ts=- dnslog_tail=-"
	if len(logs) != 2 || !strings.Contains(logs[0], "dnsstop-watch: 5353 pid=4242 state=T → netmon dns restart") ||
		logs[1] != "⚠ dnsstop-watch: ctx "+wantDetail {
		t.Fatalf("T logs = %v", logs)
	}
	evs := readWatchEvents(t, stateDir)
	if len(evs) != 2 || evs[0].Event != "dns_stopped_watch" || evs[0].Detail != "state=T pid=4242" ||
		evs[1].Event != "dns_watch_context" || evs[1].Detail != wantDetail {
		t.Fatalf("T events = %+v", evs)
	}
}

func TestTetherGuard(t *testing.T) {
	cfg, netDir, _, procRoot := watchTestCfg(t)
	cfg.netmonOn, cfg.netmonDNS = true, true
	wfile(t, filepath.Join(procRoot, "777", "cmdline"), "dnsmasq\x00--keep-in-foreground\x00--user\x00dns_tether\x00")
	w := newDNSWatch(cfg, nil)
	ensures := 0
	w.ensureTether = func() { ensures++ }
	var logs []string
	w.logWatch = func(msg string) { logs = append(logs, msg) }
	rt := &dnsWatchRuntime{}
	for i := int64(1); i <= 7; i++ {
		w.step(rt, 3000+i)
	}
	if ensures != 0 {
		t.Fatalf("guard fired before tick 8: %d", ensures)
	}
	w.step(rt, 3008)
	if ensures != 1 {
		t.Fatalf("guard tick 8 ensures=%d want 1", ensures)
	}
	if len(logs) == 0 || !strings.Contains(logs[0], "system dns_tether reappeared → dhcpdns ensure") {
		t.Fatalf("guard log = %v", logs)
	}
	// 5s 内不重复。
	w.step(rt, 3016)
	if ensures != 1 {
		t.Fatalf("guard fired again inside 5s: %d", ensures)
	}
	// native 抑制文件存在 → 不再触发。
	wfile(t, cfg.inhibitPath, "1\n")
	for i := int64(17); i <= 40; i++ {
		w.step(rt, 3000+i)
	}
	if ensures != 1 {
		t.Fatalf("inhibit must suppress guard: ensures=%d", ensures)
	}
	// NETMON_DNS=0 → 不触发；tether 已在但 netmonDNS off。
	cfg2 := cfg
	cfg2.netmonDNS = false
	cfg2.inhibitPath = filepath.Join(procRoot, "no-inhibit")
	w2 := newDNSWatch(cfg2, nil)
	ens2 := 0
	w2.ensureTether = func() { ens2++ }
	rt2 := &dnsWatchRuntime{}
	for i := int64(1); i <= 16; i++ {
		w2.step(rt2, 4000+i)
	}
	if ens2 != 0 {
		t.Fatalf("NETMON_DNS=0 must not fire tether guard: %d", ens2)
	}
	// tether 不存在（procRoot 无匹配）→ 不触发。
	cfg3 := cfg
	cfg3.inhibitPath = filepath.Join(procRoot, "no-inhibit")
	w3 := newDNSWatch(cfg3, nil)
	ens3 := 0
	w3.ensureTether = func() { ens3++ }
	w3.tetherRunning = func() bool { return false }
	rt3 := &dnsWatchRuntime{}
	for i := int64(1); i <= 16; i++ {
		w3.step(rt3, 5000+i)
	}
	if ens3 != 0 {
		t.Fatalf("no tether must not fire guard: %d", ens3)
	}
	_ = netDir
}

// 1.87/1.89：S-hang 突发（1.89 起 2 次/5 分钟）→ 写 dns.force_fb 切直连 223.5.5.5；已生效不重复写；TTL 过期后可再写。
func TestSHangBurstEscalation(t *testing.T) {
	cfg, netDir, stateDir, procRoot := watchTestCfg(t)
	cfg.qBytes = 512
	cfg.qChecks = 4
	wfile(t, filepath.Join(netDir, "dns.pid"), "4242\n")
	wfile(t, filepath.Join(procRoot, "4242", "stat"), "4242 (dnsmasq) S 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0\n")
	udp := "  sl  local_address rem_address   st tx_queue rx_queue ...\n" +
		" 1: 0101A8C0:14E9 00000000:0000 07 00000000:00000200 00 0 0 0 0 0 0 0\n"
	wfile(t, filepath.Join(procRoot, "net", "udp"), udp)
	w := newDNSWatch(cfg, nil)
	spawns := 0
	w.spawnRestart = func() { spawns++ }
	var logs []string
	w.logWatch = func(msg string) { logs = append(logs, msg) }
	rt := &dnsWatchRuntime{}
	run := func(base int64) {
		for i := int64(1); i <= 8; i++ {
			w.step(rt, base+i)
		}
	}
	burstLogs := func() int {
		n := 0
		for _, m := range logs {
			if strings.Contains(m, "S-hang burst") {
				n++
			}
		}
		return n
	}

	run(1000) // trigger @1008: #1
	if spawns != 1 {
		t.Fatalf("spawns after #1 = %d", spawns)
	}
	if fileExists(cfg.forceFb) {
		t.Fatal("force_fb must not be written on first S-hang")
	}
	run(1100) // #2 @1108 → 1.89 阈值 2 → expiry 1228
	if spawns != 2 {
		t.Fatalf("after #2 spawns=%d", spawns)
	}
	if got := readHeartbeatEpoch(cfg.forceFb); got != 1228 {
		t.Fatalf("force_fb expiry = %d want 1228", got)
	}
	if burstLogs() != 1 {
		t.Fatalf("burst logs = %d want 1: %v", burstLogs(), logs)
	}
	foundBurst := false
	foundBurstLog := false
	for _, m := range logs {
		if strings.Contains(m, "S-hang burst (2 in 300s) → upstream failover to 223.5.5.5 for 120s") {
			foundBurstLog = true
		}
	}
	if !foundBurstLog {
		t.Fatalf("missing burst log: %v", logs)
	}
	evs, _ := filepath.Glob(filepath.Join(stateDir, "events-*.jsonl"))
	for _, f := range evs {
		b, _ := os.ReadFile(f)
		if strings.Contains(string(b), `"event":"dns_upstream_fallback"`) && strings.Contains(string(b), `"detail":"ttl=120 reason=shang_burst"`) {
			foundBurst = true
		}
	}
	if !foundBurst {
		t.Fatal("missing dns_upstream_fallback shang_burst event")
	}
	// 1.92：触发上下文只追加事件，不得改变 force_fb 时机或 dns_stopped_watch 旧 detail。
	evs2 := readWatchEvents(t, stateDir)
	if got := len(findWatchEvents(evs2, "dns_stopped_watch")); got != 2 {
		t.Fatalf("dns_stopped_watch after #2 = %d want 2", got)
	}
	if got := len(findWatchEvents(evs2, "dns_watch_context")); got != 2 {
		t.Fatalf("dns_watch_context after #2 = %d want 2", got)
	}
	if got := len(findWatchEvents(evs2, "dns_upstream_fallback")); got != 1 {
		t.Fatalf("dns_upstream_fallback after #2 = %d want 1", got)
	}
	run(1200) // #3 @1208: force_fb 1228 still valid → no rewrite
	if got := readHeartbeatEpoch(cfg.forceFb); got != 1228 || burstLogs() != 1 {
		t.Fatalf("valid force_fb should not be rewritten: expiry=%d burstLogs=%d", got, burstLogs())
	}
	run(1350) // #4 @1358: TTL expired → rewrite 1478
	if got := readHeartbeatEpoch(cfg.forceFb); got != 1478 {
		t.Fatalf("force_fb after TTL = %d want 1478", got)
	}
	if burstLogs() != 2 {
		t.Fatalf("burst logs after re-escalation = %d want 2", burstLogs())
	}
	for _, ts := range rt.sHang {
		if ts < 1358-dnsWatchSHangBurstWindow {
			t.Fatalf("sHang window not pruned: %v", rt.sHang)
		}
	}
	finalEvs := readWatchEvents(t, stateDir)
	if got := len(findWatchEvents(finalEvs, "dns_watch_context")); got != 4 {
		t.Fatalf("dns_watch_context after 4 S-hang triggers = %d want 4", got)
	}
	stopped := findWatchEvents(finalEvs, "dns_stopped_watch")
	if len(stopped) != 4 {
		t.Fatalf("dns_stopped_watch after 4 S-hang triggers = %d want 4", len(stopped))
	}
	for _, ev := range stopped {
		if ev.Detail != "recvq=512B/4checks (S-hang?) pid=4242" {
			t.Fatalf("dns_stopped_watch detail changed: %q", ev.Detail)
		}
	}
	if got := len(findWatchEvents(finalEvs, "dns_upstream_fallback")); got != 2 {
		t.Fatalf("dns_upstream_fallback after 4 triggers = %d want 2", got)
	}
}

func TestRunDNSWatchHeartbeatAndExit(t *testing.T) {
	cfg, _, stateDir, _ := watchTestCfg(t)
	cfg.tick = 20 * time.Millisecond
	log := &logger{path: filepath.Join(stateDir, "auto_hotspot.log")}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { runDNSWatch(ctx, cfg, log); close(done) }()
	deadline := time.Now().Add(2 * time.Second)
	for {
		if hb := readHeartbeatEpoch(cfg.heartbeat); hb > 0 && time.Now().Unix()-hb <= 3 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("heartbeat not written within 2s")
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("runDNSWatch did not stop on ctx cancel")
	}
	if fileExists(cfg.heartbeat) {
		t.Fatal("heartbeat must be removed on exit")
	}
	b, _ := os.ReadFile(log.path)
	if !strings.Contains(string(b), "dnswatch started") || !strings.Contains(string(b), "dnswatch stopped") {
		t.Fatalf("dnswatch logs missing: %q", string(b))
	}
}

// 2.01（docs/69）：节流到期判定（epoch 秒）：首次/恰好到期/未到期/时钟回拨均按预期。
func TestDNSWatchDue(t *testing.T) {
	cases := []struct {
		last, now, every int64
		want             bool
	}{
		{0, 100, 2, true},    // 首次（last=0）必到期
		{100, 100, 2, false}, // 同一秒未到期
		{100, 101, 2, false}, // 差 1s < 2s
		{100, 102, 2, true},  // 差 2s 恰好到期
		{100, 200, 1, true},  // 心跳 1s 间隔
		{100, 99, 2, true},   // 时钟回拨 → 视为到期（重读/重写一次）
	}
	for _, tc := range cases {
		if got := dnsWatchDue(tc.last, tc.now, tc.every); got != tc.want {
			t.Fatalf("dnsWatchDue(last=%d, now=%d, every=%d) = %v want %v", tc.last, tc.now, tc.every, got, tc.want)
		}
	}
}

// 2.01（docs/69）：config 重读 / 心跳写入按时间节流（fake now，不 sleep）。
// 旧版每拍 1 次 config 读 + 1 次心跳写；现默认 250ms tick → ~2s 读 config / ~1s 写心跳：
// 4s 内 config 读 3 次（启动 + t0+2 + t0+4）、心跳写 5 次（启动 + t0+1..t0+4），
// 而 step 仍每拍执行、偶数拍 recvQ 仍每 2 拍一次（S-hang 的 4 次连续判定拍数不减）。
// 同时跑 tick=20ms ↔ 250ms 两种步长，证明节流按时间而非固定拍数。
func TestDNSWatchPacingThrottleFakeNow(t *testing.T) {
	const t0 = int64(1_700_000_000)
	for _, tc := range []struct {
		name   string
		stepMS int
	}{
		{"tick250ms", 250},
		{"tick20ms", 20},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg, _, _, _ := watchTestCfg(t)
			cfg.tick = time.Duration(tc.stepMS) * time.Millisecond
			wfile(t, cfg.configPath, "NETMON=1\nNETMON_DNS=1\n")
			w := newDNSWatch(cfg, nil)
			cfgReads, stateCalls, recvCalls := 0, 0, 0
			w.configActive = func() bool { cfgReads++; return true }
			var hbWrites []int64
			w.writeHeartbeat = func(now int64) { hbWrites = append(hbWrites, now) }
			w.readState = func() (int, string, bool) { stateCalls++; return 4242, "S", true }
			w.recvQ = func() int { recvCalls++; return 0 }
			w.spawnRestart = func() { t.Fatal("unexpected restart on healthy state") }
			w.tetherRunning = func() bool { return false }
			w.logWatch = func(msg string) { t.Fatalf("unexpected log: %s", msg) }

			rt := &dnsWatchRuntime{}
			p := w.startPacing(t0)
			if cfgReads != 1 || len(hbWrites) != 1 || hbWrites[0] != t0 || !p.cfgActive ||
				p.lastCfgRead != t0 || p.lastHB != t0 {
				t.Fatalf("startup pacing = reads:%d hb:%v active:%v lastCfg:%d lastHB:%d; want 1 read + 1 hb @t0",
					cfgReads, hbWrites, p.cfgActive, p.lastCfgRead, p.lastHB)
			}

			ticks := 4000 / tc.stepMS // 4s
			for i := 1; i <= ticks; i++ {
				w.tick(rt, p, t0+int64(i*tc.stepMS)/1000)
			}
			wantHB := []int64{t0, t0 + 1, t0 + 2, t0 + 3, t0 + 4}
			if cfgReads != 3 {
				t.Fatalf("4s config reads = %d want 3 (startup + 2s + 4s; old per-tick would be %d)", cfgReads, ticks)
			}
			if fmt.Sprint(hbWrites) != fmt.Sprint(wantHB) {
				t.Fatalf("4s heartbeat writes = %v want %v (old per-tick would be %d)", hbWrites, wantHB, ticks+1)
			}
			if stateCalls != ticks || recvCalls != ticks/2 {
				t.Fatalf("step cadence changed: stateCalls=%d recvCalls=%d want %d/%d", stateCalls, recvCalls, ticks, ticks/2)
			}
		})
	}
}

// 2.01（docs/69）：真实 config.conf 的实时 gate 仍生效：NETMON_DNS 1→0 后 ≤2s 停 step（默认 250ms tick
// 下在下一次 2s 重读），期间只维持心跳；改回 1 后 ≤2s 恢复 step（无需重启 netwatch）。
// 用 fake now 直接驱动 tick（不 sleep），startPacing 为启动时的那一次 config 读。
func TestDNSWatchPacingConfigFlipFakeNow(t *testing.T) {
	const t0 = int64(1_700_000_000)
	cfg, _, _, _ := watchTestCfg(t)
	cfg.tick = 250 * time.Millisecond
	cfg.netmonOn, cfg.netmonDNS = true, true
	wfile(t, cfg.configPath, "NETMON=1\nNETMON_DNS=1\n")
	w := newDNSWatch(cfg, nil)
	stateCalls := 0
	w.readState = func() (int, string, bool) { stateCalls++; return 4242, "S", true }
	w.recvQ = func() int { return 0 }
	w.spawnRestart = func() { t.Fatal("unexpected restart") }
	w.tetherRunning = func() bool { return false }
	w.logWatch = func(msg string) { t.Fatalf("unexpected log: %s", msg) }
	hbWrites := 0
	w.writeHeartbeat = func(int64) { hbWrites++ }

	rt := &dnsWatchRuntime{}
	p := w.startPacing(t0)
	if !p.cfgActive || stateCalls != 0 || hbWrites != 1 {
		t.Fatalf("startup: active=%v stateCalls=%d hb=%d (want true/0/1)", p.cfgActive, stateCalls, hbWrites)
	}

	// 前 4s（16 拍）：active，每拍 step；config 在 t0+2 / t0+4 重读（仍为 1）。
	for i := 1; i <= 16; i++ {
		w.tick(rt, p, t0+int64(i*250)/1000)
	}
	if stateCalls != 16 || hbWrites != 5 || !p.cfgActive {
		t.Fatalf("after 4s: stateCalls=%d hb=%d active=%v (want 16/5/true)", stateCalls, hbWrites, p.cfgActive)
	}

	// t0+4 这拍之后把 NETMON_DNS 改为 0：缓存最多再用 2s（下一次重读 = t0+6）。
	wfile(t, cfg.configPath, "NETMON=1\nNETMON_DNS=0\n")
	for i := 17; i <= 23; i++ { // t0+4.25 .. t0+5.75：缓存仍 active → 继续 step
		w.tick(rt, p, t0+int64(i*250)/1000)
	}
	if stateCalls != 23 || !p.cfgActive {
		t.Fatalf("before reload due: stateCalls=%d active=%v (want 23/true)", stateCalls, p.cfgActive)
	}
	// t0+6.0：距上次读 2s → 重读得 NETMON_DNS=0；从这一拍起不 step，只维持心跳。
	w.tick(rt, p, t0+6)
	if p.cfgActive || stateCalls != 23 {
		t.Fatalf("NETMON_DNS=0 must stop step within 2s: active=%v stateCalls=%d (want false/23)", p.cfgActive, stateCalls)
	}
	if hbWrites != 7 {
		t.Fatalf("heartbeat while inactive must continue at ~1s: hb=%d want 7", hbWrites)
	}
	// 改回 NETMON_DNS=1：关闭期间不 step、心跳照旧；t0+8.0 重读为 active 并从这一拍恢复 step。
	wfile(t, cfg.configPath, "NETMON=1\nNETMON_DNS=1\n")
	for i := 25; i <= 32; i++ { // t0+6.25 .. t0+8.0
		w.tick(rt, p, t0+int64(i*250)/1000)
	}
	if !p.cfgActive || stateCalls != 24 || hbWrites != 9 {
		t.Fatalf("NETMON_DNS=1 must resume step within 2s: active=%v stateCalls=%d hb=%d (want true/24/9)",
			p.cfgActive, stateCalls, hbWrites)
	}
	// 恢复后继续每拍 step（t0+8.25..t0+9.0，4 拍）；心跳在 t0+9 再写一次。
	for i := 33; i <= 36; i++ {
		w.tick(rt, p, t0+int64(i*250)/1000)
	}
	if stateCalls != 28 || !p.cfgActive || hbWrites != 10 {
		t.Fatalf("after resume: stateCalls=%d active=%v hb=%d (want 28/true/10)", stateCalls, p.cfgActive, hbWrites)
	}
}

// 2.01（docs/69）：经新 tick（housekeeping + step）路径，S-hang 仍在第 8 拍（偶数拍连续 4 次 ≥qBytes）
// 触发，不快不慢；T 在 2s 去重窗口后下一拍到点立即触发（拍内判定原样保留）。
func TestDNSWatchPacingSHangLatencyUnchanged(t *testing.T) {
	const t0 = int64(1_700_100_000)
	cfg, _, _, procRoot := watchTestCfg(t)
	cfg.tick = 250 * time.Millisecond
	cfg.qBytes, cfg.qChecks = 512, 4
	wfile(t, cfg.configPath, "NETMON=1\nNETMON_DNS=1\n")
	wfile(t, filepath.Join(cfg.netDir, "dns.pid"), "4242\n")
	statS := "4242 (dnsmasq) S 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0\n"
	wfile(t, filepath.Join(procRoot, "4242", "stat"), statS)
	wfile(t, filepath.Join(procRoot, "net", "udp"),
		"  sl  local_address rem_address   st tx_queue rx_queue ...\n"+
			" 1: 0101A8C0:14E9 00000000:0000 07 00000000:00000200 00 0 0 0 0 0 0 0\n")
	w := newDNSWatch(cfg, nil)
	spawns := 0
	w.spawnRestart = func() { spawns++ }
	w.claim = func(int64) bool { return true }
	w.writeWatchRest = func(int64) {}
	w.appendEvent = func(string, int64, string) {}
	w.logWatch = func(string) {}

	rt := &dnsWatchRuntime{}
	p := w.startPacing(t0)
	for i := 1; i <= 7; i++ { // 7 拍：偶数拍 2/4/6 仅 3 次 → 不得提前触发
		w.tick(rt, p, t0+int64(i*250)/1000)
		if spawns != 0 {
			t.Fatalf("S-hang fired early at tick %d (spawns=%d)", i, spawns)
		}
	}
	w.tick(rt, p, t0+2) // 第 8 拍：4 次连续 ≥512B → 触发（旧时延：≈2s）
	if spawns != 1 {
		t.Fatalf("S-hang spawns=%d want 1 at tick 8", spawns)
	}
	// T：第 8 拍触发后 lastTrigger=t0+2，2s 去重窗口内（t0+2.25/t0+2.5/t0+2.75/t0+3）不重复；
	wfile(t, filepath.Join(procRoot, "4242", "stat"), strings.Replace(statS, ") S ", ") T ", 1))
	for i := 9; i <= 15; i++ {
		w.tick(rt, p, t0+int64(i*250)/1000)
		if spawns != 1 {
			t.Fatalf("T fired inside 2s dedupe window at tick %d (spawns=%d)", i, spawns)
		}
	}
	w.tick(rt, p, t0+4) // 满 2s → T 立即触发
	if spawns != 2 {
		t.Fatalf("T spawns=%d want 2 after 2s dedupe window", spawns)
	}
}

// 2.01（docs/69）：AH_DNS_WATCH_TICK_MS 被调到 >1s（这里取允许上限 5s）时，主 tick 间隔本身大于 shell
// 兜底的 3s 心跳新鲜窗口 → 1s housekeeping ticker 必须独立写心跳。3.3s 时主 tick 尚未发生，若只靠主拍，
// 心跳 age≈3.3s 已过期，shell 兜底会误接管；有 housekeeping 时 age ≤2s。
func TestRunDNSWatchLargeTickHeartbeatFresh(t *testing.T) {
	cfg, _, stateDir, _ := watchTestCfg(t)
	cfg.tick = 5 * time.Second
	cfg.netmonOn, cfg.netmonDNS = false, false
	log := &logger{path: filepath.Join(stateDir, "auto_hotspot.log")}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() { runDNSWatch(ctx, cfg, log); close(done) }()
	start := time.Now()
	var first int64
	for time.Since(start) < time.Second {
		if hb := readHeartbeatEpoch(cfg.heartbeat); hb > 0 {
			first = hb
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if first == 0 {
		t.Fatal("startup heartbeat not written within 1s")
	}
	for time.Since(start) < 3300*time.Millisecond {
		time.Sleep(20 * time.Millisecond)
	}
	hb := readHeartbeatEpoch(cfg.heartbeat)
	now := time.Now().Unix()
	if hb <= first {
		t.Fatalf("heartbeat not refreshed before 5s main tick: first=%d current=%d", first, hb)
	}
	if age := now - hb; age > 2 {
		t.Fatalf("heartbeat stale with tick=5s: age=%ds hb=%d now=%d (want <=2s)", age, hb, now)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("runDNSWatch did not stop on ctx cancel")
	}
	if fileExists(cfg.heartbeat) {
		t.Fatal("heartbeat must be removed on exit")
	}
}

// 1.91：实时 config 的 NETMON/NETMON_DNS 开关（NETMON_DNS=0 时 Go 看门狗不得把 5353 拉回）。
func TestDNSWatchConfigActive(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "config.conf")
	write := func(s string) { _ = os.WriteFile(p, []byte(s), 0o644) }
	write("NETMON=1\nNETMON_DNS=1\n")
	if !dnsWatchConfigActive(p, false) {
		t.Fatal("NETMON=1 NETMON_DNS=1 should be active")
	}
	write("NETMON=1\nNETMON_DNS=0\n")
	if dnsWatchConfigActive(p, true) {
		t.Fatal("NETMON_DNS=0 must disable watchdog (even if fallback true)")
	}
	write("NETMON=0\nNETMON_DNS=1\n")
	if dnsWatchConfigActive(p, true) {
		t.Fatal("NETMON=0 must disable watchdog")
	}
	write("NETMON=1\n")
	if !dnsWatchConfigActive(p, false) {
		t.Fatal("missing NETMON_DNS defaults on")
	}
	if dnsWatchConfigActive(filepath.Join(dir, "missing.conf"), true) != true ||
		dnsWatchConfigActive(filepath.Join(dir, "missing.conf"), false) != false {
		t.Fatal("missing config should fall back to cfg.netmonDNS")
	}
}
