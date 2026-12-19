// src/ahnetd/vpnstate.go —— VPN 健康状态机（阶段 2e：从 stabilityd.probe_vpn 的 HTTP 探测之后状态转移迁入 Go）
//
// 背景（docs/45 §2 / docs/50 / docs/55）：stabilityd.probe_vpn 拿到 HTTP 探测结果（ok/code/why）后，
// 旧 shell 状态机按下面规则更新 FAILS / OKS / HEALTH_STATE：
//
//	if [ "$ok" = "1" ]; then
//	  FAILS=0
//	  if [ "$HEALTH_STATE" = "down" ]; then
//	    OKS=$((OKS + 1))
//	    [ "$OKS" -ge "$EDGE_OKS" ] && HEALTH_STATE=up
//	  else
//	    HEALTH_STATE=up
//	    OKS=0
//	  fi
//	else
//	  OKS=0
//	  FAILS=$((FAILS + 1))
//	  [ "$FAILS" -ge "$SB_PATH_PROBE_FAILS" ] && HEALTH_STATE=down
//	fi
//
// 阶段 2e 把这段**纯状态转移**搬进 Go `ah-netd vpnstate`。仍留在 shell 的部分（不半改）：
//   - iface link 检查（nl_iface_up "$VIF"）与 uid 路由检查（ip route get ... uid "$probe_uid"）；
//   - SB_PATH_CHECK=0 跳过路由检查、SB_PATH_PROBE=0 的 route-only、no curl 的 route-only；
//   - VIF 异常 / 路由不对时的 absent 早退（有时重置 FAILS/OKS，有时保留——各分支在 shell 原样保留）；
//   - HEALTH_CODE / HEALTH_WHY / HEALTH_TS / PROBE_TS 落值、事件/日志/restart（主循环）。
//
// Go 只接收「当前状态 + 本次 HTTP 是否成功」并输出新的三元组：
//
//		ah-netd vpnstate --state up|down|unknown|absent --fails N --oks N --ok 0|1 \
//		                 [--edge-oks N] [--fail-threshold N]
//
//	  - --state（默认 unknown）= 当前 HEALTH_STATE；--fails / --oks（默认 0）= 当前计数；
//	  - --ok 必填：本次 HTTP 探测是否成功（1/0）；--edge-oks（默认 2）= EDGE_OKS；
//	    --fail-threshold（默认 2）= SB_PATH_PROBE_FAILS。
//
// 输出固定 3 行 KV（shell 用 while IFS='=' read -r k v 解析）：
//
//	health_state=up
//	fails=0
//	oks=0
//
// 退出码：
//   - 0：转移完成（ok=1 与 ok=0 都是有效结果，stdout 总是可解析）；
//   - 2：参数/数值非法（stderr 有原因，无 stdout）→ shell 回落旧 shell 状态机；
//   - 1：写 stdout 失败（stderr 有原因）。
//
// 状态语义与旧 shell 逐字节一致：
//   - ok=1：FAILS=0；旧状态为 down → OKS++，OKS>=EDGE_OKS 才 up（OKS 保持递增值）；否则 up 且 OKS=0。
//   - ok=0：OKS=0；FAILS++；FAILS>=SB_PATH_PROBE_FAILS 才 down；未达阈值时 HEALTH_STATE 原样保留
//     （unknown / absent 不会被误改成 up/down——这就是「unknown→up/down」「absent 保留」边界）。
//   - `route-only` 不是 HEALTH_STATE：它只是 probe_vpn 的早退分支（HEALTH_STATE=up、HEALTH_WHY=route-only、
//     FAILS=OKS=0），在调用 vpnstate 之前就返回，因此不会进入本状态机（docs/55 §3）。
//
// 纯函数、只标准库，不 exec 任何命令、不读写 shell 状态文件；CLI 只解析 flags 并写 stdout。
package main

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
)

const (
	// HEALTH_STATE 的取值（与 stabilityd.probe_vpn 一致）。unknown 是启动默认；absent 是
	// iface/route 早退值；down/up 是状态机结果。route-only 只是 HEALTH_WHY，不是状态。
	vpnStateUp      = "up"
	vpnStateDown    = "down"
	vpnStateUnknown = "unknown"
	vpnStateAbsent  = "absent"

	defaultVPNEdgeOKS       = 2
	defaultVPNFailThreshold = 2
)

// vpnState 是状态机在「一次 HTTP 探测结果」前后的全部可变状态（与 shell 变量同名映射）：
//
//	State ↔ HEALTH_STATE；Fails ↔ FAILS；OKS ↔ OKS。
type vpnState struct {
	State string
	Fails int
	OKS   int
}

// vpnStateTransition 是纯状态转移，逐分支对齐旧 shell 状态机（见文件头）。
//
// 约定：edgeOKS / failThreshold 是阈值（>=0；shell 的 read_cfg 会把 SB_PATH_PROBE_FAILS 规范到 >=1，
// EDGE_OKS 默认 2）。与旧 shell 一样，阈值比较不夹紧：EDGE_OKS=0 时 down 后第一次成功即 up。
// 对 `unknown` / `absent`：成功（ok=1）一律 up + FAILS=0；失败未达阈值保持原状态、只 FAILS++、
// OKS=0；失败达到阈值才 down（与旧 shell 完全一致——旧 shell 只写 `HEALTH_STATE=up|down`，
// 不会主动把 unknown/absent 清掉）。
func vpnStateTransition(cur vpnState, httpOK bool, edgeOKS, failThreshold int) vpnState {
	if httpOK {
		cur.Fails = 0
		if cur.State == vpnStateDown {
			cur.OKS++
			// 单次成功不够退出 down：需连续 EDGE_OKS 次（旧 shell 的恢复迟滞）。
			if cur.OKS >= edgeOKS {
				cur.State = vpnStateUp
			}
		} else {
			cur.State = vpnStateUp
			cur.OKS = 0
		}
		return cur
	}
	cur.OKS = 0
	cur.Fails++
	if cur.Fails >= failThreshold {
		cur.State = vpnStateDown
	}
	return cur
}

// vpnStateOptions 是 vpnstate CLI 的全部输入（flags 解析结果；单测可直接构造 vpnState）。
type vpnStateOptions struct {
	State         string // HEALTH_STATE（默认 unknown）
	Fails         int    // FAILS（默认 0）
	OKS           int    // OKS（默认 0）
	OK            bool   // 本次 HTTP 探测是否成功（--ok 1|0，必填）
	EdgeOKS       int    // EDGE_OKS（默认 2）
	FailThreshold int    // SB_PATH_PROBE_FAILS（默认 2）
}

// parseNonNegativeInt 解析非负十进制整数（拒绝空串、符号、小数、空白、溢出）。
func parseNonNegativeInt(flag, s string) (int, error) {
	if s == "" {
		return 0, fmt.Errorf("empty value for %s", flag)
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, fmt.Errorf("invalid %s %q (want non-negative integer)", flag, s)
		}
	}
	n, err := strconv.Atoi(s)
	if err != nil {
		return 0, fmt.Errorf("invalid %s %q: %v", flag, s, err)
	}
	return n, nil
}

// parseVPNStateArgs 解析 `ah-netd vpnstate ...` 参数；未知参数/坏值/缺 --ok 返回 error（CLI exit 2）。
// 支持 `--flag value` 与 `--flag=value`；`--state` 只接受 up|down|unknown|absent（route-only 不是状态）。
func parseVPNStateArgs(args []string) (vpnStateOptions, error) {
	o := vpnStateOptions{
		State:         vpnStateUnknown,
		EdgeOKS:       defaultVPNEdgeOKS,
		FailThreshold: defaultVPNFailThreshold,
	}
	okSet := false
	validState := func(s string) bool {
		switch s {
		case vpnStateUp, vpnStateDown, vpnStateUnknown, vpnStateAbsent:
			return true
		}
		return false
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
		switch name {
		case "--state":
			v, err := val()
			if err != nil {
				return o, err
			}
			if !validState(v) {
				return o, fmt.Errorf("invalid --state %q (want up|down|unknown|absent)", v)
			}
			o.State = v
		case "--fails":
			v, err := val()
			if err != nil {
				return o, err
			}
			n, err := parseNonNegativeInt("--fails", v)
			if err != nil {
				return o, err
			}
			o.Fails = n
		case "--oks":
			v, err := val()
			if err != nil {
				return o, err
			}
			n, err := parseNonNegativeInt("--oks", v)
			if err != nil {
				return o, err
			}
			o.OKS = n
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
		case "--edge-oks":
			v, err := val()
			if err != nil {
				return o, err
			}
			n, err := parseNonNegativeInt("--edge-oks", v)
			if err != nil {
				return o, err
			}
			o.EdgeOKS = n
		case "--fail-threshold":
			v, err := val()
			if err != nil {
				return o, err
			}
			n, err := parseNonNegativeInt("--fail-threshold", v)
			if err != nil {
				return o, err
			}
			o.FailThreshold = n
		default:
			return o, fmt.Errorf("unknown argument %q", a)
		}
	}
	if !okSet {
		return o, errors.New("missing --ok 0|1")
	}
	return o, nil
}

// formatVPNStateResult 输出固定 3 行 KV（trailing newline）：
//
//	health_state=<up|down|unknown|absent>\nfails=<N>\noks=<N>\n
func formatVPNStateResult(s vpnState) string {
	return fmt.Sprintf("health_state=%s\nfails=%d\noks=%d\n", s.State, s.Fails, s.OKS)
}

// runVPNStateCLI 处理 `ah-netd vpnstate ...`：
//   - 0：转移完成，stdout 3 行 KV 总是可解析；
//   - 1：写 stdout 失败（stderr 有原因）；
//   - 2：参数错（stderr 有原因，无 stdout）→ shell 回落旧 shell 状态机。
func runVPNStateCLI(args []string) int {
	o, err := parseVPNStateArgs(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "vpnstate: %v\n", err)
		return 2
	}
	res := vpnStateTransition(vpnState{State: o.State, Fails: o.Fails, OKS: o.OKS}, o.OK, o.EdgeOKS, o.FailThreshold)
	if _, err := os.Stdout.WriteString(formatVPNStateResult(res)); err != nil {
		fmt.Fprintf(os.Stderr, "vpnstate: %v\n", err)
		return 1
	}
	return 0
}
