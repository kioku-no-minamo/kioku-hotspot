// src/ahnetd/main.go —— ah-netd：NETLINK_ROUTE 事件 → 唤醒 stabilityd + 触发 netctl reconcile --force
//
// 背景（docs/27 P2 / docs/30 §8.2）：netwatch 原来是 shell 里
// `ip monitor link | while read` 的循环，只看 link 事件、每个事件都 fork 一次 netctl。
// ah-netd 直接订阅 NETLINK_ROUTE 的 link / addr / route / rule 多播组（IPv4+IPv6），
// 去抖、合并后写唤醒文件并调用 `sh tools/netctl.sh reconcile --force`。
// 它不轮询内核，也不直接改任何内核策略 —— 唯一 writer 仍是 tools/netctl.sh。
//
// 与旧 shell netwatch 的兼容契约：
//   - PID 文件：NETWATCH_PID（默认 /data/local/tmp/netwatch.pid）。启动时若 pid 文件
//     指向一个活着的 netwatch / ah-netd（pid + /proc/<pid>/cmdline 校验），直接 exit 0。
//   - 唤醒文件：AH_WAKE（默认 ${AH_STATE_DIR:-/data/local/tmp/ah_state}/wake）。
//     触发前原子替换为 unix 秒 epoch；stabilityd 的 sleep_loop 醒来后消费。
//   - 日志：NETWATCH_LOG > AH_LOG > /data/local/tmp/auto_hotspot.log；一次合并触发一行。
//     时间戳与 shell 各模块一致，用设备本地时区（启动时 `date +%z` 探测，不依赖 zoneinfo）。
//   - 对账：AH_NETCTL（默认 AH_MODDIR/tools/netctl.sh；AH_MODDIR 缺省由可执行文件
//     的 ../ 推导，再退回 /data/adb/modules/auto_hotspot）。
//   - 子命令：--version / --check / stop；无参数 = 前台常驻（supervisor 的 netwatch
//     槽位仍运行 tools/netwatch.sh，由它 exec 本程序）。
//
// 仅用 Go 标准库；Linux 专用代码在 netlink_linux.go / proc_linux.go，
// 其余平台（--host 本地检查）由 netlink_other.go / proc_other.go 提供 stub。

package main

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

// version 由 tools/build-netd.sh 用 -X main.version=<module.prop version> 注入。
var version = "dev"

const (
	defaultModDir   = "/data/adb/modules/auto_hotspot"
	defaultStateDir = "/data/local/tmp/ah_state"
	defaultWake     = defaultStateDir + "/wake"
	defaultLog      = "/data/local/tmp/auto_hotspot.log"
	defaultPIDFile  = "/data/local/tmp/netwatch.pid"
	systemPath      = "/system/bin:/system/xbin:/odm/bin:/vendor/bin:/product/bin"

	// 去抖/合并参数（可用 AH_NETD_* 环境变量覆盖，方便设备上排障）。
	defaultDebounceMS    = 400  // 最后一次事件后等 400ms 静默再触发
	defaultMaxDelayMS    = 1500 // 事件持续不断时，从第一个事件起最多等 1.5s
	defaultMinIntervalMS = 1000 // 连续两次触发起点的最小间隔（削峰）
	defaultTimeoutS      = 60   // 单次 netctl reconcile 的超时

	childTermGrace = 1500 * time.Millisecond // 取消/超时后先 TERM 进程组，等 1.5s 再 KILL
	netlinkRecvBuf = 64 * 1024
)

// Linux rtnetlink 常量（手写一份，避免依赖 golang.org/x/sys，也便于 --host 单测解析）。
// 参考内核 include/uapi/linux/rtnetlink.h：
//
//	RTMGRP_LINK           = 0x0001
//	RTMGRP_IPV4_IFADDR    = 0x0010   RTMGRP_IPV4_ROUTE = 0x0040   RTMGRP_IPV4_RULE = 0x0080
//	RTMGRP_IPV6_IFADDR    = 0x0100   RTMGRP_IPV6_ROUTE = 0x0400   RTMGRP_IPV6_RULE = 0x0800
const (
	rtmgrpLink       uint32 = 0x0001
	rtmgrpIPv4Ifaddr uint32 = 0x0010
	rtmgrpIPv4Route  uint32 = 0x0040
	rtmgrpIPv4Rule   uint32 = 0x0080
	rtmgrpIPv6Ifaddr uint32 = 0x0100
	rtmgrpIPv6Route  uint32 = 0x0400
	rtmgrpIPv6Rule   uint32 = 0x0800

	netlinkGroupMask = rtmgrpLink | rtmgrpIPv4Ifaddr | rtmgrpIPv4Route | rtmgrpIPv4Rule |
		rtmgrpIPv6Ifaddr | rtmgrpIPv6Route | rtmgrpIPv6Rule
	netlinkGroupsText = "link,addr4,route4,rule4,addr6,route6,rule6"
)

// netlink 消息类型（rtnetlink）。
const (
	nlmsgNoop    = 1
	nlmsgError   = 2
	nlmsgDone    = 3
	nlmsgOverrun = 4

	rtmNewLink  = 16
	rtmDelLink  = 17
	rtmNewAddr  = 20
	rtmDelAddr  = 21
	rtmNewRoute = 24
	rtmDelRoute = 25
	rtmNewRule  = 32
	rtmDelRule  = 33
)

// eventKind 是一类事件（同类的 IPv4/IPv6 共用一位），最终合并进一次触发。
type eventKind uint64

const (
	evLink eventKind = 1 << iota
	evAddr
	evRoute
	evRule
	evResync // ENOBUFS / 截断 / NLMSG_ERROR：可能丢了事件，必须补一次全量对账
)

// names 输出稳定的短标签（按位序），用于日志与单测。
func (m eventKind) names() string {
	if m == 0 {
		return "none"
	}
	var parts []string
	if m&evLink != 0 {
		parts = append(parts, "link")
	}
	if m&evAddr != 0 {
		parts = append(parts, "addr")
	}
	if m&evRoute != 0 {
		parts = append(parts, "route")
	}
	if m&evRule != 0 {
		parts = append(parts, "rule")
	}
	if m&evResync != 0 {
		parts = append(parts, "resync")
	}
	if len(parts) == 0 {
		return "other"
	}
	return strings.Join(parts, "+")
}

// netlinkSummary 是一个 netlink datagram（可能含多条 nlmsghdr）的归类结果。
type netlinkSummary struct {
	bits  eventKind
	count int64
}

// summarizeNetlink 解析一个 netlink datagram：只看 nlmsghdr 类型，不依赖 payload 布局。
// 遇到截断/畸形消息、NLMSG_OVERRUN、带错误码的 NLMSG_ERROR 时置 evResync；
// 未知消息类型（未订阅的）直接忽略。nlmsg 长度按 4 字节对齐。
func summarizeNetlink(buf []byte) netlinkSummary {
	var s netlinkSummary
	off := 0
	for off < len(buf) {
		if len(buf)-off < 16 {
			s.bits |= evResync // 尾部残留不足一个 nlmsghdr
			s.count++
			break
		}
		length := int(binary.NativeEndian.Uint32(buf[off:]))
		mtype := binary.NativeEndian.Uint16(buf[off+4:])
		if length < 16 || length > len(buf)-off {
			s.bits |= evResync
			s.count++
			break
		}
		payload := buf[off+16 : off+length]
		switch mtype {
		case nlmsgNoop:
			// ignore
		case nlmsgDone:
			// 我们不做 dump，正常不会出现；忽略。
		case nlmsgError:
			// payload 头 4 字节是 int32 errno：0 = ACK（忽略），非 0 = 错误（补对账）。
			if len(payload) < 4 || binary.NativeEndian.Uint32(payload) != 0 {
				s.bits |= evResync
				s.count++
			}
		case nlmsgOverrun:
			s.bits |= evResync
			s.count++
		case rtmNewLink, rtmDelLink:
			s.bits |= evLink
			s.count++
		case rtmNewAddr, rtmDelAddr:
			s.bits |= evAddr
			s.count++
		case rtmNewRoute, rtmDelRoute:
			s.bits |= evRoute
			s.count++
		case rtmNewRule, rtmDelRule:
			s.bits |= evRule
			s.count++
		}
		next := (length + 3) &^ 3
		off += next
		if off > len(buf) {
			// 最后一条消息缺少末尾 padding：容忍，不当作错误。
			off = len(buf)
		}
	}
	return s
}

// eventQueue 是 reader goroutine 与主循环之间的聚合队列。
// reader 从不阻塞：所有原始事件在锁内按位 OR + 计数，主循环定时 take 走整批。
type eventQueue struct {
	mu    sync.Mutex
	bits  eventKind
	count int64
	first int64 // 本批第一条事件的 unix nano；0 = 空
}

func (q *eventQueue) add(bits eventKind, count int64, now int64) {
	if bits == 0 || count <= 0 {
		return
	}
	q.mu.Lock()
	if q.first == 0 {
		q.first = now
	}
	q.bits |= bits
	q.count += count
	q.mu.Unlock()
}

// take 原子取走当前全部事件；返回 (bits, count, firstUnixNano)。
func (q *eventQueue) take() (eventKind, int64, int64) {
	q.mu.Lock()
	bits, count, first := q.bits, q.count, q.first
	q.bits, q.count, q.first = 0, 0, 0
	q.mu.Unlock()
	return bits, count, first
}

// eventSource 是平台事件源接口：Linux 为 NETLINK_ROUTE socket。
type eventSource interface {
	run(ctx context.Context, q *eventQueue, notify chan<- struct{}) error
	Close() error
}

// config 是 daemon 的全部路径/时序参数（环境变量可覆盖，便于离线测试/排障）。
type config struct {
	modDir           string
	netctl           string
	wake             string
	logPath          string
	pidFile          string
	debounce         time.Duration
	maxDelay         time.Duration
	minInterval      time.Duration
	reconcileTimeout time.Duration
}

func envOr(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

func envInt(key string, def, min, max int) int {
	v := strings.TrimSpace(os.Getenv(key))
	if v == "" {
		return def
	}
	n, err := strconv.Atoi(v)
	if err != nil || n < min || n > max {
		return def
	}
	return n
}

func fileExists(path string) bool {
	st, err := os.Stat(path)
	return err == nil && !st.IsDir()
}

func dirExists(path string) bool {
	st, err := os.Stat(path)
	return err == nil && st.IsDir()
}

// defaultModDirFromExe：bin/ah-netd → 上一级目录（且必须有 tools/netctl.sh）。
func defaultModDirFromExe() string {
	if exe, err := os.Executable(); err == nil {
		d := filepath.Dir(exe)
		if filepath.Base(d) == "bin" {
			cand := filepath.Dir(d)
			if fileExists(filepath.Join(cand, "tools", "netctl.sh")) {
				return cand
			}
		}
	}
	return defaultModDir
}

func loadConfig() *config {
	modDir := envOr("AH_MODDIR", "")
	if modDir == "" {
		modDir = defaultModDirFromExe()
	}
	netctl := envOr("AH_NETCTL", filepath.Join(modDir, "tools", "netctl.sh"))
	wake := envOr("AH_WAKE", "")
	if wake == "" {
		wake = filepath.Join(envOr("AH_STATE_DIR", defaultStateDir), "wake")
	}
	logPath := envOr("NETWATCH_LOG", envOr("AH_LOG", defaultLog))
	pidFile := envOr("NETWATCH_PID", defaultPIDFile)

	debounce := time.Duration(envInt("AH_NETD_DEBOUNCE_MS", defaultDebounceMS, 50, 5000)) * time.Millisecond
	maxDelay := time.Duration(envInt("AH_NETD_MAX_DELAY_MS", defaultMaxDelayMS, 50, 60000)) * time.Millisecond
	if maxDelay < debounce {
		maxDelay = debounce
	}
	minInterval := time.Duration(envInt("AH_NETD_MIN_INTERVAL_MS", defaultMinIntervalMS, 0, 60000)) * time.Millisecond
	timeout := time.Duration(envInt("AH_NETD_RECONCILE_TIMEOUT_S", defaultTimeoutS, 1, 600)) * time.Second

	return &config{
		modDir:           modDir,
		netctl:           netctl,
		wake:             wake,
		logPath:          logPath,
		pidFile:          pidFile,
		debounce:         debounce,
		maxDelay:         maxDelay,
		minInterval:      minInterval,
		reconcileTimeout: timeout,
	}
}

// ---------------- 本地时区（日志时间戳） ----------------
//
// 其他模块的日志前缀都是 `[$(date '+%m-%d %H:%M:%S')]`（设备本地时区）。
// Go 在 Android 上没有 /usr/share/zoneinfo，time.Local 会退回 UTC，直接
// time.Now().Format 会比其他模块慢/快一个时区。这里在写第一行日志前跑一次
// `date +%z`（toybox 支持，不读 zoneinfo）拿到 ±HHMM，换成 time.FixedZone。

// parseUTCOffset 解析 `date +%z` 的 ±HHMM 输出（如 "+0800"、"-0530"）为
// 相对 UTC 的秒数。空串、缺符号、长度不对、非数字、时/分越界一律拒绝。
func parseUTCOffset(s string) (int, bool) {
	s = strings.TrimSpace(s)
	if len(s) != 5 || (s[0] != '+' && s[0] != '-') {
		return 0, false
	}
	for i := 1; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
	}
	hh := int(s[1]-'0')*10 + int(s[2]-'0')
	mm := int(s[3]-'0')*10 + int(s[4]-'0')
	if hh > 23 || mm > 59 {
		return 0, false
	}
	sec := hh*3600 + mm*60
	if s[0] == '-' {
		sec = -sec
	}
	return sec, true
}

// applyLocalTimezoneFrom 用 get 返回的 `date +%z` 输出设置 time.Local；
// 失败/空/乱码时保持 time.Local 不变（Android 上即 UTC），日志照常可用。
func applyLocalTimezoneFrom(get func() ([]byte, error)) bool {
	out, err := get()
	if err != nil {
		return false
	}
	off, ok := parseUTCOffset(string(out))
	if !ok {
		return false
	}
	time.Local = time.FixedZone("local", off)
	return true
}

// dateOffset 执行 `date +%z`（PATH 已由 ensureRuntimePath 补齐 /system/bin）。
func dateOffset() ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	return exec.CommandContext(ctx, "date", "+%z").Output()
}

// applyLocalTimezone 必须在常驻模式写第一行 [netd] 日志前调用；
// --version / --check / stop 是短命 CLI，不需要。
func applyLocalTimezone() {
	_ = applyLocalTimezoneFrom(dateOffset)
}

// logger 每次写一行追加到日志（打开-写-关：兼容 daemon 的日志轮转 mv，不长期持有 fd）。
type logger struct {
	mu   sync.Mutex
	path string
}

func (l *logger) printf(format string, args ...any) {
	msg := fmt.Sprintf(format, args...)
	msg = strings.ReplaceAll(msg, "\n", " ")
	msg = strings.ReplaceAll(msg, "\r", " ")
	line := fmt.Sprintf("[%s] [netd] %s\n", time.Now().Format("01-02 15:04:05"), msg)

	l.mu.Lock()
	defer l.mu.Unlock()
	if dir := filepath.Dir(l.path); dir != "" && dir != "." {
		_ = os.MkdirAll(dir, 0o755)
	}
	f, err := os.OpenFile(l.path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		// 日志文件写不了也不要吞掉：supervisor 把子进程 stderr 也重定向到主日志。
		_, _ = os.Stderr.WriteString(line)
		return
	}
	_, _ = f.WriteString(line)
	_ = f.Close()
}

// sanitize 把错误文本压成单行短串（日志一行一条的前提）。
func sanitize(s string) string {
	s = strings.NewReplacer("\n", " ", "\r", " ", "\t", " ").Replace(s)
	s = strings.TrimSpace(s)
	const max = 160
	if len(s) > max {
		s = s[:max] + "..."
	}
	return s
}

// ensureRuntimePath：与旧 netwatch 一样把 Android 系统 bin 放最前（直接手工启动也不怕 PATH 缺）。
func ensureRuntimePath() {
	if runtime.GOOS != "linux" {
		return
	}
	cur := os.Getenv("PATH")
	if cur == "" {
		_ = os.Setenv("PATH", systemPath)
		return
	}
	if strings.HasPrefix(cur, "/system/bin:") || cur == "/system/bin" {
		return
	}
	_ = os.Setenv("PATH", systemPath+":"+cur)
}

// ---------------- PID / /proc 兼容层 ----------------

func readPIDFile(path string) int {
	b, err := os.ReadFile(path)
	if err != nil {
		return 0
	}
	n, err := strconv.Atoi(strings.TrimSpace(string(b)))
	if err != nil || n <= 0 {
		return 0
	}
	return n
}

// writePIDFile 原子写（同目录 temp + rename），与旧 shell netwatch 的 $PIDF.$$ 语义一致。
func writePIDFile(path string, pid int) error {
	if dir := filepath.Dir(path); dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	tmp := fmt.Sprintf("%s.tmp.%d", path, pid)
	if err := os.WriteFile(tmp, []byte(strconv.Itoa(pid)+"\n"), 0o644); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

// removePIDFile 只在 pid 文件仍指向自己时删除（避免误删后来者的 pid 文件）。
func removePIDFile(path string, pid int) {
	if readPIDFile(path) == pid {
		_ = os.Remove(path)
	}
}

type procStat struct {
	state string
	ppid  int
	pgid  int
}

// readProcStat 解析 /proc/<pid>/stat（comm 可能含空格/括号，所以从最后一个 ") " 切）。
func readProcStat(pid int) (procStat, bool) {
	if pid <= 0 {
		return procStat{}, false
	}
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return procStat{}, false
	}
	s := string(b)
	i := strings.LastIndex(s, ") ")
	if i < 0 {
		return procStat{}, false
	}
	rest := strings.Fields(s[i+2:])
	if len(rest) < 3 {
		return procStat{}, false
	}
	ppid, _ := strconv.Atoi(rest[1])
	pgid, _ := strconv.Atoi(rest[2])
	return procStat{state: rest[0], ppid: ppid, pgid: pgid}, true
}

func procGone(st procStat, ok bool) bool {
	return !ok || st.state == "Z" || st.state == "X" || st.state == "x"
}

func procAlive(pid int) bool {
	st, ok := readProcStat(pid)
	return !procGone(st, ok)
}

func procCmdline(pid int) string {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", pid))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(strings.ReplaceAll(string(b), "\x00", " "))
}

// isWatcherCmdline 判定 cmdline 是否属于常驻的 netwatch/ah-netd。
// 排除 `... stop` / `--check` / `--version`（这些是短命 CLI，不是常驻实例）。
func isWatcherCmdline(cmdline string) bool {
	if cmdline == "" {
		return false
	}
	fields := strings.Fields(cmdline)
	if len(fields) == 0 {
		return false
	}
	for _, a := range fields[1:] {
		switch a {
		case "stop", "check", "--check", "version", "--version", "-version", "help", "--help", "-h":
			return false
		}
	}
	lower := strings.ToLower(cmdline)
	return strings.Contains(lower, "ah-netd") || strings.Contains(lower, "ahnetd") || strings.Contains(lower, "netwatch")
}

// runningWatcher：pid 文件里的 pid 活着、不是僵尸，且 cmdline 像 netwatch/ah-netd。
func runningWatcher(pidFile string) (int, bool) {
	pid := readPIDFile(pidFile)
	if pid <= 0 || pid == os.Getpid() {
		return 0, false
	}
	st, ok := readProcStat(pid)
	if procGone(st, ok) {
		return 0, false
	}
	if !isWatcherCmdline(procCmdline(pid)) {
		return 0, false
	}
	return pid, true
}

// childPIDs 扫描 /proc 找 ppid==pid 的直接子进程（fallback shell 的 ip monitor / netctl）。
func childPIDs(pid int) []int {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	var out []int
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		n, err := strconv.Atoi(e.Name())
		if err != nil || n <= 0 {
			continue
		}
		if st, ok := readProcStat(n); ok && st.ppid == pid {
			out = append(out, n)
		}
	}
	return out
}

// waitGone 等 pid 退出（或变僵尸），最多 d。
func waitGone(pid int, d time.Duration) bool {
	deadline := time.Now().Add(d)
	for {
		st, ok := readProcStat(pid)
		if procGone(st, ok) {
			return true
		}
		if !time.Now().Before(deadline) {
			return false
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// stopInstance 是 `stop` 子命令与旧 shell stop 的等价实现：先 TERM 子进程，再 TERM 主进程
// （若它是进程组长也 TERM 整组），等 ≤2s，必要时 KILL，最后清理 pid 文件。永远 exit 0。
func runStop() int {
	cfg := loadConfig()
	pid := readPIDFile(cfg.pidFile)
	if pid <= 0 || pid == os.Getpid() {
		_ = os.Remove(cfg.pidFile)
		fmt.Println("netwatch not running")
		return 0
	}
	st, ok := readProcStat(pid)
	if procGone(st, ok) || !isWatcherCmdline(procCmdline(pid)) {
		_ = os.Remove(cfg.pidFile)
		fmt.Println("netwatch not running (stale pid file)")
		return 0
	}
	for _, c := range childPIDs(pid) {
		_ = termProcess(c)
	}
	_ = termProcess(pid)
	if st.pgid == pid {
		_ = termProcessGroup(pid)
	}
	if !waitGone(pid, 2*time.Second) {
		for _, c := range childPIDs(pid) {
			_ = killProcess(c)
		}
		_ = killProcess(pid)
		if st.pgid == pid {
			_ = killProcessGroup(pid)
		}
		_ = waitGone(pid, time.Second)
	}
	if readPIDFile(cfg.pidFile) == pid {
		_ = os.Remove(cfg.pidFile)
	}
	fmt.Printf("netwatch stopped (pid %d)\n", pid)
	return 0
}

// ---------------- 唤醒 / 对账 ----------------

// writeWakeFile 原子更新唤醒文件：同目录 temp + rename；内容为 unix 秒 epoch + 换行。
// 不动其他 state 文件（stabilityd 在循环顶部消费它）。
func writeWakeFile(path string, epoch int64) error {
	if path == "" {
		return errors.New("empty wake path")
	}
	if dir := filepath.Dir(path); dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	tmp := fmt.Sprintf("%s.tmp.%d", path, os.Getpid())
	if err := os.WriteFile(tmp, []byte(strconv.FormatInt(epoch, 10)+"\n"), 0o644); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

// exitCode 把 cmd.Wait 的 error 转成 shell 风格退出码（信号终止 = -1）。
func exitCode(err error) int {
	if err == nil {
		return 0
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return ee.ExitCode()
	}
	return -1
}

// runReconcile 串行执行 `sh <netctl> reconcile --force`（daemon 主循环同一时刻只会有一次）。
// 子进程放独立进程组：信号/超时时 TERM 整组（netctl 派生的 iptables/ip 也一起停），
// 1.5s 后还在就 KILL。返回 (rc, note)；note 非空表示超时/取消/启动失败。
func runReconcile(parent context.Context, cfg *config) (int, string) {
	ctx, cancel := context.WithTimeout(parent, cfg.reconcileTimeout)
	defer cancel()

	cmd := exec.Command("sh", cfg.netctl, "reconcile", "--force")
	if dirExists(cfg.modDir) {
		cmd.Dir = cfg.modDir
	}
	cmd.Stdout = io.Discard
	cmd.Stderr = io.Discard
	configureChildProcessGroup(cmd)
	if err := cmd.Start(); err != nil {
		return -1, "start: " + err.Error()
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	select {
	case err := <-done:
		return exitCode(err), ""
	case <-ctx.Done():
	}
	// 与退出赛跑：已退出就直接用真实退出码。
	select {
	case err := <-done:
		return exitCode(err), ""
	default:
	}
	timedOut := parent.Err() == nil && errors.Is(ctx.Err(), context.DeadlineExceeded)
	terminateChildProcessGroup(cmd)
	select {
	case <-done:
	case <-time.After(childTermGrace):
		killChildProcessGroup(cmd)
		<-done
	}
	if timedOut {
		return -1, "timeout"
	}
	return -1, "canceled"
}

// nextDue 计算当前 pending 批次最早可触发的时刻：
//   - 静默去抖：最后一次事件后 debounce；
//   - 最长等待：第一个事件后 maxDelay（事件持续不断也不能被饿死）；
//   - 冷却：两次触发起点至少间隔 minInterval（防日志/对账风暴）。
//
// 注意：不能用 time.Now()+debounce 每次重算，否则定时器醒来时又会把 deadline 推后。
func nextDue(lastEvent, firstEvent, lastTrigger time.Time, debounce, maxDelay, minInterval time.Duration) time.Time {
	due := lastEvent.Add(debounce)
	if d := firstEvent.Add(maxDelay); d.Before(due) {
		due = d
	}
	if d := lastTrigger.Add(minInterval); d.After(due) {
		due = d
	}
	return due
}

// trigger：一批合并事件 → 写 wake → 串行 reconcile → 一行日志。
func trigger(parent context.Context, cfg *config, log *logger, mask eventKind, count int64) {
	start := time.Now()
	epoch := start.Unix()
	wakeState := "ok"
	if err := writeWakeFile(cfg.wake, epoch); err != nil {
		wakeState = "ERR(" + sanitize(err.Error()) + ")"
	}
	rc, note := runReconcile(parent, cfg)
	recState := "ok rc=0"
	switch {
	case rc == 0 && note == "":
		// default
	case note == "timeout":
		recState = "timeout rc=-1"
	case note == "canceled":
		recState = "canceled rc=-1"
	case note != "":
		recState = fmt.Sprintf("ERR(%s) rc=%d", sanitize(note), rc)
	default:
		recState = fmt.Sprintf("fail rc=%d", rc)
	}
	log.printf("trigger %s events=%d wake=%s epoch=%d reconcile=%s dur=%dms",
		mask.names(), count, wakeState, epoch, recState, time.Since(start).Milliseconds())
}

// ---------------- CLI / 主循环 ----------------

func printVersion() {
	fmt.Printf("ah-netd %s (%s/%s)\n", version, runtime.GOOS, runtime.GOARCH)
}

func printUsage(w io.Writer) {
	fmt.Fprintln(w, "usage: ah-netd [daphase|--version|--check|decide|hotpolicy|dnsprobe|dnsstate|vpnprobe|vpnstate|pathprobe|vipprobe|stop|wakewait]")
	fmt.Fprintln(w, "  (no args)  run foreground NETLINK_ROUTE watcher -> wake + netctl reconcile --force")
	fmt.Fprintln(w, "  daphase    pre-loop priority decision (airplane>force>suspend>normal) + do_* flags for daemon; prints phase=/do_*= KV")
	fmt.Fprintln(w, "  decide     pure VPN/DNS decision table (same as tools/decide.sh) for stabilityd")
	fmt.Fprintln(w, "  hotpolicy  pure hotspot condition decision (fail_count/should_close/action) for daemon; prints new_fail_count=/should_close=/action=/reason= KV")
	fmt.Fprintln(w, "  dnsprobe   one A query to 5353 (UDP/TCP) for stabilityd probe; prints A records")
	fmt.Fprintln(w, "  dnsstate   DNS probe fail/ok state machine (2-strike/cooldown/grace/force_fb/T) for stabilityd; prints 18 KV lines")
	fmt.Fprintln(w, "  vpnprobe   HTTP 2-URL probe (gstatic/ipinfo) for stabilityd; prints ok=/code=/why= KV")
	fmt.Fprintln(w, "  vpnstate   VPN health state machine after HTTP probe (FAILS/OKS/EDGE_OKS) for stabilityd; prints health_state=/fails=/oks= KV")
	fmt.Fprintln(w, "  pathprobe  client-view path probe (ip rule/neigh/route) for stabilityd; prints path_ok=/client_path=/client_src=/path_why= KV")
	fmt.Fprintln(w, "  vipprobe   VIP DNAT rule + target ping probe for stabilityd; prints vip_ok=/vip_target=/vip_why= KV")
	fmt.Fprintln(w, "  wakewait   wait for wake file (or --also-file) via inotify/poll; prints woke=/reason= KV, never deletes the file")
	fmt.Fprintln(w, "  --check    verify netlink socket + netctl path, then exit 0/1")
	fmt.Fprintln(w, "  --version  print version")
	fmt.Fprintln(w, "  stop       stop the instance recorded in NETWATCH_PID")
}

// runCheck 供 tools/netwatch.sh 判断能否使用 Go 实现：必须能开 NETLINK_ROUTE 且 netctl 存在。
func runCheck() int {
	cfg := loadConfig()
	if !fileExists(cfg.netctl) {
		fmt.Fprintf(os.Stderr, "ah-netd check: netctl not found: %s\n", cfg.netctl)
		return 1
	}
	src, err := openNetlinkSource()
	if err != nil {
		fmt.Fprintf(os.Stderr, "ah-netd check: netlink: %v\n", err)
		return 1
	}
	_ = src.Close()
	fmt.Printf("ah-netd check: ok (netlink=%s netctl=%s wake=%s)\n", netlinkGroupsText, cfg.netctl, cfg.wake)
	return 0
}

func runDaemon() int {
	cfg := loadConfig()
	ensureRuntimePath()
	applyLocalTimezone()
	log := &logger{path: cfg.logPath}

	if pid, ok := runningWatcher(cfg.pidFile); ok {
		log.printf("already running pid=%d; exiting", pid)
		return 0
	}

	src, err := openNetlinkSource()
	if err != nil {
		log.printf("fatal: open netlink: %v", err)
		return 1
	}
	defer src.Close()

	pid := os.Getpid()
	if err := writePIDFile(cfg.pidFile, pid); err != nil {
		log.printf("! cannot write pid file %s: %v (continuing)", cfg.pidFile, err)
	} else {
		defer removePIDFile(cfg.pidFile, pid)
	}
	// 与旧 shell 版一致：降低被低内存杀手选中的概率（失败无所谓）。
	_ = os.WriteFile("/proc/self/oom_score_adj", []byte("-900\n"), 0o644)

	ctx, stop := signal.NotifyContext(context.Background(), shutdownSignals()...)
	defer stop()

	q := &eventQueue{}
	notifyC := make(chan struct{}, 1)
	readerErr := make(chan error, 1)
	go func() {
		readerErr <- src.run(ctx, q, notifyC)
	}()

	log.printf("started pid=%d version=%s arch=%s/%s groups=%s debounce=%s maxwait=%s cooldown=%s wake=%s netctl=%s",
		pid, version, runtime.GOOS, runtime.GOARCH, netlinkGroupsText,
		cfg.debounce, cfg.maxDelay, cfg.minInterval, cfg.wake, cfg.netctl)

	// 1.84：5353 DNS 看门狗迁入 Go（第一阶段）。心跳 ah_net/dns.watch_go 供 stabilityd 的
	// shell 看门狗判断是否退避；Go 不在/心跳过期时 shell 自动恢复原逻辑。
	dnsCfg := loadDNSWatchConfig(cfg)
	if dnsCfg.enabled {
		go runDNSWatch(ctx, dnsCfg, log)
	} else {
		log.printf("dnswatch disabled (AH_DNS_WATCH=0); stabilityd shell watchdog stays active")
	}

	var (
		pending     eventKind
		pcount      int64
		pfirst      time.Time
		plast       time.Time
		timerC      <-chan time.Time
		lastTrigger time.Time
		rc          = 0
	)

	// absorb：把 reader 聚合到 eventQueue 的整批事件并进本地 pending。
	absorb := func() {
		bits, n, first := q.take()
		if bits == 0 {
			return
		}
		now := time.Now()
		if pending == 0 {
			pfirst = now
		}
		if first > 0 {
			if t := time.Unix(0, first); t.Before(pfirst) {
				pfirst = t
			}
		}
		plast = now
		pending |= bits
		pcount += n
	}

loop:
	for {
		if ctx.Err() != nil {
			log.printf("stopping (signal) pid=%d", pid)
			break
		}
		absorb()
		if pending != 0 {
			now := time.Now()
			due := nextDue(plast, pfirst, lastTrigger, cfg.debounce, cfg.maxDelay, cfg.minInterval)
			if !due.After(now) {
				mask, count := pending, pcount
				pending, pcount = 0, 0
				pfirst, plast = time.Time{}, time.Time{}
				timerC = nil
				lastTrigger = now
				trigger(ctx, cfg, log, mask, count)
				continue
			}
			timerC = time.After(due.Sub(now))
		} else {
			timerC = nil
		}
		select {
		case <-ctx.Done():
			// 回到循环顶部统一记录 stopping 并退出 0。
		case err := <-readerErr:
			if ctx.Err() == nil {
				if err == nil {
					log.printf("fatal: netlink reader stopped unexpectedly pid=%d", pid)
				} else {
					log.printf("fatal: netlink reader: %v", err)
				}
				rc = 1
			}
			break loop
		case <-notifyC:
			// 新事件到了：回到顶部 absorb 并重置静默去抖定时器。
		case <-timerC:
			// 定时器到点：回到顶部 absorb（可能刚好又有新事件）后计算是否该触发。
		}
	}

	_ = src.Close()
	log.printf("stopped pid=%d", pid)
	return rc
}

func realMain(args []string) int {
	if len(args) > 0 {
		switch args[0] {
		case "--version", "-version", "version":
			printVersion()
			return 0
		case "--check", "check":
			return runCheck()
		case "decide":
			// 1.85：纯决策表（与 tools/decide.sh 等价）；stabilityd 每拍调用，失败回落 shell。
			return runDecideCLI(args[1:])
		case "hotpolicy":
			// 1.98（阶段 3a）：daemon 热点条件纯决策（fail_count/should_close/action）；daemon.sh 优先用它，
			// 失败/坏 KV 回落原样保留的旧 shell 决策块。
			return runHotPolicyCLI(args[1:])
		case "daphase":
			// 1.99（阶段 3b）：daemon 主循环优先级纯决策（airplane > force > suspend > normal）+ do_* 标志；
			// daemon.sh 优先用它，失败/坏 KV 回落原样保留的 airplane_guard / force / suspend 分支。
			return runDaphaseCLI(args[1:])
		case "dnsprobe":
			// 1.86：DNS 探测执行（UDP/TCP + A 记录）；stabilityd dns_probe_once 优先用它，失败回落 dig。
			return runDNSProbeCLI(args[1:])
		case "dnsstate":
			// 1.96（阶段 2g）：DNS 探针失败/成功状态机（计数/阈值/grace/force_fb/T 决策）；stabilityd dns_probe_failed/
			// dns_probe_succeeded 优先用它，失败/坏 KV 回落旧 shell 逻辑。
			return runDNSStateCLI(args[1:])
		case "vpnprobe":
			// 1.92（阶段 2c）：VPN HTTP 2-URL 探测执行；stabilityd probe_vpn 优先用它，失败回落旧 curl 循环。
			return runVPNProbeCLI(args[1:])
		case "vpnstate":
			// 1.94（阶段 2e）：HTTP 探测之后的 VPN 健康状态转移；stabilityd probe_vpn 优先用它，失败回落旧 shell 状态机。
			return runVPNStateCLI(args[1:])
		case "pathprobe":
			// 1.93（阶段 2d）：客户端视角路径探针执行/判定；stabilityd probe_path 优先用它，失败回落旧 shell 逻辑。
			return runPathProbeCLI(args[1:])
		case "vipprobe":
			// 1.93（阶段 2d）：VIP 探针执行/判定；stabilityd probe_vip 优先用它，失败回落旧 shell 逻辑。
			return runVIPProbeCLI(args[1:])
		case "wakewait":
			// 1.95（阶段 2f）：等 wake / --also-file 出现（inotify 优先，轮询降级）；stabilityd sleep_loop 接入后替代 0.25s 切片。
			return runWakeWaitCLI(args[1:])
		case "stop":
			return runStop()
		case "--help", "-h", "help":
			printUsage(os.Stdout)
			return 0
		default:
			fmt.Fprintf(os.Stderr, "ah-netd: unknown argument %q\n", args[0])
			printUsage(os.Stderr)
			return 2
		}
	}
	return runDaemon()
}

func main() {
	os.Exit(realMain(os.Args[1:]))
}
