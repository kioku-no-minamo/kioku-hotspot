// src/ahnetd/hotpolicy.go —— 热点条件纯决策（1.98 / Go 阶段 3a：从 daemon.sh 主循环条件段迁入 Go）
//
// 背景（docs/55、docs/60 的「纯状态机 + Go 优先/回落」模式）：daemon.sh 每轮主循环先跑
// check_charging / check_temp / check_location，得到 ok/reason；随后有一段**纯决策**：
//
//	if [ "$ok" = "1" ]; then
//	  fail_count=0
//	else
//	  fail_count=$((fail_count + 1))
//	fi
//	should_close=0
//	if [ "$ok" = "0" ]; then
//	  case "$reason" in
//	    temp) should_close=1 ;;
//	    *)    [ "$fail_count" -ge "$CLOSE_CONFIRM" ] && should_close=1 ;;
//	  esac
//	fi
//	# 再由 ok / is_hotspot_on / [ -f "$OWNED" ] / should_close 选出
//	# enable | disable | keep-ours | keep-manual | debounce | skip-manual | idle-off
//
// 本轮把这段纯决策做成 `ah-netd hotpolicy`。**仍留在 shell 的部分（不半改）**：
//   - 条件采集 check_charging / check_temp / check_location 与 ensure_wifi_on（会跑命令/定位）；
//   - force / airplane / suspend / idle 自动关闭等早退与后续逻辑；
//   - is_hotspot_on 与 [ -f "$OWNED" ] 两个状态读取（结果作为 --hotspot-on / --owned 传入）；
//   - 动作执行 enable_hotspot / disable_hotspot 与全部日志/事件/状态落值。
//
// Go 只接收「本轮条件 + 计数 + 热点/归属状态」并输出下一状态与动作：
//
//	ah-netd hotpolicy --ok 0|1 [--reason R] --fail-count N --close-confirm N \
//	                  --hotspot-on 0|1 --owned 0|1
//
//	  - --ok 必填：本轮条件是否全部满足（0|1）；
//	  - --reason 默认 ""：不满足的原因（charge|temp|geo|...；只影响 temp 特判与 debounce 文案）；
//	  - --fail-count 默认 0：当前连续失败轮数；--close-confirm 默认 2（CLOSE_CONFIRM 默认值）；
//	  - --hotspot-on 默认 0：is_hotspot_on 的结果；--owned 默认 0：[ -f "$OWNED" ] 的结果。
//
// 输出固定 4 行 KV（trailing newline；shell 用 IFS='=' read 解析）：
//
//	new_fail_count=1
//	should_close=0
//	action=debounce
//	reason=charge
//
// 退出码：
//   - 0：决策完成（stdout 总是可解析）；
//   - 2：参数/数值非法（stderr 有原因，无 stdout）→ shell 回落旧 shell 决策块；
//   - 1：写 stdout 失败（stderr 有原因）。
//
// 决策规则与旧 shell 逐分支一致（docs/63 §1.2）：
//   - ok=1：new_fail_count=0、should_close=0；hotspot off → enable；on & owned → keep-ours；
//     on & !owned → keep-manual；
//   - ok=0：先 new_fail_count=旧+1（在 should_close 之前）；should_close = reason==temp ||
//     new_fail_count>=close_confirm（temp 不看 close_confirm；阈值不夹紧）；hotspot off → idle-off；
//     on & !owned → skip-manual；on & owned & should_close → disable；on & owned & !should_close → debounce。
//
// 纯函数、只标准库，不 exec 任何命令、不读写 shell 状态文件；CLI 只解析 flags 并写 stdout。
package main

import (
	"errors"
	"fmt"
	"os"
	"strings"
)

// 动作枚举（与 daemon.sh 原日志 key / 旧分支一一对应）。
const (
	hotPolicyActionEnable     = "enable"
	hotPolicyActionDisable    = "disable"
	hotPolicyActionKeepOurs   = "keep-ours"
	hotPolicyActionKeepManual = "keep-manual"
	hotPolicyActionDebounce   = "debounce"
	hotPolicyActionSkipManual = "skip-manual"
	hotPolicyActionIdleOff    = "idle-off"

	// defaultHotPolicyCloseConfirm 对齐 daemon.sh 的 `: "${CLOSE_CONFIRM:=2}"`。
	defaultHotPolicyCloseConfirm = 2

	// hotPolicyReasonTemp 是唯一绕过 CLOSE_CONFIRM 的原因（旧 shell 的 `case "$reason" in temp)`）。
	hotPolicyReasonTemp = "temp"
)

// hotPolicyState 是一次决策的全部输入（与 daemon.sh 主循环变量同名映射）：
//
//	OK ↔ ok；Reason ↔ reason；FailCount ↔ fail_count；CloseConfirm ↔ CLOSE_CONFIRM；
//	HotspotOn ↔ is_hotspot_on；Owned ↔ [ -f "$OWNED" ]。
type hotPolicyState struct {
	OK           bool
	Reason       string
	FailCount    int
	CloseConfirm int
	HotspotOn    bool
	Owned        bool
}

// hotPolicyDecision 是纯决策结果：
//
//	NewFailCount ↔ 新的 fail_count；ShouldClose ↔ should_close；
//	Action ↔ 旧 shell 的 keep-ours/keep-manual/enable/disable/debounce/skip-manual/idle-off 分支；
//	Reason 原样回显输入（便于 debug 与 helper 对账；空串是 ok=1 的正常值）。
type hotPolicyDecision struct {
	NewFailCount int
	ShouldClose  bool
	Action       string
	Reason       string
}

// decideHotPolicy 是纯决策函数，逐分支对齐旧 shell（见文件头）。不读文件、不看环境、不 exec。
//
// 顺序很重要（与旧代码一致）：
//  1. ok=1 先重置 fail_count=0；否则先 fail_count++；
//  2. 再计算 should_close（仅 ok=0；temp 无条件 1，其它看自增后的 fail_count >= close_confirm）；
//  3. 最后按 ok / hotspot_on / owned / should_close 选动作。
//
// 边界：close_confirm=0 时任意失败都 should_close=1（旧 `-ge` 语义，阈值不夹紧）；
// reason 非 temp 的其它值（包括未来新增原因）一律走 close_confirm 阈值；ok=1 时 reason 不参与
// should_close（旧 shell 在 ok=1 时 should_close 恒 0）。
func decideHotPolicy(st hotPolicyState) hotPolicyDecision {
	d := hotPolicyDecision{Reason: st.Reason}
	if st.OK {
		d.NewFailCount = 0
		d.ShouldClose = false
		switch {
		case !st.HotspotOn:
			d.Action = hotPolicyActionEnable
		case st.Owned:
			d.Action = hotPolicyActionKeepOurs
		default:
			d.Action = hotPolicyActionKeepManual
		}
		return d
	}

	// 旧代码的 fail_count 自增发生在 should_close 之前：debounce 日志里的 N 是自增后的值。
	d.NewFailCount = st.FailCount + 1
	d.ShouldClose = st.Reason == hotPolicyReasonTemp || d.NewFailCount >= st.CloseConfirm

	switch {
	case !st.HotspotOn:
		// 条件不满足且热点没开：无论 should_close / owned 都不动作，只记 idle-off。
		d.Action = hotPolicyActionIdleOff
	case !st.Owned:
		// 热点是手开的：旧代码永远不动它（连 temp 也只记 skip-manual）。
		d.Action = hotPolicyActionSkipManual
	case d.ShouldClose:
		d.Action = hotPolicyActionDisable
	default:
		d.Action = hotPolicyActionDebounce
	}
	return d
}

// hotPolicyOptions 是 hotpolicy CLI 的全部输入（flags 解析结果；单测可直接构造 hotPolicyState）。
type hotPolicyOptions struct {
	OK           bool
	Reason       string
	FailCount    int
	CloseConfirm int
	HotspotOn    bool
	Owned        bool
}

// validHotPolicyReason 校验 --reason：空串（ok=1 的旧默认）或安全标识符
// （字母开头，后接字母/数字/`_`/`-`/`.`，≤32 字符）。旧 shell 只会传 charge/temp/geo，
// 这里放宽到其它安全 token 以便未来新增原因（非 temp 一律走 close_confirm），
// 同时避免换行/`=` 破坏 KV 输出。不合法 → exit 2 → daemon.sh 回落旧块（旧块接受任意字符串）。
func validHotPolicyReason(s string) bool {
	if s == "" {
		return true
	}
	if len(s) > 32 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		isLetter := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		isDigit := c >= '0' && c <= '9'
		if i == 0 {
			if !isLetter {
				return false
			}
			continue
		}
		if !isLetter && !isDigit && c != '_' && c != '-' && c != '.' {
			return false
		}
	}
	return true
}

// parseHotPolicyArgs 解析 `ah-netd hotpolicy ...` 参数；未知参数/坏值/缺 --ok 返回 error（CLI exit 2）。
// 支持 `--flag value` 与 `--flag=value`。
func parseHotPolicyArgs(args []string) (hotPolicyOptions, error) {
	o := hotPolicyOptions{CloseConfirm: defaultHotPolicyCloseConfirm}
	okSet := false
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
		switch name {
		case "--ok":
			v, err := val()
			if err != nil {
				return o, err
			}
			switch v {
			case "0":
				o.OK = false
				okSet = true
			case "1":
				o.OK = true
				okSet = true
			default:
				return o, fmt.Errorf("invalid --ok %q (want 0|1)", v)
			}
		case "--reason":
			v, err := val()
			if err != nil {
				return o, err
			}
			if !validHotPolicyReason(v) {
				return o, fmt.Errorf("invalid --reason %q (want empty or identifier like charge|temp|geo)", v)
			}
			o.Reason = v
		case "--fail-count":
			v, err := val()
			if err != nil {
				return o, err
			}
			n, err := parseNonNegativeInt("--fail-count", v)
			if err != nil {
				return o, err
			}
			o.FailCount = n
		case "--close-confirm":
			v, err := val()
			if err != nil {
				return o, err
			}
			n, err := parseNonNegativeInt("--close-confirm", v)
			if err != nil {
				return o, err
			}
			o.CloseConfirm = n
		case "--hotspot-on":
			v, err := val()
			if err != nil {
				return o, err
			}
			switch v {
			case "0":
				o.HotspotOn = false
			case "1":
				o.HotspotOn = true
			default:
				return o, fmt.Errorf("invalid --hotspot-on %q (want 0|1)", v)
			}
		case "--owned":
			v, err := val()
			if err != nil {
				return o, err
			}
			switch v {
			case "0":
				o.Owned = false
			case "1":
				o.Owned = true
			default:
				return o, fmt.Errorf("invalid --owned %q (want 0|1)", v)
			}
		default:
			return o, fmt.Errorf("unknown argument %q", a)
		}
	}
	if !okSet {
		return o, errors.New("missing --ok 0|1")
	}
	return o, nil
}

// formatHotPolicyResult 输出固定 4 行 KV（trailing newline）：
//
//	new_fail_count=<N>\nshould_close=<0|1>\naction=<7 枚举之一>\nreason=<原样回显>\n
func formatHotPolicyResult(d hotPolicyDecision) string {
	sc := 0
	if d.ShouldClose {
		sc = 1
	}
	return fmt.Sprintf("new_fail_count=%d\nshould_close=%d\naction=%s\nreason=%s\n",
		d.NewFailCount, sc, d.Action, d.Reason)
}

// runHotPolicyCLI 处理 `ah-netd hotpolicy ...`：
//   - 0：决策完成，stdout 4 行 KV 总是可解析；
//   - 1：写 stdout 失败（stderr 有原因）；
//   - 2：参数错（stderr 有原因，无 stdout）→ daemon.sh 回落旧 shell 决策块。
func runHotPolicyCLI(args []string) int {
	o, err := parseHotPolicyArgs(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "hotpolicy: %v\n", err)
		return 2
	}
	res := decideHotPolicy(hotPolicyState{
		OK:           o.OK,
		Reason:       o.Reason,
		FailCount:    o.FailCount,
		CloseConfirm: o.CloseConfirm,
		HotspotOn:    o.HotspotOn,
		Owned:        o.Owned,
	})
	if _, err := os.Stdout.WriteString(formatHotPolicyResult(res)); err != nil {
		fmt.Fprintf(os.Stderr, "hotpolicy: %v\n", err)
		return 1
	}
	return 0
}
