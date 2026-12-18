// src/ahnetd/decide.go —— VPN/DNS 决策表（1.85：从 tools/decide.sh 迁入 Go 的第一小步，阶段 2a）
//
// 与 tools/decide.sh 语义逐条一致（shell 版本保留为兜底/对照，tests/test_decide.sh 仍测它）：
//
//	vpn ∈ {up,down,absent,unknown} × ts_ok/sb_ok/dns_up/dns_hint/path_fails/latch/down_for
//	→ fail_open / dns_failover / latch / note
//
// 由 stabilityd 主循环每拍调用：
//
//	bin/ah-netd decide vpn=... down_for=... delay=... ts_ok=... sb_ok=... dns_up=... \
//	    dns_hint=... path_fails=... latch=...
//
// 输出 4 行 KV（顺序同 decide.sh）。Go 不可用（非 Linux/旧 bin）时 decide_run 回落 sh decide.sh。
package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"
)

type decideInput struct {
	vpn       string
	downFor   int
	delay     int
	tsOK      int
	sbOK      int
	dnsUp     int
	dnsHint   int
	pathFails int
	latch     int
}

type decideResult struct {
	failOpen    int
	dnsFailover int
	latch       int
	note        string
}

func defaultDecideInput() decideInput {
	return decideInput{vpn: "unknown", downFor: 0, delay: 10, tsOK: 0, sbOK: 0, dnsUp: 0, dnsHint: 0, pathFails: 0, latch: 0}
}

func intOr(s string, def int) int {
	n, err := strconv.Atoi(strings.TrimSpace(s))
	if err != nil {
		return def
	}
	return n
}

func bitOr(s string, def int) int {
	switch strings.TrimSpace(s) {
	case "0":
		return 0
	case "1":
		return 1
	default:
		return def
	}
}

// parseDecideArgs 与 decide.sh 的参数解析一致：未知参数报错；数值清洗保守。
func parseDecideArgs(args []string) (decideInput, error) {
	in := defaultDecideInput()
	for _, arg := range args {
		i := strings.IndexByte(arg, '=')
		if i < 0 {
			return in, fmt.Errorf("unknown argument: %s", arg)
		}
		k, v := arg[:i], arg[i+1:]
		switch k {
		case "vpn":
			in.vpn = v
		case "down_for":
			in.downFor = intOr(v, 0)
		case "delay":
			in.delay = intOr(v, 10)
		case "ts_ok":
			in.tsOK = bitOr(v, 0)
		case "sb_ok":
			in.sbOK = bitOr(v, 0)
		case "dns_up":
			in.dnsUp = bitOr(v, 0)
		case "dns_hint":
			in.dnsHint = bitOr(v, 0)
		case "path_fails":
			in.pathFails = intOr(v, 0)
		case "latch":
			in.latch = bitOr(v, 0)
		default:
			return in, fmt.Errorf("unknown argument: %s", arg)
		}
	}
	return in, nil
}

// decide 是纯函数：与 tools/decide.sh 的 hard/timed/latch/dnsfo 规则逐行对应。
func decide(in decideInput) decideResult {
	vpn := in.vpn
	hard := false
	hardWhy := ""
	switch vpn {
	case "absent":
		hard, hardWhy = true, "vpn=absent"
	case "unknown":
		hard, hardWhy = true, "vpn=unknown"
	case "up", "down":
	default:
		hard, hardWhy = true, "vpn="+vpn+"(invalid)"
		if vpn == "" {
			hardWhy = "vpn=?(invalid)"
		}
		vpn = "unknown"
	}
	if !hard && in.tsOK != 1 {
		hard, hardWhy = true, "tunshare_dead"
	}
	if !hard && in.sbOK != 1 {
		hard, hardWhy = true, "singbox_dead"
	}
	if !hard && in.pathFails >= 2 {
		hard, hardWhy = true, fmt.Sprintf("client_path_wrong(%d)", in.pathFails)
	}

	timed := !hard && vpn == "down" && in.downFor >= in.delay

	var fo, latchNext int
	var note string
	switch {
	case hard:
		fo, latchNext, note = 1, 1, "fail_open:"+hardWhy
	case timed:
		fo, latchNext, note = 1, 1, fmt.Sprintf("fail_open:vpn_down>=%ds", in.delay)
	case in.latch == 1:
		if vpn == "up" && in.tsOK == 1 && in.sbOK == 1 && in.pathFails < 1 {
			fo, latchNext, note = 0, 0, "recovered"
		} else {
			fo, latchNext, note = 1, 1, fmt.Sprintf("fail_open:latch(vpn=%s path_fails=%d)", vpn, in.pathFails)
		}
	default:
		fo, latchNext = 0, 0
		if vpn == "down" {
			note = fmt.Sprintf("hold:vpn_down(%d/%ds)", in.downFor, in.delay)
		} else {
			note = "ok"
		}
	}

	dnsfo := 0
	if fo == 1 || vpn != "up" || in.dnsHint == 1 || in.dnsUp != 1 || in.pathFails >= 2 {
		dnsfo = 1
	}
	return decideResult{failOpen: fo, dnsFailover: dnsfo, latch: latchNext, note: note}
}

func formatDecide(r decideResult) string {
	return fmt.Sprintf("fail_open=%d\ndns_failover=%d\nlatch=%d\nnote=%s\n", r.failOpen, r.dnsFailover, r.latch, r.note)
}

// runDecideCLI 处理 `ah-netd decide ...`：成功 exit 0；参数错误 exit 2（stabilityd 会回落 decide.sh）。
func runDecideCLI(args []string) int {
	in, err := parseDecideArgs(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "decide: %v\n", err)
		return 2
	}
	_, _ = os.Stdout.WriteString(formatDecide(decide(in)))
	return 0
}
