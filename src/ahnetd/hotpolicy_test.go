// src/ahnetd/hotpolicy_test.go —— ah-netd hotpolicy（1.98 / Go 阶段 3a）单测
//
// 覆盖：flags 解析与坏参、全部分支状态表、temp 绕过 close_confirm、fail_count 先自增后判阈、
// ok 恢复清零、旧 shell 逐分支直译的穷举差分、独立不变量、固定 KV 格式、CLI exit 0/2。
package main

import (
	"strings"
	"testing"
)

// ---------------- 参数解析 ----------------

func TestParseHotPolicyArgs(t *testing.T) {
	// 默认值：--ok 必填；--reason ""；--fail-count 0；--close-confirm 2（CLOSE_CONFIRM 默认）；
	// --hotspot-on 0；--owned 0。
	o, err := parseHotPolicyArgs([]string{"--ok", "1"})
	if err != nil {
		t.Fatalf("minimal --ok 1: err=%v", err)
	}
	if !o.OK || o.Reason != "" || o.FailCount != 0 || o.CloseConfirm != 2 || o.HotspotOn || o.Owned {
		t.Fatalf("minimal defaults: got %+v", o)
	}

	o, err = parseHotPolicyArgs([]string{"--ok", "0", "--reason", "charge", "--fail-count", "3",
		"--close-confirm", "4", "--hotspot-on", "1", "--owned", "1"})
	if err != nil {
		t.Fatalf("full args: err=%v", err)
	}
	want := hotPolicyOptions{OK: false, Reason: "charge", FailCount: 3, CloseConfirm: 4, HotspotOn: true, Owned: true}
	if o != want {
		t.Fatalf("full args: got %+v want %+v", o, want)
	}

	// --flag=value 形式 + ok=1 与任意安全 reason。
	o, err = parseHotPolicyArgs([]string{"--ok=1", "--reason=temp", "--fail-count=5", "--close-confirm=7",
		"--hotspot-on=1", "--owned=0"})
	if err != nil {
		t.Fatalf("inline args: err=%v", err)
	}
	want = hotPolicyOptions{OK: true, Reason: "temp", FailCount: 5, CloseConfirm: 7, HotspotOn: true, Owned: false}
	if o != want {
		t.Fatalf("inline args: got %+v want %+v", o, want)
	}

	// --reason 可空（ok=1 的旧默认）、可 temp/geo/未来安全 token。
	for _, reason := range []string{"", "charge", "temp", "geo", "wifi", "net_down", "a-b.c", "X9", strings.Repeat("a", 32)} {
		o, err = parseHotPolicyArgs([]string{"--ok=0", "--reason=" + reason})
		if err != nil {
			t.Errorf("reason %q should be accepted: %v", reason, err)
			continue
		}
		if o.Reason != reason {
			t.Errorf("reason %q: got %q", reason, o.Reason)
		}
	}

	// 允许阈值 0 且不夹紧（旧 shell -ge 语义）。
	o, err = parseHotPolicyArgs([]string{"--ok", "0", "--fail-count", "0", "--close-confirm", "0"})
	if err != nil || o.FailCount != 0 || o.CloseConfirm != 0 {
		t.Fatalf("zero thresholds: o=%+v err=%v", o, err)
	}

	bad := [][]string{
		{},                                  // 缺 --ok
		{"--ok"},                            // 缺值
		{"--ok", ""},                        // 空 ok
		{"--ok", "2"},                       // 越界
		{"--ok", "yes"},                     // 非 0|1
		{"--ok", "true"},                    // 非 0|1
		{"--ok", "0", "--fail-count"},       // 缺值
		{"--ok", "0", "--fail-count", "-1"}, // 负数
		{"--ok", "0", "--fail-count", "1.5"},
		{"--ok", "0", "--fail-count", "abc"},
		{"--ok", "0", "--fail-count", ""},
		{"--ok", "0", "--fail-count", " 1"},
		{"--ok", "0", "--close-confirm", "-2"},
		{"--ok", "0", "--close-confirm", "x"},
		{"--ok", "0", "--close-confirm", ""},
		{"--ok", "0", "--hotspot-on", "2"},
		{"--ok", "0", "--hotspot-on", "-1"},
		{"--ok", "0", "--hotspot-on", "yes"},
		{"--ok", "0", "--hotspot-on", ""},
		{"--ok", "0", "--owned", "2"},
		{"--ok", "0", "--owned", "-1"},
		{"--ok", "0", "--owned", "true"},
		{"--ok", "0", "--owned", ""},
		{"--ok", "0", "--reason", "bad reason"},
		{"--ok", "0", "--reason", "charge;rm"},
		{"--ok", "0", "--reason", "a=b"},
		{"--ok", "0", "--reason", "charge\nx"},
		{"--ok", "0", "--reason", "-temp"},
		{"--ok", "0", "--reason", "9temp"},
		{"--ok", "0", "--reason", "温度"},
		{"--ok", "0", "--reason", strings.Repeat("a", 33)},
		{"--ok", "0", "--bogus"},
		{"--bogus"},
		{"--ok", "0", "extra"},
		{"--ok=0", "--reason"}, // 缺值
	}
	for _, args := range bad {
		if o, err := parseHotPolicyArgs(args); err == nil {
			t.Errorf("bad args %q: expected error, got %+v", strings.Join(args, " "), o)
		}
	}
}

// ---------------- 状态表（逐分支） ----------------

func TestHotPolicyStateTable(t *testing.T) {
	cases := []struct {
		name string
		in   hotPolicyState
		want hotPolicyDecision
	}{
		{
			"ok + off → enable，且 fail_count 归 0",
			hotPolicyState{OK: true, FailCount: 5, CloseConfirm: 2, HotspotOn: false, Owned: false},
			hotPolicyDecision{NewFailCount: 0, ShouldClose: false, Action: hotPolicyActionEnable, Reason: ""},
		},
		{
			"ok + off + 残留 owned=1 → 仍 enable",
			hotPolicyState{OK: true, FailCount: 3, CloseConfirm: 2, HotspotOn: false, Owned: true},
			hotPolicyDecision{NewFailCount: 0, ShouldClose: false, Action: hotPolicyActionEnable, Reason: ""},
		},
		{
			"ok + on + owned → keep-ours",
			hotPolicyState{OK: true, FailCount: 0, CloseConfirm: 2, HotspotOn: true, Owned: true},
			hotPolicyDecision{NewFailCount: 0, ShouldClose: false, Action: hotPolicyActionKeepOurs, Reason: ""},
		},
		{
			"ok + on + manual → keep-manual",
			hotPolicyState{OK: true, FailCount: 0, CloseConfirm: 2, HotspotOn: true, Owned: false},
			hotPolicyDecision{NewFailCount: 0, ShouldClose: false, Action: hotPolicyActionKeepManual, Reason: ""},
		},
		{
			"ok=1 即使 reason=temp 也不 should_close（旧代码 ok=1 恒 0）",
			hotPolicyState{OK: true, Reason: "temp", FailCount: 4, CloseConfirm: 0, HotspotOn: true, Owned: true},
			hotPolicyDecision{NewFailCount: 0, ShouldClose: false, Action: hotPolicyActionKeepOurs, Reason: "temp"},
		},
		{
			"fail charge 首轮未达阈值 → debounce，N=1",
			hotPolicyState{OK: false, Reason: "charge", FailCount: 0, CloseConfirm: 2, HotspotOn: true, Owned: true},
			hotPolicyDecision{NewFailCount: 1, ShouldClose: false, Action: hotPolicyActionDebounce, Reason: "charge"},
		},
		{
			"fail charge 自增后达阈值 → disable，N=2",
			hotPolicyState{OK: false, Reason: "charge", FailCount: 1, CloseConfirm: 2, HotspotOn: true, Owned: true},
			hotPolicyDecision{NewFailCount: 2, ShouldClose: true, Action: hotPolicyActionDisable, Reason: "charge"},
		},
		{
			"fail geo 超过阈值 → disable",
			hotPolicyState{OK: false, Reason: "geo", FailCount: 4, CloseConfirm: 2, HotspotOn: true, Owned: true},
			hotPolicyDecision{NewFailCount: 5, ShouldClose: true, Action: hotPolicyActionDisable, Reason: "geo"},
		},
		{
			"fail charge close_confirm=1 → 首败即 disable",
			hotPolicyState{OK: false, Reason: "charge", FailCount: 0, CloseConfirm: 1, HotspotOn: true, Owned: true},
			hotPolicyDecision{NewFailCount: 1, ShouldClose: true, Action: hotPolicyActionDisable, Reason: "charge"},
		},
		{
			"fail charge close_confirm=0 → 首败即 disable（阈值不夹紧）",
			hotPolicyState{OK: false, Reason: "charge", FailCount: 0, CloseConfirm: 0, HotspotOn: true, Owned: true},
			hotPolicyDecision{NewFailCount: 1, ShouldClose: true, Action: hotPolicyActionDisable, Reason: "charge"},
		},
		{
			"fail temp 不看 close_confirm（99）→ should_close=1 + disable",
			hotPolicyState{OK: false, Reason: "temp", FailCount: 0, CloseConfirm: 99, HotspotOn: true, Owned: true},
			hotPolicyDecision{NewFailCount: 1, ShouldClose: true, Action: hotPolicyActionDisable, Reason: "temp"},
		},
		{
			"fail temp + manual → should_close=1 但 skip-manual",
			hotPolicyState{OK: false, Reason: "temp", FailCount: 0, CloseConfirm: 2, HotspotOn: true, Owned: false},
			hotPolicyDecision{NewFailCount: 1, ShouldClose: true, Action: hotPolicyActionSkipManual, Reason: "temp"},
		},
		{
			"fail temp + off → should_close=1 但 idle-off",
			hotPolicyState{OK: false, Reason: "temp", FailCount: 0, CloseConfirm: 2, HotspotOn: false, Owned: false},
			hotPolicyDecision{NewFailCount: 1, ShouldClose: true, Action: hotPolicyActionIdleOff, Reason: "temp"},
		},
		{
			"fail charge + manual 未达阈值 → should_close=0 + skip-manual",
			hotPolicyState{OK: false, Reason: "charge", FailCount: 0, CloseConfirm: 2, HotspotOn: true, Owned: false},
			hotPolicyDecision{NewFailCount: 1, ShouldClose: false, Action: hotPolicyActionSkipManual, Reason: "charge"},
		},
		{
			"fail charge + manual 达阈值 → should_close=1 仍 skip-manual",
			hotPolicyState{OK: false, Reason: "charge", FailCount: 5, CloseConfirm: 2, HotspotOn: true, Owned: false},
			hotPolicyDecision{NewFailCount: 6, ShouldClose: true, Action: hotPolicyActionSkipManual, Reason: "charge"},
		},
		{
			"fail charge + off → should_close 按阈值算，但动作 idle-off",
			hotPolicyState{OK: false, Reason: "charge", FailCount: 0, CloseConfirm: 2, HotspotOn: false, Owned: true},
			hotPolicyDecision{NewFailCount: 1, ShouldClose: false, Action: hotPolicyActionIdleOff, Reason: "charge"},
		},
		{
			"fail charge + off + 已达阈值 → should_close=1 + idle-off",
			hotPolicyState{OK: false, Reason: "charge", FailCount: 2, CloseConfirm: 2, HotspotOn: false, Owned: false},
			hotPolicyDecision{NewFailCount: 3, ShouldClose: true, Action: hotPolicyActionIdleOff, Reason: "charge"},
		},
		{
			"未知 reason（wifi）按非 temp 走 close_confirm → debounce",
			hotPolicyState{OK: false, Reason: "wifi", FailCount: 0, CloseConfirm: 2, HotspotOn: true, Owned: true},
			hotPolicyDecision{NewFailCount: 1, ShouldClose: false, Action: hotPolicyActionDebounce, Reason: "wifi"},
		},
		{
			"未知 reason（wifi）达阈值 → disable",
			hotPolicyState{OK: false, Reason: "wifi", FailCount: 1, CloseConfirm: 2, HotspotOn: true, Owned: true},
			hotPolicyDecision{NewFailCount: 2, ShouldClose: true, Action: hotPolicyActionDisable, Reason: "wifi"},
		},
	}
	for _, c := range cases {
		got := decideHotPolicy(c.in)
		if got != c.want {
			t.Errorf("%s: got %+v want %+v", c.name, got, c.want)
		}
	}
}

// TestHotPolicyTempBypassesCloseConfirm 锁定「temp 不看 close_confirm」：
// 无论 close_confirm 多大、fail_count 多小，temp 都 should_close=1；动作仍按 off/manual/owned 分流。
func TestHotPolicyTempBypassesCloseConfirm(t *testing.T) {
	for _, cc := range []int{0, 1, 2, 3, 10, 99, 1000} {
		for fc := 0; fc <= 3; fc++ {
			for _, on := range []bool{false, true} {
				for _, owned := range []bool{false, true} {
					in := hotPolicyState{OK: false, Reason: "temp", FailCount: fc, CloseConfirm: cc, HotspotOn: on, Owned: owned}
					got := decideHotPolicy(in)
					if got.NewFailCount != fc+1 || !got.ShouldClose {
						t.Errorf("temp must increment and should_close: in=%+v got=%+v", in, got)
					}
					wantAct := hotPolicyActionIdleOff
					if on {
						if owned {
							wantAct = hotPolicyActionDisable
						} else {
							wantAct = hotPolicyActionSkipManual
						}
					}
					if got.Action != wantAct {
						t.Errorf("temp action: in=%+v got=%q want=%q", in, got.Action, wantAct)
					}
				}
			}
		}
	}
}

// TestHotPolicyFailCountIncrementAndRecoverySequence 锁定 fail_count 自增发生在 should_close 之前、
// 未达阈值时 debounce 的 N 是自增后的值、ok=1 清零从任意计数恢复。
func TestHotPolicyFailCountIncrementAndRecoverySequence(t *testing.T) {
	step := func(st hotPolicyState) hotPolicyDecision { return decideHotPolicy(st) }

	// 阈值 2：fail_count 0→1 仍 debounce；1→2 才 disable。
	d := step(hotPolicyState{Reason: "charge", FailCount: 0, CloseConfirm: 2, HotspotOn: true, Owned: true})
	if d.NewFailCount != 1 || d.ShouldClose || d.Action != hotPolicyActionDebounce {
		t.Fatalf("first fail: got %+v", d)
	}
	d = step(hotPolicyState{Reason: "charge", FailCount: d.NewFailCount, CloseConfirm: 2, HotspotOn: true, Owned: true})
	if d.NewFailCount != 2 || !d.ShouldClose || d.Action != hotPolicyActionDisable {
		t.Fatalf("second fail: got %+v", d)
	}

	// 恢复：ok=1 无论旧 fail_count 多大都归 0，且 should_close=0。
	for _, fc := range []int{0, 1, 2, 5, 100} {
		d = step(hotPolicyState{OK: true, FailCount: fc, CloseConfirm: 2, HotspotOn: true, Owned: true})
		if d.NewFailCount != 0 || d.ShouldClose || d.Action != hotPolicyActionKeepOurs {
			t.Errorf("ok recovery from fc=%d: got %+v", fc, d)
		}
	}

	// 模拟一段多轮序列（close_confirm=2，owned 热点）：
	// ok → fail1(debounce) → fail2(disable) → fail3(仍 disable) → ok(恢复 keep-ours) →
	// temp(立即 disable) → ok(恢复) → 手动热点 fail(跳过) 。
	fc := 0
	on, owned := true, true
	seq := []struct {
		ok     bool
		reason string
		wantFC int
		wantSC bool
		want   string
	}{
		{true, "", 0, false, hotPolicyActionKeepOurs},
		{false, "charge", 1, false, hotPolicyActionDebounce},
		{false, "geo", 2, true, hotPolicyActionDisable},
		{false, "charge", 3, true, hotPolicyActionDisable},
		{true, "", 0, false, hotPolicyActionKeepOurs},
		{false, "temp", 1, true, hotPolicyActionDisable},
		{true, "", 0, false, hotPolicyActionKeepOurs},
	}
	for i, s := range seq {
		d = step(hotPolicyState{OK: s.ok, Reason: s.reason, FailCount: fc, CloseConfirm: 2, HotspotOn: on, Owned: owned})
		if d.NewFailCount != s.wantFC || d.ShouldClose != s.wantSC || d.Action != s.want {
			t.Fatalf("sequence step %d: got %+v want fc=%d sc=%v action=%s", i, d, s.wantFC, s.wantSC, s.want)
		}
		fc = d.NewFailCount
	}
	owned = false
	d = step(hotPolicyState{OK: false, Reason: "temp", FailCount: fc, CloseConfirm: 2, HotspotOn: true, Owned: owned})
	if d.NewFailCount != 1 || !d.ShouldClose || d.Action != hotPolicyActionSkipManual {
		t.Fatalf("manual hotspot temp: got %+v", d)
	}
	if d = step(hotPolicyState{OK: false, Reason: "charge", FailCount: d.NewFailCount, CloseConfirm: 2, HotspotOn: true, Owned: owned}); d.Action != hotPolicyActionSkipManual || !d.ShouldClose || d.NewFailCount != 2 {
		t.Fatalf("manual hotspot fail: got %+v", d)
	}
}

// oldShellHotPolicyRef 是 daemon.sh 旧决策块的逐行直译（docs/63 §1.2 的「旧」侧），
// 用于与 decideHotPolicy 做穷举差分；不要复用到生产路径。
func oldShellHotPolicyRef(st hotPolicyState) (newFailCount int, shouldClose bool, action string) {
	// if [ "$ok" = "1" ]; then fail_count=0; else fail_count=$((fail_count + 1)); fi
	if st.OK {
		newFailCount = 0
	} else {
		newFailCount = st.FailCount + 1
	}
	// should_close=0; if [ "$ok" = "0" ]; then case "$reason" in temp) ... *) [ fc -ge cc ] ... esac; fi
	shouldClose = false
	if !st.OK {
		switch st.Reason {
		case "temp":
			shouldClose = true
		default:
			if newFailCount >= st.CloseConfirm {
				shouldClose = true
			}
		}
	}
	// if ok=1: if on: if owned keep-ours else keep-manual; else enable.
	// else: if on: if owned: if should_close disable else debounce; else skip-manual; else idle-off.
	if st.OK {
		if st.HotspotOn {
			if st.Owned {
				action = hotPolicyActionKeepOurs
			} else {
				action = hotPolicyActionKeepManual
			}
		} else {
			action = hotPolicyActionEnable
		}
	} else {
		if st.HotspotOn {
			if st.Owned {
				if shouldClose {
					action = hotPolicyActionDisable
				} else {
					action = hotPolicyActionDebounce
				}
			} else {
				action = hotPolicyActionSkipManual
			}
		} else {
			action = hotPolicyActionIdleOff
		}
	}
	return
}

// TestHotPolicyMatchesOldShellSemantics 用旧 shell 逐分支直译参照做穷举差分：
// ok × reason（含未知原因）× fail_count × close_confirm × hotspot_on × owned。
func TestHotPolicyMatchesOldShellSemantics(t *testing.T) {
	reasons := []string{"", "charge", "temp", "geo", "wifi", "network_down"}
	confirms := []int{0, 1, 2, 3, 4, 5, 99}
	count, diffs := 0, 0
	for _, ok := range []bool{false, true} {
		for _, reason := range reasons {
			for fc := 0; fc <= 6; fc++ {
				for _, cc := range confirms {
					for _, on := range []bool{false, true} {
						for _, owned := range []bool{false, true} {
							in := hotPolicyState{OK: ok, Reason: reason, FailCount: fc, CloseConfirm: cc, HotspotOn: on, Owned: owned}
							got := decideHotPolicy(in)
							refFC, refSC, refAct := oldShellHotPolicyRef(in)
							count++
							if got.NewFailCount != refFC || got.ShouldClose != refSC || got.Action != refAct || got.Reason != reason {
								diffs++
								if diffs <= 20 {
									t.Errorf("diff in=%+v: got=%+v ref=(fc=%d sc=%v action=%s)", in, got, refFC, refSC, refAct)
								}
							}
						}
					}
				}
			}
		}
	}
	if count < 2000 {
		t.Fatalf("differential matrix too small: %d", count)
	}
	if diffs != 0 {
		t.Fatalf("old/new differential: %d diffs in %d cases", diffs, count)
	}
	t.Logf("hotpolicy old/new differential: %d cases, 0 diffs (reasons=%d confirms=%d)", count, len(reasons), len(confirms))
}

// TestHotPolicyInvariants 独立于实现的不变量（与旧 shell 语义一一对应）。
func TestHotPolicyInvariants(t *testing.T) {
	reasons := []string{"", "charge", "temp", "geo", "other"}
	actions := map[string]bool{
		hotPolicyActionEnable: true, hotPolicyActionDisable: true, hotPolicyActionKeepOurs: true,
		hotPolicyActionKeepManual: true, hotPolicyActionDebounce: true, hotPolicyActionSkipManual: true,
		hotPolicyActionIdleOff: true,
	}
	for _, ok := range []bool{false, true} {
		for _, reason := range reasons {
			for fc := 0; fc <= 5; fc++ {
				for _, cc := range []int{0, 1, 2, 3, 9} {
					for _, on := range []bool{false, true} {
						for _, owned := range []bool{false, true} {
							in := hotPolicyState{OK: ok, Reason: reason, FailCount: fc, CloseConfirm: cc, HotspotOn: on, Owned: owned}
							d := decideHotPolicy(in)
							if !actions[d.Action] {
								t.Fatalf("unknown action %q for in=%+v", d.Action, in)
							}
							if d.Reason != reason {
								t.Fatalf("reason not echoed: in=%+v got=%+v", in, d)
							}
							if ok {
								if d.NewFailCount != 0 || d.ShouldClose {
									t.Fatalf("ok must reset fc/sc: in=%+v got=%+v", in, d)
								}
								want := hotPolicyActionKeepManual
								if !on {
									want = hotPolicyActionEnable
								} else if owned {
									want = hotPolicyActionKeepOurs
								}
								if d.Action != want {
									t.Fatalf("ok action: in=%+v got=%q want=%q", in, d.Action, want)
								}
								continue
							}
							if d.NewFailCount != fc+1 {
								t.Fatalf("fail must increment fc first: in=%+v got=%+v", in, d)
							}
							wantSC := reason == "temp" || d.NewFailCount >= cc
							if d.ShouldClose != wantSC {
								t.Fatalf("should_close mismatch: in=%+v got=%+v", in, d)
							}
							switch {
							case !on:
								if d.Action != hotPolicyActionIdleOff {
									t.Fatalf("off must idle-off: in=%+v got=%+v", in, d)
								}
							case !owned:
								if d.Action != hotPolicyActionSkipManual {
									t.Fatalf("manual must skip-manual: in=%+v got=%+v", in, d)
								}
							case d.ShouldClose:
								if d.Action != hotPolicyActionDisable {
									t.Fatalf("owned+should_close must disable: in=%+v got=%+v", in, d)
								}
							default:
								if d.Action != hotPolicyActionDebounce {
									t.Fatalf("owned+!should_close must debounce: in=%+v got=%+v", in, d)
								}
							}
						}
					}
				}
			}
		}
	}
}

// ---------------- 输出格式 ----------------

func TestFormatHotPolicyResult(t *testing.T) {
	cases := []struct {
		name string
		in   hotPolicyDecision
		want string
	}{
		{
			"enable + empty reason",
			hotPolicyDecision{NewFailCount: 0, ShouldClose: false, Action: hotPolicyActionEnable, Reason: ""},
			"new_fail_count=0\nshould_close=0\naction=enable\nreason=\n",
		},
		{
			"debounce + charge",
			hotPolicyDecision{NewFailCount: 1, ShouldClose: false, Action: hotPolicyActionDebounce, Reason: "charge"},
			"new_fail_count=1\nshould_close=0\naction=debounce\nreason=charge\n",
		},
		{
			"disable + temp + should_close=1",
			hotPolicyDecision{NewFailCount: 2, ShouldClose: true, Action: hotPolicyActionDisable, Reason: "temp"},
			"new_fail_count=2\nshould_close=1\naction=disable\nreason=temp\n",
		},
	}
	for _, c := range cases {
		if got := formatHotPolicyResult(c.in); got != c.want {
			t.Errorf("%s: got %q want %q", c.name, got, c.want)
		}
	}
}

// ---------------- CLI 输出 / 退出码 ----------------

func TestRunHotPolicyCLI(t *testing.T) {
	cases := []struct {
		name string
		args []string
		want string
	}{
		{
			"minimal defaults: --ok 1 → enable",
			[]string{"--ok", "1"},
			"new_fail_count=0\nshould_close=0\naction=enable\nreason=\n",
		},
		{
			"ok + on + owned → keep-ours（旧 fail_count 被清零）",
			[]string{"--ok", "1", "--reason", "", "--fail-count", "4", "--close-confirm", "2", "--hotspot-on", "1", "--owned", "1"},
			"new_fail_count=0\nshould_close=0\naction=keep-ours\nreason=\n",
		},
		{
			"ok + on + manual → keep-manual",
			[]string{"--ok", "1", "--hotspot-on", "1", "--owned", "0"},
			"new_fail_count=0\nshould_close=0\naction=keep-manual\nreason=\n",
		},
		{
			"fail charge below threshold → debounce N=1",
			[]string{"--ok", "0", "--reason", "charge", "--fail-count", "0", "--close-confirm", "2", "--hotspot-on", "1", "--owned", "1"},
			"new_fail_count=1\nshould_close=0\naction=debounce\nreason=charge\n",
		},
		{
			"fail geo at threshold → disable N=2",
			[]string{"--ok", "0", "--reason", "geo", "--fail-count", "1", "--close-confirm", "2", "--hotspot-on", "1", "--owned", "1"},
			"new_fail_count=2\nshould_close=1\naction=disable\nreason=geo\n",
		},
		{
			"fail temp bypasses close_confirm=99 → disable",
			[]string{"--ok", "0", "--reason", "temp", "--fail-count", "0", "--close-confirm", "99", "--hotspot-on", "1", "--owned", "1"},
			"new_fail_count=1\nshould_close=1\naction=disable\nreason=temp\n",
		},
		{
			"fail temp + manual → skip-manual",
			[]string{"--ok", "0", "--reason", "temp", "--fail-count", "0", "--close-confirm", "2", "--hotspot-on", "1", "--owned", "0"},
			"new_fail_count=1\nshould_close=1\naction=skip-manual\nreason=temp\n",
		},
		{
			"fail temp + off → idle-off",
			[]string{"--ok", "0", "--reason", "temp", "--fail-count", "0", "--close-confirm", "2", "--hotspot-on", "0", "--owned", "0"},
			"new_fail_count=1\nshould_close=1\naction=idle-off\nreason=temp\n",
		},
		{
			"fail + off + owned 残留 → idle-off",
			[]string{"--ok", "0", "--reason", "charge", "--fail-count", "0", "--close-confirm", "2", "--hotspot-on", "0", "--owned", "1"},
			"new_fail_count=1\nshould_close=0\naction=idle-off\nreason=charge\n",
		},
		{
			"inline flags / close-confirm=0 → first fail disable",
			[]string{"--ok=0", "--reason=charge", "--fail-count=0", "--close-confirm=0", "--hotspot-on=1", "--owned=1"},
			"new_fail_count=1\nshould_close=1\naction=disable\nreason=charge\n",
		},
		{
			"future non-temp reason → threshold applies (debounce)",
			[]string{"--ok=0", "--reason=wifi", "--fail-count=0", "--close-confirm=2", "--hotspot-on=1", "--owned=1"},
			"new_fail_count=1\nshould_close=0\naction=debounce\nreason=wifi\n",
		},
		{
			"future non-temp reason at threshold → disable",
			[]string{"--ok=0", "--reason=wifi", "--fail-count=1", "--close-confirm=2", "--hotspot-on=1", "--owned=1"},
			"new_fail_count=2\nshould_close=1\naction=disable\nreason=wifi\n",
		},
	}
	for _, c := range cases {
		var rc int
		out := captureProbeStdout(t, func() { rc = runHotPolicyCLI(c.args) })
		if rc != 0 {
			t.Errorf("%s: rc = %d, want 0", c.name, rc)
		}
		if out != c.want {
			t.Errorf("%s: stdout = %q, want %q", c.name, out, c.want)
		}
	}

	// 参数/数值非法 → exit 2 且无 stdout（daemon.sh 据此回落旧 shell 决策块）。
	bad := [][]string{
		{},
		{"--ok"},
		{"--ok", "2"},
		{"--ok", "yes"},
		{"--ok", "1", "--fail-count", "-1"},
		{"--ok", "1", "--fail-count", "1.5"},
		{"--ok", "1", "--fail-count", "abc"},
		{"--ok", "1", "--close-confirm", "-2"},
		{"--ok", "1", "--close-confirm", "x"},
		{"--ok", "1", "--hotspot-on", "2"},
		{"--ok", "1", "--owned", "2"},
		{"--ok", "1", "--reason", "bad reason"},
		{"--ok", "1", "--reason", "a=b"},
		{"--ok", "1", "--reason", "charge\nx"},
		{"--ok", "1", "--bogus"},
		{"--bogus"},
		{"--ok", "1", "extra"},
		{"--ok", "1", "--fail-count"},
	}
	for _, args := range bad {
		var rc int
		out := captureProbeStdout(t, func() { rc = runHotPolicyCLI(args) })
		if rc != 2 || out != "" {
			t.Errorf("bad args %q: rc = %d, stdout = %q; want rc=2, stdout empty", strings.Join(args, " "), rc, out)
		}
	}
}

// 确保 action 枚举 7 个值都出现过（防止未来常量改名/丢分支而测试仍绿）。
func TestHotPolicyActionEnumCovered(t *testing.T) {
	seen := map[string]bool{}
	for _, ok := range []bool{false, true} {
		for _, on := range []bool{false, true} {
			for _, owned := range []bool{false, true} {
				for _, reason := range []string{"charge", "temp"} {
					for _, cc := range []int{0, 2} {
						for fc := 0; fc <= 2; fc++ {
							d := decideHotPolicy(hotPolicyState{OK: ok, Reason: reason, FailCount: fc, CloseConfirm: cc, HotspotOn: on, Owned: owned})
							seen[d.Action] = true
						}
					}
				}
			}
		}
	}
	want := []string{
		hotPolicyActionEnable, hotPolicyActionDisable, hotPolicyActionKeepOurs, hotPolicyActionKeepManual,
		hotPolicyActionDebounce, hotPolicyActionSkipManual, hotPolicyActionIdleOff,
	}
	for _, a := range want {
		if !seen[a] {
			t.Errorf("action %q never produced by decision table", a)
		}
	}
	if len(want) != 7 {
		t.Fatalf("action enum size = %d, want 7", len(want))
	}
}
