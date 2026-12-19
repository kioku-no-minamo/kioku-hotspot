// src/ahnetd/vipprobe.go —— VIP 探针执行/判定（阶段 2d：从 stabilityd.probe_vip 迁入 Go）
//
// 背景（docs/20 / docs/39 §6 / docs/45）：stabilityd.probe_vip 此前每拍：
//
//	enabled=0
//	case "$(sed -n 's/^VIP_FORWARD=//p' "$CONF" | tail -1 | tr -d ' \r\"')" in 1) enabled=1 ;; esac
//	[ -f "$VIP_STATE" ] && enabled=1
//	rules=$(iptables -w 5 -t nat -S 2>/dev/null | tr -d '"')
//	vip_rule_present "$rules"          # 整张 nat 表里含 --comment ahctl-vip 或 --comment ah-vip
//	target=$(head -1 "$VIP_STATE" | cut -d'|' -f3)
//	ping -c 1 -W 1 "$target"
//
// 阶段 2d 把「配置/状态启用判定、iptables 规则查询、target 解析、ping 执行」搬进 Go `ah-netd vipprobe`；
// **状态机/日志/事件仍在 shell**：VIP_OK/VIP_TARGET/VIP_LAST_OK 的更新、vip_ok / vip_degraded 事件、
// "VIP DNAT rule missing" / "vip probe recovered" / "vip probe failed" 日志都留在 probe_vip。
//
//	ah-netd vipprobe --conf <config.conf> --vip-state <ah_vip.state>
//
// flags：
//   - --conf PATH         config.conf（取最后一个 VIP_FORWARD= 行；缺失/不可读 = 未启用）
//   - --vip-state PATH    VIP_STATE（-f 存在即启用；首行第 3 个 '|' 字段 = target）
//   - --iptables-bin PATH 默认 $AH_IPTABLES_BIN 或 PATH 的 "iptables"（调用 `-w 5 -t nat -S`）
//   - --ping-bin PATH     默认 $AH_PING_BIN 或 PATH 的 "ping"（调用 `-c 1 -W 1 <target>`）
//
// 启用判定（与旧 shell 完全一致）：
//   - VIP_FORWARD：最后一个以 "VIP_FORWARD=" 开头的行，去掉值里的空格、CR、双引号后等于 "1"；
//   - 或 VIP_STATE 是存在的普通文件（空文件也算启用）。
//
// 规则判定：`iptables -w 5 -t nat -S` 的 stdout 去掉所有双引号后，含 "--comment ahctl-vip"
// 或 "--comment ah-vip" 即存在（查整张 nat 表：netctl 把新规则放在 AHCTL_VIP_PRE/OUT/POST 自定义链，
// PREROUTING 只有跳转；旧版 ah-vip 直接规则也认）。
//
// target 判定：VIP_STATE 首行（到第一个 '\n'）按 '|' 切第 3 段（无 '|' 时 cut 语义 = 整行）；
// 非空且只含 [0-9.] 才 ping（旧 shell 是字符集检查，不校验 IPv4 语法）；否则 vip_ok=0 且不 ping。
//
// stdout 固定 3 行 KV（shell 用 while IFS='=' read -r k v 解析）：
//
//	vip_ok=0
//	vip_target=10.0.0.2
//	vip_why=rule missing
//
// vip_why 取值与对应输出：
//   - disabled        vip_ok=1 / vip_target=（未启用；旧 shell 置 VIP_OK=1、VIP_TARGET=""）
//   - rule missing    vip_ok=0 / vip_target=（旧 shell 此时**不更新** VIP_TARGET，保持上一拍值）
//   - target invalid  vip_ok=0 / vip_target=<原样 target>（空或含 [0-9.] 以外字符；不 ping）
//   - ping failed     vip_ok=0 / vip_target=<target>
//   - ok              vip_ok=1 / vip_target=<target>
//
// 退出码：
//   - 0：判定完成 —— vip_ok=0 或 1 都是有效结果（含 disabled / rule missing / ping failed）；
//   - 2：参数错（stderr 有原因，无 stdout）；
//   - 1：iptables/ping 无法启动（缺命令/不可执行）或写 stdout 失败 → shell 回落旧 shell 实现。
//     iptables 非 0 退出（无权限/无该表等）按空规则 → rule missing（同旧 shell 的 2>/dev/null）；
//     ping 非 0 退出 = ping failed（探测结果，不回落）。
//
// 只标准库（os/exec）；只读，不写内核策略。
package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

const (
	defaultVIPStatePath = "/data/local/tmp/ah_vip.state"
	vipWhyDisabled      = "disabled"
	vipWhyRuleMissing   = "rule missing"
	vipWhyTargetInvalid = "target invalid"
	vipWhyPingFailed    = "ping failed"
	vipWhyOK            = "ok"
)

// vipProbeRunner 执行 iptables / ping：返回 stdout、退出码与「进程是否成功启动」。
// iptables/ping 非 0 退出都是有效探测结果（空规则 / ping 不通）；只有启动失败 started=false
// 才是执行失败（CLI exit 1 → shell 回落）。
type vipProbeRunner func(bin string, args ...string) (stdout string, exitCode int, started bool)

// vipProbeOptions 是 VIP 探针的全部输入（CLI flags 或单测直接构造）。
type vipProbeOptions struct {
	confPath    string
	statePath   string
	iptablesBin string
	pingBin     string
	runCmd      vipProbeRunner // 仅测试注入用；nil = 真 exec
}

// vipProbeResult 是 VIP 探针的判定结果（与 shell 变量同名映射）。
type vipProbeResult struct {
	OK     bool
	Target string
	Why    string // disabled|rule missing|target invalid|ping failed|ok
}

// defaultVIPProbeConfPath：未给 --conf 时的默认 config.conf（AH_MODDIR / 可执行文件推导）。
func defaultVIPProbeConfPath() string {
	modDir := envOr("AH_MODDIR", "")
	if modDir == "" {
		modDir = defaultModDirFromExe()
	}
	return filepath.Join(modDir, "config.conf")
}

// defaultVIPProbeStatePath：未给 --vip-state 时的默认 VIP_STATE。
func defaultVIPProbeStatePath() string {
	if v := strings.TrimSpace(os.Getenv("AH_VIP_STATE")); v != "" {
		return v
	}
	return defaultVIPStatePath
}

// parseVIPProbeArgs 解析 `ah-netd vipprobe ...` 参数；未知参数/坏值返回 error（CLI exit 2）。
func parseVIPProbeArgs(args []string) (vipProbeOptions, error) {
	o := vipProbeOptions{
		confPath:    defaultVIPProbeConfPath(),
		statePath:   defaultVIPProbeStatePath(),
		iptablesBin: strings.TrimSpace(os.Getenv("AH_IPTABLES_BIN")),
		pingBin:     strings.TrimSpace(os.Getenv("AH_PING_BIN")),
	}
	if o.iptablesBin == "" {
		o.iptablesBin = "iptables"
	}
	if o.pingBin == "" {
		o.pingBin = "ping"
	}
	for i := 0; i < len(args); i++ {
		a := args[i]
		val := func() (string, error) {
			if strings.Contains(a, "=") {
				return strings.SplitN(a, "=", 2)[1], nil
			}
			if i+1 >= len(args) {
				return "", fmt.Errorf("missing value for %s", a)
			}
			i++
			return args[i], nil
		}
		switch {
		case a == "--conf" || strings.HasPrefix(a, "--conf="):
			v, err := val()
			if err != nil {
				return o, err
			}
			o.confPath = v
		case a == "--vip-state" || strings.HasPrefix(a, "--vip-state="):
			v, err := val()
			if err != nil {
				return o, err
			}
			o.statePath = v
		case a == "--iptables-bin" || strings.HasPrefix(a, "--iptables-bin="):
			v, err := val()
			if err != nil {
				return o, err
			}
			v = strings.TrimSpace(v)
			if v == "" {
				return o, errors.New("empty --iptables-bin")
			}
			o.iptablesBin = v
		case a == "--ping-bin" || strings.HasPrefix(a, "--ping-bin="):
			v, err := val()
			if err != nil {
				return o, err
			}
			v = strings.TrimSpace(v)
			if v == "" {
				return o, errors.New("empty --ping-bin")
			}
			o.pingBin = v
		default:
			return o, fmt.Errorf("unknown argument %q", a)
		}
	}
	return o, nil
}

// execVIPProbeCommand 真实执行 iptables/ping（用同一个可执行文件参数；PATH 解析在 exec.Command）。
// 非 0 退出返回 (stdout, exitCode, true)；只有启动失败返回 started=false。
func execVIPProbeCommand(bin string, args ...string) (string, int, bool) {
	out, err := exec.Command(bin, args...).Output()
	if err == nil {
		return string(out), 0, true
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return string(out), ee.ExitCode(), true
	}
	return "", -1, false
}

// vipForwardEnabled 读 config.conf 的最后一个 VIP_FORWARD= 行：
// 去掉值里的空格、CR、双引号后等于 "1" 才启用（等价旧 shell 的 sed|tail|tr|case）。
// 文件缺失/不可读 → false。
func vipForwardEnabled(confPath string) bool {
	if confPath == "" {
		return false
	}
	b, err := os.ReadFile(confPath)
	if err != nil {
		return false
	}
	enabled := false
	for _, line := range strings.Split(string(b), "\n") {
		if !strings.HasPrefix(line, "VIP_FORWARD=") {
			continue
		}
		v := strings.TrimPrefix(line, "VIP_FORWARD=")
		v = strings.NewReplacer(" ", "", "\r", "", `"`, "").Replace(v)
		enabled = v == "1"
	}
	return enabled
}

// vipRulePresent：等价旧 shell 的 vip_rule_present（输入是 `iptables -t nat -S` 原始 stdout；
// 这里一并做 `tr -d '"'`，兼容带引号的注释）。新注释 ahctl-vip 与旧 ah-vip 都认。
func vipRulePresent(rules string) bool {
	rules = strings.ReplaceAll(rules, `"`, "")
	return strings.Contains(rules, "--comment ahctl-vip") || strings.Contains(rules, "--comment ah-vip")
}

// vipTargetFromState：等价 `head -1 "$VIP_STATE" | cut -d'|' -f3`：
// 取首行（到第一个 '\n'）；无 '|' 时 cut 输出整行；有 '|' 但不足 3 段输出空串。
func vipTargetFromState(content string) string {
	line := content
	if i := strings.IndexByte(line, '\n'); i >= 0 {
		line = line[:i]
	}
	if !strings.Contains(line, "|") {
		return line
	}
	parts := strings.Split(line, "|")
	if len(parts) >= 3 {
		return parts[2]
	}
	return ""
}

// vipTargetValid：与旧 shell 的 case 空值或含 [0-9.] 以外字符 → VIP_OK=0 一致 —— 非空且只含数字/点。
func vipTargetValid(target string) bool {
	if target == "" {
		return false
	}
	for i := 0; i < len(target); i++ {
		c := target[i]
		if (c < '0' || c > '9') && c != '.' {
			return false
		}
	}
	return true
}

// vipStateFileExists：同旧 shell 的 `[ -f "$VIP_STATE" ]` —— 存在且是普通文件
// （符号链接跟随到普通文件也算；目录/FIFO/设备不算）。
func vipStateFileExists(path string) bool {
	if path == "" {
		return false
	}
	st, err := os.Stat(path)
	return err == nil && st.Mode().IsRegular()
}

// readFileOrEmpty：读不到就当空内容（同旧 shell 的 head 2>/dev/null）。
func readFileOrEmpty(path string) string {
	if path == "" {
		return ""
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return string(b)
}

// probeVIP 执行 VIP 启用判定、nat 规则检查、target 解析与 ping（与旧 shell probe_vip 的探测段一致）。
// 返回 error 仅表示「iptables/ping 无法启动」；disabled/rule missing/target invalid/ping failed 都是结果。
func probeVIP(o vipProbeOptions) (vipProbeResult, error) {
	run := o.runCmd
	if run == nil {
		run = execVIPProbeCommand
	}
	enabled := vipForwardEnabled(o.confPath) || vipStateFileExists(o.statePath)
	if !enabled {
		return vipProbeResult{OK: true, Why: vipWhyDisabled}, nil
	}
	rulesOut, _, started := run(o.iptablesBin, "-w", "5", "-t", "nat", "-S")
	if !started {
		return vipProbeResult{}, fmt.Errorf("cannot run iptables (%s)", o.iptablesBin)
	}
	if !vipRulePresent(rulesOut) {
		return vipProbeResult{OK: false, Why: vipWhyRuleMissing}, nil
	}
	target := vipTargetFromState(readFileOrEmpty(o.statePath))
	if !vipTargetValid(target) {
		return vipProbeResult{OK: false, Target: target, Why: vipWhyTargetInvalid}, nil
	}
	_, rc, started := run(o.pingBin, "-c", "1", "-W", "1", target)
	if !started {
		return vipProbeResult{}, fmt.Errorf("cannot run ping (%s)", o.pingBin)
	}
	if rc == 0 {
		return vipProbeResult{OK: true, Target: target, Why: vipWhyOK}, nil
	}
	return vipProbeResult{OK: false, Target: target, Why: vipWhyPingFailed}, nil
}

// formatVIPProbeResult 输出固定 3 行 KV（trailing newline）：
//
//	vip_ok=0|1\nvip_target=<target>\nvip_why=<why>\n
func formatVIPProbeResult(r vipProbeResult) string {
	ok := 0
	if r.OK {
		ok = 1
	}
	return fmt.Sprintf("vip_ok=%d\nvip_target=%s\nvip_why=%s\n", ok, r.Target, r.Why)
}

// runVIPProbeCLI 处理 `ah-netd vipprobe ...`：
//   - 0：判定完成，stdout 3 行 KV 总是可解析（vip_ok=1 或 0）；
//   - 1：iptables/ping 无法启动或写 stdout 失败，stderr 有原因；
//   - 2：参数错（stderr）。
func runVIPProbeCLI(args []string) int {
	return runVIPProbeCLIWith(args, nil)
}

// runVIPProbeCLIWith 同 runVIPProbeCLI，但允许单测注入 fake iptables/ping（run == nil 时走真实 exec）。
func runVIPProbeCLIWith(args []string, run vipProbeRunner) int {
	o, err := parseVIPProbeArgs(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "vipprobe: %v\n", err)
		return 2
	}
	if run != nil {
		o.runCmd = run
	}
	res, err := probeVIP(o)
	if err != nil {
		fmt.Fprintf(os.Stderr, "vipprobe: %v\n", err)
		return 1
	}
	if _, err := os.Stdout.WriteString(formatVIPProbeResult(res)); err != nil {
		fmt.Fprintf(os.Stderr, "vipprobe: %v\n", err)
		return 1
	}
	return 0
}
