package main

import (
	"testing"
)

// ---------------- 参数解析 ----------------

func TestParseVPNStateArgs(t *testing.T) {
	// 最小参数：--ok 必填，其余默认 state=unknown / fails=0 / oks=0 / edge-oks=2 / fail-threshold=2。
	o, err := parseVPNStateArgs([]string{"--ok", "1"})
	if err != nil {
		t.Fatal(err)
	}
	if o.State != vpnStateUnknown || o.Fails != 0 || o.OKS != 0 || !o.OK || o.EdgeOKS != 2 || o.FailThreshold != 2 {
		t.Fatalf("defaults = %+v", o)
	}

	// 全部 flags，混用 `--flag value` 与 `--flag=value`。
	o, err = parseVPNStateArgs([]string{"--state=down", "--fails", "3", "--oks=1", "--ok", "0", "--edge-oks=4", "--fail-threshold", "5"})
	if err != nil {
		t.Fatal(err)
	}
	if o.State != vpnStateDown || o.Fails != 3 || o.OKS != 1 || o.OK || o.EdgeOKS != 4 || o.FailThreshold != 5 {
		t.Fatalf("full flags = %+v", o)
	}

	// 四种合法状态都接受；route-only 不是 HEALTH_STATE（只是 shell 早退的 why）。
	for _, st := range []string{vpnStateUp, vpnStateDown, vpnStateUnknown, vpnStateAbsent} {
		o, err = parseVPNStateArgs([]string{"--state", st, "--ok", "0"})
		if err != nil {
			t.Errorf("state %q: %v", st, err)
		} else if o.State != st {
			t.Errorf("state %q parsed as %q", st, o.State)
		}
	}

	// 阈值 0 也按旧 shell 比较语义接受（EDGE_OKS=0 → down 后第一次成功就 up；threshold=0 → 首次失败即 down）。
	o, err = parseVPNStateArgs([]string{"--ok", "1", "--edge-oks", "0", "--fail-threshold", "0"})
	if err != nil {
		t.Fatalf("zero thresholds: %v", err)
	}
	if o.EdgeOKS != 0 || o.FailThreshold != 0 {
		t.Fatalf("zero thresholds = %+v", o)
	}

	bad := [][]string{
		{},                                       // 缺 --ok
		{"--ok"},                                 // 缺值
		{"--ok", "2"},                            // 只接受 0|1
		{"--ok", "true"},                         // 布尔字面量不接受
		{"--ok="},                                // 空值
		{"--state", "route-only", "--ok", "1"},   // route-only 不是 HEALTH_STATE
		{"--state", "bogus", "--ok", "1"},        // 未知状态
		{"--state", "UP", "--ok", "1"},           // 大小写敏感（同 shell）
		{"--fails", "-1", "--ok", "1"},           // 负数
		{"--fails", "1.5", "--ok", "1"},          // 小数
		{"--fails", "abc", "--ok", "1"},          // 非数字
		{"--oks", "", "--ok", "1"},               // 空串
		{"--oks", "-2", "--ok", "1"},             // 负数
		{"--edge-oks", "x", "--ok", "1"},         // 非数字
		{"--edge-oks", "-1", "--ok", "1"},        // 负数
		{"--fail-threshold", "1.0", "--ok", "1"}, // 小数
		{"--fail-threshold", "-5", "--ok", "1"},  // 负数
		{"--bogus"},                              // 未知 flag
		{"--bogus", "1", "--ok", "1"},            // 未知 flag（后跟 --ok）
		{"--state"},                              // 缺值
		{"--fails"},                              // 缺值
		{"--oks"},                                // 缺值
		{"--edge-oks"},                           // 缺值
		{"--fail-threshold"},                     // 缺值
		{"--ok", "1", "--state"},                 // 缺 state 值
		{"--ok", "1", "extra"},                   // 位置参数
	}
	for _, args := range bad {
		if got, err := parseVPNStateArgs(args); err == nil {
			t.Errorf("parseVPNStateArgs(%q) = %+v, want error", args, got)
		}
	}
}

// ---------------- 纯状态转移矩阵 ----------------

func TestVPNStateTransitionMatrix(t *testing.T) {
	cases := []struct {
		name      string
		in        vpnState
		ok        bool
		edge      int
		threshold int
		want      vpnState
	}{
		// unknown → up / down（启动默认状态）
		{"unknown+ok→up", vpnState{vpnStateUnknown, 0, 0}, true, 2, 2, vpnState{vpnStateUp, 0, 0}},
		{"unknown+fail below threshold preserved", vpnState{vpnStateUnknown, 0, 0}, false, 2, 2, vpnState{vpnStateUnknown, 1, 0}},
		{"unknown+second fail→down", vpnState{vpnStateUnknown, 1, 0}, false, 2, 2, vpnState{vpnStateDown, 2, 0}},
		{"unknown+fail threshold=1→down", vpnState{vpnStateUnknown, 0, 0}, false, 2, 1, vpnState{vpnStateDown, 1, 0}},
		{"unknown+ok resets stale counters", vpnState{vpnStateUnknown, 3, 2}, true, 2, 2, vpnState{vpnStateUp, 0, 0}},

		// up / down 抖动
		{"up+ok clears stale OKS/FAILS", vpnState{vpnStateUp, 3, 1}, true, 2, 2, vpnState{vpnStateUp, 0, 0}},
		{"up+fail below threshold stays up", vpnState{vpnStateUp, 0, 0}, false, 2, 2, vpnState{vpnStateUp, 1, 0}},
		{"up+second fail→down", vpnState{vpnStateUp, 1, 0}, false, 2, 2, vpnState{vpnStateDown, 2, 0}},
		{"up+fail threshold=1→down", vpnState{vpnStateUp, 0, 0}, false, 2, 1, vpnState{vpnStateDown, 1, 0}},
		{"up+fail threshold=3 stays up", vpnState{vpnStateUp, 1, 0}, false, 2, 3, vpnState{vpnStateUp, 2, 0}},

		// down 恢复迟滞（EDGE_OKS=2 默认）：第一次成功只 OKS=1，仍 down；第二次才 up
		{"down+ok first stays down (OKS=1)", vpnState{vpnStateDown, 0, 0}, true, 2, 2, vpnState{vpnStateDown, 0, 1}},
		{"down+ok second→up (OKS=2)", vpnState{vpnStateDown, 0, 1}, true, 2, 2, vpnState{vpnStateUp, 0, 2}},
		{"recovered up+ok clears OKS", vpnState{vpnStateUp, 0, 2}, true, 2, 2, vpnState{vpnStateUp, 0, 0}},
		{"down+ok resets FAILS", vpnState{vpnStateDown, 5, 0}, true, 2, 2, vpnState{vpnStateDown, 0, 1}},
		{"down+fail stays down and accumulates", vpnState{vpnStateDown, 2, 1}, false, 2, 3, vpnState{vpnStateDown, 3, 0}},
		{"down+ok edge=1→up", vpnState{vpnStateDown, 0, 0}, true, 1, 2, vpnState{vpnStateUp, 0, 1}},
		{"down+ok edge=3 stays down (OKS=2)", vpnState{vpnStateDown, 0, 1}, true, 3, 2, vpnState{vpnStateDown, 0, 2}},
		{"down+ok edge=3 third→up (OKS=3)", vpnState{vpnStateDown, 0, 2}, true, 3, 2, vpnState{vpnStateUp, 0, 3}},
		{"down+ok edge=0→up", vpnState{vpnStateDown, 0, 0}, true, 0, 2, vpnState{vpnStateUp, 0, 1}},

		// absent 保留（iface/route 早退值）：失败未达阈值保持 absent；成功→up；达阈值→down
		{"absent+ok→up", vpnState{vpnStateAbsent, 0, 0}, true, 2, 2, vpnState{vpnStateUp, 0, 0}},
		{"absent+ok clears stale OKS", vpnState{vpnStateAbsent, 0, 2}, true, 2, 2, vpnState{vpnStateUp, 0, 0}},
		{"absent+fail below threshold preserved", vpnState{vpnStateAbsent, 0, 0}, false, 2, 2, vpnState{vpnStateAbsent, 1, 0}},
		{"absent+fail at threshold→down", vpnState{vpnStateAbsent, 1, 0}, false, 2, 2, vpnState{vpnStateDown, 2, 0}},
		{"absent+ok resets FAILS", vpnState{vpnStateAbsent, 1, 0}, true, 2, 2, vpnState{vpnStateUp, 0, 0}},

		// threshold=0（旧 shell 的 -ge 0 恒真）
		{"threshold=0 up+fail→down", vpnState{vpnStateUp, 0, 0}, false, 2, 0, vpnState{vpnStateDown, 1, 0}},
	}
	for _, c := range cases {
		got := vpnStateTransition(c.in, c.ok, c.edge, c.threshold)
		if got != c.want {
			t.Errorf("%s: got %+v, want %+v", c.name, got, c.want)
		}
	}
}

// TestVPNStateFlappingAndRecoverySequence 锁定完整抖动序列（与旧 shell 逐拍等价）：
// up → fail → ok（抖动清零）→ fail×2 → down → fail（仍计数）→ ok（OKS=1 仍 down）
// → fail（OKS 清零）→ ok（OKS=1）→ ok（OKS=2 → up）→ ok（OKS=0）→ fail×2 → down。
func TestVPNStateFlappingAndRecoverySequence(t *testing.T) {
	type step struct {
		ok   bool
		want vpnState
	}
	steps := []step{
		{true, vpnState{vpnStateUp, 0, 0}},
		{false, vpnState{vpnStateUp, 1, 0}},
		{true, vpnState{vpnStateUp, 0, 0}}, // 单次失败被成功清掉（FAILS 不累计）
		{false, vpnState{vpnStateUp, 1, 0}},
		{false, vpnState{vpnStateDown, 2, 0}}, // 2-strike → down
		{false, vpnState{vpnStateDown, 3, 0}}, // down 后失败继续累计
		{true, vpnState{vpnStateDown, 0, 1}},  // 首次成功：FAILS=0、OKS=1、仍 down
		{false, vpnState{vpnStateDown, 1, 0}}, // 抖动：OKS 清零、FAILS=1，仍 down
		{true, vpnState{vpnStateDown, 0, 1}},  // OKS 重新从 1 开始
		{true, vpnState{vpnStateUp, 0, 2}},    // 连续第 2 次成功（EDGE_OKS=2）→ up；OKS 保持 2
		{true, vpnState{vpnStateUp, 0, 0}},    // up 后成功清 OKS
		{false, vpnState{vpnStateUp, 1, 0}},
		{false, vpnState{vpnStateDown, 2, 0}},
	}
	st := vpnState{State: vpnStateUp}
	for i, s := range steps {
		st = vpnStateTransition(st, s.ok, 2, 2)
		if st != s.want {
			t.Fatalf("step %d (ok=%v): got %+v, want %+v", i+1, s.ok, st, s.want)
		}
	}
}

// TestVPNStateUnknownAndAbsentPreserved 专门锁边界：unknown→up/down 与 absent 保留。
// 特别地，失败未达阈值时 old shell 不会改写 HEALTH_STATE（unknown/absent 原样保留）；
// 成功时 old shell 一律置 up 并清 OKS（对 absent 也一样）。
func TestVPNStateUnknownAndAbsentPreserved(t *testing.T) {
	// unknown 起步：1 次失败仍是 unknown；第 2 次才 down。
	st := vpnState{State: vpnStateUnknown, Fails: 0, OKS: 0}
	st = vpnStateTransition(st, false, 2, 2)
	if st != (vpnState{vpnStateUnknown, 1, 0}) {
		t.Fatalf("unknown+fail#1 = %+v", st)
	}
	st = vpnStateTransition(st, false, 2, 2)
	if st != (vpnState{vpnStateDown, 2, 0}) {
		t.Fatalf("unknown+fail#2 = %+v", st)
	}

	// absent 起步：1 次失败仍是 absent；第 2 次才 down。
	st = vpnState{State: vpnStateAbsent, Fails: 0, OKS: 0}
	st = vpnStateTransition(st, false, 2, 2)
	if st != (vpnState{vpnStateAbsent, 1, 0}) {
		t.Fatalf("absent+fail#1 = %+v", st)
	}
	st = vpnStateTransition(st, false, 2, 2)
	if st != (vpnState{vpnStateDown, 2, 0}) {
		t.Fatalf("absent+fail#2 = %+v", st)
	}

	// absent 起步成功 → up，并清掉残留 OKS/FAILS（非 down 分支）。
	st = vpnState{vpnStateAbsent, 1, 2}
	st = vpnStateTransition(st, true, 2, 2)
	if st != (vpnState{vpnStateUp, 0, 0}) {
		t.Fatalf("absent+ok = %+v", st)
	}

	// unknown 起步成功 → up。
	st = vpnState{vpnStateUnknown, 1, 1}
	st = vpnStateTransition(st, true, 2, 2)
	if st != (vpnState{vpnStateUp, 0, 0}) {
		t.Fatalf("unknown+ok = %+v", st)
	}
}

// shellTransitionRef 是旧 shell 状态机（tools/stabilityd.sh probe_vpn）的逐行直译，仅供交叉校验。
func shellTransitionRef(cur vpnState, httpOK bool, edgeOKS, failThreshold int) vpnState {
	if httpOK {
		cur.Fails = 0
		if cur.State == vpnStateDown {
			cur.OKS = cur.OKS + 1
			if cur.OKS >= edgeOKS {
				cur.State = vpnStateUp
			}
		} else {
			cur.State = vpnStateUp
			cur.OKS = 0
		}
	} else {
		cur.OKS = 0
		cur.Fails = cur.Fails + 1
		if cur.Fails >= failThreshold {
			cur.State = vpnStateDown
		}
	}
	return cur
}

// TestVPNStateMatchesOldShellSemantics 穷举状态/计数/阈值/ok 组合，与旧 shell 直译逐项对齐。
func TestVPNStateMatchesOldShellSemantics(t *testing.T) {
	states := []string{vpnStateUp, vpnStateDown, vpnStateUnknown, vpnStateAbsent}
	edges := []int{0, 1, 2, 3}
	thresholds := []int{0, 1, 2, 3}
	count := 0
	for _, state := range states {
		for fails := 0; fails <= 4; fails++ {
			for oks := 0; oks <= 4; oks++ {
				for _, edge := range edges {
					for _, thr := range thresholds {
						for _, ok := range []bool{false, true} {
							in := vpnState{State: state, Fails: fails, OKS: oks}
							got := vpnStateTransition(in, ok, edge, thr)
							want := shellTransitionRef(in, ok, edge, thr)
							if got != want {
								t.Fatalf("state=%s fails=%d oks=%d ok=%v edge=%d thr=%d: got %+v want %+v",
									state, fails, oks, ok, edge, thr, got, want)
							}
							count++
						}
					}
				}
			}
		}
	}
	if want := len(states) * 5 * 5 * len(edges) * len(thresholds) * 2; count != want {
		t.Fatalf("checked %d cases, want %d", count, want)
	}
}

// TestVPNStateInvariants 锁住 old shell 状态机必须保持的基本不变量（额外独立于参考实现）。
func TestVPNStateInvariants(t *testing.T) {
	states := []string{vpnStateUp, vpnStateDown, vpnStateUnknown, vpnStateAbsent}
	for _, state := range states {
		for fails := 0; fails <= 3; fails++ {
			for oks := 0; oks <= 3; oks++ {
				for _, edge := range []int{1, 2, 3} {
					for _, thr := range []int{1, 2, 3} {
						in := vpnState{State: state, Fails: fails, OKS: oks}

						okRes := vpnStateTransition(in, true, edge, thr)
						if okRes.Fails != 0 {
							t.Fatalf("ok must clear FAILS: in=%+v got=%+v", in, okRes)
						}
						if okRes.State != vpnStateUp && okRes.State != vpnStateDown {
							t.Fatalf("ok result state must be up or down: in=%+v got=%+v", in, okRes)
						}
						if in.State == vpnStateDown {
							if okRes.OKS != oks+1 {
								t.Fatalf("down+ok must increment OKS: in=%+v got=%+v", in, okRes)
							}
							wantState := vpnStateDown
							if okRes.OKS >= edge {
								wantState = vpnStateUp
							}
							if okRes.State != wantState {
								t.Fatalf("down+ok hysteresis: in=%+v edge=%d got=%+v", in, edge, okRes)
							}
						} else {
							if okRes.State != vpnStateUp || okRes.OKS != 0 {
								t.Fatalf("non-down+ok must be up/OKS=0: in=%+v got=%+v", in, okRes)
							}
						}

						failRes := vpnStateTransition(in, false, edge, thr)
						if failRes.OKS != 0 {
							t.Fatalf("fail must clear OKS: in=%+v got=%+v", in, failRes)
						}
						if failRes.Fails != fails+1 {
							t.Fatalf("fail must increment FAILS: in=%+v got=%+v", in, failRes)
						}
						if failRes.Fails >= thr {
							if failRes.State != vpnStateDown {
								t.Fatalf("FAILS>=threshold must be down: in=%+v thr=%d got=%+v", in, thr, failRes)
							}
						} else if in.State != vpnStateDown && failRes.State != in.State {
							t.Fatalf("below-threshold fail must preserve prior state: in=%+v thr=%d got=%+v", in, thr, failRes)
						}
					}
				}
			}
		}
	}
}

// ---------------- CLI 输出 ----------------

func TestRunVPNStateCLI(t *testing.T) {
	cases := []struct {
		name string
		args []string
		want string
	}{
		{"unknown+ok→up", []string{"--state", "unknown", "--fails", "0", "--oks", "0", "--ok", "1", "--edge-oks", "2", "--fail-threshold", "2"},
			"health_state=up\nfails=0\noks=0\n"},
		{"minimal defaults", []string{"--ok", "1"}, "health_state=up\nfails=0\noks=0\n"},
		{"empty state defaults to unknown", []string{"--ok", "0"}, "health_state=unknown\nfails=1\noks=0\n"},
		{"down+ok oks=0 stays down", []string{"--state=down", "--oks=0", "--ok=1"}, "health_state=down\nfails=0\noks=1\n"},
		{"down+ok oks=1→up keeps OKS=2", []string{"--state=down", "--oks=1", "--ok=1"}, "health_state=up\nfails=0\noks=2\n"},
		{"up+fail below threshold", []string{"--state", "up", "--fails", "0", "--oks", "2", "--ok", "0"},
			"health_state=up\nfails=1\noks=0\n"},
		{"up+fail at threshold→down", []string{"--state", "up", "--fails", "1", "--ok", "0"},
			"health_state=down\nfails=2\noks=0\n"},
		{"unknown+fail preserved", []string{"--state", "unknown", "--fails", "0", "--ok", "0"},
			"health_state=unknown\nfails=1\noks=0\n"},
		{"absent+fail preserved", []string{"--state", "absent", "--fails", "0", "--ok", "0"},
			"health_state=absent\nfails=1\noks=0\n"},
		{"absent+ok→up", []string{"--state", "absent", "--fails", "1", "--oks", "1", "--ok", "1"},
			"health_state=up\nfails=0\noks=0\n"},
		{"fail-threshold=1", []string{"--state", "up", "--fails", "0", "--ok", "0", "--fail-threshold", "1"},
			"health_state=down\nfails=1\noks=0\n"},
		{"edge-oks=3 stays down (OKS=2)", []string{"--state", "down", "--oks", "1", "--ok", "1", "--edge-oks", "3"},
			"health_state=down\nfails=0\noks=2\n"},
		{"edge-oks=3→up (OKS=3)", []string{"--state", "down", "--oks", "2", "--ok", "1", "--edge-oks", "3"},
			"health_state=up\nfails=0\noks=3\n"},
	}
	for _, c := range cases {
		var rc int
		out := captureProbeStdout(t, func() { rc = runVPNStateCLI(c.args) })
		if rc != 0 {
			t.Errorf("%s: rc = %d, want 0", c.name, rc)
		}
		if out != c.want {
			t.Errorf("%s: stdout = %q, want %q", c.name, out, c.want)
		}
	}

	// 参数/数值非法 → exit 2 且无 stdout（shell 据此回落旧 shell 状态机）。
	bad := [][]string{
		{},
		{"--ok"},
		{"--ok", "2"},
		{"--ok", "yes"},
		{"--ok", "1", "--state", "route-only"},
		{"--ok", "1", "--state", "nope"},
		{"--ok", "1", "--fails", "-1"},
		{"--ok", "1", "--oks", "1.5"},
		{"--ok", "1", "--fails", "abc"},
		{"--ok", "1", "--edge-oks", "-2"},
		{"--ok", "1", "--fail-threshold", "x"},
		{"--ok", "1", "--bogus"},
		{"--bogus"},
		{"--state"},
		{"--ok", "1", "extra"},
	}
	for _, args := range bad {
		var rc int
		out := captureProbeStdout(t, func() { rc = runVPNStateCLI(args) })
		if rc != 2 || out != "" {
			t.Errorf("bad args %q: rc = %d, stdout = %q; want rc=2, stdout empty", args, rc, out)
		}
	}
}
