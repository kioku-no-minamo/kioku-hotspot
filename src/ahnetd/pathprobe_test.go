package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestMain：测试二进制也充当 fake ip / iptables / ping（跨平台，不依赖 sh 脚本）。
// 这样能用真实 exec 路径覆盖 --ip-bin / AH_IP_BIN / --iptables-bin / AH_PING_BIN。
// 子进程由 AH_TEST_TOOL_HELPER=ip|vip 触发，在进入 testing 的参数解析前就分流。
func TestMain(m *testing.M) {
	switch os.Getenv("AH_TEST_TOOL_HELPER") {
	case "ip":
		os.Exit(fakeIPMain(os.Args[1:]))
	case "vip":
		os.Exit(fakeVIPMain(os.Args[1:]))
	}
	os.Exit(m.Run())
}

func readToolFile(dir, name string) string {
	if dir == "" {
		return ""
	}
	b, err := os.ReadFile(filepath.Join(dir, name))
	if err != nil {
		return ""
	}
	return string(b)
}

func readToolRC(dir, name string) int {
	s := strings.TrimSpace(readToolFile(dir, name))
	if s == "" {
		return 0
	}
	var n int
	if _, err := fmt.Sscanf(s, "%d", &n); err != nil {
		return 0
	}
	return n
}

func appendToolCall(dir, line string) {
	if dir == "" {
		return
	}
	f, err := os.OpenFile(filepath.Join(dir, "calls"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return
	}
	_, _ = fmt.Fprintln(f, line)
	_ = f.Close()
}

// fakeIPMain 模拟 ip：状态来自 $AH_TEST_TOOL_DIR 下的 rules/addr/neigh.<ifc>/route.<ifc>。
func fakeIPMain(args []string) int {
	dir := os.Getenv("AH_TEST_TOOL_DIR")
	appendToolCall(dir, "ip "+strings.Join(args, " "))
	switch {
	case len(args) == 3 && args[0] == "-4" && args[1] == "rule" && args[2] == "show":
		fmt.Print(readToolFile(dir, "rules"))
	case len(args) == 4 && args[0] == "neigh" && args[1] == "show" && args[2] == "dev":
		fmt.Print(readToolFile(dir, "neigh."+args[3]))
	case len(args) == 3 && args[0] == "-4" && args[1] == "addr" && args[2] == "show":
		fmt.Print(readToolFile(dir, "addr"))
	case len(args) >= 2 && args[0] == "route" && args[1] == "get":
		ifc := ""
		for i := 0; i+1 < len(args); i++ {
			if args[i] == "iif" {
				ifc = args[i+1]
			}
		}
		fmt.Print(readToolFile(dir, "route."+ifc))
	default:
		return 2
	}
	return 0
}

// fakeVIPMain 模拟 iptables（-w ...）与 ping（-c ...）：输出 nat 文件；退出码来自 *.rc 文件。
func fakeVIPMain(args []string) int {
	dir := os.Getenv("AH_TEST_TOOL_DIR")
	if len(args) > 0 && args[0] == "-w" {
		appendToolCall(dir, "iptables "+strings.Join(args, " "))
		fmt.Print(readToolFile(dir, "nat"))
		return readToolRC(dir, "iptables.rc")
	}
	if len(args) > 0 && args[0] == "-c" {
		appendToolCall(dir, "ping "+strings.Join(args, " "))
		return readToolRC(dir, "ping.rc")
	}
	return 2
}

// captureProbeStdout 捕获 run*CLI 写出的 stdout（与 vpnprobe 测试同一手法）。
func captureProbeStdout(t *testing.T, fn func()) string {
	t.Helper()
	old := os.Stdout
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan string, 1)
	go func() {
		b, _ := io.ReadAll(r)
		done <- string(b)
	}()
	os.Stdout = w
	fn()
	_ = w.Close()
	os.Stdout = old
	return <-done
}

// ---------------- 参数解析 ----------------

func TestParsePathProbeArgs(t *testing.T) {
	t.Setenv("AH_IP_BIN", "")
	o, err := parsePathProbeArgs(nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(o.ifaces) != 0 || o.health != "unknown" || o.tunReady != "0" || o.latch != "0" || o.ipBin != "ip" {
		t.Fatalf("defaults = %+v", o)
	}

	o, err = parsePathProbeArgs([]string{
		"--ifaces", " wlan2  usb0 ",
		"--health", "up",
		"--tun-ready", "1",
		"--latch", "0",
		"--ip-bin", "/tmp/fake ip",
	})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Join(o.ifaces, ",") != "wlan2,usb0" || o.health != "up" || o.tunReady != "1" || o.latch != "0" || o.ipBin != "/tmp/fake ip" {
		t.Fatalf("flags = %+v", o)
	}

	// = 形式
	o, err = parsePathProbeArgs([]string{"--ifaces=wlan2", "--health=absent", "--tun-ready=0", "--latch=1", "--ip-bin=/x/ip"})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Join(o.ifaces, ",") != "wlan2" || o.health != "absent" || o.tunReady != "0" || o.latch != "1" || o.ipBin != "/x/ip" {
		t.Fatalf("= flags = %+v", o)
	}

	// AH_IP_BIN 作为默认；--ip-bin 覆盖它。
	t.Setenv("AH_IP_BIN", "/from/env")
	o, err = parsePathProbeArgs(nil)
	if err != nil || o.ipBin != "/from/env" {
		t.Fatalf("AH_IP_BIN default = %q, %v", o.ipBin, err)
	}
	o, err = parsePathProbeArgs([]string{"--ip-bin", "/explicit"})
	if err != nil || o.ipBin != "/explicit" {
		t.Fatalf("--ip-bin override = %q, %v", o.ipBin, err)
	}

	for _, bad := range [][]string{
		{"--bogus"},
		{"--ifaces"},
		{"--health"},
		{"--tun-ready"},
		{"--latch"},
		{"--ip-bin"},
		{"--tun-ready", "yes"},
		{"--latch", "2"},
		{"--ip-bin="},
		{"positional"},
	} {
		if _, err := parsePathProbeArgs(bad); err == nil {
			t.Fatalf("parsePathProbeArgs(%v) should fail", bad)
		}
	}
}

// ---------------- 纯解析函数 ----------------

func TestPathRulesHave20450(t *testing.T) {
	cases := []struct {
		name  string
		rules string
		ifc   string
		want  bool
	}{
		{"new rule", "20450:\tfrom all iif wlan2 lookup 2001 \n", "wlan2", true},
		{"no 20450", "20500:\tfrom all iif wlan2 lookup rmnet_data1 \n", "wlan2", false},
		{"other iface only", "20450:\tfrom all iif usb0 lookup 2001 \n", "wlan2", false},
		{"prefix collision wlan20", "20450:\tfrom all iif wlan20 lookup 2001 \n", "wlan2", false},
		{"needs trailing space", "20450: from all iif wlan2", "wlan2", false},
		{"iif before 20450", "100:\tfrom all iif wlan2 lookup 1\n20450:\tfrom all lookup 2001 \n", "wlan2", false},
		// 旧 shell 的 *"20450:"*"iif $ifc "* 是整段字符串子串匹配：只要 20450 之后出现过 iif wlan2 就算。
		{"20450 then iif other iface", "20450:\tfrom all iif wlan20 lookup 2001 \n20500:\tfrom all iif wlan2 lookup rmnet_data1 \n", "wlan2", true},
		{"20450 then iif other iface only", "20450:\tfrom all iif wlan20 lookup 2001 \n20500:\tfrom all iif usb0 lookup rmnet_data1 \n", "wlan2", false},
		{"later match after early iif", "20500:\tfrom all iif wlan2 lookup rmnet_data1 \n20450:\tfrom all iif wlan2 lookup 2001 \n", "wlan2", true},
		{"usb0", "20450:\tfrom all iif usb0 lookup 2001 \n", "usb0", true},
		{"empty rules", "", "wlan2", false},
		{"empty ifc", "20450:\tfrom all iif wlan2 lookup 2001 \n", "", false},
	}
	for _, c := range cases {
		if got := pathRulesHave20450(c.rules, c.ifc); got != c.want {
			t.Errorf("%s: pathRulesHave20450(%q, %q) = %v, want %v", c.name, c.rules, c.ifc, got, c.want)
		}
	}
}

func TestPathNeighborSrc(t *testing.T) {
	cases := []struct {
		name string
		out  string
		want string
	}{
		{"normal", "10.133.16.207 lladdr 80:13:16:8d:e3:b6 REACHABLE\n", "10.133.16.207"},
		{"first with lladdr", "10.0.0.1 REACHABLE\n10.0.0.2 lladdr aa:bb FAILED\n10.0.0.3 lladdr cc:dd STALE\n", "10.0.0.2"},
		{"skip non dotted", "fe80::1 lladdr aa:bb REACHABLE\n10.0.0.9 lladdr cc:dd STALE\n", "10.0.0.9"},
		{"no lladdr", "10.0.0.1 REACHABLE\n", ""},
		{"bad first token", "10.0.0.1x lladdr aa:bb\n", ""},
		{"empty", "", ""},
		{"whitespace line", "   \n10.0.0.5 lladdr aa:bb REACHABLE\n", "10.0.0.5"},
	}
	for _, c := range cases {
		if got := pathNeighborSrc(c.out); got != c.want {
			t.Errorf("%s: pathNeighborSrc(%q) = %q, want %q", c.name, c.out, got, c.want)
		}
	}
}

func TestPathFallbackClientSrc(t *testing.T) {
	multi := `1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536
    inet 127.0.0.1/8 scope host lo
2: wlan2: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
    inet 10.133.16.138/24 brd 10.133.16.255 scope global wlan2
    inet 192.168.1.1/24 scope global secondary wlan2
3: usb0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
    inet 172.16.5.9/16 brd 172.16.255.255 scope global usb0
`
	cases := []struct {
		name string
		out  string
		wan  string
		want string
	}{
		{"wlan2 first non-/32", multi, "wlan2", "10.133.16.100"},
		{"usb0 /16", multi, "usb0", "172.16.0.100"},
		{"other iface", multi, "rmnet0", ""},
		{"one-line dev form", "inet 10.133.16.138/24 dev wlan2 scope global\n", "wlan2", "10.133.16.100"},
		{"skip /32", "2: wlan2: <UP>\n    inet 10.0.0.5/32 scope global wlan2\n    inet 10.20.30.40/24 scope global wlan2\n", "wlan2", "10.20.30.100"},
		{"/28", "2: wlan2: <UP>\n    inet 10.0.0.18/28 scope global wlan2\n", "wlan2", "10.0.0.100"},
		{"/30", "2: wlan2: <UP>\n    inet 10.1.2.5/30 scope global wlan2\n", "wlan2", "10.1.2.100"},
		{"/26", "2: wlan2: <UP>\n    inet 10.0.0.70/26 scope global wlan2\n", "wlan2", "10.0.0.100"},
		{"only /32", "2: wlan2: <UP>\n    inet 10.0.0.5/32 scope global wlan2\n", "wlan2", ""},
		{"ipv6 ignored", "2: wlan2: <UP>\n    inet6 fe80::1/64 scope link\n", "wlan2", ""},
		{"empty", "", "wlan2", ""},
		{"malformed prefix", "2: wlan2: <UP>\n    inet 10.0.0.5/xx scope global wlan2\n", "wlan2", ""},
		{"bad ip", "2: wlan2: <UP>\n    inet 999.0.0.5/24 scope global wlan2\n", "wlan2", ""},
		{"no iface header, no dev", "    inet 10.0.0.5/24 scope global\n", "wlan2", ""},
		{"header then dev override", "2: wlan2: <UP>\n    inet 10.0.0.5/24 dev usb0 scope global\n", "wlan2", ""},
		{"dev override match", "2: wlan2: <UP>\n    inet 10.0.0.5/24 dev usb0 scope global\n", "usb0", "10.0.0.100"},
	}
	for _, c := range cases {
		if got := pathFallbackClientSrc(c.out, c.wan); got != c.want {
			t.Errorf("%s: pathFallbackClientSrc(..., %q) = %q, want %q", c.name, c.wan, got, c.want)
		}
	}
}

func TestPathRouteDev(t *testing.T) {
	cases := []struct {
		name string
		out  string
		want string
	}{
		{"relay", "1.1.1.1 from 10.133.16.207 dev sb0 table 2001\n    cache iif wlan2\n", "sb0"},
		{"direct", "1.1.1.1 from 10.133.16.207 dev rmnet_data1 table rmnet_data1\n", "rmnet_data1"},
		{"no dev", "RTNETLINK answers: Network is unreachable\n", ""},
		{"dev only on second line", "1.1.1.1 from 10.0.0.2\n    dev sb0\n", ""},
		{"trailing dev", "1.1.1.1 from 10.0.0.2 dev\n", ""},
		{"empty", "", ""},
	}
	for _, c := range cases {
		if got := pathRouteDev(c.out); got != c.want {
			t.Errorf("%s: pathRouteDev(%q) = %q, want %q", c.name, c.out, got, c.want)
		}
	}
}

// ---------------- 判定（fake ip runner） ----------------

// pathFake 记录 ip 调用并按参数返回假输出；started 可单独破坏以测「ip 无法启动」。
type pathFake struct {
	calls     []string
	rules     string
	addr      string
	neigh     map[string]string
	route     map[string]string
	fail      map[string]bool
	addrCalls int
}

func newPathFake() *pathFake {
	return &pathFake{neigh: map[string]string{}, route: map[string]string{}, fail: map[string]bool{}}
}

func (f *pathFake) addNeigh(ifc, src string) {
	f.neigh[ifc] = src + " lladdr 80:13:16:8d:e3:b6 REACHABLE\n"
}

func (f *pathFake) run(args ...string) (string, bool) {
	f.calls = append(f.calls, strings.Join(args, " "))
	switch {
	case len(args) == 3 && args[0] == "-4" && args[1] == "rule" && args[2] == "show":
		return f.rules, !f.fail["rules"]
	case len(args) == 4 && args[0] == "neigh" && args[1] == "show" && args[2] == "dev":
		return f.neigh[args[3]], !f.fail["neigh"]
	case len(args) == 3 && args[0] == "-4" && args[1] == "addr" && args[2] == "show":
		f.addrCalls++
		return f.addr, !f.fail["addr"]
	case len(args) >= 2 && args[0] == "route" && args[1] == "get":
		return f.route[args[len(args)-1]], !f.fail["route"]
	}
	return "", false
}

func (f *pathFake) opt(health, tunReady, latch string, ifaces ...string) pathProbeOptions {
	return pathProbeOptions{
		ifaces:   ifaces,
		health:   health,
		tunReady: tunReady,
		latch:    latch,
		ipBin:    "ip",
		ipRun:    f.run,
	}
}

func TestProbePathRelayAndDirect(t *testing.T) {
	const rule = "20450:\tfrom all iif wlan2 lookup 2001 \n"
	cases := []struct {
		name     string
		rules    string
		neigh    string
		route    string
		health   string
		tunReady string
		latch    string
		wantOK   bool
		wantPath string
		wantWhy  string
		wantSrc  string
	}{
		{
			name: "relay ok", rules: rule, neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev sb0 table 2001\n",
			health: "up", tunReady: "1", latch: "0",
			wantOK: true, wantPath: "relay",
			wantWhy: "wlan2: 10.133.16.207 → sb0 (20450)", wantSrc: "10.133.16.207",
		},
		{
			name: "relay missing 20450", rules: "20500:\tfrom all iif wlan2 lookup rmnet_data1 \n",
			neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev rmnet_data1 table rmnet_data1\n",
			health: "up", tunReady: "1", latch: "0",
			wantOK: false, wantPath: "weak",
			wantWhy: "wlan2: 10.133.16.207 → rmnet_data1 (期望 sb0/20450，实际 20450=0)", wantSrc: "10.133.16.207",
		},
		{
			name: "relay 20450 but wrong dev", rules: rule, neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev rmnet_data1\n",
			health: "up", tunReady: "1", latch: "0",
			wantOK: false, wantPath: "weak",
			wantWhy: "wlan2: 10.133.16.207 → rmnet_data1 (期望 sb0/20450，实际 20450=1)", wantSrc: "10.133.16.207",
		},
		{
			name: "relay no 20450 but sb0", rules: "", neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev sb0\n",
			health: "up", tunReady: "1", latch: "0",
			wantOK: false, wantPath: "weak",
			wantWhy: "wlan2: 10.133.16.207 → sb0 (期望 sb0/20450，实际 20450=0)", wantSrc: "10.133.16.207",
		},
		{
			name: "direct on absent", rules: "20500:\tfrom all iif wlan2 lookup rmnet_data1 \n",
			neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev rmnet_data1 table rmnet_data1\n",
			health: "absent", tunReady: "1", latch: "1",
			wantOK: true, wantPath: "direct",
			wantWhy: "wlan2: 10.133.16.207 → rmnet_data1 (直连兜底)", wantSrc: "10.133.16.207",
		},
		{
			name: "direct when tun not ready", rules: "20500: from all iif wlan2 lookup rmnet_data1 \n",
			neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev rmnet_data1\n",
			health: "up", tunReady: "0", latch: "0",
			wantOK: true, wantPath: "direct",
			wantWhy: "wlan2: 10.133.16.207 → rmnet_data1 (直连兜底)", wantSrc: "10.133.16.207",
		},
		{
			name: "direct when latch set", rules: "20500: from all iif wlan2 lookup rmnet_data1 \n",
			neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev rmnet_data1\n",
			health: "up", tunReady: "1", latch: "1",
			wantOK: true, wantPath: "direct",
			wantWhy: "wlan2: 10.133.16.207 → rmnet_data1 (直连兜底)", wantSrc: "10.133.16.207",
		},
		{
			name: "direct on unknown health", rules: "20500: from all iif wlan2 lookup rmnet_data1 \n",
			neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev rmnet_data1\n",
			health: "unknown", tunReady: "1", latch: "0",
			wantOK: true, wantPath: "direct",
			wantWhy: "wlan2: 10.133.16.207 → rmnet_data1 (直连兜底)", wantSrc: "10.133.16.207",
		},
		{
			name: "direct but 20450 remains", rules: rule, neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev rmnet_data1\n",
			health: "down", tunReady: "1", latch: "1",
			wantOK: false, wantPath: "weak",
			wantWhy: "wlan2: 10.133.16.207 → rmnet_data1 (期望直连，实际 20450=1)", wantSrc: "10.133.16.207",
		},
		{
			name: "direct but dev sb0", rules: "", neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev sb0\n",
			health: "down", tunReady: "1", latch: "1",
			wantOK: false, wantPath: "weak",
			wantWhy: "wlan2: 10.133.16.207 → sb0 (期望直连，实际 20450=0)", wantSrc: "10.133.16.207",
		},
		{
			name: "direct with both", rules: rule, neigh: "10.133.16.207", route: "1.1.1.1 from 10.133.16.207 dev sb0\n",
			health: "absent", tunReady: "0", latch: "0",
			wantOK: false, wantPath: "weak",
			wantWhy: "wlan2: 10.133.16.207 → sb0 (期望直连，实际 20450=1)", wantSrc: "10.133.16.207",
		},
	}
	for _, c := range cases {
		f := newPathFake()
		f.rules = c.rules
		f.addNeigh("wlan2", c.neigh)
		f.route["wlan2"] = c.route
		res, err := probePath(f.opt(c.health, c.tunReady, c.latch, "wlan2"))
		if err != nil {
			t.Fatalf("%s: unexpected error: %v", c.name, err)
		}
		if res.OK != c.wantOK || res.ClientPath != c.wantPath || res.Why != c.wantWhy || res.ClientSrc != c.wantSrc {
			t.Errorf("%s: got %+v, want ok=%v path=%s src=%s why=%q", c.name, res, c.wantOK, c.wantPath, c.wantSrc, c.wantWhy)
		}
		if !containsString(f.calls, "route get 1.1.1.1 from "+c.neigh+" iif wlan2") {
			t.Errorf("%s: route get args missing/wrong: %v", c.name, f.calls)
		}
	}
}

func containsString(xs []string, want string) bool {
	for _, x := range xs {
		if x == want {
			return true
		}
	}
	return false
}

func TestProbePathNoClientAndUnknown(t *testing.T) {
	// 无邻居、无地址 → unknown / "no client src" / ok=1，并检查回退到 `ip -4 addr show`。
	f := newPathFake()
	res, err := probePath(f.opt("up", "1", "0", "wlan2"))
	if err != nil {
		t.Fatal(err)
	}
	if !res.OK || res.ClientPath != "unknown" || res.Why != "no client src" || res.ClientSrc != "" {
		t.Fatalf("no client src = %+v", res)
	}
	if f.addrCalls != 1 {
		t.Fatalf("addr show calls = %d, want 1", f.addrCalls)
	}
	if containsString(f.calls, "route get 1.1.1.1 from  iif wlan2") {
		t.Fatalf("must not call route get without src: %v", f.calls)
	}

	// route get 没有 dev → 跳过（不算 any），src 不写入结果。
	f = newPathFake()
	f.addNeigh("wlan2", "10.133.16.207")
	f.route["wlan2"] = "RTNETLINK answers: Network is unreachable\n"
	res, err = probePath(f.opt("up", "1", "0", "wlan2"))
	if err != nil {
		t.Fatal(err)
	}
	if !res.OK || res.ClientPath != "unknown" || res.Why != "no client src" || res.ClientSrc != "" {
		t.Fatalf("no dev = %+v", res)
	}
}

func TestProbePathNeighborFallbackUses100(t *testing.T) {
	f := newPathFake()
	f.rules = "20450:\tfrom all iif wlan2 lookup 2001 \n"
	f.addr = "2: wlan2: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500\n    inet 10.133.16.138/24 brd 10.133.16.255 scope global wlan2\n"
	f.route["wlan2"] = "1.1.1.1 from 10.133.16.100 dev sb0 table 2001\n"
	res, err := probePath(f.opt("up", "1", "0", "wlan2"))
	if err != nil {
		t.Fatal(err)
	}
	if !res.OK || res.ClientPath != "relay" || res.ClientSrc != "10.133.16.100" {
		t.Fatalf("fallback = %+v", res)
	}
	if res.Why != "wlan2: 10.133.16.100 → sb0 (20450)" {
		t.Fatalf("fallback why = %q", res.Why)
	}
	if !containsString(f.calls, "route get 1.1.1.1 from 10.133.16.100 iif wlan2") {
		t.Fatalf("route args = %v", f.calls)
	}
}

func TestProbePathMultiIface(t *testing.T) {
	// 第 1 个 iface 无 src → 跳过；usb0 relay 成功 → 不 break（同旧 shell `[ weak = 0 ] || break`）；
	// 继续查 wlan2 且也 relay → 最后一个成功 iface 的 src/why 生效。
	f := newPathFake()
	f.rules = "20450:\tfrom all iif usb0 lookup 2001 \n20450:\tfrom all iif wlan2 lookup 2001 \n"
	f.addNeigh("usb0", "172.16.5.100")
	f.route["usb0"] = "1.1.1.1 from 172.16.5.100 dev sb0 table 2001\n"
	f.route["wlan2"] = "1.1.1.1 from 10.0.0.100 dev sb0 table 2001\n"
	f.addr = "2: wlan2: <UP>\n    inet 10.0.0.1/24 scope global wlan2\n"
	res, err := probePath(f.opt("up", "1", "0", "rmnet0", "usb0", "wlan2"))
	if err != nil {
		t.Fatal(err)
	}
	if !res.OK || res.ClientPath != "relay" || res.ClientSrc != "10.0.0.100" {
		t.Fatalf("multi = %+v", res)
	}
	if res.Why != "wlan2: 10.0.0.100 → sb0 (20450)" {
		t.Fatalf("multi why = %q", res.Why)
	}
	// 成功不 break：usb0 与 wlan2 的 route get 都执行过。
	for _, want := range []string{
		"route get 1.1.1.1 from 172.16.5.100 iif usb0",
		"route get 1.1.1.1 from 10.0.0.100 iif wlan2",
	} {
		if !containsString(f.calls, want) {
			t.Errorf("success should continue to next iface; missing %q in %v", want, f.calls)
		}
	}

	// 第 1 个 weak → break，保留第 1 个的 src/why。
	f = newPathFake()
	f.rules = "20450:\tfrom all iif usb0 lookup 2001 \n"
	f.addNeigh("usb0", "172.16.5.100")
	f.route["usb0"] = "1.1.1.1 from 172.16.5.100 dev rmnet_data1\n"
	f.addr = "2: wlan2: <UP>\n    inet 10.0.0.1/24 scope global wlan2\n"
	f.route["wlan2"] = "1.1.1.1 from 10.0.0.100 dev sb0 table 2001\n"
	res, err = probePath(f.opt("up", "1", "0", "usb0", "wlan2"))
	if err != nil {
		t.Fatal(err)
	}
	if res.OK || res.ClientPath != "weak" || res.ClientSrc != "172.16.5.100" {
		t.Fatalf("multi weak = %+v", res)
	}
	if containsString(f.calls, "route get 1.1.1.1 from 10.0.0.100 iif wlan2") {
		t.Fatalf("weak should break before wlan2: %v", f.calls)
	}
}

func TestProbePathEmptyIfacesAndAddrLazyOnce(t *testing.T) {
	f := newPathFake()
	res, err := probePath(f.opt("up", "1", "0"))
	if err != nil {
		t.Fatal(err)
	}
	if !res.OK || res.ClientPath != "unknown" || res.Why != "no share iface" || res.ClientSrc != "" {
		t.Fatalf("empty ifaces = %+v", res)
	}
	if len(f.calls) != 0 {
		t.Fatalf("empty ifaces should not run ip: %v", f.calls)
	}

	// 两个 iface 都无邻居 → 只查一次 ip -4 addr show。
	f = newPathFake()
	f.addr = "2: wlan2: <UP>\n    inet 10.0.0.1/24 scope global wlan2\n3: usb0: <UP>\n    inet 172.16.5.9/16 scope global usb0\n"
	f.route["wlan2"] = "1.1.1.1 from 10.0.0.100 dev rmnet_data1\n"
	f.route["usb0"] = "1.1.1.1 from 172.16.0.100 dev rmnet_data1\n"
	res, err = probePath(f.opt("absent", "0", "0", "wlan2", "usb0"))
	if err != nil {
		t.Fatal(err)
	}
	// 成功不 break：最后成功的是 usb0 → 结果取 usb0 的 src/why。
	if !res.OK || res.ClientPath != "direct" || res.ClientSrc != "172.16.0.100" {
		t.Fatalf("addr fallback multi = %+v", res)
	}
	if res.Why != "usb0: 172.16.0.100 → rmnet_data1 (直连兜底)" {
		t.Fatalf("addr fallback why = %q", res.Why)
	}
	if f.addrCalls != 1 {
		t.Fatalf("addr show should be lazy once, got %d", f.addrCalls)
	}
}

func TestProbePathIPExecErrors(t *testing.T) {
	cases := []string{"rules", "neigh", "addr", "route"}
	for _, which := range cases {
		f := newPathFake()
		f.addNeigh("wlan2", "10.133.16.207")
		f.addr = "2: wlan2: <UP>\n    inet 10.0.0.1/24 scope global wlan2\n"
		f.route["wlan2"] = "1.1.1.1 from 10.133.16.207 dev sb0\n"
		if which == "addr" {
			// addr 只在邻居为空时才执行。
			f.neigh = map[string]string{}
		}
		f.fail[which] = true
		if _, err := probePath(f.opt("up", "1", "0", "wlan2")); err == nil {
			t.Errorf("fail %s: expected error", which)
		}
	}
}

// ---------------- CLI 输出 / 真实 exec ----------------

func TestRunPathProbeCLI(t *testing.T) {
	f := newPathFake()
	f.rules = "20450:\tfrom all iif wlan2 lookup 2001 \n"
	f.addNeigh("wlan2", "10.133.16.207")
	f.route["wlan2"] = "1.1.1.1 from 10.133.16.207 dev sb0 table 2001\n"

	var rc int
	out := captureProbeStdout(t, func() {
		rc = runPathProbeCLIWith([]string{"--ifaces", "wlan2", "--health", "up", "--tun-ready", "1", "--latch", "0"}, f.run)
	})
	if rc != 0 {
		t.Fatalf("rc = %d, want 0", rc)
	}
	want := "path_ok=1\nclient_path=relay\nclient_src=10.133.16.207\npath_why=wlan2: 10.133.16.207 → sb0 (20450)\n"
	if out != want {
		t.Fatalf("stdout = %q, want %q", out, want)
	}

	// weak（path_ok=0）也 exit 0（有效结果）。
	f2 := newPathFake()
	f2.addNeigh("wlan2", "10.133.16.207")
	f2.route["wlan2"] = "1.1.1.1 from 10.133.16.207 dev rmnet_data1\n"
	out = captureProbeStdout(t, func() {
		rc = runPathProbeCLIWith([]string{"--ifaces", "wlan2", "--health", "up", "--tun-ready", "1", "--latch", "0"}, f2.run)
	})
	if rc != 0 {
		t.Fatalf("weak rc = %d, want 0", rc)
	}
	want = "path_ok=0\nclient_path=weak\nclient_src=10.133.16.207\npath_why=wlan2: 10.133.16.207 → rmnet_data1 (期望 sb0/20450，实际 20450=0)\n"
	if out != want {
		t.Fatalf("weak stdout = %q, want %q", out, want)
	}

	// 空 ifaces（直接 CLI 调用）→ no share iface。
	out = captureProbeStdout(t, func() {
		rc = runPathProbeCLIWith([]string{}, f.run)
	})
	if rc != 0 || out != "path_ok=1\nclient_path=unknown\nclient_src=\npath_why=no share iface\n" {
		t.Fatalf("empty ifaces rc=%d out=%q", rc, out)
	}

	// 参数错 → exit 2、无 stdout。
	out = captureProbeStdout(t, func() {
		rc = runPathProbeCLIWith([]string{"--bogus"}, f.run)
	})
	if rc != 2 || out != "" {
		t.Fatalf("bad args rc=%d out=%q", rc, out)
	}

	// ip 无法启动 → exit 1、无 stdout（shell 据此回落旧 shell 实现）。
	notStarted := func(args ...string) (string, bool) { return "", false }
	out = captureProbeStdout(t, func() {
		rc = runPathProbeCLIWith([]string{"--ifaces", "wlan2", "--health", "up"}, notStarted)
	})
	if rc != 1 || out != "" {
		t.Fatalf("not started rc=%d out=%q", rc, out)
	}
}

// TestPathProbeRealExecWithFakeBin：用测试二进制充当 fake ip，走真实 exec.Command。
// 覆盖 AH_IP_BIN 环境变量（shell 可用）与 --ip-bin 显式覆盖。
func TestPathProbeRealExecWithFakeBin(t *testing.T) {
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
	write("rules", "20450:\tfrom all iif wlan2 lookup 2001 \n")
	write("neigh.wlan2", "10.133.16.207 lladdr 80:13:16:8d:e3:b6 REACHABLE\n")
	write("route.wlan2", "1.1.1.1 from 10.133.16.207 dev sb0 table 2001\n")
	t.Setenv("AH_TEST_TOOL_HELPER", "ip")
	t.Setenv("AH_TEST_TOOL_DIR", dir)
	t.Setenv("AH_IP_BIN", exe)

	var rc int
	out := captureProbeStdout(t, func() {
		rc = runPathProbeCLI([]string{"--ifaces", "wlan2", "--health", "up", "--tun-ready", "1", "--latch", "0"})
	})
	if rc != 0 {
		t.Fatalf("AH_IP_BIN real exec rc = %d, want 0", rc)
	}
	want := "path_ok=1\nclient_path=relay\nclient_src=10.133.16.207\npath_why=wlan2: 10.133.16.207 → sb0 (20450)\n"
	if out != want {
		t.Fatalf("AH_IP_BIN stdout = %q, want %q", out, want)
	}
	calls, _ := os.ReadFile(filepath.Join(dir, "calls"))
	for _, sub := range []string{
		"ip -4 rule show",
		"ip neigh show dev wlan2",
		"ip route get 1.1.1.1 from 10.133.16.207 iif wlan2",
	} {
		if !strings.Contains(string(calls), sub) {
			t.Errorf("calls missing %q: %s", sub, calls)
		}
	}

	// --ip-bin 覆盖 AH_IP_BIN（后者指向不存在的文件也照样成功）。
	t.Setenv("AH_IP_BIN", filepath.Join(dir, "definitely-not-a-real-ip-binary"))
	out = captureProbeStdout(t, func() {
		rc = runPathProbeCLI([]string{"--ifaces", "wlan2", "--health", "up", "--tun-ready", "1", "--latch", "0", "--ip-bin", exe})
	})
	if rc != 0 || out != want {
		t.Fatalf("--ip-bin override rc=%d out=%q", rc, out)
	}

	// 可执行文件不存在 → exit 1（shell 回落）。
	out = captureProbeStdout(t, func() {
		rc = runPathProbeCLI([]string{"--ifaces", "wlan2", "--health", "up", "--ip-bin", filepath.Join(dir, "nope")})
	})
	if rc != 1 || out != "" {
		t.Fatalf("missing ip bin rc=%d out=%q", rc, out)
	}
}
