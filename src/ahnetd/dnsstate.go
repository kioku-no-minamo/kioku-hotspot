// src/ahnetd/dnsstate.go —— DNS 探针失败/成功状态机（阶段 2g：从 stabilityd.dns_probe_failed /
// dns_probe_succeeded 的纯计数/阈值/决策迁入 Go）
//
// 背景（docs/39 / docs/44 / docs/57）：stabilityd 主循环每秒探测 192.168.1.1:5353 是否答对
// one.one.one.one；失败/成功后的状态转移一直写在 shell 的 dns_probe_failed / dns_probe_succeeded：
//
//	失败（旧 dns_probe_failed）：
//	  grace 内 → 只记日志、不计数；看门狗 dns.watch_restart <4s → 只记日志、忽略；
//	  计数：STATE=fail, FAILS++, OKS=0；fails==1 → 首发 dns_probe_fail + 首败上下文；
//	  fails>=DNS_HINT_AFTER 且 HINT!=1 → HINT=1 + dns_probe_fallback；
//	  T/t 冻结 → 无视 2-strike/冷却立即重启；普通失败 → fails>=DNS_RESTART_AFTER 且过冷却才重启；
//	  fails>=DNS_FALLBACK_AFTER 且非 T → force_fb 过期/缺失时写 now+TTL 并请求重启；
//	  本轮若要重启/要写 force_fb/需要 T 立即 → 先抢共享 dns.restart_req 3s 占位，失败则跳过重复。
//	成功（旧 dns_probe_succeeded）：
//	  STATE=ok；若旧 FAILS>0 或 HINT=1 → dns_probe_ok；FAILS=0, HINT=0；距上次 ok 日志 >=60s 再记一行。
//
// 阶段 2g 把「下一状态 + 本轮应做哪些动作」做成纯函数 decideDNSState，CLI 为 `ah-netd dnsstate`。
// **仍留在 shell**（不半改）：日志文案、事件（dns_probe_fail / dns_probe_fail_context / dns_probe_fallback /
// dns_probe_restart / dns_upstream_fallback / dns_probe_ok）、dns.restart_req claim 文件、force_fb 写文件
// （含写失败清理）、DNS_RESTART_PENDING / LAST_DNS_RESTART / LAST_DNS_OK_LOG 落值、上下文采集、
// 主循环异步 restart、dns5353_stopped（读 /proc）与看门狗/主循环其它部分。
//
// 用法：
//
//	ah-netd dnsstate --result fail|ok --now EPOCH
//	    [--state unknown|ok|fail] [--fails N] [--oks N] [--hint 0|1]
//	    [--grace-until N] [--watch-restart N] [--stopped 0|1] [--last-restart N]
//	    [--restart-after N] [--hint-after N] [--cooldown N]
//	    [--fallback-after N] [--fallback-ttl N] [--force-fb N] [--last-ok-log N]
//
// 输入全部走 flags（shell 负责读 dns.watch_restart / dns.force_fb 后把数值传进来）；纯函数只标准库，
// 不 exec、不读写文件、不联网。输出固定 18 行 KV（trailing newline；shell 用 while IFS='=' read）：
//
//	action=ok|fail|grace|watch_restart
//	ignore=0|1
//	new_state=<unknown|ok|fail>
//	new_fails=N
//	new_oks=N
//	hint=0|1
//	hint_changed=0|1
//	first_fail=0|1
//	restart=0|1
//	restart_kind=none|normal|stopped
//	need_claim=0|1
//	fallback=0|1
//	force_fb=0|1
//	force_fb_exp=N
//	new_last_restart=N
//	last_ok_log=N
//	ok_event=0|1
//	ok_log=0|1
//
// 退出码：0 = 决策完成；2 = 参数/数值非法（stderr 有原因，无 stdout）→ shell 回落旧 shell 逻辑；
// 1 = 写 stdout 失败（stderr）。
//
// 与旧 shell 逐分支对应的语义（详见 docs/60-dnsstate-go.md）：
//   - FAILS / DNS_PROBE_STATE / DNS_PROBE_HINT / DNS_PROBE_FAILS 的递推与阈值比较不夹紧（0 也照旧）；
//   - DNS_PROBE_OKS 在旧 shell 里只在失败时清 0、成功时**不动**（历史变量，从未递增）；本实现同样
//     成功时 new_oks=旧 oks、失败时 new_oks=0，不擅自“修正”旧行为；
//   - grace：now < grace_until；看门狗：now - watch_restart < 4（含 watch_restart=0 且 now<4 的旧边界）；
//   - force_fb 缺失/非法由 shell 归一为 0；0 <= now 等价旧 case 的“空/坏 → 需要写”与 `<= now`；
//   - claim 结果由 shell 的 dns_restart_claim 决定：Go 输出 need_claim 与“若 claim 成功则执行”的
//     restart/force_fb 动作；claim 失败时 shell 记 skip duplicate 日志后返回（状态/计数/hint 已生效，
//     与旧 shell 一致）。
package main

import (
	"errors"
	"fmt"
	"os"
	"strings"
)

const (
	// DNS_PROBE_STATE 的取值（stabilityd 旧变量只有这三种）。
	dnsStateUnknown = "unknown"
	dnsStateOK      = "ok"
	dnsStateFail    = "fail"

	// dnsstate 的 --result 取值。
	dnsResultOK   = "ok"
	dnsResultFail = "fail"

	// action：fail=已计数；grace/watch_restart=忽略本轮（不计数、不改状态）；ok=成功重置。
	dnsActionFail         = "fail"
	dnsActionOK           = "ok"
	dnsActionGrace        = "grace"
	dnsActionWatchRestart = "watch_restart"

	// restart_kind：none=不重启；normal=普通 2-strike+冷却；stopped=T/t 冻结立即（绕过冷却）。
	dnsRestartNone    = "none"
	dnsRestartNormal  = "normal"
	dnsRestartStopped = "stopped"

	// 与 stabilityd.sh 的默认值一一对应（config.conf / read_cfg 可覆盖，由 shell 通过 flags 传入）。
	defaultDNSRestartAfter    = 2   // DNS_RESTART_AFTER
	defaultDNSHintAfter       = 1   // DNS_HINT_AFTER
	defaultDNSRestartCooldown = 30  // DNS_RESTART_COOLDOWN
	defaultDNSFallbackAfter   = 3   // DNS_FALLBACK_AFTER
	defaultDNSFallbackTTL     = 120 // DNS_FALLBACK_TTL

	// 旧 shell 里写死的两个常量。
	dnsWatchIgnoreWindow = 4  // 看门狗 dns.watch_restart 标记 <4s → 忽略本轮探针失败
	dnsOKLogEvery        = 60 // 成功日志至少每 60s 一行（now - LAST_DNS_OK_LOG >= 60）
)

// dnsState 是一次失败/成功结果之前的可变状态（与 shell 变量同名映射）：
//
//	State ↔ DNS_PROBE_STATE；Fails ↔ DNS_PROBE_FAILS；OKS ↔ DNS_PROBE_OKS；
//	Hint ↔ DNS_PROBE_HINT；LastRestart ↔ LAST_DNS_RESTART；LastOKLog ↔ LAST_DNS_OK_LOG。
type dnsState struct {
	State       string
	Fails       int
	OKS         int
	Hint        int
	LastRestart int
	LastOKLog   int
}

// dnsStateDecision 是 decideDNSState 的完整输出（也是 CLI 的 18 行 KV）。
type dnsStateDecision struct {
	Action      string // ok | fail | grace | watch_restart
	Ignore      bool   // grace / watch_restart 为 true（本轮不计数、不改状态）
	State       string // 新 DNS_PROBE_STATE
	Fails       int    // 新 DNS_PROBE_FAILS
	OKS         int    // 新 DNS_PROBE_OKS
	Hint        int    // 新 DNS_PROBE_HINT（0|1）
	HintChanged bool   // 仅失败路径：本轮首次把 hint 置 1（→ dns_probe_fallback 事件 + 日志）
	FirstFail   bool   // 仅失败路径：新 fails==1（→ dns_probe_fail 事件 + 首败上下文）
	Restart     bool   // 若 claim 成功应执行 restart 块（LAST_DNS_RESTART=now, pending=1, 日志+事件）
	RestartKind string // none | normal | stopped
	NeedClaim   bool   // 需要先尝试 dns_restart_claim（= Restart || ForceFB）
	Fallback    bool   // 上游 failover 分支适用（fails>=fallback_after 且非 T；不代表一定要写文件）
	ForceFB     bool   // 本轮应写 force_fb（Fallback 且现有文件过期/缺失）；写入成功才置 pending
	ForceFBExp  int    // 写入的 expiry = now + fallback_ttl（ForceFB 为 false 时 0）
	LastRestart int    // 预测的新 LAST_DNS_RESTART（Restart 或 ForceFB 写入成功时为 now）
	LastOKLog   int    // 新 LAST_DNS_OK_LOG（仅成功且到 60s 时更新）
	OKEvent     bool   // 仅成功路径：旧 fails>0 或 hint==1 → dns_probe_ok 事件 + 恢复日志
	OKLog       bool   // 仅成功路径：now-last_ok_log>=60 → 周期 ok 日志并更新 LAST_DNS_OK_LOG
}

// decideDNSState 是纯状态转移：给当前状态 + 一轮输入，返回下一状态与应执行的动作。
// 逐分支对齐旧 shell（stabilityd.dns_probe_failed / dns_probe_succeeded，1.95）。
//
// 注意：Result=="ok" 时与旧 dns_probe_succeeded 一样不检查 grace / watch_restart / stopped；
// Result=="fail" 时先 grace 后 watch_restart（都 return），再计数/阈值/claim 计划。
func decideDNSState(st dnsState, in dnsStateOptions) dnsStateDecision {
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

	if in.Result == dnsResultOK {
		// 旧 dns_probe_succeeded：
		//   DNS_PROBE_STATE=ok
		//   if FAILS>0 || HINT==1 → 日志 + dns_probe_ok
		//   DNS_PROBE_FAILS=0; DNS_PROBE_HINT=0
		//   if now-LAST_DNS_OK_LOG>=60 → LAST_DNS_OK_LOG=now + 日志
		// DNS_PROBE_OKS 与 LAST_DNS_RESTART 不动。
		d.Action = dnsActionOK
		d.State = dnsStateOK
		d.Fails = 0
		d.Hint = 0
		d.OKEvent = st.Fails > 0 || st.Hint == 1
		if in.Now-st.LastOKLog >= dnsOKLogEvery {
			d.OKLog = true
			d.LastOKLog = in.Now
		}
		return d
	}

	// ---- 失败路径：先做两个忽略判定（顺序与旧 shell 一致：grace → 看门狗 <4s）----
	if in.Now < in.GraceUntil {
		d.Action = dnsActionGrace
		d.Ignore = true
		return d
	}
	if in.Now-in.WatchRestart < dnsWatchIgnoreWindow {
		d.Action = dnsActionWatchRestart
		d.Ignore = true
		return d
	}

	d.Action = dnsActionFail
	d.State = dnsStateFail
	d.Fails = st.Fails + 1
	d.OKS = 0
	d.FirstFail = d.Fails == 1

	// 旧：if FAILS>=DNS_HINT_AFTER && HINT!=1 → HINT=1 + 日志 + dns_probe_fallback。
	// 输入 HINT 只允许 0|1；旧 HINT==1 保持不变，否则达到阈值才置 1。
	if d.Fails >= in.HintAfter && st.Hint != 1 {
		d.Hint = 1
		d.HintChanged = true
	}

	// 旧 restart 条件：T/t 立即，或 fails>=DNS_RESTART_AFTER 且 now-LAST_DNS_RESTART>=cooldown。
	restartCond := in.Stopped || (d.Fails >= in.RestartAfter && in.Now-st.LastRestart >= in.Cooldown)

	// 旧 fallback 条件：fails>=DNS_FALLBACK_AFTER 且非 T；再看 force_fb 过期/缺失（<=now）。
	// shell 把缺失/非数字/空文件统一传 --force-fb 0（0<=now 恒成立，等价旧“缺失 → 需要写”）。
	// 注意：这里只判断“本轮需要写”；是否真的写成功（以及写成功才置 pending/LAST）由 shell 处理。
	fallbackEligible := d.Fails >= in.FallbackAfter && !in.Stopped
	forceFB := fallbackEligible && in.ForceFB <= in.Now

	d.Restart = restartCond
	if restartCond {
		if in.Stopped {
			d.RestartKind = dnsRestartStopped
		} else {
			d.RestartKind = dnsRestartNormal
		}
	}
	d.Fallback = fallbackEligible
	d.ForceFB = forceFB
	d.NeedClaim = restartCond || forceFB
	if forceFB {
		d.ForceFBExp = in.Now + in.FallbackTTL
	}
	if restartCond || forceFB {
		d.LastRestart = in.Now
	}
	return d
}

// dnsStateOptions 是 dnsstate CLI 的全部输入（纯函数测试可直接构造）。
type dnsStateOptions struct {
	Result        string // --result ok|fail（必填）
	Now           int    // --now（调用方传入 now；缺省 0）
	State         string // --state unknown|ok|fail（默认 unknown）
	Fails         int    // --fails（默认 0）
	OKS           int    // --oks（默认 0）
	Hint          int    // --hint 0|1（默认 0）
	GraceUntil    int    // --grace-until（默认 0）
	WatchRestart  int    // --watch-restart（默认 0）
	Stopped       bool   // --stopped 0|1（默认 0；dns5353_stopped 的结果）
	LastRestart   int    // --last-restart（默认 0）
	RestartAfter  int    // --restart-after（默认 2）
	HintAfter     int    // --hint-after（默认 1）
	Cooldown      int    // --cooldown（默认 30）
	FallbackAfter int    // --fallback-after（默认 3）
	FallbackTTL   int    // --fallback-ttl（默认 120）
	ForceFB       int    // --force-fb（dns.force_fb 当前值；缺失/坏由 shell 归一为 0）
	LastOKLog     int    // --last-ok-log（默认 0）
}

// parseDNSStateBool 解析 0|1（--stopped / --hint）。
func parseDNSStateBool(flag, s string) (bool, error) {
	switch s {
	case "0":
		return false, nil
	case "1":
		return true, nil
	}
	return false, fmt.Errorf("invalid %s %q (want 0|1)", flag, s)
}

// parseDNSStateArgs 解析 `ah-netd dnsstate ...` 参数；未知参数/坏值/缺 --result 返回 error（CLI exit 2）。
// 支持 `--flag value` 与 `--flag=value`。所有数值非负、阈值不夹紧（0 合法，与旧 shell -ge 一致）。
func parseDNSStateArgs(args []string) (dnsStateOptions, error) {
	o := dnsStateOptions{
		State:         dnsStateUnknown,
		RestartAfter:  defaultDNSRestartAfter,
		HintAfter:     defaultDNSHintAfter,
		Cooldown:      defaultDNSRestartCooldown,
		FallbackAfter: defaultDNSFallbackAfter,
		FallbackTTL:   defaultDNSFallbackTTL,
	}
	for i := 0; i < len(args); i++ {
		a := args[i]
		name := a
		inline := ""
		hasInline := false
		if j := strings.IndexByte(a, '='); j >= 0 && strings.HasPrefix(a, "--") {
			name = a[:j]
			inline = a[j+1:]
			hasInline = true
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
		intVal := func() (int, error) {
			v, err := val()
			if err != nil {
				return 0, err
			}
			return parseNonNegativeInt(name, v)
		}
		switch name {
		case "--result":
			v, err := val()
			if err != nil {
				return o, err
			}
			switch v {
			case dnsResultOK, dnsResultFail:
				o.Result = v
			default:
				return o, fmt.Errorf("invalid --result %q (want fail|ok)", v)
			}
		case "--now":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.Now = n
		case "--state":
			v, err := val()
			if err != nil {
				return o, err
			}
			switch v {
			case dnsStateUnknown, dnsStateOK, dnsStateFail:
				o.State = v
			default:
				return o, fmt.Errorf("invalid --state %q (want unknown|ok|fail)", v)
			}
		case "--fails":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.Fails = n
		case "--oks":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.OKS = n
		case "--hint":
			v, err := val()
			if err != nil {
				return o, err
			}
			b, err := parseDNSStateBool("--hint", v)
			if err != nil {
				return o, err
			}
			if b {
				o.Hint = 1
			}
		case "--grace-until":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.GraceUntil = n
		case "--watch-restart":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.WatchRestart = n
		case "--stopped":
			v, err := val()
			if err != nil {
				return o, err
			}
			b, err := parseDNSStateBool("--stopped", v)
			if err != nil {
				return o, err
			}
			o.Stopped = b
		case "--last-restart":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.LastRestart = n
		case "--restart-after":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.RestartAfter = n
		case "--hint-after":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.HintAfter = n
		case "--cooldown":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.Cooldown = n
		case "--fallback-after":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.FallbackAfter = n
		case "--fallback-ttl":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.FallbackTTL = n
		case "--force-fb":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.ForceFB = n
		case "--last-ok-log":
			n, err := intVal()
			if err != nil {
				return o, err
			}
			o.LastOKLog = n
		default:
			return o, fmt.Errorf("unknown argument %q", a)
		}
	}
	if o.Result == "" {
		return o, errors.New("missing --result fail|ok")
	}
	return o, nil
}

// dnsBool01 把 bool 写成 KV 里的 0|1。
func dnsBool01(b bool) int {
	if b {
		return 1
	}
	return 0
}

// formatDNSStateDecision 输出固定 18 行 KV（trailing newline；顺序固定，shell/测试依赖）。
func formatDNSStateDecision(d dnsStateDecision) string {
	return fmt.Sprintf(
		"action=%s\nignore=%d\nnew_state=%s\nnew_fails=%d\nnew_oks=%d\nhint=%d\n"+
			"hint_changed=%d\nfirst_fail=%d\nrestart=%d\nrestart_kind=%s\nneed_claim=%d\n"+
			"fallback=%d\nforce_fb=%d\nforce_fb_exp=%d\nnew_last_restart=%d\nlast_ok_log=%d\n"+
			"ok_event=%d\nok_log=%d\n",
		d.Action, dnsBool01(d.Ignore), d.State, d.Fails, d.OKS, d.Hint,
		dnsBool01(d.HintChanged), dnsBool01(d.FirstFail), dnsBool01(d.Restart), d.RestartKind,
		dnsBool01(d.NeedClaim), dnsBool01(d.Fallback), dnsBool01(d.ForceFB), d.ForceFBExp,
		d.LastRestart, d.LastOKLog, dnsBool01(d.OKEvent), dnsBool01(d.OKLog),
	)
}

// runDNSStateCLI 处理 `ah-netd dnsstate ...`：
//   - 0：决策完成，stdout 18 行 KV 总是可解析；
//   - 1：写 stdout 失败（stderr 有原因）；
//   - 2：参数错（stderr 有原因，无 stdout）→ shell 回落旧 shell 状态机。
func runDNSStateCLI(args []string) int {
	o, err := parseDNSStateArgs(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "dnsstate: %v\n", err)
		return 2
	}
	res := decideDNSState(dnsState{
		State:       o.State,
		Fails:       o.Fails,
		OKS:         o.OKS,
		Hint:        o.Hint,
		LastRestart: o.LastRestart,
		LastOKLog:   o.LastOKLog,
	}, o)
	if _, err := os.Stdout.WriteString(formatDNSStateDecision(res)); err != nil {
		fmt.Fprintf(os.Stderr, "dnsstate: %v\n", err)
		return 1
	}
	return 0
}
