package main

import (
	"context"
	"encoding/json"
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
	// 事件：v/ts/event/detail，JSON 合法，detail="state=T pid=4242"。
	evs, _ := filepath.Glob(filepath.Join(stateDir, "events-*.jsonl"))
	if len(evs) != 1 {
		t.Fatalf("event files = %v", evs)
	}
	eb, _ := os.ReadFile(evs[0])
	var ev struct {
		V      int    `json:"v"`
		TS     int64  `json:"ts"`
		Event  string `json:"event"`
		Detail string `json:"detail"`
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(string(eb))), &ev); err != nil {
		t.Fatalf("event JSON invalid: %v (%q)", err, string(eb))
	}
	if ev.V != 1 || ev.TS != 1000 || ev.Event != "dns_stopped_watch" || ev.Detail != "state=T pid=4242" {
		t.Fatalf("event = %+v", ev)
	}

	// 2s 内不重复。
	w.step(rt, 1001)
	if spawns != 1 {
		t.Fatalf("T second tick inside 2s spawns=%d want 1", spawns)
	}
	// 2s 到点但 3s claim 窗口仍挡住 → skip duplicate 日志、不 spawn。
	w.step(rt, 1002)
	if spawns != 1 {
		t.Fatalf("T claim dedupe failed: spawns=%d want 1", spawns)
	}
	if len(logs) < 2 || !strings.Contains(logs[len(logs)-1], "skip duplicate (state=T)") {
		t.Fatalf("dedupe log missing: %v", logs)
	}
	// 4s 后 >3s → 新 claim + 新 spawn。
	w.step(rt, 1004)
	if spawns != 2 {
		t.Fatalf("T after claim window spawns=%d want 2", spawns)
	}
	// S 状态（非 T）不清零也不触发 T。
	wfile(t, filepath.Join(procRoot, "4242", "stat"), "4242 (dnsmasq) S 1 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 0 20 0 1 0 123 0 0\n")
	w.step(rt, 1006)
	if spawns != 2 {
		t.Fatalf("S state must not trigger T: spawns=%d", spawns)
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
	evs, _ := filepath.Glob(filepath.Join(stateDir, "events-*.jsonl"))
	eb, _ := os.ReadFile(evs[0])
	if !strings.Contains(string(eb), `"detail":"recvq=512B/4checks (S-hang?) pid=4242"`) {
		t.Fatalf("S-hang event = %s", string(eb))
	}
	// 阈值以下（511）不得累计：再走 8 拍也不触发。
	wfile(t, filepath.Join(procRoot, "net", "udp"), strings.ReplaceAll(udp, "00000200", "000001ff"))
	for i := int64(9); i <= 16; i++ {
		w.step(rt, 2000+i)
	}
	if spawns != 1 {
		t.Fatalf("below-threshold rx must not trigger (spawns=%d)", spawns)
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
