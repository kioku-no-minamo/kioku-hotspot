// src/ahnetd/dnsprobe.go —— DNS 探测执行（1.86：阶段 2b，从 dig 迁入 Go）
//
// 背景（docs/33–38）：stabilityd 每秒探 `192.168.1.1:5353` 是否答对 `one.one.one.one`
// （期望 1.1.1.1/1.0.0.1）。此前每次探针 fork `timeout`+`dig`（Termux 包），再 0.3s 复检、
// UDP 答错才 +tcp 重试。1.86 把**单次探测执行**（构造 DNS 查询、UDP/TCP、解析 A 记录）
// 搬进 Go `ah-netd dnsprobe`：
//   - `stabilityd.dns_probe_once` 优先调它，输出与 `dig +short` 同类（每行一个 A 记录）；
//     退出码：0=有响应（可能无 A 记录），非 0=超时/网络错误/RCODE 错（调用方保持 RAW 为空）；
//   - 失败/不可执行（非 Linux/旧 bin，如本机离线测试）→ 回落 `dig`（`DNS_PROBE_GO=0` 可强制）；
//   - **状态机仍在 shell**：0.3s 复检、UDP 答错才试 TCP、2-strike、force_fb、T 立即、grace/冷却
//     等仍由 stabilityd 主循环控制（本文件只做“一次查询”）。
//
// 仅标准库；`encoding/binary` 手写 DNS 报文解析（无第三方依赖、无 CGO）。
package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"time"
)

type dnsProbeOptions struct {
	server  string
	port    int
	name    string
	timeout time.Duration
	tcp     bool
	rtt     bool // 1.88：向 stderr 输出 rtt_ms=<耗时>（供 dns-rtt.sh 采样；不影响 stdout 的 A 记录）
}

func defaultDNSProbeOptions() dnsProbeOptions {
	return dnsProbeOptions{server: "192.168.1.1", port: 5353, name: "one.one.one.one", timeout: time.Second}
}

// parseDNSProbeArgs 解析 `ah-netd dnsprobe ...` 参数（尽量简单、严格；错误 exit 2）。
func parseDNSProbeArgs(args []string) (dnsProbeOptions, error) {
	o := defaultDNSProbeOptions()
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
		case a == "--tcp":
			o.tcp = true
		case a == "--udp":
			o.tcp = false
		case a == "--rtt":
			o.rtt = true
		case a == "--server" || strings.HasPrefix(a, "--server="):
			v, err := val()
			if err != nil {
				return o, err
			}
			o.server = v
		case a == "--port" || strings.HasPrefix(a, "--port="):
			v, err := val()
			if err != nil {
				return o, err
			}
			n, err := strconv.Atoi(v)
			if err != nil || n < 1 || n > 65535 {
				return o, fmt.Errorf("invalid port %q", v)
			}
			o.port = n
		case a == "--name" || strings.HasPrefix(a, "--name="):
			v, err := val()
			if err != nil {
				return o, err
			}
			o.name = v
		case a == "--timeout" || strings.HasPrefix(a, "--timeout="):
			v, err := val()
			if err != nil {
				return o, err
			}
			d, err := parseProbeTimeout(v)
			if err != nil {
				return o, err
			}
			o.timeout = d
		default:
			return o, fmt.Errorf("unknown argument %q", a)
		}
	}
	if strings.TrimSpace(o.server) == "" {
		return o, errors.New("empty server")
	}
	if _, err := buildDNSQuery(o.name, 1); err != nil {
		return o, err
	}
	return o, nil
}

func parseProbeTimeout(v string) (time.Duration, error) {
	v = strings.TrimSpace(v)
	if v == "" {
		return time.Second, nil
	}
	if d, err := time.ParseDuration(v); err == nil {
		if d < 50*time.Millisecond || d > 5*time.Second {
			return 0, fmt.Errorf("timeout %q out of range (50ms..5s)", v)
		}
		return d, nil
	}
	sec, err := strconv.ParseFloat(v, 64)
	if err != nil {
		return 0, fmt.Errorf("invalid timeout %q", v)
	}
	d := time.Duration(sec * float64(time.Second))
	if d < 50*time.Millisecond || d > 5*time.Second {
		return 0, fmt.Errorf("timeout %q out of range (50ms..5s)", v)
	}
	return d, nil
}

// buildDNSQuery 构造一个标准 A/IN 递归查询（12 字节头 + QNAME + QTYPE/QCLASS），
// 无 EDNS/附加段（与 dig +short 的最小查询等价）。RD=1；ID 由调用方给。
func buildDNSQuery(name string, id uint16) ([]byte, error) {
	n := strings.TrimSuffix(strings.TrimSpace(name), ".")
	if n == "" || len(n) > 253 {
		return nil, fmt.Errorf("invalid dns name %q", name)
	}
	q := make([]byte, 12, 12+len(n)+6)
	binary.BigEndian.PutUint16(q[0:2], id)
	binary.BigEndian.PutUint16(q[2:4], 0x0100) // RD
	binary.BigEndian.PutUint16(q[4:6], 1)      // QDCOUNT
	for _, lab := range strings.Split(n, ".") {
		if lab == "" || len(lab) > 63 {
			return nil, fmt.Errorf("invalid dns label in %q", name)
		}
		for i := 0; i < len(lab); i++ {
			if lab[i] <= ' ' || lab[i] >= 0x7f {
				return nil, fmt.Errorf("invalid dns label char in %q", name)
			}
		}
		q = append(q, byte(len(lab)))
		q = append(q, lab...)
	}
	q = append(q, 0)    // root
	q = append(q, 0, 1) // QTYPE A
	q = append(q, 0, 1) // QCLASS IN
	return q, nil
}

// skipDNSName 跳过（可能带压缩指针的）域名，返回下一个字段偏移。
func skipDNSName(msg []byte, off int) (int, error) {
	for i := 0; i < 128; i++ {
		if off < 0 || off >= len(msg) {
			return 0, errors.New("dns name out of range")
		}
		l := int(msg[off])
		if l == 0 {
			return off + 1, nil
		}
		if l&0xC0 == 0xC0 {
			if off+1 >= len(msg) {
				return 0, errors.New("truncated dns pointer")
			}
			return off + 2, nil
		}
		if l&0xC0 != 0 {
			return 0, errors.New("bad dns label")
		}
		off++
		if off+l > len(msg) {
			return 0, errors.New("truncated dns label")
		}
		off += l
	}
	return 0, errors.New("dns name too long")
}

// parseDNSResponse 解析响应：校验 ID/QR；返回 answer 里的 A 记录（顺序保持）与 RCODE。
// 只读取 answer section（忽略 authority/additional）；CNAME/其它类型跳过。
func parseDNSResponse(msg []byte, id uint16) ([]string, int, error) {
	if len(msg) < 12 {
		return nil, 0, errors.New("dns response too short")
	}
	if binary.BigEndian.Uint16(msg[0:2]) != id {
		return nil, 0, errors.New("dns response id mismatch")
	}
	flags := binary.BigEndian.Uint16(msg[2:4])
	if flags&0x8000 == 0 {
		return nil, 0, errors.New("dns packet is not a response")
	}
	rcode := int(flags & 0x000F)
	qd := int(binary.BigEndian.Uint16(msg[4:6]))
	an := int(binary.BigEndian.Uint16(msg[6:8]))
	off := 12
	for i := 0; i < qd; i++ {
		var err error
		off, err = skipDNSName(msg, off)
		if err != nil {
			return nil, 0, err
		}
		if off+4 > len(msg) {
			return nil, 0, errors.New("truncated dns question")
		}
		off += 4
	}
	answers := make([]string, 0, an)
	for i := 0; i < an; i++ {
		var err error
		off, err = skipDNSName(msg, off)
		if err != nil {
			return nil, 0, err
		}
		if off+10 > len(msg) {
			return nil, 0, errors.New("truncated dns rr header")
		}
		typ := binary.BigEndian.Uint16(msg[off : off+2])
		class := binary.BigEndian.Uint16(msg[off+2 : off+4])
		rdlen := int(binary.BigEndian.Uint16(msg[off+8 : off+10]))
		off += 10
		if off+rdlen > len(msg) {
			return nil, 0, errors.New("truncated dns rdata")
		}
		if typ == 1 && class == 1 && rdlen == 4 { // A/IN
			answers = append(answers, net.IP(msg[off:off+4]).String())
		}
		off += rdlen
	}
	return answers, rcode, nil
}

// probeDNS 执行一次 UDP 或 TCP 查询；超时/连接错误/RCODE!=0 返回 error（调用方当作“无响应”）。
// 有响应但无 A 记录 → (空, nil)（与 dig rc=0 / +short 空输出一致）。
func probeDNS(o dnsProbeOptions) ([]string, error) {
	addr := net.JoinHostPort(o.server, strconv.Itoa(o.port))
	id := uint16(time.Now().UnixNano() & 0xffff)
	if id == 0 {
		id = 1
	}
	q, err := buildDNSQuery(o.name, id)
	if err != nil {
		return nil, err
	}
	if o.tcp {
		conn, err := net.DialTimeout("tcp", addr, o.timeout)
		if err != nil {
			return nil, err
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(o.timeout))
		hdr := []byte{byte(len(q) >> 8), byte(len(q))}
		if _, err := conn.Write(append(hdr, q...)); err != nil {
			return nil, err
		}
		var lb [2]byte
		if _, err := io.ReadFull(conn, lb[:]); err != nil {
			return nil, err
		}
		n := int(binary.BigEndian.Uint16(lb[:]))
		if n < 12 || n > 65535 {
			return nil, fmt.Errorf("bad tcp dns length %d", n)
		}
		msg := make([]byte, n)
		if _, err := io.ReadFull(conn, msg); err != nil {
			return nil, err
		}
		answers, rcode, err := parseDNSResponse(msg, id)
		if err != nil {
			return nil, err
		}
		if rcode != 0 {
			return nil, fmt.Errorf("dns rcode=%d", rcode)
		}
		return answers, nil
	}
	conn, err := net.DialTimeout("udp", addr, o.timeout)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(o.timeout))
	if _, err := conn.Write(q); err != nil {
		return nil, err
	}
	buf := make([]byte, 4096)
	n, err := conn.Read(buf)
	if err != nil {
		return nil, err
	}
	answers, rcode, err := parseDNSResponse(buf[:n], id)
	if err != nil {
		return nil, err
	}
	if rcode != 0 {
		return nil, fmt.Errorf("dns rcode=%d", rcode)
	}
	return answers, nil
}

// runDNSProbeCLI：成功 exit 0（每行一个 A 记录，可能空）；无响应/RCODE 错 exit 1；参数错 exit 2。
func runDNSProbeCLI(args []string) int {
	o, err := parseDNSProbeArgs(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "dnsprobe: %v\n", err)
		return 2
	}
	start := time.Now()
	answers, err := probeDNS(o)
	if o.rtt {
		fmt.Fprintf(os.Stderr, "rtt_ms=%d\n", time.Since(start).Milliseconds())
	}
	if err != nil {
		return 1
	}
	for _, ip := range answers {
		fmt.Fprintln(os.Stdout, ip)
	}
	return 0
}
