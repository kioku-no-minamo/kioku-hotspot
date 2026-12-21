// src/ahnetd/dnswatch.go —— 5353 DNS 看门狗（1.84：从 stabilityd shell 迁入 Go ah-netd 的第一阶段）
//
// 背景（docs/33 §看门狗、docs/36 §7）：1.79 起 stabilityd 里有一个后台 shell 子循环
// `dns_stop_watch_loop`，每 0.25s 检查 5353 dnsmasq 是否 T/t 冻结；每 0.5s 读 ss 的
// 192.168.1.1:5353 Recv-Q，连续 4 次 ≥512B 判 S 状态挂死；每 ~2s 看系统 dns_tether 是否
// 重生。1.84 第一阶段把这三个检查搬进常驻 Go `ah-netd`（本文件）：
//   - 直接读 /proc/<dns.pid>/stat 状态（无 awk fork）；读 /proc/net/udp 的 5353 rx_queue
//     （无 ss/awk fork）；扫 /proc/<pid>/cmdline 找 dns_tether（无 pgrep fork）；
//   - 触发语义与 shell 完全一致：T/t 立即（2s 内最多一次）；S-hang 2s 采样门控 + 4 次
//     连续 ≥512B；tether guard 每 8 拍（≈2s，距上次 ≥5s）且 NETMON=1、NETMON_DNS=1、
//     无 ah_dhcpdns.native 抑制；
//   - 共享去重 dns.restart_req（3s 窗口，O_EXCL 等效 set -C）、写 dns.watch_restart、
//     追加 dns_stopped_watch 事件（events-YYYY-MM-DD.jsonl）、日志沿用
//     `[stabilityd] ⚠ dnsstop-watch: ...`（便于现有 drill/grep 识别）、detached 调
//     `netmon.sh dns restart`；
//   - **心跳 / shell 兜底**：Go 原子写 `ah_net/dns.watch_go`（epoch）；stabilityd 的
//     shell 看门狗看到 ≤3s 新鲜心跳就只 sleep 不检查；心跳过期/不存在时自动恢复原 shell
//     逻辑。ah-netd 没跑/被 --check 回退到 shell netwatch 时，shell 看门狗照常工作。
//   - 开关：AH_DNS_WATCH=0 关闭 Go watchdog（不写心跳 → shell 兜底立即接管）。
//
// 1.92（docs/46）：S-hang/T 触发时（重启前）抓一份只读上下文，写入**新事件** dns_watch_context
// 与日志 `⚠ dnsstop-watch: ctx ...`（pid/state/wchan/io/loadavg/MemAvailable/dns.log 大小/net.json）。
// 不改 dns_stopped_watch 既有 detail，也不改 T 立即、claim 去重、S-hang 突发 force_fb 与 gating 逻辑；
// 任何上下文读取失败只回退为 "-"（/proc/<pid>/io、wchan 在设备上可能不可读）。
//
// 1.95（docs/57）：dns_watch_context 在既有字段末尾追加 dnslog_tail（dns.log 末尾 1–3 条 query/reply 行，
// 空白压 "_"、行间 "|"、单 token；空/缺文件 "-"）；旧字段/顺序与 dns_stopped_watch detail 不变。
//
// 2.01（docs/69）：tick 节流（CPU 优化，不改变触发语义）——
//   - config 实时 gate：启动读一次，之后距上次读 ≥2s 才重读（默认 250ms tick → 约每 8 拍）；
//     NETMON/NETMON_DNS 变化最多延迟约 2s（+1 拍抖动）生效；
//   - 心跳：启动写一次，之后距上次写 ≥1s 才写（默认 → 约每 4 拍）；退出删心跳不变；
//   - 若 AH_DNS_WATCH_TICK_MS 被调到 >1s，另起 1s housekeeping ticker 只做“到期重读 config +
//     到期写心跳”，step 仍按 cfg.tick，保证任意允许 tick 下心跳都远小于 shell 的 3s 新鲜窗口；
//   - T/t、偶数拍 recvQ、guardEvery 的拍数与判定在 step 内原样保留（S-hang 时延不退化）。
//
// 测试：dnswatch_test.go 用 fake /proc、fake netDir 与注入的 now/spawn/ensure，不碰设备。
// 设备验证由 lead 做（/proc/net/udp rx_queue 与 ss Recv-Q 的一致性已按设备实测格式：
//
//	0101A8C0:14E9 00000000:0000 07 00000000:00000200 ...
//
// 第四个字段 tx_queue:rx_queue 的 rx_queue 即 Recv-Q，单位字节）。
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const (
	dnsWatchPort           = 5353
	dnsWatchDefaultBytes   = 512
	dnsWatchDefaultChecks  = 4
	dnsWatchDefaultGuard   = 8
	dnsWatchClaimWindow    = 3
	dnsWatchHeartbeatFresh = 3
	dnsWatchDefaultTickMS  = 250
	// 2.01：config 重读 / 心跳写入的节流间隔（epoch 秒；按时间而非拍数，任意 tick 语义稳定）。
	dnsWatchConfigReloadSec = 2
	dnsWatchHeartbeatSec    = 1
	// 1.87：S-hang 突发升级（3 次/5 分钟内 → 写 dns.force_fb 120s，切 223.5.5.5 直连上游）。
	// 1.89：docs/42 lab 证实 strict-order 慢主上游可让 1s 探针连续失败；阈值下调为 2 次/5 分钟，
	//       首对 23:10:25/23:13:40 就会升级（原阈值 3 次要等到 23:17:09，晚 ~3.5 分钟）。
	dnsWatchSHangBurstWindow = 300
	dnsWatchSHangBurstCount  = 2
	dnsWatchFallbackTTL      = 120
	// 1.95：dns_watch_context 的 dnslog_tail（最后 1–3 条非空 query/reply 行；空白压 "_"、"|" 连接；
	// 合并后超过 160 字节只留末尾，保留最新查询/回复）。
	dnsWatchLogTailLines     = 3
	dnsWatchLogTailMax       = 160
	dnsWatchTetherLogMessage = "⚠ dnsstop-watch: system dns_tether reappeared → dhcpdns ensure (write DHCP DNS then stop)"
)

type dnsWatchConfig struct {
	enabled      bool
	modDir       string
	netDir       string
	stateDir     string
	logPath      string
	configPath   string
	netmon       string
	dhcpdns      string
	inhibitPath  string
	heartbeat    string
	restartReq   string
	watchRestart string
	forceFb      string
	fallbackTTL  int
	fallbackDNS  string
	procRoot     string
	netmonOn     bool
	netmonDNS    bool
	qBytes       int
	qChecks      int
	guardEvery   int
	tick         time.Duration
}

// readConfigKV 是极简 config.conf 读取（只服务 watchdog 需要的 NETMON/NETMON_DNS/阈值）。
// 不执行 shell，不展开引号；`KEY=value` 最后一个同名键生效，去掉成对单/双引号与行尾 CR。
func readConfigKV(path string) map[string]string {
	m := map[string]string{}
	b, err := os.ReadFile(path)
	if err != nil {
		return m
	}
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimRight(line, "\r")
		t := strings.TrimSpace(line)
		if t == "" || strings.HasPrefix(t, "#") {
			continue
		}
		i := strings.IndexByte(t, '=')
		if i <= 0 {
			continue
		}
		k := strings.TrimSpace(t[:i])
		v := strings.TrimSpace(t[i+1:])
		if len(v) >= 2 && ((v[0] == '"' && v[len(v)-1] == '"') || (v[0] == '\'' && v[len(v)-1] == '\'')) {
			v = v[1 : len(v)-1]
		}
		if k != "" {
			m[k] = v
		}
	}
	return m
}

func cfgBoolOn(m map[string]string, key string, def bool) bool {
	v, ok := m[key]
	if !ok {
		return def
	}
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "", "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	}
	return def
}

func cfgInt(m map[string]string, key string, def, min, max int) int {
	n, err := strconv.Atoi(strings.TrimSpace(m[key]))
	if err != nil || n < min || n > max {
		return def
	}
	return n
}

func envBoolOff(key string) bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(key))) {
	case "0", "off", "false", "no":
		return true
	}
	return false
}

func loadDNSWatchConfig(base *config) dnsWatchConfig {
	modDir := base.modDir
	if modDir == "" {
		modDir = defaultModDir
	}
	netDir := envOr("AH_NET_DIR", "/data/local/tmp/ah_net")
	stateDir := envOr("AH_STATE_DIR", defaultStateDir)
	configPath := envOr("AH_CONFIG", filepath.Join(modDir, "config.conf"))
	kv := readConfigKV(configPath)
	cfg := dnsWatchConfig{
		enabled:      !envBoolOff("AH_DNS_WATCH"),
		modDir:       modDir,
		netDir:       netDir,
		stateDir:     stateDir,
		logPath:      base.logPath,
		configPath:   configPath,
		netmon:       envOr("AH_NETMON_BIN", filepath.Join(modDir, "tools", "netmon.sh")),
		dhcpdns:      envOr("AH_DHCPDNS_BIN", filepath.Join(modDir, "tools", "dhcpdns.sh")),
		inhibitPath:  envOr("AH_DHCPDNS_NATIVE", "/data/local/tmp/ah_dhcpdns.native"),
		heartbeat:    filepath.Join(netDir, "dns.watch_go"),
		restartReq:   filepath.Join(netDir, "dns.restart_req"),
		watchRestart: filepath.Join(netDir, "dns.watch_restart"),
		forceFb:      filepath.Join(netDir, "dns.force_fb"),
		fallbackTTL: envInt("AH_DNS_WATCH_FALLBACK_TTL",
			cfgInt(kv, "DNS_FALLBACK_TTL", dnsWatchFallbackTTL, 1, 86400), 1, 86400),
		fallbackDNS: kvString(kv, "VPN_SHARE_DNS_FALLBACK", "223.5.5.5"),
		procRoot:    envOr("AH_DNS_WATCH_PROC", "/proc"),
		netmonOn:    cfgBoolOn(kv, "NETMON", true),
		netmonDNS:   cfgBoolOn(kv, "NETMON_DNS", true),
		qBytes: envInt("AH_DNS_WATCH_Q_BYTES",
			cfgInt(kv, "DNS_WATCH_Q_BYTES", dnsWatchDefaultBytes, 1, 1<<30), 1, 1<<30),
		qChecks: envInt("AH_DNS_WATCH_Q_CHECKS",
			cfgInt(kv, "DNS_WATCH_Q_CHECKS", dnsWatchDefaultChecks, 1, 1000), 1, 1000),
		guardEvery: envInt("AH_DNS_WATCH_GUARD_EVERY",
			cfgInt(kv, "DNS_TETHER_GUARD_EVERY", dnsWatchDefaultGuard, 1, 100000), 1, 100000),
		tick: time.Duration(envInt("AH_DNS_WATCH_TICK_MS", dnsWatchDefaultTickMS, 20, 5000)) * time.Millisecond,
	}
	if cfg.logPath == "" {
		cfg.logPath = defaultLog
	}
	return cfg
}

// dnsWatchConfigActive 读实时 config：NETMON=1 且 NETMON_DNS=1 才允许看门狗触发重启。
// 1.91：NETMON_DNS=0（模块 DNS 关闭）时，Go 看门狗不能把 5353 再拉回来（stabilityd 同理）；
// 文件缺失/未配置该键时回落启动时的 cfg.netmonDNS，保持旧测试行为。
func dnsWatchConfigActive(configPath string, fallback bool) bool {
	if configPath == "" {
		return fallback
	}
	if _, err := os.Stat(configPath); err != nil {
		return fallback
	}
	kv := readConfigKV(configPath)
	return cfgBoolOn(kv, "NETMON", true) && cfgBoolOn(kv, "NETMON_DNS", true)
}

// readDNSWatchPID 读 $NETMON_DIR/dns.pid；缺失/非法返回 0。
func readDNSWatchPID(netDir string) int {
	b, err := os.ReadFile(filepath.Join(netDir, "dns.pid"))
	if err != nil {
		return 0
	}
	p, err := strconv.Atoi(strings.TrimSpace(string(b)))
	if err != nil || p <= 0 {
		return 0
	}
	return p
}

// readProcStateFrom 从 fake/real procRoot 读 /proc/<pid>/stat 状态字段（comm 从最后一个 ") " 切）。
func readProcStateFrom(procRoot string, pid int) (string, bool) {
	if pid <= 0 {
		return "", false
	}
	b, err := os.ReadFile(filepath.Join(procRoot, strconv.Itoa(pid), "stat"))
	if err != nil {
		return "", false
	}
	s := string(b)
	i := strings.LastIndex(s, ") ")
	if i < 0 {
		return "", false
	}
	f := strings.Fields(s[i+2:])
	if len(f) == 0 {
		return "", false
	}
	return f[0], true
}

// dashIfEmpty 把上下文值压成单个 token（换行/空白→下划线）；空值输出 "-"，保证事件/日志单行可解析。
func dashIfEmpty(s string) string {
	if t := strings.Join(strings.Fields(s), "_"); t != "" {
		return t
	}
	return "-"
}

// readProcWchanFrom 读 /proc/<pid>/wchan（fake/real procRoot）。缺失/空文件返回 false；
// 内核可能给出 "0"（正在运行、未睡眠），保留原值。
func readProcWchanFrom(procRoot string, pid int) (string, bool) {
	if procRoot == "" || pid <= 0 {
		return "", false
	}
	b, err := os.ReadFile(filepath.Join(procRoot, strconv.Itoa(pid), "wchan"))
	if err != nil {
		return "", false
	}
	f := strings.Fields(string(b))
	if len(f) == 0 {
		return "", false
	}
	return f[0], true
}

// readProcIOFrom 读 /proc/<pid>/io 的 rchar/wchar/syscr/syscw（1.92 上下文用）。
// 文件缺失、权限不足（Android 上可能 SELinux 拒绝）或值非十进制数字时容错跳过；调用方输出 "-"。
func readProcIOFrom(procRoot string, pid int) map[string]string {
	out := map[string]string{}
	if procRoot == "" || pid <= 0 {
		return out
	}
	b, err := os.ReadFile(filepath.Join(procRoot, strconv.Itoa(pid), "io"))
	if err != nil {
		return out
	}
	for _, line := range strings.Split(string(b), "\n") {
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		k = strings.TrimSpace(k)
		switch k {
		case "rchar", "wchar", "syscr", "syscw":
			v = strings.TrimSpace(v)
			if _, err := strconv.ParseUint(v, 10, 64); err == nil {
				out[k] = v
			}
		}
	}
	return out
}

// readLoadAvgFrom 读 /proc/loadavg 的 load1/load5/load15；缺失或格式异常返回 false。
func readLoadAvgFrom(procRoot string) (string, string, string, bool) {
	if procRoot == "" {
		return "", "", "", false
	}
	b, err := os.ReadFile(filepath.Join(procRoot, "loadavg"))
	if err != nil {
		return "", "", "", false
	}
	f := strings.Fields(string(b))
	if len(f) < 3 {
		return "", "", "", false
	}
	for _, v := range f[:3] {
		if _, err := strconv.ParseFloat(v, 64); err != nil {
			return "", "", "", false
		}
	}
	return f[0], f[1], f[2], true
}

// readMemAvailableFrom 读 /proc/meminfo 的 MemAvailable 行，返回 kB 数字串；缺失返回 false。
func readMemAvailableFrom(procRoot string) (string, bool) {
	if procRoot == "" {
		return "", false
	}
	b, err := os.ReadFile(filepath.Join(procRoot, "meminfo"))
	if err != nil {
		return "", false
	}
	for _, line := range strings.Split(string(b), "\n") {
		if !strings.HasPrefix(line, "MemAvailable:") {
			continue
		}
		f := strings.Fields(line)
		if len(f) >= 2 {
			if _, err := strconv.ParseUint(f[1], 10, 64); err == nil {
				return f[1], true
			}
		}
	}
	return "", false
}

// fileSizeBytesString 返回文件大小（字节）的十进制串；缺失/目录/出错返回 false。
func fileSizeBytesString(path string) (string, bool) {
	if path == "" {
		return "", false
	}
	st, err := os.Stat(path)
	if err != nil || st.IsDir() {
		return "", false
	}
	return strconv.FormatInt(st.Size(), 10), true
}

// isDNSLogQueryOrReply 判断 dnsmasq 日志是否为 query/reply 行（dnsmasq: 与 dnsmasq[pid]: 均可）。
// dnslog_tail 只收 query[...] 与 reply ...；forwarded/cached/started 等行不进入上下文。
func isDNSLogQueryOrReply(line string) bool {
	return strings.Contains(line, "query[") || strings.Contains(line, "reply ")
}

// dnsLogTailTokens 把 dns.log 内容压成单 token（1.95，与 stabilityd dns_ctx_dnslog_tail 同口径）：
//   - 取最后 maxLines 条非空 query/reply 行（按日志时间顺序）；
//   - 每条空白压成 "_"；行间用 "|" 连接（无空格）；
//   - 合并后超过 maxBytes 字节时只保留末尾（最新）maxBytes 字节。
//
// 无匹配返回 ""（调用方经 dashIfEmpty 输出 "-"）。
func dnsLogTailTokens(data string, maxLines, maxBytes int) string {
	if maxLines <= 0 {
		return ""
	}
	lines := strings.Split(data, "\n")
	picked := make([]string, 0, maxLines)
	for i := len(lines) - 1; i >= 0 && len(picked) < maxLines; i-- {
		raw := strings.TrimSpace(lines[i])
		if raw == "" || !isDNSLogQueryOrReply(raw) {
			continue
		}
		tok := strings.Join(strings.Fields(raw), "_")
		if tok != "" {
			picked = append(picked, tok)
		}
	}
	if len(picked) == 0 {
		return ""
	}
	// picked 是倒序（最新在前）；翻回日志顺序。
	for i, j := 0, len(picked)-1; i < j; i, j = i+1, j-1 {
		picked[i], picked[j] = picked[j], picked[i]
	}
	tail := strings.Join(picked, "|")
	if maxBytes > 0 && len(tail) > maxBytes {
		tail = tail[len(tail)-maxBytes:]
	}
	return tail
}

// readDNSLogTailFrom 读 netDir/dns.log 末尾 query/reply 行；缺失/空/无匹配返回 ""。
func readDNSLogTailFrom(path string) string {
	if path == "" {
		return ""
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return dnsLogTailTokens(string(b), dnsWatchLogTailLines, dnsWatchLogTailMax)
}

// dnsWatchNetContextKeys 是上下文从 stateDir/net.json 读取的字段（schema 见 conf/schema/net.schema）。
var dnsWatchNetContextKeys = []string{"dns_probe", "dns_fails", "dns_up", "fail_open", "dns_failover", "vpn", "probe_ts"}

// readNetWatchContextFrom 读 stateDir/net.json 的 dns_probe 等字段（只读；缺失/坏 JSON → 空 map）。
// stabilityd 的 state_write 把这些字段都写成字符串；这里同时兼容数字/bool，统一成无引号字符串。
func readNetWatchContextFrom(stateDir string) map[string]string {
	out := map[string]string{}
	if stateDir == "" {
		return out
	}
	b, err := os.ReadFile(filepath.Join(stateDir, "net.json"))
	if err != nil {
		return out
	}
	var m map[string]any
	if err := json.Unmarshal(b, &m); err != nil {
		return out
	}
	for _, k := range dnsWatchNetContextKeys {
		v, ok := m[k]
		if !ok {
			continue
		}
		switch t := v.(type) {
		case string:
			if s := strings.TrimSpace(t); s != "" {
				out[k] = s
			}
		case float64:
			out[k] = strconv.FormatFloat(t, 'f', -1, 64)
		case bool:
			if t {
				out[k] = "1"
			} else {
				out[k] = "0"
			}
		}
	}
	return out
}

// parseUDPRecvQ 解析 /proc/net/udp 文本，返回本地端口为 port 的 socket 的 rx_queue 字节数。
// 行格式：sl local_address rem_address st tx_queue:rx_queue ...；地址/队列均为十六进制。
// 没有匹配行返回 0。若有多行同端口取最大值（正常只有一条 5353）。
func parseUDPRecvQ(data string, port int) int {
	best := 0
	for _, line := range strings.Split(data, "\n") {
		f := strings.Fields(line)
		if len(f) < 5 || f[0] == "sl" {
			continue
		}
		addr := strings.Split(f[1], ":")
		if len(addr) != 2 {
			continue
		}
		p, err := strconv.ParseUint(addr[1], 16, 16)
		if err != nil || int(p) != port {
			continue
		}
		q := strings.SplitN(f[4], ":", 2)
		if len(q) != 2 {
			continue
		}
		rx, err := strconv.ParseUint(q[1], 16, 64)
		if err != nil {
			continue
		}
		if int(rx) > best {
			best = int(rx)
		}
	}
	return best
}

func readUDPRecvQFrom(procRoot string, port int) int {
	b, err := os.ReadFile(filepath.Join(procRoot, "net", "udp"))
	if err != nil {
		return 0
	}
	return parseUDPRecvQ(string(b), port)
}

// tetherRunningInProc 扫 procRoot 的数字子目录，找 dnsmasq 且 cmdline 含 --user dns_tether
// 或 --listen-mark（与 stabilityd dns_tether_running 的判定一致）。
func tetherRunningInProc(procRoot string) bool {
	ents, err := os.ReadDir(procRoot)
	if err != nil {
		return false
	}
	for _, e := range ents {
		if !e.IsDir() {
			continue
		}
		if _, err := strconv.Atoi(e.Name()); err != nil {
			continue
		}
		b, err := os.ReadFile(filepath.Join(procRoot, e.Name(), "cmdline"))
		if err != nil {
			continue
		}
		c := strings.ReplaceAll(string(b), "\x00", " ")
		if strings.Contains(c, "dnsmasq") &&
			(strings.Contains(c, "--user dns_tether") || strings.Contains(c, "--listen-mark ")) {
			return true
		}
	}
	return false
}

// claimDNSRestart 与 shell dns_restart_claim 等价：3s 窗口；陈旧占位先删；O_EXCL 创建。
func claimDNSRestart(path string, now int64) bool {
	last := int64(0)
	exists := false
	if b, err := os.ReadFile(path); err == nil {
		exists = true
		if n, err := strconv.ParseInt(strings.TrimSpace(string(b)), 10, 64); err == nil {
			last = n
		}
	}
	// 损坏/空的占位（last<=0）视为陈旧，先删掉再抢（否则 O_EXCL 永远失败）。
	if exists && last <= 0 {
		_ = os.Remove(path)
		exists = false
	}
	if last > 0 && now-last < dnsWatchClaimWindow {
		return false
	}
	if exists {
		_ = os.Remove(path)
	}
	if dir := filepath.Dir(path); dir != "" && dir != "." {
		_ = os.MkdirAll(dir, 0o755)
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return false
	}
	_, _ = f.WriteString(strconv.FormatInt(now, 10) + "\n")
	_ = f.Close()
	return true
}

// writeFileAtomic 写同目录临时文件再 rename（心跳/标记文件用；避免读者看到半行）。
func writeFileAtomic(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	tmp := fmt.Sprintf("%s.tmp.%d", path, os.Getpid())
	if err := os.WriteFile(tmp, data, mode); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

// kvString 取 config 字符串值，空/缺省回落 def。
func kvString(m map[string]string, key, def string) string {
	if v := strings.TrimSpace(m[key]); v != "" {
		return v
	}
	return def
}

// appendDNSWatchEvent 向 events-YYYY-MM-DD.jsonl 追加一条事件（1.87 起可指定 event 名）。
// 结构与 tools/state.sh 的 state_event 一致：v/ts/event/detail（JSON 合法、单行）。
func appendDNSWatchEvent(stateDir, event string, now int64, detail string) {
	if err := os.MkdirAll(stateDir, 0o755); err != nil {
		return
	}
	ts := time.Unix(now, 0)
	path := filepath.Join(stateDir, "events-"+ts.Format("2006-01-02")+".jsonl")
	ev := struct {
		V      int    `json:"v"`
		TS     int64  `json:"ts"`
		Event  string `json:"event"`
		Detail string `json:"detail"`
	}{1, now, event, detail}
	b, err := json.Marshal(ev)
	if err != nil {
		return
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return
	}
	_, _ = f.Write(append(b, '\n'))
	_ = f.Close()
}

// writeWatchLog 写主日志；沿用 shell 看门狗的 [stabilityd] 前缀/措辞，drill 与 grep 兼容。
func writeWatchLog(path, msg string) {
	if path == "" {
		return
	}
	msg = strings.NewReplacer("\n", " ", "\r", " ").Replace(msg)
	line := fmt.Sprintf("[%s] [stabilityd] %s\n", time.Now().Format("01-02 15:04:05"), msg)
	if dir := filepath.Dir(path); dir != "" && dir != "." {
		_ = os.MkdirAll(dir, 0o755)
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return
	}
	_, _ = f.WriteString(line)
	_ = f.Close()
}

func readHeartbeatEpoch(path string) int64 {
	b, err := os.ReadFile(path)
	if err != nil {
		return 0
	}
	n, err := strconv.ParseInt(strings.TrimSpace(string(b)), 10, 64)
	if err != nil || n < 0 {
		return 0
	}
	return n
}

type dnsWatchRuntime struct {
	tick        int
	lastTrigger int64
	hi          int
	tetherLast  int64
	sHang       []int64 // 1.87：最近 S-hang 触发时刻（突发升级用）
}

type dnsWatch struct {
	cfg            dnsWatchConfig
	now            func() int64
	configActive   func() bool
	writeHeartbeat func(now int64)
	readState      func() (int, string, bool)
	recvQ          func() int
	tetherRunning  func() bool
	claim          func(now int64) bool
	writeWatchRest func(now int64)
	appendEvent    func(event string, now int64, detail string)
	logWatch       func(msg string)
	logInfo        func(format string, args ...any)
	spawnRestart   func()
	ensureTether   func()
}

func newDNSWatch(cfg dnsWatchConfig, log *logger) *dnsWatch {
	w := &dnsWatch{cfg: cfg}
	w.now = func() int64 { return time.Now().Unix() }
	// 1.91 实时 config gate（NETMON=1 且 NETMON_DNS=1）；2.01 起由 startPacing/housekeeping 按 2s 节流调用。
	w.configActive = func() bool {
		if dnsWatchConfigActive(cfg.configPath, cfg.netmonDNS) {
			return true
		}
		return false
	}
	w.writeHeartbeat = func(now int64) {
		_ = writeFileAtomic(cfg.heartbeat, []byte(strconv.FormatInt(now, 10)+"\n"), 0o644)
	}
	w.readState = func() (int, string, bool) {
		pid := readDNSWatchPID(cfg.netDir)
		if pid <= 0 {
			return 0, "", false
		}
		st, ok := readProcStateFrom(cfg.procRoot, pid)
		return pid, st, ok
	}
	w.recvQ = func() int { return readUDPRecvQFrom(cfg.procRoot, dnsWatchPort) }
	w.tetherRunning = func() bool { return tetherRunningInProc(cfg.procRoot) }
	w.claim = func(now int64) bool { return claimDNSRestart(cfg.restartReq, now) }
	w.writeWatchRest = func(now int64) {
		_ = writeFileAtomic(cfg.watchRestart, []byte(strconv.FormatInt(now, 10)+"\n"), 0o644)
	}
	w.appendEvent = func(event string, now int64, detail string) {
		appendDNSWatchEvent(cfg.stateDir, event, now, detail)
	}
	w.logWatch = func(msg string) { writeWatchLog(cfg.logPath, msg) }
	if log != nil {
		w.logInfo = log.printf
	} else {
		w.logInfo = func(string, ...any) {}
	}
	w.spawnRestart = func() {
		cmd := exec.Command("sh", cfg.netmon, "dns", "restart")
		if err := startDetachedProcess(cmd); err != nil {
			w.logWatch("! dnswatch: failed to spawn netmon dns restart: " + sanitize(err.Error()))
		}
	}
	w.ensureTether = func() {
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			_ = exec.CommandContext(ctx, "sh", cfg.dhcpdns, "ensure").Run()
		}()
	}
	return w
}

// noteSHangBurst 在 S-hang 触发成功时记录窗口；≥2 次/300s（1.89 下调）且无有效 force_fb 时写 dns.force_fb（120s）。
// 目的（docs/40）：23:10–23:33 的 S-hang 突发里反复重启同一慢主上游；升级到直连 223.5.5.5 让 dnsmasq
// 脱离“strict-order 等慢主上游 → Recv-Q 堆积 → 重启 → 再等”循环。只由 Go 看门狗执行（shell 兜底只重启）。
func (w *dnsWatch) noteSHangBurst(rt *dnsWatchRuntime, now int64) {
	// prune + append
	cut := now - dnsWatchSHangBurstWindow
	keep := rt.sHang[:0]
	for _, t := range rt.sHang {
		if t >= cut {
			keep = append(keep, t)
		}
	}
	rt.sHang = append(keep, now)
	if len(rt.sHang) < dnsWatchSHangBurstCount || w.cfg.forceFb == "" {
		return
	}
	if cur := readHeartbeatEpoch(w.cfg.forceFb); cur > now {
		return // 已有未过期 force_fb（别人/上次已切），不重复写
	}
	exp := now + int64(w.cfg.fallbackTTL)
	if err := writeFileAtomic(w.cfg.forceFb, []byte(strconv.FormatInt(exp, 10)+"\n"), 0o644); err != nil {
		w.logWatch("! dnsstop-watch: cannot write dns.force_fb for S-hang burst: " + sanitize(err.Error()))
		return
	}
	w.logWatch(fmt.Sprintf("⚠ dnsstop-watch: S-hang burst (%d in %ds) → upstream failover to %s for %ds (owner: dnswatch)",
		len(rt.sHang), dnsWatchSHangBurstWindow, w.cfg.fallbackDNS, w.cfg.fallbackTTL))
	w.appendEvent("dns_upstream_fallback", now, fmt.Sprintf("ttl=%d reason=shang_burst", w.cfg.fallbackTTL))
}

// dnsWatchContext 是一次 S-hang/T 触发时（重启前）的只读上下文快照。
// 空字段在 detail() 中统一输出 "-"；字段顺序固定，便于 grep/awk 与测试。
type dnsWatchContext struct {
	pid         int
	state       string
	wchan       string
	rchar       string
	wchar       string
	syscr       string
	syscw       string
	load1       string
	load5       string
	load15      string
	memavail    string // /proc/meminfo MemAvailable，单位 kB
	dnslog      string // netDir/dns.log 文件大小，单位字节
	dnslogTail  string // 1.95：netDir/dns.log 末尾 1–3 条 query/reply 行（压缩单 token）
	dnsProbe    string // stateDir/net.json 的 dns_probe
	dnsFails    string
	dnsUp       string
	failOpen    string
	dnsFailover string
	vpn         string
	probeTS     string
}

// detail 输出 dns_watch_context 的 detail（同时也是 ctx 日志行 `⚠ dnsstop-watch: ctx ` 之后的内容）。
func (c dnsWatchContext) detail() string {
	parts := []string{
		fmt.Sprintf("pid=%d", c.pid),
		"state=" + dashIfEmpty(c.state),
		"wchan=" + dashIfEmpty(c.wchan),
		"rchar=" + dashIfEmpty(c.rchar),
		"wchar=" + dashIfEmpty(c.wchar),
		"syscr=" + dashIfEmpty(c.syscr),
		"syscw=" + dashIfEmpty(c.syscw),
		"load1=" + dashIfEmpty(c.load1),
		"load5=" + dashIfEmpty(c.load5),
		"load15=" + dashIfEmpty(c.load15),
		"memavail=" + dashIfEmpty(c.memavail),
		"dnslog=" + dashIfEmpty(c.dnslog),
		"dns_probe=" + dashIfEmpty(c.dnsProbe),
		"dns_fails=" + dashIfEmpty(c.dnsFails),
		"dns_up=" + dashIfEmpty(c.dnsUp),
		"fail_open=" + dashIfEmpty(c.failOpen),
		"dns_failover=" + dashIfEmpty(c.dnsFailover),
		"vpn=" + dashIfEmpty(c.vpn),
		"probe_ts=" + dashIfEmpty(c.probeTS),
		// 1.95：新字段必须追加在末尾；既有字段/顺序不变（旧解析器按前缀/空格切仍兼容）。
		"dnslog_tail=" + dashIfEmpty(c.dnslogTail),
	}
	return strings.Join(parts, " ")
}

// captureContext 在写 dns.watch_restart / spawn 重启前抓取一份上下文快照（只读 /proc 与状态文件）。
// 任何字段读取失败都只留空（detail 输出 "-"），不会阻止/延迟触发语义。
func (w *dnsWatch) captureContext(pid int) dnsWatchContext {
	c := dnsWatchContext{pid: pid}
	procRoot := w.cfg.procRoot
	if pid > 0 && procRoot != "" {
		if st, ok := readProcStateFrom(procRoot, pid); ok {
			c.state = st
		}
		if wc, ok := readProcWchanFrom(procRoot, pid); ok {
			c.wchan = wc
		}
		io := readProcIOFrom(procRoot, pid)
		c.rchar, c.wchar, c.syscr, c.syscw = io["rchar"], io["wchar"], io["syscr"], io["syscw"]
	}
	if l1, l5, l15, ok := readLoadAvgFrom(procRoot); ok {
		c.load1, c.load5, c.load15 = l1, l5, l15
	}
	if m, ok := readMemAvailableFrom(procRoot); ok {
		c.memavail = m
	}
	if w.cfg.netDir != "" {
		dnsLogPath := filepath.Join(w.cfg.netDir, "dns.log")
		if sz, ok := fileSizeBytesString(dnsLogPath); ok {
			c.dnslog = sz
		}
		c.dnslogTail = readDNSLogTailFrom(dnsLogPath)
	}
	net := readNetWatchContextFrom(w.cfg.stateDir)
	c.dnsProbe = net["dns_probe"]
	c.dnsFails = net["dns_fails"]
	c.dnsUp = net["dns_up"]
	c.failOpen = net["fail_open"]
	c.dnsFailover = net["dns_failover"]
	c.vpn = net["vpn"]
	c.probeTS = net["probe_ts"]
	return c
}

// trigger 与 shell dns_watch_trigger 等价：claim → (S-hang burst 升级) → 写 watch_restart → 日志 → 事件 → detached restart。
func (w *dnsWatch) trigger(rt *dnsWatchRuntime, now int64, reason string) {
	if !w.claim(now) {
		w.logWatch(fmt.Sprintf("dnsstop-watch: restart already requested within %ds → skip duplicate (%s)", dnsWatchClaimWindow, reason))
		return
	}
	if strings.HasPrefix(reason, "recvq=") {
		w.noteSHangBurst(rt, now)
	}
	pid := readDNSWatchPID(w.cfg.netDir)
	// 1.92：重启前抓上下文（/proc/<pid>/stat+wchan+io、loadavg、MemAvailable、dns.log 大小、net.json）。
	// 1.95：末尾追加 dnslog_tail（dns.log 最后 query/reply 行）。
	// 只读；失败字段为 "-"；不改变下面的触发/升级/重启顺序。
	ctx := w.captureContext(pid)
	w.writeWatchRest(now)
	w.logWatch(fmt.Sprintf("⚠ dnsstop-watch: 5353 pid=%d %s → netmon dns restart (independent of main-loop probes)", pid, reason))
	w.appendEvent("dns_stopped_watch", now, fmt.Sprintf("%s pid=%d", reason, pid))
	// 新事件 dns_watch_context：与 dns_stopped_watch 同 ts（紧邻在它之后），便于按 ts 对齐；
	// dns_stopped_watch 既有 detail 格式保持不变（旧测试/解析器不受影响）。
	w.logWatch("⚠ dnsstop-watch: ctx " + ctx.detail())
	w.appendEvent("dns_watch_context", now, ctx.detail())
	w.spawnRestart()
}

// step 是一拍看门狗逻辑（0.25s/拍），抽出便于 fake 单测：
//   - T/t：立即（距上次 trigger ≥2s）；
//   - 偶数拍（≈0.5s）读 Recv-Q，连续 qChecks 次 ≥qBytes → S-hang（距上次 ≥2s）；
//   - tether guard：每 guardEvery 拍且距上次 ≥5s；NETMON/NETMON_DNS=1、无抑制文件时。
func (w *dnsWatch) step(rt *dnsWatchRuntime, now int64) {
	rt.tick++
	_, st, ok := w.readState()
	if ok && (st == "T" || st == "t") {
		rt.hi = 0
		if now-rt.lastTrigger >= 2 {
			w.trigger(rt, now, "state=T")
			rt.lastTrigger = now
		}
	} else if rt.tick%2 == 0 {
		q := w.recvQ()
		if q >= w.cfg.qBytes {
			rt.hi++
		} else {
			rt.hi = 0
		}
		if rt.hi >= w.cfg.qChecks && now-rt.lastTrigger >= 2 {
			w.trigger(rt, now, fmt.Sprintf("recvq=%dB/%dchecks (S-hang?)", q, rt.hi))
			rt.lastTrigger = now
			rt.hi = 0
		}
	}
	if w.cfg.netmonOn && w.cfg.netmonDNS && !fileExists(w.cfg.inhibitPath) &&
		w.cfg.guardEvery > 0 && rt.tick%w.cfg.guardEvery == 0 && now-rt.tetherLast >= 5 &&
		w.tetherRunning() {
		rt.tetherLast = now
		w.logWatch(dnsWatchTetherLogMessage)
		if w.ensureTether != nil {
			w.ensureTether()
		}
	}
}

// dnsWatchPacing 是 config 实时 gate 与心跳写入的节流状态（epoch 秒，来自 w.now，便于 fake now 单测）。
// 2.01：旧版每拍都读 config.conf + 原子写心跳（250ms → 4 次/s）；现按时间节流：
//   - config：启动读一次，之后距上次读 ≥dnsWatchConfigReloadSec（2s）才重读（默认约每 8 拍）；
//   - 心跳：启动写一次，之后距上次写 ≥dnsWatchHeartbeatSec（1s）才写（默认约每 4 拍）；退出删心跳不变。
//
// 用时间而非固定拍数：AH_DNS_WATCH_TICK_MS 可在 20..5000 内调整，拍数阈值会随 tick 放大延迟。
type dnsWatchPacing struct {
	lastCfgRead int64
	lastHB      int64
	cfgActive   bool // 最近一次 gate 结果；config 变化最多延迟一个重读周期生效
}

// dnsWatchDue 报告距上次执行是否到期；时钟回拨也视为到期（最多重读/重写一次），避免缓存停更或心跳停写。
func dnsWatchDue(last, now, everySec int64) bool {
	return last == 0 || now < last || now-last >= everySec
}

// startPacing 做启动时的第一次：读一次 config（NETMON/NETMON_DNS gate）+ 写一次心跳。
func (w *dnsWatch) startPacing(now int64) *dnsWatchPacing {
	p := &dnsWatchPacing{lastCfgRead: now, lastHB: now}
	p.cfgActive = w.configActive()
	w.writeHeartbeat(now)
	return p
}

// housekeeping 只做“到期重读 config / 到期写心跳”，不碰 step。
// 默认 tick 时由 tick（主拍）调用；cfg.tick > 1s 时另由 1s housekeeping ticker 调用，保证心跳新鲜。
func (w *dnsWatch) housekeeping(p *dnsWatchPacing, now int64) {
	if dnsWatchDue(p.lastCfgRead, now, dnsWatchConfigReloadSec) {
		p.cfgActive = w.configActive()
		p.lastCfgRead = now
	}
	if dnsWatchDue(p.lastHB, now, dnsWatchHeartbeatSec) {
		w.writeHeartbeat(now)
		p.lastHB = now
	}
}

// tick 是一拍：先做到期 housekeeping，再在 config active 时跑原有 step 逻辑。
// 1.91 语义保留：NETMON/NETMON_DNS 关闭期间只维持心跳、不触发重启；重新打开后自动恢复 step。
// step 内 T/t、偶数拍 recvQ、guardEvery 的拍数与判定完全不变（S-hang 时延不退化）。
func (w *dnsWatch) tick(rt *dnsWatchRuntime, p *dnsWatchPacing, now int64) {
	w.housekeeping(p, now)
	if p.cfgActive {
		w.step(rt, now)
	}
}

// runDNSWatch 是 Go 看门狗 goroutine 入口：启动读一次 config + 写一次心跳；之后每拍按时间节流
// （config 2s 重读、心跳 1s 写）；ctx 取消时删心跳退出。
//
// 心跳必须保持在 shell 兜底的 ≤3s 新鲜窗口内。cfg.tick 默认 250ms，此时主拍内的时间条件已足够；
// 若 AH_DNS_WATCH_TICK_MS 被调到 >1s（最大 5s），主拍间隔本身会让心跳过期 → 额外起一个 1s 的
// housekeeping ticker（只重读 config + 写心跳），step 仍严格按 cfg.tick，不改变触发拍数/时延。
func runDNSWatch(ctx context.Context, cfg dnsWatchConfig, log *logger) {
	w := newDNSWatch(cfg, log)
	w.logInfo("dnswatch started tick=%s q=%dB/%d guard=%d netmon=%v/%v hb=%s",
		cfg.tick, cfg.qBytes, cfg.qChecks, cfg.guardEvery, cfg.netmonOn, cfg.netmonDNS, cfg.heartbeat)
	defer func() {
		_ = os.Remove(cfg.heartbeat)
		w.logInfo("dnswatch stopped hb_removed=%s", cfg.heartbeat)
	}()
	rt := &dnsWatchRuntime{}
	p := w.startPacing(w.now())
	ticker := time.NewTicker(cfg.tick)
	defer ticker.Stop()
	var housekeepingC <-chan time.Time
	if cfg.tick > time.Second {
		hk := time.NewTicker(time.Second)
		defer hk.Stop()
		housekeepingC = hk.C
	}
	for {
		select {
		case <-ctx.Done():
			return
		case <-housekeepingC:
			w.housekeeping(p, w.now())
		case <-ticker.C:
			w.tick(rt, p, w.now())
		}
	}
}
