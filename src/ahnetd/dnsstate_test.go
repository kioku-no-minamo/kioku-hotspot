package main

import (
	"strings"
	"testing"
)

// ---------------- 测试辅助 ----------------

// dnsFailOpts 构造失败路径输入：状态取自 st，阈值用 stabilityd 默认值，可用 tweak 覆盖单轮输入。
func dnsFailOpts(st dnsState, now int, tweak func(*dnsStateOptions)) dnsStateOptions {
	o := dnsStateOptions{
		Result:        dnsResultFail,
		Now:           now,
		State:         st.State,
		Fails:         st.Fails,
		OKS:           st.OKS,
		Hint:          st.Hint,
		LastRestart:   st.LastRestart,
		LastOKLog:     st.LastOKLog,
		RestartAfter:  defaultDNSRestartAfter,
		HintAfter:     defaultDNSHintAfter,
		Cooldown:      defaultDNSRestartCooldown,
		FallbackAfter: defaultDNSFallbackAfter,
		FallbackTTL:   defaultDNSFallbackTTL,
	}
	if tweak != nil {
		tweak(&o)
	}
	return o
}

func dnsOKOpts(st dnsState, now int, tweak func(*dnsStateOptions)) dnsStateOptions {
	o := dnsStateOptions{
		Result:        dnsResultOK,
		Now:           now,
		State:         st.State,
		Fails:         st.Fails,
		OKS:           st.OKS,
		Hint:          st.Hint,
		LastRestart:   st.LastRestart,
		LastOKLog:     st.LastOKLog,
		RestartAfter:  defaultDNSRestartAfter,
		HintAfter:     defaultDNSHintAfter,
		Cooldown:      defaultDNSRestartCooldown,
		FallbackAfter: defaultDNSFallbackAfter,
		FallbackTTL:   defaultDNSFallbackTTL,
	}
	if tweak != nil {
		tweak(&o)
	}
	return o
}

func dnsFail(st dnsState, now int, tweak func(*dnsStateOptions)) dnsStateDecision {
	return decideDNSState(st, dnsFailOpts(st, now, tweak))
}

func dnsOK(st dnsState, now int, tweak func(*dnsStateOptions)) dnsStateDecision {
	return decideDNSState(st, dnsOKOpts(st, now, tweak))
}

// oldShellDNSFailRef 是旧 stabilityd.dns_probe_failed（1.95）的逐行直译，用于穷举差分。
// 返回与 dnsStateDecision 同形的“期望结果”（含预测的 LAST_DNS_RESTART / 事件标志）。
func oldShellDNSFailRef(st dnsState, in dnsStateOptions) dnsStateDecision {
	d := dnsStateDecision{
		Action:      dnsActionFail,
		State:       st.State,
		Fails:       st.Fails,
		OKS:         st.OKS,
		Hint:        st.Hint,
		RestartKind: dnsRestartNone,
		LastRestart: st.LastRestart,
		LastOKLog:   st.LastOKLog,
	}
	// if [ "$now" -lt "$DNS_GRACE_UNTIL" ]; then log ...; return 0; fi
	if in.Now < in.GraceUntil {
		d.Action = dnsActionGrace
		d.Ignore = true
		return d
	}
	// if [ $((now - _wr)) -lt 4 ]; then log ...; return 0; fi
	if in.Now-in.WatchRestart < 4 {
		d.Action = dnsActionWatchRestart
		d.Ignore = true
		return d
	}
	// DNS_PROBE_STATE=fail; DNS_PROBE_FAILS++; DNS_PROBE_OKS=0
	d.State = dnsStateFail
	d.Fails = st.Fails + 1
	d.OKS = 0
	if d.Fails == 1 {
		d.FirstFail = true
	}
	// if FAILS>=DNS_HINT_AFTER && HINT!=1; then HINT=1; ...
	if d.Fails >= in.HintAfter && st.Hint != 1 {
		d.Hint = 1
		d.HintChanged = true
	}
	// restart condition（出现两次，旧 shell 里重复判断；这里等价只算一次）
	restart := in.Stopped || (d.Fails >= in.RestartAfter && in.Now-st.LastRestart >= in.Cooldown)
	// fallback block 的条件（非 T 且 fails>=DNS_FALLBACK_AFTER）；再读 force_fb 是否 <= now。
	fallbackBranch := d.Fails >= in.FallbackAfter && !in.Stopped
	forceFB := fallbackBranch && in.ForceFB <= in.Now
	d.Restart = restart
	if restart {
		if in.Stopped {
			d.RestartKind = dnsRestartStopped
		} else {
			d.RestartKind = dnsRestartNormal
		}
	}
	d.Fallback = fallbackBranch
	d.ForceFB = forceFB
	d.NeedClaim = restart || forceFB
	if forceFB {
		d.ForceFBExp = in.Now + in.FallbackTTL
	}
	// 旧 shell：restart 块与 force_fb 写成功块各自置 LAST_DNS_RESTART=now。
	if restart || forceFB {
		d.LastRestart = in.Now
	}
	return d
}

// oldShellDNSOKRef 是旧 stabilityd.dns_probe_succeeded（1.95）的逐行直译。
func oldShellDNSOKRef(st dnsState, in dnsStateOptions) dnsStateDecision {
	d := dnsStateDecision{
		Action:      dnsActionOK,
		State:       dnsStateOK,
		Fails:       0,
		OKS:         st.OKS,
		Hint:        0,
		RestartKind: dnsRestartNone,
		LastRestart: st.LastRestart,
		LastOKLog:   st.LastOKLog,
	}
	// if FAILS>0 || HINT==1 → 恢复日志 + dns_probe_ok
	if st.Fails > 0 || st.Hint == 1 {
		d.OKEvent = true
	}
	// if now-LAST_DNS_OK_LOG>=60 → LAST_DNS_OK_LOG=now + 日志
	if in.Now-st.LastOKLog >= 60 {
		d.OKLog = true
		d.LastOKLog = in.Now
	}
	return d
}

// ---------------- 参数解析 ----------------

func TestParseDNSStateArgs(t *testing.T) {
	// 只给必填 --result：其余全部默认（与 stabilityd.sh 默认值一致）。
	o, err := parseDNSStateArgs([]string{"--result", "fail"})
	if err != nil {
		t.Fatalf("minimal args: %v", err)
	}
	if o.Result != dnsResultFail || o.Now != 0 || o.State != dnsStateUnknown || o.Fails != 0 || o.OKS != 0 || o.Hint != 0 ||
		o.GraceUntil != 0 || o.WatchRestart != 0 || o.Stopped || o.LastRestart != 0 || o.ForceFB != 0 || o.LastOKLog != 0 {
		t.Errorf("minimal defaults wrong: %+v", o)
	}
	if o.RestartAfter != 2 || o.HintAfter != 1 || o.Cooldown != 30 || o.FallbackAfter != 3 || o.FallbackTTL != 120 {
		t.Errorf("threshold defaults wrong: %+v", o)
	}

	// 全量 flags + `--flag=value` 形式。
	all := []string{
		"--result=ok", "--now=1700000000", "--state=ok", "--fails=3", "--oks=2", "--hint=1",
		"--grace-until=100", "--watch-restart=90", "--stopped=1", "--last-restart=80",
		"--restart-after=4", "--hint-after=2", "--cooldown=45", "--fallback-after=5",
		"--fallback-ttl=60", "--force-fb=120", "--last-ok-log=50",
	}
	o, err = parseDNSStateArgs(all)
	if err != nil {
		t.Fatalf("all flags: %v", err)
	}
	want := dnsStateOptions{
		Result: dnsResultOK, Now: 1700000000, State: dnsStateOK, Fails: 3, OKS: 2, Hint: 1,
		GraceUntil: 100, WatchRestart: 90, Stopped: true, LastRestart: 80,
		RestartAfter: 4, HintAfter: 2, Cooldown: 45, FallbackAfter: 5, FallbackTTL: 60,
		ForceFB: 120, LastOKLog: 50,
	}
	if o != want {
		t.Errorf("all flags = %+v, want %+v", o, want)
	}

	// 分开写与 = 写、枚举值：合法。
	for _, args := range [][]string{
		{"--result", "ok"},
		{"--result", "fail", "--state", "unknown"},
		{"--result", "fail", "--state", "ok"},
		{"--result", "fail", "--state", "fail"},
		{"--result", "fail", "--stopped", "0", "--hint", "0"},
		{"--result=fail", "--stopped=1", "--hint=1"},
		{"--result", "fail", "--restart-after", "0", "--hint-after", "0", "--cooldown", "0", "--fallback-after", "0", "--fallback-ttl", "0"},
		{"--result", "fail", "--fails", "0", "--oks", "0", "--force-fb", "0", "--last-ok-log", "0"},
	} {
		if _, err := parseDNSStateArgs(args); err != nil {
			t.Errorf("valid args %q rejected: %v", args, err)
		}
	}

	// 参数/数值非法 → error（CLI exit 2，无 stdout → shell 回落旧逻辑）。
	bad := [][]string{
		{},
		{"--result"},
		{"--result", "nope"},
		{"--result", "success"},
		{"--result", "FAIL"},
		{"--result", "fail", "--state", "route-only"},
		{"--result", "fail", "--state", "UP"},
		{"--result", "fail", "--state", ""},
		{"--result", "fail", "--now", "-1"},
		{"--result", "fail", "--now", "1.5"},
		{"--result", "fail", "--now", "abc"},
		{"--result", "fail", "--now", ""},
		{"--result", "fail", "--fails", "-1"},
		{"--result", "fail", "--fails", "1.5"},
		{"--result", "fail", "--fails", "x"},
		{"--result", "fail", "--oks", "-2"},
		{"--result", "fail", "--hint", "2"},
		{"--result", "fail", "--hint", "true"},
		{"--result", "fail", "--stopped", "2"},
		{"--result", "fail", "--stopped", "yes"},
		{"--result", "fail", "--grace-until", "-1"},
		{"--result", "fail", "--grace-until", "x"},
		{"--result", "fail", "--watch-restart", "-1"},
		{"--result", "fail", "--last-restart", "-1"},
		{"--result", "fail", "--restart-after", "-1"},
		{"--result", "fail", "--restart-after", "x"},
		{"--result", "fail", "--hint-after", "-1"},
		{"--result", "fail", "--cooldown", "-1"},
		{"--result", "fail", "--fallback-after", "-1"},
		{"--result", "fail", "--fallback-ttl", "-1"},
		{"--result", "fail", "--force-fb", "-1"},
		{"--result", "fail", "--force-fb", "x"},
		{"--result", "fail", "--last-ok-log", "-1"},
		{"--result", "fail", "--bogus", "1"},
		{"--result", "fail", "extra"},
		{"--result", "fail", "--now"},
		{"--result", "fail", "--state"},
		{"--now", "1000"},
	}
	for _, args := range bad {
		if _, err := parseDNSStateArgs(args); err == nil {
			t.Errorf("bad args %q accepted", args)
		}
	}
}

// ---------------- grace / 看门狗 <4s 忽略 ----------------

func TestDNSStateGraceAndWatchIgnore(t *testing.T) {
	// 状态里带非零计数/hint：忽略时必须原样保留，不能“顺手”改任何值。
	st := dnsState{State: dnsStateOK, Fails: 2, OKS: 5, Hint: 1, LastRestart: 100, LastOKLog: 10}

	// grace：now < grace_until → action=grace、ignore=1、全字段保持；即使 T 冻结/force_fb 过期也不生效。
	got := dnsFail(st, 1004, func(o *dnsStateOptions) {
		o.GraceUntil = 1005
		o.Stopped = true
		o.LastRestart = 999999
		o.ForceFB = 0
	})
	if got.Action != dnsActionGrace || !got.Ignore {
		t.Fatalf("grace: action=%q ignore=%v", got.Action, got.Ignore)
	}
	wantNoop := dnsStateDecision{
		Action: dnsActionGrace, Ignore: true, State: st.State, Fails: st.Fails, OKS: st.OKS,
		Hint: st.Hint, RestartKind: dnsRestartNone, LastRestart: st.LastRestart, LastOKLog: st.LastOKLog,
	}
	if got != wantNoop {
		t.Errorf("grace changed state/actions: got %+v, want %+v", got, wantNoop)
	}

	// grace 边界：now==grace_until 不忽略（旧 shell `-lt`）。
	got = dnsFail(st, 1005, func(o *dnsStateOptions) { o.GraceUntil = 1005 })
	if got.Action != dnsActionFail || got.Ignore || got.Fails != 3 || got.FirstFail {
		t.Errorf("grace boundary now==grace_until should count: %+v", got)
	}

	// 看门狗标记：now - watch_restart < 4 忽略。
	got = dnsFail(st, 1000, func(o *dnsStateOptions) { o.WatchRestart = 997 })
	if got.Action != dnsActionWatchRestart || !got.Ignore {
		t.Fatalf("watch 997/now 1000: action=%q ignore=%v", got.Action, got.Ignore)
	}
	wantWatch := wantNoop
	wantWatch.Action = dnsActionWatchRestart
	if got != wantWatch {
		t.Errorf("watch ignore changed state/actions: got %+v, want %+v", got, wantWatch)
	}

	// 边界：now - watch_restart == 4 → 不再忽略，开始计数。
	got = dnsFail(st, 1000, func(o *dnsStateOptions) { o.WatchRestart = 996 })
	if got.Action != dnsActionFail || got.Ignore || got.Fails != 3 {
		t.Errorf("watch boundary diff==4 should count: %+v", got)
	}

	// watch_restart 在未来：now - watch 为负，仍 <4 → 忽略（旧 shell 同样）。
	got = dnsFail(st, 1000, func(o *dnsStateOptions) { o.WatchRestart = 1001 })
	if got.Action != dnsActionWatchRestart || !got.Ignore {
		t.Errorf("future watch_restart should ignore: %+v", got)
	}

	// 旧边界 quirk：watch_restart 缺失(0) 且 now<4 → now-0<4 → 忽略；now=4 起才计数。
	clean := dnsState{State: dnsStateUnknown, Fails: 0, OKS: 0, Hint: 0}
	for _, now := range []int{0, 1, 3} {
		got = dnsFail(clean, now, nil)
		if got.Action != dnsActionWatchRestart || !got.Ignore || got.Fails != 0 || got.Hint != 0 {
			t.Errorf("watch_restart=0 now=%d: want watch ignore unchanged, got %+v", now, got)
		}
	}
	got = dnsFail(clean, 4, nil)
	if got.Action != dnsActionFail || got.Fails != 1 || got.Hint != 1 || !got.FirstFail {
		t.Errorf("watch_restart=0 now=4 should count first fail: %+v", got)
	}

	// 两个条件同时命中：旧 shell 先 grace 后看门狗 → action=grace。
	got = dnsFail(st, 1000, func(o *dnsStateOptions) {
		o.GraceUntil = 1001
		o.WatchRestart = 999
	})
	if got.Action != dnsActionGrace || !got.Ignore {
		t.Errorf("grace must win over watch ignore: %+v", got)
	}
}

// ---------------- 失败计数 / hint / 阈值边界 ----------------

func TestDNSStateFailureCountingAndHint(t *testing.T) {
	// unknown + 首败（默认 hint_after=1）→ fail/1/0、hint=1、首败、无重启/无 claim。
	st := dnsState{State: dnsStateUnknown}
	got := dnsFail(st, 1000, nil)
	if got.Action != dnsActionFail || got.Ignore || got.State != dnsStateFail || got.Fails != 1 || got.OKS != 0 ||
		got.Hint != 1 || !got.HintChanged || !got.FirstFail || got.Restart || got.RestartKind != dnsRestartNone ||
		got.NeedClaim || got.Fallback || got.ForceFB || got.ForceFBExp != 0 || got.LastRestart != 0 ||
		got.OKEvent || got.OKLog {
		t.Errorf("first fail defaults: %+v", got)
	}

	// 第二次失败：hint 已 1 不再变；fails=2 达 2-strike 且过冷却 → restart normal + need_claim。
	st = dnsState{State: dnsStateFail, Fails: 1, OKS: 5, Hint: 1, LastRestart: 0}
	got = dnsFail(st, 1002, nil)
	if got.State != dnsStateFail || got.Fails != 2 || got.OKS != 0 || got.Hint != 1 || got.HintChanged || got.FirstFail ||
		!got.Restart || got.RestartKind != dnsRestartNormal || !got.NeedClaim || got.Fallback || got.ForceFB ||
		got.LastRestart != 1002 {
		t.Errorf("second fail restart: %+v", got)
	}

	// 旧状态 ok / fail / unknown 都被置 fail；旧 OKS 非零被清 0。
	for _, state := range []string{dnsStateUnknown, dnsStateOK, dnsStateFail} {
		got = dnsFail(dnsState{State: state, Fails: 4, OKS: 7, Hint: 0, LastRestart: 995}, 1000, nil)
		if got.State != dnsStateFail || got.Fails != 5 || got.OKS != 0 || got.FirstFail {
			t.Errorf("state %q: got %+v", state, got)
		}
	}

	// hint_after=2：第 1 次不置 hint，第 2 次才置并 hint_changed。
	st = dnsState{State: dnsStateUnknown}
	got = dnsFail(st, 1000, func(o *dnsStateOptions) { o.HintAfter = 2 })
	if got.Fails != 1 || got.Hint != 0 || got.HintChanged {
		t.Errorf("hint_after=2 first fail: %+v", got)
	}
	got = dnsFail(dnsState{State: dnsStateFail, Fails: 1, Hint: 0}, 1001, func(o *dnsStateOptions) { o.HintAfter = 2 })
	if got.Fails != 2 || got.Hint != 1 || !got.HintChanged {
		t.Errorf("hint_after=2 second fail: %+v", got)
	}

	// hint_after=0：首次失败即 hint（-ge 0 为真，与旧 shell 一致）。
	got = dnsFail(dnsState{State: dnsStateUnknown}, 1000, func(o *dnsStateOptions) { o.HintAfter = 0 })
	if got.Hint != 1 || !got.HintChanged {
		t.Errorf("hint_after=0 first fail: %+v", got)
	}

	// 旧 HINT 已 1、FAILS=0：失败后保持 1，不重复发 hint_changed。
	got = dnsFail(dnsState{State: dnsStateOK, Fails: 0, Hint: 1, LastRestart: 999}, 1000, nil)
	if got.Fails != 1 || got.Hint != 1 || got.HintChanged || !got.FirstFail || got.Restart {
		t.Errorf("old hint=1 preserved: %+v", got)
	}

	// restart_after=1：首次失败即普通重启（过冷却）；restart_after=3：第 2 次仍不重启。
	got = dnsFail(dnsState{State: dnsStateUnknown}, 1000, func(o *dnsStateOptions) { o.RestartAfter = 1 })
	if !got.Restart || got.RestartKind != dnsRestartNormal || !got.NeedClaim {
		t.Errorf("restart_after=1 first fail: %+v", got)
	}
	got = dnsFail(dnsState{State: dnsStateFail, Fails: 1, Hint: 1}, 1002, func(o *dnsStateOptions) { o.RestartAfter = 3 })
	if got.Fails != 2 || got.Restart || got.NeedClaim {
		t.Errorf("restart_after=3 second fail: %+v", got)
	}

	// TTL=0：force_fb expiry=now；且此时首次失败（fallback_after=0）走 force_fb 而非 restart。
	got = dnsFail(dnsState{State: dnsStateUnknown}, 1000, func(o *dnsStateOptions) {
		o.FallbackAfter = 0
		o.FallbackTTL = 0
	})
	if got.Fails != 1 || !got.Fallback || !got.ForceFB || got.ForceFBExp != 1000 || !got.NeedClaim || got.Restart {
		t.Errorf("fallback_after=0/ttl=0 first fail: %+v", got)
	}
}

// ---------------- 冷却 / last_restart=0 / 边界 ----------------

func TestDNSStateRestartCooldownAndLastRestartZero(t *testing.T) {
	// fails 达 2-strike，冷却边界：now-last == 30 过；29 不过；last 在未来不过。
	base := dnsState{State: dnsStateFail, Fails: 1, Hint: 1}
	for _, tc := range []struct {
		name string
		now  int
		last int
		want bool
	}{
		{"diff==30 passes", 1000, 970, true},
		{"diff==29 blocked", 1000, 971, false},
		{"diff==0 blocked", 1000, 1000, false},
		{"future last blocked", 1000, 1001, false},
		{"diff huge passes", 1000, 0, true},
	} {
		st := base
		st.LastRestart = tc.last
		got := dnsFail(st, tc.now, nil)
		if got.Fails != 2 || got.Restart != tc.want || got.NeedClaim != tc.want || got.RestartKind != dnsRestartNone && got.RestartKind != dnsRestartNormal {
			t.Errorf("%s: restart=%v kind=%q needclaim=%v", tc.name, got.Restart, got.RestartKind, got.NeedClaim)
		}
		if tc.want && got.RestartKind != dnsRestartNormal {
			t.Errorf("%s: kind=%q want normal", tc.name, got.RestartKind)
		}
		if !tc.want && got.LastRestart != tc.last {
			t.Errorf("%s: blocked restart changed last_restart to %d", tc.name, got.LastRestart)
		}
		if tc.want && got.LastRestart != tc.now {
			t.Errorf("%s: restart should set last_restart=now=%d, got %d", tc.name, tc.now, got.LastRestart)
		}
	}

	// last_restart=0（启动默认）边界：now=29/cooldown=30 不重启；now=30 重启。
	got := dnsFail(dnsState{State: dnsStateFail, Fails: 1, Hint: 1}, 29, nil)
	if got.Fails != 2 || got.Restart || got.NeedClaim {
		t.Errorf("last_restart=0 now=29 cooldown=30 should block: %+v", got)
	}
	got = dnsFail(dnsState{State: dnsStateFail, Fails: 1, Hint: 1}, 30, nil)
	if got.Fails != 2 || !got.Restart || got.RestartKind != dnsRestartNormal || !got.NeedClaim || got.LastRestart != 30 {
		t.Errorf("last_restart=0 now=30 cooldown=30 should restart: %+v", got)
	}

	// cooldown=0：last==now 也视为过冷却（-ge 0）。
	got = dnsFail(dnsState{State: dnsStateFail, Fails: 1, Hint: 1, LastRestart: 1000}, 1000, func(o *dnsStateOptions) { o.Cooldown = 0 })
	if !got.Restart || got.LastRestart != 1000 {
		t.Errorf("cooldown=0 should allow restart at last==now: %+v", got)
	}

	// 非 T、fails 未达 restart_after 时即便过冷却也不重启（2-strike）。
	got = dnsFail(dnsState{State: dnsStateOK, Fails: 0, Hint: 1, LastRestart: 0}, 1000, nil)
	if got.Fails != 1 || got.Restart || got.NeedClaim || got.RestartKind != dnsRestartNone || got.LastRestart != 0 {
		t.Errorf("first fail must not restart: %+v", got)
	}
}

// ---------------- T/t 冻结立即（绕过 2-strike 与冷却），且不走 force_fb ----------------

func TestDNSStateTStoppedImmediate(t *testing.T) {
	// T + 首败：last_restart 在未来（冷却必然不过）仍立即重启 stopped；首败 hint/context 语义保留。
	st := dnsState{State: dnsStateOK, Fails: 0, OKS: 4, Hint: 0, LastRestart: 999999}
	got := dnsFail(st, 1000, func(o *dnsStateOptions) { o.Stopped = true })
	if got.Action != dnsActionFail || got.State != dnsStateFail || got.Fails != 1 || got.OKS != 0 ||
		got.Hint != 1 || !got.HintChanged || !got.FirstFail || !got.Restart ||
		got.RestartKind != dnsRestartStopped || !got.NeedClaim || got.Fallback || got.ForceFB ||
		got.ForceFBExp != 0 || got.LastRestart != 1000 {
		t.Errorf("T first fail: %+v", got)
	}

	// T + fails=2（从 1 起）：仍立即 stopped；fails<fallback_after → 无 fallback。
	st = dnsState{State: dnsStateFail, Fails: 1, Hint: 1, LastRestart: 999}
	got = dnsFail(st, 1000, func(o *dnsStateOptions) { o.Stopped = true })
	if got.Fails != 2 || !got.Restart || got.RestartKind != dnsRestartStopped || !got.NeedClaim ||
		got.Fallback || got.ForceFB || got.LastRestart != 1000 {
		t.Errorf("T second fail: %+v", got)
	}

	// T + fails=3（达 fallback_after）：旧 shell `_stopped != 1` 门禁 → 不写 force_fb、不 fallback。
	st = dnsState{State: dnsStateFail, Fails: 2, Hint: 1, LastRestart: 999}
	got = dnsFail(st, 1000, func(o *dnsStateOptions) {
		o.Stopped = true
		o.ForceFB = 0
	})
	if got.Fails != 3 || !got.Restart || got.RestartKind != dnsRestartStopped || got.Fallback || got.ForceFB ||
		got.ForceFBExp != 0 || got.LastRestart != 1000 {
		t.Errorf("T at fallback threshold must not force_fb: %+v", got)
	}

	// 同一状态但非 T、冷却内：不重启，但 fallback 分支仍生效（force_fb 过期 → 写）。
	st = dnsState{State: dnsStateFail, Fails: 2, Hint: 1, LastRestart: 990}
	got = dnsFail(st, 1000, nil)
	if got.Fails != 3 || got.Restart || got.RestartKind != dnsRestartNone || !got.Fallback || !got.ForceFB ||
		!got.NeedClaim || got.ForceFBExp != 1120 || got.LastRestart != 1000 {
		t.Errorf("non-T cooldown-blocked fallback-only: %+v", got)
	}
}

// ---------------- force_fb 条件 / expiry / 仅 force_fb 也需 claim ----------------

func TestDNSStateForceFBExpiry(t *testing.T) {
	// 基础：fails 2→3，过冷却，默认 TTL=120。
	base := dnsState{State: dnsStateFail, Fails: 2, Hint: 1, LastRestart: 900}
	for _, tc := range []struct {
		name    string
		ff      int
		wantFF  bool
		wantExp int
	}{
		{"missing normalized 0", 0, true, 1120},
		{"expired 999", 999, true, 1120},
		{"equal now=1000", 1000, true, 1120},
		{"future 1001 unexpired", 1001, false, 0},
		{"future 2000 unexpired", 2000, false, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := dnsFail(base, 1000, func(o *dnsStateOptions) { o.ForceFB = tc.ff })
			if got.Fails != 3 || !got.Restart || got.RestartKind != dnsRestartNormal || !got.NeedClaim {
				t.Errorf("restart part wrong: %+v", got)
			}
			if !got.Fallback {
				t.Errorf("Fallback eligibility should be true: %+v", got)
			}
			if got.ForceFB != tc.wantFF || got.ForceFBExp != tc.wantExp {
				t.Errorf("force_fb=%v exp=%d, want %v/%d", got.ForceFB, got.ForceFBExp, tc.wantFF, tc.wantExp)
			}
			if got.LastRestart != 1000 {
				t.Errorf("last_restart=%d want 1000", got.LastRestart)
			}
		})
	}

	// force_fb 未过期 + 冷却未过：不重启、不 claim、不写（need_claim=0）。
	got := dnsFail(dnsState{State: dnsStateFail, Fails: 2, Hint: 1, LastRestart: 990}, 1000, func(o *dnsStateOptions) {
		o.ForceFB = 1001
	})
	if got.Fails != 3 || got.Restart || got.NeedClaim || got.ForceFB || got.ForceFBExp != 0 || !got.Fallback || got.LastRestart != 990 {
		t.Errorf("unexpired force_fb + cooldown: %+v", got)
	}

	// 仅 force_fb（fails>=3、冷却未过、force_fb 过期）：restart=false 但 need_claim=true，
	// 写成功后 shell 单独置 pending+LAST（旧 shell 的 fallback block）。
	got = dnsFail(dnsState{State: dnsStateFail, Fails: 2, Hint: 1, LastRestart: 990}, 1000, func(o *dnsStateOptions) {
		o.ForceFB = 999
	})
	if got.Fails != 3 || got.Restart || got.RestartKind != dnsRestartNone || !got.NeedClaim || !got.Fallback ||
		!got.ForceFB || got.ForceFBExp != 1120 || got.LastRestart != 1000 {
		t.Errorf("force_fb-only claim: %+v", got)
	}

	// fallback_after=4：fails=3 不触发 fallback（即使 force_fb 过期、过冷却）。
	got = dnsFail(base, 1000, func(o *dnsStateOptions) {
		o.FallbackAfter = 4
		o.ForceFB = 0
	})
	if !got.Restart || got.Fallback || got.ForceFB || got.ForceFBExp != 0 || !got.NeedClaim || got.LastRestart != 1000 {
		t.Errorf("fallback_after=4 should not fallback: %+v", got)
	}

	// fallback_after=2：fails=2（从 1 起）就触发 force_fb；restart_after 默认 2 且过冷却 → 同时 restart+forcefb。
	got = dnsFail(dnsState{State: dnsStateFail, Fails: 1, Hint: 1, LastRestart: 900}, 1000, func(o *dnsStateOptions) {
		o.FallbackAfter = 2
		o.ForceFB = 0
		o.FallbackTTL = 60
	})
	if got.Fails != 2 || !got.Restart || !got.Fallback || !got.ForceFB || got.ForceFBExp != 1060 || !got.NeedClaim {
		t.Errorf("fallback_after=2: %+v", got)
	}

	// 自定义 TTL。
	got = dnsFail(base, 1000, func(o *dnsStateOptions) {
		o.ForceFB = 0
		o.FallbackTTL = 60
	})
	if !got.ForceFB || got.ForceFBExp != 1060 {
		t.Errorf("ttl=60 exp=%d want 1060", got.ForceFBExp)
	}
}

// ---------------- 成功重置 / ok 事件 / 60s 日志 ----------------

func TestDNSStateSucceededReset(t *testing.T) {
	// 有失败/HINT：state→ok、fails→0、hint→0、ok_event；OKS 与 LAST_DNS_RESTART 保持旧值。
	st := dnsState{State: dnsStateFail, Fails: 2, OKS: 4, Hint: 1, LastRestart: 950, LastOKLog: 900}
	got := dnsOK(st, 959, nil)
	if got.Action != dnsActionOK || got.Ignore || got.State != dnsStateOK || got.Fails != 0 || got.OKS != 4 ||
		got.Hint != 0 || got.HintChanged || got.FirstFail || got.Restart || got.RestartKind != dnsRestartNone ||
		got.NeedClaim || got.Fallback || got.ForceFB || got.ForceFBExp != 0 || got.LastRestart != 950 ||
		!got.OKEvent || got.OKLog || got.LastOKLog != 900 {
		t.Errorf("succeed after fails (59s): %+v", got)
	}

	// now-last_ok_log==60 → ok_log=1 且 LAST_DNS_OK_LOG=now。
	got = dnsOK(dnsState{State: dnsStateFail, Fails: 2, Hint: 1, LastOKLog: 900}, 960, nil)
	if !got.OKLog || got.LastOKLog != 960 {
		t.Errorf("ok_log boundary diff==60: %+v", got)
	}
	// diff==59 → 不记日志、LAST_DNS_OK_LOG 保持。
	got = dnsOK(dnsState{State: dnsStateFail, Fails: 2, Hint: 1, LastOKLog: 900}, 959, nil)
	if got.OKLog || got.LastOKLog != 900 {
		t.Errorf("ok_log boundary diff==59: %+v", got)
	}
	// last_ok_log=0 & now=0：diff 0<60 → 不记（旧 shell `-ge 60` 为假）。
	got = dnsOK(dnsState{State: dnsStateUnknown}, 0, nil)
	if got.OKLog || got.LastOKLog != 0 || got.OKEvent {
		t.Errorf("now=0 last_ok_log=0: %+v", got)
	}
	// 未来 last_ok_log → 负差 <60 → 不记。
	got = dnsOK(dnsState{State: dnsStateOK, LastOKLog: 1000}, 100, nil)
	if got.OKLog || got.LastOKLog != 1000 {
		t.Errorf("future last_ok_log: %+v", got)
	}

	// 无旧失败/hint：不发 dns_probe_ok；状态 unknown→ok；OKS 保持。
	got = dnsOK(dnsState{State: dnsStateUnknown, Fails: 0, OKS: 3, Hint: 0, LastOKLog: 990}, 1000, nil)
	if got.State != dnsStateOK || got.Fails != 0 || got.OKS != 3 || got.Hint != 0 || got.OKEvent || got.OKLog || got.LastOKLog != 990 {
		t.Errorf("clean success: %+v", got)
	}

	// 旧 fails=0 但 hint=1 → 仍发 ok 事件并清 hint（旧条件 `FAILS>0 || HINT=1`）。
	got = dnsOK(dnsState{State: dnsStateOK, Fails: 0, OKS: 1, Hint: 1, LastOKLog: 1000}, 1000, nil)
	if !got.OKEvent || got.Hint != 0 || got.HintChanged {
		t.Errorf("hint=1 fails=0 success: %+v", got)
	}

	// 旧 fails>0 但 hint=0 → 仍发 ok 事件。
	got = dnsOK(dnsState{State: dnsStateFail, Fails: 1, Hint: 0, LastOKLog: 1000}, 1000, nil)
	if !got.OKEvent || got.Fails != 0 {
		t.Errorf("fails=1 hint=0 success: %+v", got)
	}

	// 成功不受 grace/watch/stopped 影响（旧 dns_probe_succeeded 不检查这些）。
	got = dnsOK(dnsState{State: dnsStateFail, Fails: 3, Hint: 1, LastRestart: 900, LastOKLog: 1000}, 1000, func(o *dnsStateOptions) {
		o.GraceUntil = 2000
		o.WatchRestart = 999
		o.Stopped = true
		o.ForceFB = 0
	})
	if got.Action != dnsActionOK || got.Ignore || got.State != dnsStateOK || got.Fails != 0 || got.Hint != 0 ||
		got.Restart || got.Fallback || got.ForceFB || got.NeedClaim || got.LastRestart != 900 {
		t.Errorf("success must ignore grace/watch/stopped: %+v", got)
	}
}

// ---------------- 抖动/恢复序列（逐拍应用决策） ----------------

func TestDNSStateFlappingRecoverySequence(t *testing.T) {
	type step struct {
		ok             bool
		now            int
		wantFails      int
		wantHint       int
		wantLast       int
		wantFirst      bool
		wantHintChange bool
		wantRestart    string
		wantFF         bool
		wantOKEvent    bool
		wantOKLog      bool
	}
	steps := []step{
		{false, 1000, 1, 1, 0, true, true, "none", false, false, false},        // fail1：hint，无重启
		{false, 1002, 2, 1, 1002, false, false, "normal", false, false, false}, // fail2：2-strike → 重启（fails<3 无 ff）
		{true, 1004, 0, 0, 1002, false, false, "none", false, true, true},      // ok：恢复；ok 日志（1004-0>=60）
		{false, 1006, 1, 1, 1002, true, true, "none", false, false, false},     // fail1：冷却内不重启
		{true, 1008, 0, 0, 1002, false, false, "none", false, true, false},     // ok：恢复事件，日志未到 60s
		{false, 1010, 1, 1, 1002, true, true, "none", false, false, false},     // fail1
		{false, 1012, 2, 1, 1002, false, false, "none", false, false, false},   // fail2：冷却 10s<30 → 仍不重启
		{false, 1032, 3, 1, 1032, false, false, "normal", true, false, false},  // fail3：冷却到期 → 重启 + force_fb
		{false, 1034, 4, 1, 1032, false, false, "none", false, false, false},   // fail4：冷却内 + force_fb 未过期 → 不写/不重启
		{false, 1062, 5, 1, 1062, false, false, "normal", false, false, false}, // fail5：冷却到期 → 重启；force_fb 仍有效
		{true, 1064, 0, 0, 1062, false, false, "none", false, true, true},      // ok：恢复；1064-1004>=60 → ok 日志
		{false, 1066, 1, 1, 1062, true, true, "none", false, false, false},     // fail1：新周期
		{true, 1068, 0, 0, 1062, false, false, "none", false, true, false},     // ok：恢复
	}
	st := dnsState{State: dnsStateUnknown}
	forceFB := 0
	lastOKLog := 0
	for i, s := range steps {
		st.LastOKLog = lastOKLog
		o := dnsFailOpts(st, s.now, nil)
		o.ForceFB = forceFB
		var got dnsStateDecision
		if s.ok {
			o.Result = dnsResultOK
			got = decideDNSState(st, o)
		} else {
			got = decideDNSState(st, o)
		}
		if got.Fails != s.wantFails || got.Hint != s.wantHint || got.LastRestart != s.wantLast ||
			got.FirstFail != s.wantFirst || got.HintChanged != s.wantHintChange ||
			got.RestartKind != s.wantRestart || got.ForceFB != s.wantFF ||
			got.OKEvent != s.wantOKEvent || got.OKLog != s.wantOKLog {
			t.Fatalf("step %d (%+v): got %+v", i+1, s, got)
		}
		if s.ok {
			if got.Action != dnsActionOK || got.State != dnsStateOK {
				t.Fatalf("step %d ok: action/state %+v", i+1, got)
			}
		} else if got.Action != dnsActionFail || got.State != dnsStateFail {
			t.Fatalf("step %d fail: action/state %+v", i+1, got)
		}
		// 应用新状态（模拟 shell 落值）。
		st = dnsState{
			State: got.State, Fails: got.Fails, OKS: got.OKS, Hint: got.Hint,
			LastRestart: got.LastRestart, LastOKLog: got.LastOKLog,
		}
		if got.ForceFB {
			// shell 写文件成功后文件内容 = exp；下一步开始时 force_fb 仍生效（在此简化：文件值）。
			forceFB = got.ForceFBExp
		}
		lastOKLog = got.LastOKLog
	}
}

// ---------------- 与旧 shell 穷举差分 ----------------

func TestDNSStateMatchesOldShellSemantics(t *testing.T) {
	now := 1000
	states := []string{dnsStateUnknown, dnsStateOK, dnsStateFail}
	failsVals := []int{0, 1, 2, 3, 4}
	oksVals := []int{0, 1, 2}
	hintVals := []int{0, 1}
	stoppedVals := []bool{false, true}
	graceVals := []int{0, now - 1, now, now + 1}
	watchVals := []int{0, now - 4, now - 3, now, now + 5}
	lastVals := []int{0, now - 30, now - 29, now, now + 30}
	ffVals := []int{0, now - 1, now, now + 1}
	thresholds := []struct {
		restartAfter, hintAfter, cooldown, fallbackAfter, ttl int
	}{
		{2, 1, 30, 3, 120}, // 默认
		{1, 1, 30, 3, 120}, // restart_after=1
		{3, 2, 30, 4, 120}, // 更宽阈值
		{0, 0, 0, 0, 120},  // 全部 0（不夹紧）
		{2, 2, 10, 2, 60},  // hint_after=2 / fallback_after=2 / TTL=60
		{2, 1, 0, 3, 120},  // cooldown=0
		{2, 1, 30, 5, 120}, // fallback_after=5
		{4, 1, 30, 2, 0},   // restart_after=4 / TTL=0
	}
	count := 0
	for _, state := range states {
		for _, fails := range failsVals {
			for _, oks := range oksVals {
				for _, hint := range hintVals {
					for _, stopped := range stoppedVals {
						for _, last := range lastVals {
							st := dnsState{State: state, Fails: fails, OKS: oks, Hint: hint, LastRestart: last, LastOKLog: 0}
							for _, grace := range graceVals {
								for _, watch := range watchVals {
									for _, ff := range ffVals {
										for _, th := range thresholds {
											in := dnsFailOpts(st, now, nil)
											in.GraceUntil = grace
											in.WatchRestart = watch
											in.Stopped = stopped
											in.ForceFB = ff
											in.RestartAfter = th.restartAfter
											in.HintAfter = th.hintAfter
											in.Cooldown = th.cooldown
											in.FallbackAfter = th.fallbackAfter
											in.FallbackTTL = th.ttl
											got := decideDNSState(st, in)
											want := oldShellDNSFailRef(st, in)
											count++
											if got != want {
												t.Fatalf("failure mismatch at st=%+v in=%+v\n got=%+v\nwant=%+v", st, in, got, want)
											}
										}
									}
								}
							}
						}
					}
				}
			}
		}
	}
	if count < 500000 {
		t.Errorf("failure matrix too small: %d", count)
	}

	// 成功路径穷举：state × fails × oks × hint × last_ok_log × grace/watch/stopped（验证成功忽略这些）。
	lastOKVals := []int{0, now - 61, now - 60, now - 59, now, now + 10}
	okCount := 0
	for _, state := range states {
		for _, fails := range failsVals {
			for _, oks := range oksVals {
				for _, hint := range hintVals {
					for _, lastOK := range lastOKVals {
						for _, grace := range []int{0, now + 100, now - 1} {
							for _, watch := range []int{0, now - 3, now + 50} {
								for _, stopped := range stoppedVals {
									st := dnsState{State: state, Fails: fails, OKS: oks, Hint: hint, LastRestart: 777, LastOKLog: lastOK}
									in := dnsOKOpts(st, now, nil)
									in.GraceUntil = grace
									in.WatchRestart = watch
									in.Stopped = stopped
									in.ForceFB = 0
									got := decideDNSState(st, in)
									want := oldShellDNSOKRef(st, in)
									okCount++
									if got != want {
										t.Fatalf("success mismatch at st=%+v in=%+v\n got=%+v\nwant=%+v", st, in, got, want)
									}
								}
							}
						}
					}
				}
			}
		}
	}
	if okCount < 5000 {
		t.Errorf("success matrix too small: %d", okCount)
	}
	t.Logf("differential compared failure=%d success=%d", count, okCount)
}

// ---------------- 独立不变量 ----------------

func TestDNSStateInvariants(t *testing.T) {
	now := 2000
	states := []string{dnsStateUnknown, dnsStateOK, dnsStateFail}
	thresholds := []struct {
		restartAfter, hintAfter, cooldown, fallbackAfter, ttl int
	}{
		{2, 1, 30, 3, 120}, {1, 1, 30, 3, 120}, {3, 2, 30, 4, 120}, {0, 0, 0, 0, 0},
	}
	failsVals := []int{0, 1, 2, 3, 5}
	hintVals := []int{0, 1}
	stoppedVals := []bool{false, true}
	graceVals := []int{0, now, now + 1}
	watchVals := []int{0, now - 4, now - 3}
	lastVals := []int{0, now - 30, now - 29, now + 10}
	ffVals := []int{0, now, now + 1}

	for _, state := range states {
		for _, fails := range failsVals {
			for _, hint := range hintVals {
				for _, stopped := range stoppedVals {
					for _, last := range lastVals {
						st := dnsState{State: state, Fails: fails, OKS: 3, Hint: hint, LastRestart: last, LastOKLog: 5}
						for _, grace := range graceVals {
							for _, watch := range watchVals {
								for _, ff := range ffVals {
									for _, th := range thresholds {
										in := dnsFailOpts(st, now, nil)
										in.GraceUntil = grace
										in.WatchRestart = watch
										in.Stopped = stopped
										in.ForceFB = ff
										in.RestartAfter = th.restartAfter
										in.HintAfter = th.hintAfter
										in.Cooldown = th.cooldown
										in.FallbackAfter = th.fallbackAfter
										in.FallbackTTL = th.ttl
										d := decideDNSState(st, in)

										if d.Ignore {
											if d.Action != dnsActionGrace && d.Action != dnsActionWatchRestart {
												t.Fatalf("ignore with bad action: %+v", d)
											}
											if d.State != st.State || d.Fails != st.Fails || d.OKS != st.OKS || d.Hint != st.Hint ||
												d.LastRestart != st.LastRestart || d.LastOKLog != st.LastOKLog ||
												d.FirstFail || d.HintChanged || d.Restart || d.NeedClaim || d.Fallback || d.ForceFB ||
												d.ForceFBExp != 0 || d.OKEvent || d.OKLog || d.RestartKind != dnsRestartNone {
												t.Fatalf("ignore mutated state: st=%+v in=%+v d=%+v", st, in, d)
											}
											continue
										}
										if d.Action != dnsActionFail || d.Ignore {
											t.Fatalf("failure action wrong: %+v", d)
										}
										if d.State != dnsStateFail || d.Fails != st.Fails+1 || d.OKS != 0 {
											t.Fatalf("count wrong: st=%+v d=%+v", st, d)
										}
										if d.FirstFail != (d.Fails == 1) {
											t.Fatalf("first_fail mismatch: %+v", d)
										}
										if d.Hint < st.Hint || d.Hint > 1 {
											t.Fatalf("hint regressed/out of range: st=%+v d=%+v", st, d)
										}
										if d.HintChanged {
											if st.Hint != 0 || d.Hint != 1 || d.Fails < th.hintAfter {
												t.Fatalf("hint_changed without 0→1: st=%+v in=%+v d=%+v", st, in, d)
											}
										}
										if st.Hint == 1 && (d.Hint != 1 || d.HintChanged) {
											t.Fatalf("old hint=1 must stay without change event: st=%+v d=%+v", st, d)
										}
										if d.NeedClaim != (d.Restart || d.ForceFB) {
											t.Fatalf("need_claim != restart||force_fb: %+v", d)
										}
										if d.ForceFB {
											if !d.Fallback || !d.NeedClaim || stopped || d.ForceFBExp != now+th.ttl || d.LastRestart != now {
												t.Fatalf("force_fb invariants: in=%+v d=%+v", in, d)
											}
										} else if d.ForceFBExp != 0 {
											t.Fatalf("force_fb_exp nonzero without force_fb: %+v", d)
										}
										if d.Fallback != (d.Fails >= th.fallbackAfter && !stopped) {
											t.Fatalf("fallback eligibility mismatch: in=%+v d=%+v", in, d)
										}
										if d.Restart != (stopped || (d.Fails >= th.restartAfter && now-last >= th.cooldown)) {
											t.Fatalf("restart condition mismatch: in=%+v d=%+v", in, d)
										}
										if d.Restart {
											if d.RestartKind == dnsRestartStopped && !stopped {
												t.Fatalf("stopped kind without stopped: %+v", d)
											}
											if d.RestartKind == dnsRestartNormal && stopped {
												t.Fatalf("normal kind with stopped: %+v", d)
											}
											if !d.NeedClaim || d.LastRestart != now {
												t.Fatalf("restart must need claim and set last=now: %+v", d)
											}
										} else if d.RestartKind != dnsRestartNone {
											t.Fatalf("restart kind without restart: %+v", d)
										}
										if stopped && (!d.Restart || d.RestartKind != dnsRestartStopped || d.Fallback || d.ForceFB) {
											t.Fatalf("stopped invariants: %+v", d)
										}
										if d.LastRestart != st.LastRestart && d.LastRestart != now {
											t.Fatalf("last_restart unexpected: st=%+v d=%+v", st, d)
										}
										if d.LastRestart != st.LastRestart && !d.Restart && !d.ForceFB {
											t.Fatalf("last_restart changed without restart/force_fb: st=%+v d=%+v", st, d)
										}
										if d.OKEvent || d.OKLog || d.LastOKLog != st.LastOKLog {
											t.Fatalf("failure touched ok fields: st=%+v d=%+v", st, d)
										}
									}
								}
							}
						}
					}
				}
			}
		}
	}

	// 成功路径不变量。
	for _, state := range states {
		for _, fails := range failsVals {
			for _, oks := range []int{0, 2} {
				for _, hint := range hintVals {
					for _, lastOK := range []int{0, now - 61, now - 60, now - 59, now + 1} {
						st := dnsState{State: state, Fails: fails, OKS: oks, Hint: hint, LastRestart: 4321, LastOKLog: lastOK}
						in := dnsOKOpts(st, now, nil)
						d := decideDNSState(st, in)
						if d.Action != dnsActionOK || d.Ignore || d.State != dnsStateOK || d.Fails != 0 ||
							d.Hint != 0 || d.HintChanged || d.FirstFail || d.Restart || d.RestartKind != dnsRestartNone ||
							d.NeedClaim || d.Fallback || d.ForceFB || d.ForceFBExp != 0 || d.LastRestart != 4321 ||
							d.OKS != oks {
							t.Fatalf("success invariants: st=%+v d=%+v", st, d)
						}
						if d.OKEvent != (fails > 0 || hint == 1) {
							t.Fatalf("ok_event mismatch: st=%+v d=%+v", st, d)
						}
						wantLog := now-lastOK >= 60
						wantLastOK := lastOK
						if wantLog {
							wantLastOK = now
						}
						if d.OKLog != wantLog || d.LastOKLog != wantLastOK {
							t.Fatalf("ok_log mismatch: st=%+v d=%+v", st, d)
						}
					}
				}
			}
		}
	}
}

// ---------------- CLI（stdout 精确 KV / 退出码 / 坏参） ----------------

func TestRunDNSStateCLI(t *testing.T) {
	const failFirst = "action=fail\nignore=0\nnew_state=fail\nnew_fails=1\nnew_oks=0\nhint=1\n" +
		"hint_changed=1\nfirst_fail=1\nrestart=0\nrestart_kind=none\nneed_claim=0\n" +
		"fallback=0\nforce_fb=0\nforce_fb_exp=0\nnew_last_restart=0\nlast_ok_log=0\nok_event=0\nok_log=0\n"

	cases := []struct {
		name string
		args []string
		want string
	}{
		{"first fail defaults", []string{"--result", "fail", "--now", "1000"}, failFirst},
		{"first fail --flag=value", []string{"--result=fail", "--now=1000"}, failFirst},
		{"first fail hint_after=2 → no hint", []string{"--result", "fail", "--now", "1000", "--hint-after", "2"},
			"action=fail\nignore=0\nnew_state=fail\nnew_fails=1\nnew_oks=0\nhint=0\n" +
				"hint_changed=0\nfirst_fail=1\nrestart=0\nrestart_kind=none\nneed_claim=0\n" +
				"fallback=0\nforce_fb=0\nforce_fb_exp=0\nnew_last_restart=0\nlast_ok_log=0\nok_event=0\nok_log=0\n"},
		{"second fail restart normal", []string{"--result", "fail", "--now", "1002", "--state", "fail", "--fails", "1", "--oks", "5", "--hint", "1"},
			"action=fail\nignore=0\nnew_state=fail\nnew_fails=2\nnew_oks=0\nhint=1\n" +
				"hint_changed=0\nfirst_fail=0\nrestart=1\nrestart_kind=normal\nneed_claim=1\n" +
				"fallback=0\nforce_fb=0\nforce_fb_exp=0\nnew_last_restart=1002\nlast_ok_log=0\nok_event=0\nok_log=0\n"},
		{"third fail restart + force_fb", []string{"--result", "fail", "--now", "1200", "--state", "fail", "--fails", "2", "--hint", "1", "--last-restart", "1002"},
			"action=fail\nignore=0\nnew_state=fail\nnew_fails=3\nnew_oks=0\nhint=1\n" +
				"hint_changed=0\nfirst_fail=0\nrestart=1\nrestart_kind=normal\nneed_claim=1\n" +
				"fallback=1\nforce_fb=1\nforce_fb_exp=1320\nnew_last_restart=1200\nlast_ok_log=0\nok_event=0\nok_log=0\n"},
		{"force_fb only when cooldown blocks restart", []string{"--result", "fail", "--now", "1000", "--state", "fail", "--fails", "2", "--hint", "1", "--last-restart", "990", "--force-fb", "900"},
			"action=fail\nignore=0\nnew_state=fail\nnew_fails=3\nnew_oks=0\nhint=1\n" +
				"hint_changed=0\nfirst_fail=0\nrestart=0\nrestart_kind=none\nneed_claim=1\n" +
				"fallback=1\nforce_fb=1\nforce_fb_exp=1120\nnew_last_restart=1000\nlast_ok_log=0\nok_event=0\nok_log=0\n"},
		{"force_fb unexpired → no write", []string{"--result", "fail", "--now", "1000", "--state", "fail", "--fails", "2", "--hint", "1", "--last-restart", "900", "--force-fb", "2000"},
			"action=fail\nignore=0\nnew_state=fail\nnew_fails=3\nnew_oks=0\nhint=1\n" +
				"hint_changed=0\nfirst_fail=0\nrestart=1\nrestart_kind=normal\nneed_claim=1\n" +
				"fallback=1\nforce_fb=0\nforce_fb_exp=0\nnew_last_restart=1000\nlast_ok_log=0\nok_event=0\nok_log=0\n"},
		{"T stopped immediate", []string{"--result", "fail", "--now", "1000", "--stopped", "1", "--last-restart", "999999"},
			"action=fail\nignore=0\nnew_state=fail\nnew_fails=1\nnew_oks=0\nhint=1\n" +
				"hint_changed=1\nfirst_fail=1\nrestart=1\nrestart_kind=stopped\nneed_claim=1\n" +
				"fallback=0\nforce_fb=0\nforce_fb_exp=0\nnew_last_restart=1000\nlast_ok_log=0\nok_event=0\nok_log=0\n"},
		{"grace ignore", []string{"--result", "fail", "--now", "1000", "--state", "ok", "--fails", "2", "--oks", "1", "--hint", "1", "--grace-until", "1001", "--last-restart", "900"},
			"action=grace\nignore=1\nnew_state=ok\nnew_fails=2\nnew_oks=1\nhint=1\n" +
				"hint_changed=0\nfirst_fail=0\nrestart=0\nrestart_kind=none\nneed_claim=0\n" +
				"fallback=0\nforce_fb=0\nforce_fb_exp=0\nnew_last_restart=900\nlast_ok_log=0\nok_event=0\nok_log=0\n"},
		{"watch restart ignore", []string{"--result", "fail", "--now", "1000", "--state", "ok", "--watch-restart", "997"},
			"action=watch_restart\nignore=1\nnew_state=ok\nnew_fails=0\nnew_oks=0\nhint=0\n" +
				"hint_changed=0\nfirst_fail=0\nrestart=0\nrestart_kind=none\nneed_claim=0\n" +
				"fallback=0\nforce_fb=0\nforce_fb_exp=0\nnew_last_restart=0\nlast_ok_log=0\nok_event=0\nok_log=0\n"},
		{"ok reset + ok event + 60s log", []string{"--result", "ok", "--now", "1004", "--state", "fail", "--fails", "2", "--oks", "4", "--hint", "1", "--last-restart", "900", "--last-ok-log", "900"},
			"action=ok\nignore=0\nnew_state=ok\nnew_fails=0\nnew_oks=4\nhint=0\n" +
				"hint_changed=0\nfirst_fail=0\nrestart=0\nrestart_kind=none\nneed_claim=0\n" +
				"fallback=0\nforce_fb=0\nforce_fb_exp=0\nnew_last_restart=900\nlast_ok_log=1004\nok_event=1\nok_log=1\n"},
		{"ok clean no event/log", []string{"--result", "ok", "--now", "100", "--state", "ok", "--last-ok-log", "50"},
			"action=ok\nignore=0\nnew_state=ok\nnew_fails=0\nnew_oks=0\nhint=0\n" +
				"hint_changed=0\nfirst_fail=0\nrestart=0\nrestart_kind=none\nneed_claim=0\n" +
				"fallback=0\nforce_fb=0\nforce_fb_exp=0\nnew_last_restart=0\nlast_ok_log=50\nok_event=0\nok_log=0\n"},
	}
	for _, c := range cases {
		var rc int
		out := captureProbeStdout(t, func() { rc = runDNSStateCLI(c.args) })
		if rc != 0 {
			t.Errorf("%s: rc=%d, want 0", c.name, rc)
		}
		if out != c.want {
			t.Errorf("%s: stdout mismatch\n got=%q\nwant=%q", c.name, out, c.want)
		}
		// 固定 18 行 / key 唯一。
		if n := strings.Count(out, "\n"); n != 18 || strings.Count(out, "=") != 18 {
			t.Errorf("%s: want 18 KV lines, got lines=%d equals=%d", c.name, n, strings.Count(out, "="))
		}
	}

	// 自定义阈值：--restart-after 3 / --fallback-after 2 / --fallback-ttl 60。
	{
		args := []string{"--result", "fail", "--now", "1000", "--state", "fail", "--fails", "1", "--hint", "1",
			"--restart-after", "3", "--fallback-after", "2", "--fallback-ttl", "60"}
		want := "action=fail\nignore=0\nnew_state=fail\nnew_fails=2\nnew_oks=0\nhint=1\n" +
			"hint_changed=0\nfirst_fail=0\nrestart=0\nrestart_kind=none\nneed_claim=1\n" +
			"fallback=1\nforce_fb=1\nforce_fb_exp=1060\nnew_last_restart=1000\nlast_ok_log=0\nok_event=0\nok_log=0\n"
		var rc int
		out := captureProbeStdout(t, func() { rc = runDNSStateCLI(args) })
		if rc != 0 || out != want {
			t.Errorf("custom thresholds: rc=%d\n got=%q\nwant=%q", rc, out, want)
		}
	}

	// 参数/数值非法 → exit 2 且无 stdout（shell 据此回落旧 shell 状态机）。
	bad := [][]string{
		{},
		{"--result"},
		{"--result", "nope"},
		{"--result", "fail", "--now", "-1"},
		{"--result", "fail", "--fails", "-1"},
		{"--result", "fail", "--state", "route-only"},
		{"--result", "fail", "--state", "UP"},
		{"--result", "fail", "--hint", "2"},
		{"--result", "fail", "--stopped", "2"},
		{"--result", "fail", "--fallback-after", "x"},
		{"--result", "fail", "--bogus"},
		{"--result", "fail", "extra"},
		{"--now", "1000"},
		{"--result", "fail", "--now"},
		{"--result", "fail", "--force-fb", "-1"},
	}
	for _, args := range bad {
		var rc int
		out := captureProbeStdout(t, func() { rc = runDNSStateCLI(args) })
		if rc != 2 || out != "" {
			t.Errorf("bad args %q: rc=%d stdout=%q; want rc=2 stdout empty", args, rc, out)
		}
	}
}
