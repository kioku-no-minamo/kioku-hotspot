package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// ---------------- 参数解析 ----------------

func TestParseVIPProbeArgs(t *testing.T) {
	t.Setenv("AH_IPTABLES_BIN", "")
	t.Setenv("AH_PING_BIN", "")
	t.Setenv("AH_VIP_STATE", "")
	t.Setenv("AH_MODDIR", "/tmp/ahmod")
	o, err := parseVIPProbeArgs(nil)
	if err != nil {
		t.Fatal(err)
	}
	if o.confPath != filepath.Join("/tmp/ahmod", "config.conf") || o.statePath != defaultVIPStatePath ||
		o.iptablesBin != "iptables" || o.pingBin != "ping" {
		t.Fatalf("defaults = %+v", o)
	}

	o, err = parseVIPProbeArgs([]string{
		"--conf", "/x/config.conf",
		"--vip-state", "/x/ah_vip.state",
		"--iptables-bin", "/x/iptables",
		"--ping-bin", "/x/ping",
	})
	if err != nil {
		t.Fatal(err)
	}
	if o.confPath != "/x/config.conf" || o.statePath != "/x/ah_vip.state" || o.iptablesBin != "/x/iptables" || o.pingBin != "/x/ping" {
		t.Fatalf("flags = %+v", o)
	}

	o, err = parseVIPProbeArgs([]string{"--conf=/c", "--vip-state=/s", "--iptables-bin=/i", "--ping-bin=/p"})
	if err != nil {
		t.Fatal(err)
	}
	if o.confPath != "/c" || o.statePath != "/s" || o.iptablesBin != "/i" || o.pingBin != "/p" {
		t.Fatalf("= flags = %+v", o)
	}

	// env 默认值。
	t.Setenv("AH_IPTABLES_BIN", "/env/iptables")
	t.Setenv("AH_PING_BIN", "/env/ping")
	t.Setenv("AH_VIP_STATE", "/env/vip.state")
	t.Setenv("AH_MODDIR", "/env/mod")
	o, err = parseVIPProbeArgs(nil)
	if err != nil {
		t.Fatal(err)
	}
	if o.confPath != filepath.Join("/env/mod", "config.conf") || o.statePath != "/env/vip.state" ||
		o.iptablesBin != "/env/iptables" || o.pingBin != "/env/ping" {
		t.Fatalf("env defaults = %+v", o)
	}

	for _, bad := range [][]string{
		{"--bogus"},
		{"--conf"},
		{"--vip-state"},
		{"--iptables-bin"},
		{"--ping-bin"},
		{"--iptables-bin="},
		{"--ping-bin="},
		{"positional"},
	} {
		if _, err := parseVIPProbeArgs(bad); err == nil {
			t.Fatalf("parseVIPProbeArgs(%v) should fail", bad)
		}
	}
}

// ---------------- 纯解析函数 ----------------

func TestVIPForwardEnabled(t *testing.T) {
	dir := t.TempDir()
	write := func(name, content string) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}
	cases := []struct {
		name    string
		content string
		want    bool
	}{
		{"one", "VIP_FORWARD=1\n", true},
		{"zero", "VIP_FORWARD=0\n", false},
		{"last wins 0", "VIP_FORWARD=1\nVIP_FORWARD=0\n", false},
		{"last wins 1", "VIP_FORWARD=0\nVIP_FORWARD=1\n", true},
		{"quoted", "VIP_FORWARD=\"1\"\n", true},
		{"spaces and crlf", "VIP_FORWARD= 1 \r\n", true},
		{"trailing comment", "VIP_FORWARD=1 # on\n", false},
		{"ten", "VIP_FORWARD=10\n", false},
		{"empty value", "VIP_FORWARD=\n", false},
		{"other keys", "OTHER=1\nVIP_FORWARD=1\n", true},
		{"leading space ignored", " VIP_FORWARD=1\n", false},
		{"no trailing newline", "VIP_FORWARD=1", true},
		{"cr only", "VIP_FORWARD=1\r", true},
		{"tab not stripped", "VIP_FORWARD=1\t\n", false},
		{"crlf zero", "VIP_FORWARD=0\r\n", false},
	}
	for i, c := range cases {
		p := write("c"+string(rune('a'+i))+".conf", c.content)
		if got := vipForwardEnabled(p); got != c.want {
			t.Errorf("%s: vipForwardEnabled(%q) = %v, want %v", c.name, c.content, got, c.want)
		}
	}
	if vipForwardEnabled(filepath.Join(dir, "missing.conf")) {
		t.Error("missing conf should be disabled")
	}
	if vipForwardEnabled("") {
		t.Error("empty conf path should be disabled")
	}
}

func TestVIPRulePresent(t *testing.T) {
	cases := []struct {
		name  string
		rules string
		want  bool
	}{
		{"new comment direct", "-A PREROUTING -i wlan2 -m comment --comment ahctl-vip -j DNAT --to-destination 10.0.0.2\n", true},
		{"old comment", "-A PREROUTING -i wlan2 -m comment --comment ah-vip -j DNAT --to-destination 10.0.0.2\n", true},
		{"netctl shape", "-A PREROUTING -j AHCTL_VIP_PRE\n-N AHCTL_VIP_PRE\n-A AHCTL_VIP_PRE -d 10.0.0.5/32 -m comment --comment ahctl-vip -j DNAT --to-destination 10.0.0.2\n", true},
		{"quoted comment", "-A PREROUTING -i wlan2 -m comment --comment \"ahctl-vip\" -j DNAT --to-destination 10.0.0.2\n", true},
		{"quoted old", "-A PREROUTING -i wlan2 -m comment --comment \"ah-vip\" -j DNAT\n", true},
		{"none", "-P PREROUTING ACCEPT\n-P OUTPUT ACCEPT\n", false},
		{"other comment", "-A PREROUTING -m comment --comment ahctl-other -j DNAT\n", false},
		{"empty", "", false},
		{"ahctl prefix but not full", "-A PREROUTING -m comment --comment ahctl-vip-extra -j DNAT\n", true}, // 与旧 shell 子串匹配一致
	}
	for _, c := range cases {
		if got := vipRulePresent(c.rules); got != c.want {
			t.Errorf("%s: vipRulePresent(%q) = %v, want %v", c.name, c.rules, got, c.want)
		}
	}
}

func TestVIPTargetFromState(t *testing.T) {
	cases := []struct {
		name    string
		content string
		want    string
	}{
		{"normal", "wlan2|10.0.0.5|10.0.0.2\n", "10.0.0.2"},
		{"first line only", "wlan2|10.0.0.5|10.0.0.2\nother|1.2.3.4|9.9.9.9\n", "10.0.0.2"},
		{"extra fields", "a|b|c|d\n", "c"},
		{"too few fields", "a|b\n", ""},
		{"no delimiter = cut whole line", "abc\n", "abc"},
		{"empty", "", ""},
		{"first line empty", "\na|b|c\n", ""},
		{"no newline", "a|b|10.0.0.2", "10.0.0.2"},
		{"crlf kept", "a|b|10.0.0.2\r\n", "10.0.0.2\r"},
		{"spaces kept", "a|b| 10.0.0.2 \n", " 10.0.0.2 "},
	}
	for _, c := range cases {
		if got := vipTargetFromState(c.content); got != c.want {
			t.Errorf("%s: vipTargetFromState(%q) = %q, want %q", c.name, c.content, got, c.want)
		}
	}
}

func TestVIPTargetValid(t *testing.T) {
	valid := []string{"10.0.0.2", "1.2.3.4.5", "...", "0", "255.255.255.255"}
	for _, s := range valid {
		if !vipTargetValid(s) {
			t.Errorf("vipTargetValid(%q) = false, want true", s)
		}
	}
	invalid := []string{"", "10.0.0.2 ", "10.0.0.x", "-1.2.3.4", "1.2.3.4\n", "10,0,0,2", "abc", "10.0.0.2\r"}
	for _, s := range invalid {
		if vipTargetValid(s) {
			t.Errorf("vipTargetValid(%q) = true, want false", s)
		}
	}
}

// ---------------- 判定（fake runner） ----------------

type vipFake struct {
	calls        []string
	rulesOut     string
	rulesRC      int
	rulesStarted bool
	pingRC       int
	pingStarted  bool
}

func newVIPFake() *vipFake {
	return &vipFake{rulesStarted: true, pingStarted: true}
}

func (f *vipFake) run(bin string, args ...string) (string, int, bool) {
	f.calls = append(f.calls, bin+" "+strings.Join(args, " "))
	switch bin {
	case "iptables":
		return f.rulesOut, f.rulesRC, f.rulesStarted
	case "ping":
		if !f.pingStarted {
			return "", -1, false
		}
		// 记录 ping 的 target 便于断言；stdout 无意义。
		return "", f.pingRC, true
	}
	return "", -1, false
}

func (f *vipFake) opt(conf, state string) vipProbeOptions {
	return vipProbeOptions{confPath: conf, statePath: state, iptablesBin: "iptables", pingBin: "ping", runCmd: f.run}
}

func writeVIPFiles(t *testing.T, conf, state string) (string, string) {
	t.Helper()
	dir := t.TempDir()
	cp := filepath.Join(dir, "config.conf")
	sp := filepath.Join(dir, "ah_vip.state")
	if conf != "" {
		if err := os.WriteFile(cp, []byte(conf), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if state != "" {
		if err := os.WriteFile(sp, []byte(state), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return cp, sp
}

const vipRulesGood = "-A PREROUTING -j AHCTL_VIP_PRE\n-N AHCTL_VIP_PRE\n-A AHCTL_VIP_PRE -d 10.0.0.5/32 -m comment --comment ahctl-vip -j DNAT --to-destination 10.0.0.2\n"

func TestProbeVIPModes(t *testing.T) {
	const (
		confOn  = "VIP_FORWARD=1\n"
		confOff = "VIP_FORWARD=0\n"
		stateOk = "wlan2|10.0.0.5|10.0.0.2\n"
	)

	cases := []struct {
		name       string
		confSet    bool
		conf       string
		stateSet   bool
		state      string
		rulesOut   string
		rulesRC    int
		rulesStart bool
		pingRC     int
		pingStart  bool
		wantOK     bool
		wantTarget string
		wantWhy    string
		wantCalls  []string
	}{
		{
			name: "ok", confSet: true, conf: confOn, stateSet: true, state: stateOk, rulesOut: vipRulesGood, rulesStart: true, pingStart: true,
			wantOK: true, wantTarget: "10.0.0.2", wantWhy: "ok",
			wantCalls: []string{"iptables -w 5 -t nat -S", "ping -c 1 -W 1 10.0.0.2"},
		},
		{
			name: "disabled no conf no state", confSet: false, stateSet: false, rulesOut: vipRulesGood, rulesStart: true, pingStart: true,
			wantOK: true, wantTarget: "", wantWhy: "disabled", wantCalls: nil,
		},
		{
			name: "disabled conf 0 no state", confSet: true, conf: confOff, stateSet: false, rulesOut: vipRulesGood, rulesStart: true, pingStart: true,
			wantOK: true, wantTarget: "", wantWhy: "disabled", wantCalls: nil,
		},
		{
			name: "conf 0 but state exists is enabled", confSet: true, conf: confOff, stateSet: true, state: stateOk, rulesOut: vipRulesGood, rulesStart: true, pingStart: true,
			wantOK: true, wantTarget: "10.0.0.2", wantWhy: "ok",
			wantCalls: []string{"iptables -w 5 -t nat -S", "ping -c 1 -W 1 10.0.0.2"},
		},
		{
			name: "conf enables without state -> target invalid", confSet: true, conf: confOn, stateSet: false, rulesOut: vipRulesGood, rulesStart: true, pingStart: true,
			wantOK: false, wantTarget: "", wantWhy: "target invalid",
			wantCalls: []string{"iptables -w 5 -t nat -S"},
		},
		{
			name: "rule missing", confSet: true, conf: confOn, stateSet: true, state: stateOk, rulesOut: "-P PREROUTING ACCEPT\n", rulesStart: true, pingStart: true,
			wantOK: false, wantTarget: "", wantWhy: "rule missing",
			wantCalls: []string{"iptables -w 5 -t nat -S"},
		},
		{
			name: "iptables nonzero empty = rule missing", confSet: true, conf: confOn, stateSet: true, state: stateOk, rulesOut: "", rulesRC: 1, rulesStart: true, pingStart: true,
			wantOK: false, wantTarget: "", wantWhy: "rule missing",
			wantCalls: []string{"iptables -w 5 -t nat -S"},
		},
		{
			name: "iptables nonzero with rule still proceeds", confSet: true, conf: confOn, stateSet: true, state: stateOk, rulesOut: vipRulesGood, rulesRC: 1, rulesStart: true, pingStart: true,
			wantOK: true, wantTarget: "10.0.0.2", wantWhy: "ok",
			wantCalls: []string{"iptables -w 5 -t nat -S", "ping -c 1 -W 1 10.0.0.2"},
		},
		{
			name: "old comment", confSet: true, conf: confOn, stateSet: true, state: stateOk,
			rulesOut:   "-A PREROUTING -i wlan2 -m comment --comment ah-vip -j DNAT --to-destination 10.0.0.2\n",
			rulesStart: true, pingStart: true,
			wantOK: true, wantTarget: "10.0.0.2", wantWhy: "ok",
			wantCalls: []string{"iptables -w 5 -t nat -S", "ping -c 1 -W 1 10.0.0.2"},
		},
		{
			name: "quoted comment", confSet: true, conf: confOn, stateSet: true, state: stateOk,
			rulesOut:   "-A PREROUTING -m comment --comment \"ahctl-vip\" -j DNAT\n",
			rulesStart: true, pingStart: true,
			wantOK: true, wantTarget: "10.0.0.2", wantWhy: "ok",
			wantCalls: []string{"iptables -w 5 -t nat -S", "ping -c 1 -W 1 10.0.0.2"},
		},
		{
			name: "ping failed", confSet: true, conf: confOn, stateSet: true, state: stateOk, rulesOut: vipRulesGood, rulesStart: true, pingRC: 1, pingStart: true,
			wantOK: false, wantTarget: "10.0.0.2", wantWhy: "ping failed",
			wantCalls: []string{"iptables -w 5 -t nat -S", "ping -c 1 -W 1 10.0.0.2"},
		},
		{
			name: "ping rc 2 is failed", confSet: true, conf: confOn, stateSet: true, state: stateOk, rulesOut: vipRulesGood, rulesStart: true, pingRC: 2, pingStart: true,
			wantOK: false, wantTarget: "10.0.0.2", wantWhy: "ping failed",
			wantCalls: []string{"iptables -w 5 -t nat -S", "ping -c 1 -W 1 10.0.0.2"},
		},
		{
			name: "target invalid empty state file", confSet: true, conf: confOn, stateSet: true, state: "", rulesOut: vipRulesGood, rulesStart: true, pingStart: true,
			wantOK: false, wantTarget: "", wantWhy: "target invalid",
			wantCalls: []string{"iptables -w 5 -t nat -S"},
		},
		{
			name: "target invalid keeps raw", confSet: true, conf: confOn, stateSet: true, state: "wlan2|10.0.0.5|10.0.0.x\n", rulesOut: vipRulesGood, rulesStart: true, pingStart: true,
			wantOK: false, wantTarget: "10.0.0.x", wantWhy: "target invalid",
			wantCalls: []string{"iptables -w 5 -t nat -S"},
		},
		{
			name: "target with cr is invalid", confSet: true, conf: confOn, stateSet: true, state: "wlan2|10.0.0.5|10.0.0.2\r\n", rulesOut: vipRulesGood, rulesStart: true, pingStart: true,
			wantOK: false, wantTarget: "10.0.0.2\r", wantWhy: "target invalid",
			wantCalls: []string{"iptables -w 5 -t nat -S"},
		},
		{
			name: "charset valid odd target still pinged", confSet: true, conf: confOn, stateSet: true, state: "wlan2|10.0.0.5|1.2.3.4.5\n", rulesOut: vipRulesGood, rulesStart: true, pingStart: true,
			wantOK: true, wantTarget: "1.2.3.4.5", wantWhy: "ok",
			wantCalls: []string{"iptables -w 5 -t nat -S", "ping -c 1 -W 1 1.2.3.4.5"},
		},
	}
	for _, c := range cases {
		dir := t.TempDir()
		confPath := filepath.Join(dir, "config.conf")
		statePath := filepath.Join(dir, "ah_vip.state")
		if c.confSet {
			if err := os.WriteFile(confPath, []byte(c.conf), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		if c.stateSet {
			if err := os.WriteFile(statePath, []byte(c.state), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		f := newVIPFake()
		f.rulesOut, f.rulesRC, f.rulesStarted = c.rulesOut, c.rulesRC, c.rulesStart
		f.pingRC, f.pingStarted = c.pingRC, c.pingStart
		res, err := probeVIP(f.opt(confPath, statePath))
		if err != nil {
			t.Fatalf("%s: unexpected error: %v", c.name, err)
		}
		if res.OK != c.wantOK || res.Target != c.wantTarget || res.Why != c.wantWhy {
			t.Errorf("%s: got %+v, want ok=%v target=%q why=%q", c.name, res, c.wantOK, c.wantTarget, c.wantWhy)
		}
		if strings.Join(f.calls, "|") != strings.Join(c.wantCalls, "|") {
			t.Errorf("%s: calls = %v, want %v", c.name, f.calls, c.wantCalls)
		}
	}
}

// TestProbeVIPStateMustBeRegularFile：VIP_STATE 是目录/不存在不算启用（同 `[ -f ]`）。
func TestProbeVIPStateMustBeRegularFile(t *testing.T) {
	dir := t.TempDir()
	confOff := filepath.Join(dir, "config.conf")
	if err := os.WriteFile(confOff, []byte("VIP_FORWARD=0\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	stateDir := filepath.Join(dir, "ah_vip.state")
	if err := os.Mkdir(stateDir, 0o755); err != nil {
		t.Fatal(err)
	}

	f := newVIPFake()
	f.rulesOut = vipRulesGood
	res, err := probeVIP(f.opt(confOff, stateDir))
	if err != nil {
		t.Fatal(err)
	}
	if !res.OK || res.Why != "disabled" || len(f.calls) != 0 {
		t.Fatalf("VIP_STATE dir must not enable probe: %+v calls=%v", res, f.calls)
	}

	// conf 开启但 VIP_STATE 是目录：enabled；target 读不到 → target invalid。
	confOn := filepath.Join(dir, "config.on.conf")
	if err := os.WriteFile(confOn, []byte("VIP_FORWARD=1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	f = newVIPFake()
	f.rulesOut = vipRulesGood
	res, err = probeVIP(f.opt(confOn, stateDir))
	if err != nil {
		t.Fatal(err)
	}
	if res.OK || res.Why != "target invalid" || res.Target != "" {
		t.Fatalf("dir state with conf on = %+v", res)
	}

	// 符号链接指向普通文件：-f 跟随链接 → 启用。
	realState := filepath.Join(dir, "real.state")
	if err := os.WriteFile(realState, []byte("wlan2|10.0.0.5|10.0.0.2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	linkState := filepath.Join(dir, "link.state")
	if err := os.Symlink(realState, linkState); err != nil {
		t.Skipf("symlink unsupported: %v", err)
	}
	f = newVIPFake()
	f.rulesOut = vipRulesGood
	res, err = probeVIP(f.opt(confOff, linkState))
	if err != nil {
		t.Fatal(err)
	}
	if !res.OK || res.Why != "ok" || res.Target != "10.0.0.2" {
		t.Fatalf("symlink state = %+v", res)
	}
}

func TestProbeVIPExecErrors(t *testing.T) {
	confOn, stateGood := writeVIPFiles(t, "VIP_FORWARD=1\n", "wlan2|10.0.0.5|10.0.0.2\n")

	// iptables 无法启动 → 执行失败（error → CLI exit 1 → shell 回落）。
	f := newVIPFake()
	f.rulesStarted = false
	if _, err := probeVIP(f.opt(confOn, stateGood)); err == nil {
		t.Fatal("iptables not started: expected error")
	}

	// ping 无法启动 → 执行失败。
	f = newVIPFake()
	f.rulesOut = vipRulesGood
	f.pingStarted = false
	if _, err := probeVIP(f.opt(confOn, stateGood)); err == nil {
		t.Fatal("ping not started: expected error")
	}

	// 未启用时不该执行任何命令（哪怕两个 bin 都不可用）。
	f = newVIPFake()
	f.rulesStarted, f.pingStarted = false, false
	if res, err := probeVIP(f.opt("", "")); err != nil || !res.OK || res.Why != "disabled" {
		t.Fatalf("disabled must not exec: %+v %v", res, err)
	}
}

// ---------------- CLI 输出 / 真实 exec ----------------

func TestRunVIPProbeCLI(t *testing.T) {
	confOn, stateGood := writeVIPFiles(t, "VIP_FORWARD=1\n", "wlan2|10.0.0.5|10.0.0.2\n")
	confOff, stateEmpty := writeVIPFiles(t, "VIP_FORWARD=0\n", "")

	f := newVIPFake()
	f.rulesOut = vipRulesGood

	var rc int
	out := captureProbeStdout(t, func() {
		rc = runVIPProbeCLIWith([]string{"--conf", confOn, "--vip-state", stateGood}, f.run)
	})
	if rc != 0 {
		t.Fatalf("ok rc = %d, want 0", rc)
	}
	if want := "vip_ok=1\nvip_target=10.0.0.2\nvip_why=ok\n"; out != want {
		t.Fatalf("ok stdout = %q, want %q", out, want)
	}

	// disabled：exit 0、vip_ok=1、target 空。
	out = captureProbeStdout(t, func() {
		rc = runVIPProbeCLIWith([]string{"--conf", confOff, "--vip-state", stateEmpty}, f.run)
	})
	if rc != 0 || out != "vip_ok=1\nvip_target=\nvip_why=disabled\n" {
		t.Fatalf("disabled rc=%d out=%q", rc, out)
	}

	// rule missing：exit 0。
	f2 := newVIPFake()
	f2.rulesOut = "-P PREROUTING ACCEPT\n"
	out = captureProbeStdout(t, func() {
		rc = runVIPProbeCLIWith([]string{"--conf", confOn, "--vip-state", stateGood}, f2.run)
	})
	if rc != 0 || out != "vip_ok=0\nvip_target=\nvip_why=rule missing\n" {
		t.Fatalf("rule missing rc=%d out=%q", rc, out)
	}

	// ping failed：exit 0。
	f3 := newVIPFake()
	f3.rulesOut = vipRulesGood
	f3.pingRC = 1
	out = captureProbeStdout(t, func() {
		rc = runVIPProbeCLIWith([]string{"--conf", confOn, "--vip-state", stateGood}, f3.run)
	})
	if rc != 0 || out != "vip_ok=0\nvip_target=10.0.0.2\nvip_why=ping failed\n" {
		t.Fatalf("ping failed rc=%d out=%q", rc, out)
	}

	// 参数错 → exit 2、无 stdout。
	out = captureProbeStdout(t, func() {
		rc = runVIPProbeCLIWith([]string{"--bogus"}, f.run)
	})
	if rc != 2 || out != "" {
		t.Fatalf("bad args rc=%d out=%q", rc, out)
	}

	// 执行失败（iptables 无法启动）→ exit 1、无 stdout。
	bad := func(bin string, args ...string) (string, int, bool) { return "", -1, false }
	out = captureProbeStdout(t, func() {
		rc = runVIPProbeCLIWith([]string{"--conf", confOn, "--vip-state", stateGood}, bad)
	})
	if rc != 1 || out != "" {
		t.Fatalf("not started rc=%d out=%q", rc, out)
	}
}

// TestVIPProbeRealExecWithFakeBin：测试二进制充当 fake iptables/ping，走真实 exec.Command。
// 覆盖 --iptables-bin/--ping-bin 与 AH_IPTABLES_BIN/AH_PING_BIN。
func TestVIPProbeRealExecWithFakeBin(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Skipf("os.Executable: %v", err)
	}
	dir := t.TempDir()
	write := func(name, content string) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("nat", vipRulesGood)
	write("ping.rc", "0\n")
	write("iptables.rc", "0\n")
	conf := filepath.Join(dir, "config.conf")
	state := filepath.Join(dir, "ah_vip.state")
	write("config.conf", "VIP_FORWARD=1\n")
	write("ah_vip.state", "wlan2|10.0.0.5|10.0.0.2\n")

	t.Setenv("AH_TEST_TOOL_HELPER", "vip")
	t.Setenv("AH_TEST_TOOL_DIR", dir)
	t.Setenv("AH_IPTABLES_BIN", exe)
	t.Setenv("AH_PING_BIN", exe)

	var rc int
	out := captureProbeStdout(t, func() {
		rc = runVIPProbeCLI([]string{"--conf", conf, "--vip-state", state})
	})
	if rc != 0 {
		t.Fatalf("real exec rc = %d, want 0", rc)
	}
	if want := "vip_ok=1\nvip_target=10.0.0.2\nvip_why=ok\n"; out != want {
		t.Fatalf("real exec stdout = %q, want %q", out, want)
	}
	calls, _ := os.ReadFile(filepath.Join(dir, "calls"))
	for _, sub := range []string{"iptables -w 5 -t nat -S", "ping -c 1 -W 1 10.0.0.2"} {
		if !strings.Contains(string(calls), sub) {
			t.Errorf("calls missing %q: %s", sub, calls)
		}
	}

	// ping rc 非 0 → ping failed（仍是有效结果 exit 0）。
	write("ping.rc", "1\n")
	out = captureProbeStdout(t, func() {
		rc = runVIPProbeCLI([]string{"--conf", conf, "--vip-state", state})
	})
	if rc != 0 || out != "vip_ok=0\nvip_target=10.0.0.2\nvip_why=ping failed\n" {
		t.Fatalf("real ping fail rc=%d out=%q", rc, out)
	}

	// 显式 --iptables-bin/--ping-bin 覆盖 env（env 指向不存在文件也成功）。
	t.Setenv("AH_IPTABLES_BIN", filepath.Join(dir, "no-iptables"))
	t.Setenv("AH_PING_BIN", filepath.Join(dir, "no-ping"))
	write("ping.rc", "0\n")
	out = captureProbeStdout(t, func() {
		rc = runVIPProbeCLI([]string{"--conf", conf, "--vip-state", state, "--iptables-bin", exe, "--ping-bin", exe})
	})
	if rc != 0 || out != "vip_ok=1\nvip_target=10.0.0.2\nvip_why=ok\n" {
		t.Fatalf("explicit bins rc=%d out=%q", rc, out)
	}

	// 不存在的 ping bin → exit 1。
	out = captureProbeStdout(t, func() {
		rc = runVIPProbeCLI([]string{"--conf", conf, "--vip-state", state, "--iptables-bin", exe, "--ping-bin", filepath.Join(dir, "no-ping2")})
	})
	if rc != 1 || out != "" {
		t.Fatalf("missing ping rc=%d out=%q", rc, out)
	}
}
