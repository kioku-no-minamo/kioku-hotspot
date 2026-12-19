// src/ahnetd/pathprobe.go —— 客户端视角路径探针（阶段 2d：从 stabilityd.probe_path 的 ip 查询 + 判定迁入 Go）
//
// 背景（docs/39 §6 / docs/45）：stabilityd.probe_path 此前每拍：
//
//	rules=$(ip -4 rule show 2>/dev/null)
//	src=$(nl_client_src "$ifc")          # ip neigh show dev <ifc>，邻居为空时退回网段 .100
//	out=$(ip route get 1.1.1.1 from "$src" iif "$ifc" 2>/dev/null | head -1)
//	... 按「期望 relay/direct + 20450 规则 + dev」分类 relay/direct/weak/unknown ...
//
// 阶段 2d 把「ip 查询执行 + 分类判定」搬进 Go `ah-netd pathprobe`；**状态机仍在 shell**：
// PATH_TS/PATH_OK/CLIENT_PATH/CLIENT_SRC/PATH_WHY 的落值、PATH_FAILS 计数（ok→0，weak→+1）、
// net.json/日志/事件，以及 IFACES 为空时「no share iface」早退（不改 PATH_FAILS）全部保留在 probe_path。
//
//	ah-netd pathprobe --ifaces "wlan2 usb0" --health up --tun-ready 1 --latch 0
//
// 输入（与 shell 现有变量一一对应）：
//   - --ifaces     空格分隔的共享接口列表（IFACES）；空 = 无可探接口（输出 unknown / no share iface）
//   - --health     HEALTH_STATE（只有 "up" 才可能期望 relay；缺省 unknown）
//   - --tun-ready  P_TUN_READY（"1" 才可能期望 relay；缺省 0）
//   - --latch      FAILOPEN_LATCH（"0" 才可能期望 relay；缺省 0）
//   - --ip-bin     ip 可执行文件；缺省 $AH_IP_BIN，再退回 PATH 的 "ip"
//     期望语义与旧 shell 完全一致：expected=relay 当且仅当 health=up && tun-ready=1 && latch=0；
//     其余一律 expected=direct。
//
// 执行（全部经同一个 ip 可执行文件；stderr 丢弃，非 0 退出按空 stdout 处理 —— 同旧 shell 的 2>/dev/null）：
//  1. ip -4 rule show                            → 是否有 "20450:"，且其后出现 "iif <ifc> "
//  2. ip neigh show dev <ifc>                    → 首行首字段为 [0-9.]+ 且含 lladdr 的地址（nl_client_src 第 1 步）
//  3. ip -4 addr show（仅邻居为空时查一次）       → 首个非 /32 地址所在网段 .100（nl_client_src 第 2 步）
//  4. ip route get 1.1.1.1 from <src> iif <ifc>  → 首行 "dev" 后一个字段
//
// 判定（与旧 shell 逐字一致，含 → 与中文提示）：
//   - expected=relay：has204 && dev=sb0 → relay / "<ifc>: <src> → sb0 (20450)"；
//     否则 weak / "<ifc>: <src> → <dev> (期望 sb0/20450，实际 20450=<0|1>)"，并 break。
//   - expected=direct：!has204 && dev!=sb0 → direct / "<ifc>: <src> → <dev> (直连兜底)"；
//     否则 weak / "<ifc>: <src> → <dev> (期望直连，实际 20450=<0|1>)"，并 break。
//   - 循环控制同旧 shell 的 `[ "$weak" = 0 ] || break`：成功（relay/direct）继续下一个 iface，
//     最后一个成功 iface 的结果生效；第一次 weak 立即 break（保留该 iface 的 src/why）。
//   - 所有 iface 都没有 src、或 ip route get 首行没有 dev → unknown / "no client src"，path_ok=1。
//   - 其余 path_ok=1；weak → path_ok=0。
//
// stdout 固定 4 行 KV（shell 用 while IFS='=' read -r k v 解析；path_why 可含 '=' 与空格）：
//
//	path_ok=1
//	client_path=relay
//	client_src=10.133.16.207
//	path_why=wlan2: 10.133.16.207 → sb0 (20450)
//
// 退出码：
//   - 0：探测完成 —— path_ok=1 或 path_ok=0 都是有效结果，stdout 总是可解析；
//   - 2：参数错（stderr 有原因，无 stdout）；
//   - 1：ip 无法启动（缺 ip/不可执行）或写 stdout 失败（stderr 有原因）→ shell 回落旧 shell 实现。
//     只有「连 ip 都跑不起来」才算执行失败；ip 非 0 退出（设备/规则不存在等）按旧 shell 的空输出处理，
//     属探测结果，不回落（否则一次真实 weak 会重复两次 ip 查询）。
//
// 只标准库（os/exec）；不直接写内核策略（只做只读 ip 查询）。
package main

import (
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
)

const (
	pathProbeTargetIP  = "1.1.1.1"
	pathProbe20450Mark = "20450:"
	pathProbeSBDev     = "sb0"
)

// pathIPRunner 执行一条 ip 子命令：返回 stdout 与「进程是否成功启动」。
// 退出码非 0 不算执行失败（旧 shell 静默按空 stdout 处理）；启动失败才返回 started=false。
type pathIPRunner func(args ...string) (stdout string, started bool)

// pathProbeOptions 是路径探针的全部输入（CLI flags 或单测直接构造）。
type pathProbeOptions struct {
	ifaces   []string
	health   string
	tunReady string // "0"|"1"
	latch    string // "0"|"1"
	ipBin    string
	ipRun    pathIPRunner // 仅测试注入用；nil = 真 exec ipBin
}

// pathProbeResult 是路径探针的判定结果（与 shell 变量同名映射）。
type pathProbeResult struct {
	OK         bool
	ClientPath string // relay|direct|weak|unknown
	ClientSrc  string
	Why        string
}

// parsePathProbeArgs 解析 `ah-netd pathprobe ...` 参数；未知参数/坏值返回 error（CLI exit 2）。
func parsePathProbeArgs(args []string) (pathProbeOptions, error) {
	o := pathProbeOptions{
		health:   "unknown",
		tunReady: "0",
		latch:    "0",
		ipBin:    strings.TrimSpace(os.Getenv("AH_IP_BIN")),
	}
	if o.ipBin == "" {
		o.ipBin = "ip"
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
		case a == "--ifaces" || strings.HasPrefix(a, "--ifaces="):
			v, err := val()
			if err != nil {
				return o, err
			}
			o.ifaces = strings.Fields(v)
		case a == "--health" || strings.HasPrefix(a, "--health="):
			v, err := val()
			if err != nil {
				return o, err
			}
			o.health = strings.TrimSpace(v)
		case a == "--tun-ready" || strings.HasPrefix(a, "--tun-ready="):
			v, err := val()
			if err != nil {
				return o, err
			}
			if v != "0" && v != "1" {
				return o, fmt.Errorf("invalid --tun-ready %q (want 0 or 1)", v)
			}
			o.tunReady = v
		case a == "--latch" || strings.HasPrefix(a, "--latch="):
			v, err := val()
			if err != nil {
				return o, err
			}
			if v != "0" && v != "1" {
				return o, fmt.Errorf("invalid --latch %q (want 0 or 1)", v)
			}
			o.latch = v
		case a == "--ip-bin" || strings.HasPrefix(a, "--ip-bin="):
			v, err := val()
			if err != nil {
				return o, err
			}
			v = strings.TrimSpace(v)
			if v == "" {
				return o, errors.New("empty --ip-bin")
			}
			o.ipBin = v
		default:
			return o, fmt.Errorf("unknown argument %q", a)
		}
	}
	return o, nil
}

// execPathIP 真实执行 ip 子命令（用同一个二进制，PATH 解析在 exec.Command 内完成）。
// 退出码非 0 不算「执行失败」：返回已捕获的 stdout（通常为空）且 started=true。
func execPathIP(bin string) pathIPRunner {
	return func(args ...string) (string, bool) {
		out, err := exec.Command(bin, args...).Output()
		if err == nil {
			return string(out), true
		}
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			// 旧 shell 对 ip 的非 0 退出静默（2>/dev/null），把 stdout 当结果继续解析。
			return string(out), true
		}
		return "", false
	}
}

// pathProbeExpectedRelay：与旧 shell 的 expected 判定逐字一致。
func pathProbeExpectedRelay(health, tunReady, latch string) bool {
	return health == "up" && tunReady == "1" && latch == "0"
}

// pathRulesHave20450：等价于旧 shell 的
//
//	case "$rules" in *"20450:"*"iif $ifc "*) has204=1 ;;
//
// 要求 "20450:" 在前，且它之后出现 "iif <ifc> "（带尾随空格；避免 wlan2 误配 wlan20）。
func pathRulesHave20450(rules, ifc string) bool {
	i := strings.Index(rules, pathProbe20450Mark)
	if i < 0 {
		return false
	}
	return strings.Contains(rules[i:], "iif "+ifc+" ")
}

// pathDigitsDots：与 awk 的 /^[0-9.]+$/ 一致（不额外校验 IPv4 合法性；最终由 ip route get 判定）。
func pathDigitsDots(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < '0' || c > '9') && c != '.' {
			return false
		}
	}
	return true
}

// pathNeighborSrc：nl_client_src 第 1 步。
// awk '$1 ~ /^[0-9.]+$/ && $0 ~ /lladdr/ { print $1; exit }' → 首个匹配行的首字段。
func pathNeighborSrc(out string) string {
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(line)
		if len(f) == 0 || !pathDigitsDots(f[0]) || !strings.Contains(line, "lladdr") {
			continue
		}
		return f[0]
	}
	return ""
}

// pathAddrHeaderIfc：模拟 nl_addr_rows 的 `/^[0-9]+: [^:]+:/` 头行解析（ifc = $2 去掉尾随 ':'）。
func pathAddrHeaderIfc(line string) (string, bool) {
	i := 0
	for i < len(line) && line[i] >= '0' && line[i] <= '9' {
		i++
	}
	if i == 0 || i+2 > len(line) || line[i] != ':' || line[i+1] != ' ' {
		return "", false
	}
	f := strings.Fields(line)
	if len(f) < 2 || !strings.HasSuffix(f[1], ":") {
		return "", false
	}
	name := strings.TrimSuffix(f[1], ":")
	if name == "" {
		return "", false
	}
	return name, true
}

// pathFallbackClientSrc：nl_client_src 第 2 步 —— 从 `ip -4 addr show` 输出里找 ifc 的首个非 /32 地址，
// 取所在网段的 .100。逐行状态机与 nl_addr_rows 一致：头行设当前 iface，inet 行含 dev 时以 dev 为准。
func pathFallbackClientSrc(addrOut, want string) string {
	cur := ""
	for _, line := range strings.Split(addrOut, "\n") {
		if ifc, ok := pathAddrHeaderIfc(line); ok {
			cur = ifc
			continue
		}
		if !strings.HasPrefix(strings.TrimLeft(line, " \t"), "inet ") {
			continue
		}
		f := strings.Fields(line)
		if len(f) < 2 || f[0] != "inet" {
			continue
		}
		dev := cur
		for i := 0; i+1 < len(f); i++ {
			if f[i] == "dev" {
				dev = f[i+1]
			}
		}
		if dev == "" || dev != want {
			continue
		}
		cidr := f[1]
		ipPart := cidr
		pfxPart := ""
		if j := strings.IndexByte(cidr, '/'); j >= 0 {
			ipPart = cidr[:j]
			pfxPart = cidr[j+1:]
		}
		if ipPart == "" || pfxPart == "" || pfxPart == "32" {
			continue
		}
		ip := net.ParseIP(ipPart)
		if ip == nil {
			continue
		}
		v4 := ip.To4()
		if v4 == nil {
			continue
		}
		pfx, err := strconv.Atoi(pfxPart)
		if err != nil || pfx < 0 || pfx > 32 {
			continue
		}
		v := uint64(v4[0])<<24 | uint64(v4[1])<<16 | uint64(v4[2])<<8 | uint64(v4[3])
		blk := uint64(1) << uint(32-pfx)
		base := (v / blk) * blk
		return fmt.Sprintf("%d.%d.%d.100", byte(base>>24), byte(base>>16), byte(base>>8))
	}
	return ""
}

// pathRouteDev：与旧 shell 的 awk 一致 —— 取首行第一个 "dev" 后的字段；无 dev 返回空。
func pathRouteDev(out string) string {
	line := out
	if i := strings.IndexByte(line, '\n'); i >= 0 {
		line = line[:i]
	}
	f := strings.Fields(line)
	for i := 0; i+1 < len(f); i++ {
		if f[i] == "dev" {
			return f[i+1]
		}
	}
	return ""
}

// pathProbeClientSrc 选一个 iface 的客户端源地址（对应 nl_client_src "$ifc"）。
// 第 1 步 ip neigh；为空再懒加载一次 ip -4 addr show 取网段 .100。
// 返回 (src, started)：started=false 表示 ip 无法启动（由 probePath 转成 exit 1 → shell 回落）。
func pathProbeClientSrc(run pathIPRunner, ifc string, addrOut *string, addrLoaded, addrStarted *bool) (string, bool) {
	neigh, started := run("neigh", "show", "dev", ifc)
	if !started {
		return "", false
	}
	if src := pathNeighborSrc(neigh); src != "" {
		return src, true
	}
	if !*addrLoaded {
		*addrLoaded = true
		out, ok := run("-4", "addr", "show")
		*addrOut, *addrStarted = out, ok
	}
	if !*addrStarted {
		return "", false
	}
	return pathFallbackClientSrc(*addrOut, ifc), true
}

// probePath 执行 ip 查询并给出 relay/direct/weak/unknown 判定（与旧 shell probe_path 的循环/分类逐字一致）。
// 返回 error 仅表示「ip 无法启动」——不是 weak；weak/direct/unknown 都是正常结果（err=nil）。
func probePath(o pathProbeOptions) (pathProbeResult, error) {
	res := pathProbeResult{OK: true, ClientPath: "unknown"}
	if len(o.ifaces) == 0 {
		res.Why = "no share iface"
		return res, nil
	}
	run := o.ipRun
	if run == nil {
		run = execPathIP(o.ipBin)
	}
	rules, started := run("-4", "rule", "show")
	if !started {
		return res, fmt.Errorf("cannot run ip (%s)", o.ipBin)
	}
	expectedRelay := pathProbeExpectedRelay(o.health, o.tunReady, o.latch)

	var (
		addrOut     string
		addrLoaded  bool
		addrStarted = true
		any         bool
		weak        bool
	)
	for _, ifc := range o.ifaces {
		src, ok := pathProbeClientSrc(run, ifc, &addrOut, &addrLoaded, &addrStarted)
		if !ok {
			return res, fmt.Errorf("cannot run ip (%s)", o.ipBin)
		}
		if src == "" {
			continue
		}
		out, ok := run("route", "get", pathProbeTargetIP, "from", src, "iif", ifc)
		if !ok {
			return res, fmt.Errorf("cannot run ip (%s)", o.ipBin)
		}
		dev := pathRouteDev(out)
		if dev == "" {
			continue
		}
		any = true
		res.ClientSrc = src
		has204 := pathRulesHave20450(rules, ifc)
		has204v := 0
		if has204 {
			has204v = 1
		}
		if expectedRelay {
			if has204 && dev == pathProbeSBDev {
				res.ClientPath = "relay"
				res.Why = fmt.Sprintf("%s: %s → sb0 (20450)", ifc, src)
			} else {
				weak = true
				res.ClientPath = "weak"
				res.Why = fmt.Sprintf("%s: %s → %s (期望 sb0/20450，实际 20450=%d)", ifc, src, dev, has204v)
			}
		} else {
			if !has204 && dev != pathProbeSBDev {
				res.ClientPath = "direct"
				res.Why = fmt.Sprintf("%s: %s → %s (直连兜底)", ifc, src, dev)
			} else {
				weak = true
				res.ClientPath = "weak"
				res.Why = fmt.Sprintf("%s: %s → %s (期望直连，实际 20450=%d)", ifc, src, dev, has204v)
			}
		}
		if weak {
			break
		}
	}
	if !any {
		res.ClientPath = "unknown"
		res.Why = "no client src"
		res.OK = true
	} else if weak {
		res.OK = false
	}
	return res, nil
}

// formatPathProbeResult 输出固定 4 行 KV（trailing newline）：
//
//	path_ok=0|1\nclient_path=relay|direct|weak|unknown\nclient_src=<src>\npath_why=<text>\n
func formatPathProbeResult(r pathProbeResult) string {
	ok := 0
	if r.OK {
		ok = 1
	}
	return fmt.Sprintf("path_ok=%d\nclient_path=%s\nclient_src=%s\npath_why=%s\n", ok, r.ClientPath, r.ClientSrc, r.Why)
}

// runPathProbeCLI 处理 `ah-netd pathprobe ...`：
//   - 0：探测完成，stdout 4 行 KV 总是可解析（path_ok=1 或 0）；
//   - 1：ip 无法启动 / 写 stdout 失败，stderr 有原因；
//   - 2：参数错（stderr）。
func runPathProbeCLI(args []string) int {
	return runPathProbeCLIWith(args, nil)
}

// runPathProbeCLIWith 同 runPathProbeCLI，但允许单测注入 fake ip（run == nil 时走真实 exec）。
func runPathProbeCLIWith(args []string, run pathIPRunner) int {
	o, err := parsePathProbeArgs(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "pathprobe: %v\n", err)
		return 2
	}
	if run != nil {
		o.ipRun = run
	}
	res, err := probePath(o)
	if err != nil {
		fmt.Fprintf(os.Stderr, "pathprobe: %v\n", err)
		return 1
	}
	if _, err := os.Stdout.WriteString(formatPathProbeResult(res)); err != nil {
		fmt.Fprintf(os.Stderr, "pathprobe: %v\n", err)
		return 1
	}
	return 0
}
