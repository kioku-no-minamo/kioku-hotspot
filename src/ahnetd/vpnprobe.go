// src/ahnetd/vpnprobe.go —— VPN HTTP 探测执行（阶段 2c：从 stabilityd.probe_vpn 的 curl 循环迁入 Go）
//
// 背景（docs/39 §6 / docs/44 §5）：stabilityd.probe_vpn 此前每拍 fork 两次
// `curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 3`，按顺序探
// https://www.gstatic.com/generate_204 与 https://ipinfo.io/；任一返回
// 2xx/3xx/401/403/404 即认为「经 VPN 能出网」。状态机（FAILS/OKS/HEALTH_STATE/
// EDGE_OKS、iface link 与 uid 路由检查）留在 shell。阶段 2c 只把「HTTP 2-URL
// 探测执行」搬进 Go `ah-netd vpnprobe`：
//
//		ah-netd vpnprobe [--url URL ...] [--timeout 3s] [--dns IP[:port]]
//
//	  - 默认按顺序 GET 上面两个 URL；首个成功即停（与旧 curl 循环一致）。
//	    2xx/3xx 不跟随重定向（与 curl 默认一致）、401/403/404 都算成功。
//	  - stdout 固定三行 KV（与 `ah-netd decide` 同风格，shell 用 IFS='=' read 解析）：
//
//	        ok=1
//	        code=204
//	        why= generate_204=204
//
//	    失败：
//
//	        ok=0
//	        code=000
//	        why= generate_204=000 ipinfo.io=000
//
//	    `code` 是最后一次尝试的 HTTP 状态码；没拿到 HTTP 响应（超时/连接/TLS/DNS 失败）
//	    用 000（与 curl -w '%{http_code}' 的 000 一致）。`why` 以空格开头（与旧 shell
//	    的 `why="$why ..."` 完全一致），每项 `<label>=<code|000>`，按尝试顺序；label 取
//	    URL 路径最后一段，空则取主机名（gstatic → generate_204；ipinfo.io/ → ipinfo.io）。
//	  - 退出码：0 = 探测完成（ok=1 或 ok=0 都是有效结果，stdout 总是可解析）；2 = 参数错；
//	    1 = 无法执行探测（无可用 DNS 解析器 / 写 stdout 失败等）。
//	    **ok=0 是探测结果不是进程失败**：stabilityd 据它计 FAILS，不会再跑一遍 curl
//	    （否则一次真实失败会 2× 超时）；只有非 0（含 126/127 不可执行）才回落旧 curl。
//	  - timeout 默认 3s（每次请求，含解析/连接/TLS；范围 50ms..5s，与 dnsprobe 共用解析）；
//	    只标准库（net/http + crypto/x509），无 CGO、无第三方依赖。
//
// Android 适配（真机是 linux/arm64、CGO_ENABLED=0 的静态 Go 二进制）：
//  1. Android 没有 /etc/resolv.conf（DNS 由 netd 管理），纯 Go 解析器会退到 127.0.0.1:53
//     而全部失败。因此 `--dns IP[:port]` 可指定解析服务器；未指定时依次看环境变量
//     AH_VPN_PROBE_DNS、模块当前 DNS 上游 $AH_NET_DIR/dns.up（默认 /data/local/tmp/ah_net，
//     和客户端/5353 走同一条上游，通常是隧道 DNS 198.19.255.254；fail-open 时是 223.5.5.5）。
//     三者都没有时用 Go 系统解析器；若宿主为 linux 且 /etc/resolv.conf 里没有 nameserver
//     （Android 典型情况）且 URL 需要域名解析 → 返回 error（exit 1），shell 回落 curl。
//  2. GOOS=linux 时 crypto/x509 不会自动读 Android 系统 CA（只在 GOOS=android 时加目录）；
//     这里在系统 roots 之外显式追加 /system/etc/security/cacerts 与
//     /apex/com.android.conscrypt/cacerts（存在才读），避免 HTTPS 报 unknown authority。
//  3. Windows/macOS/普通 Linux 行为不变：系统 roots + 系统解析器（测试/离线可用）。
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

// defaultVPNProbeURLs 与旧 shell curl 循环的两个 URL（顺序敏感：先 gstatic 再 ipinfo）。
var defaultVPNProbeURLs = []string{
	"https://www.gstatic.com/generate_204",
	"https://ipinfo.io/",
}

type vpnProbeOptions struct {
	urls    []string
	timeout time.Duration
	dns     string         // 显式 --dns，已归一化为 host:port；空 = 自动（env / dns.up / 系统）
	rootCAs *x509.CertPool // 仅 Go 单测注入用（nil = 系统 roots + Android 目录）
	diag    io.Writer      // 失败原因（超时/DNS/TLS/连接）写这里；CLI 设为 stderr，shell 重定向丢弃
}

// normalizeDNSServer 把 "IP" / "IP:port" / "[IPv6]:port" 归一化为 host:port。
func normalizeDNSServer(s string) (string, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return "", errors.New("empty dns server")
	}
	if ip := net.ParseIP(s); ip != nil {
		return net.JoinHostPort(s, "53"), nil
	}
	host, port, err := net.SplitHostPort(s)
	if err != nil || net.ParseIP(host) == nil {
		return "", fmt.Errorf("invalid dns server %q", s)
	}
	n, err := strconv.Atoi(port)
	if err != nil || n < 1 || n > 65535 {
		return "", fmt.Errorf("invalid dns server port %q", port)
	}
	return net.JoinHostPort(host, port), nil
}

// validateVPNProbeURL 只接受带主机名的 http/https URL（与 curl 可用的探测目标一致）。
func validateVPNProbeURL(raw string) error {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return fmt.Errorf("invalid url %q: %v", raw, err)
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return fmt.Errorf("invalid url %q: scheme must be http or https", raw)
	}
	if u.Hostname() == "" {
		return fmt.Errorf("invalid url %q: missing host", raw)
	}
	return nil
}

// parseVPNProbeArgs 解析 `ah-netd vpnprobe ...` 参数；未知参数/坏值返回 error（CLI exit 2）。
func parseVPNProbeArgs(args []string) (vpnProbeOptions, error) {
	o := vpnProbeOptions{timeout: 3 * time.Second}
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
		case a == "--url" || strings.HasPrefix(a, "--url="):
			v, err := val()
			if err != nil {
				return o, err
			}
			v = strings.TrimSpace(v)
			if err := validateVPNProbeURL(v); err != nil {
				return o, err
			}
			o.urls = append(o.urls, v)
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
		case a == "--dns" || strings.HasPrefix(a, "--dns="):
			v, err := val()
			if err != nil {
				return o, err
			}
			d, err := normalizeDNSServer(v)
			if err != nil {
				return o, err
			}
			o.dns = d
		default:
			return o, fmt.Errorf("unknown argument %q", a)
		}
	}
	if len(o.urls) == 0 {
		o.urls = append([]string(nil), defaultVPNProbeURLs...)
	}
	return o, nil
}

// vpnProbeStatusAccepted：与旧 shell 的 case `2??|3??|401|403|404) ok=1` 完全一致。
func vpnProbeStatusAccepted(code int) bool {
	return (code >= 200 && code < 400) || code == 401 || code == 403 || code == 404
}

// vpnURLBase 给 why 生成稳定的短标签：路径最后一段；路径为空（如 https://ipinfo.io/）用主机名。
// 空格与 '=' 会破坏 why 的 `<label>=<code>` / 空格分隔约定，统一换成 '_'。
func vpnURLBase(raw string) string {
	u, err := url.Parse(raw)
	if err != nil {
		return "url"
	}
	p := strings.TrimRight(u.Path, "/")
	if i := strings.LastIndexByte(p, '/'); i >= 0 {
		p = p[i+1:]
	}
	label := p
	if label == "" {
		label = u.Hostname()
	}
	if label == "" {
		label = "url"
	}
	label = strings.Map(func(r rune) rune {
		if r <= ' ' || r == '=' || r == '"' || r == '\\' {
			return '_'
		}
		return r
	}, label)
	return label
}

// resolvConfHasNameserver 读 resolv.conf：至少有一条合法 nameserver 才算有系统解析器。
// （Android 没有该文件；有文件但全是注释/空行也当没有。）
func resolvConfHasNameserver(path string) bool {
	b, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	for _, line := range strings.Split(string(b), "\n") {
		f := strings.Fields(strings.TrimSpace(line))
		if len(f) >= 2 && f[0] == "nameserver" {
			ip := f[1]
			if i := strings.IndexByte(ip, '%'); i >= 0 {
				ip = ip[:i]
			}
			if net.ParseIP(ip) != nil {
				return true
			}
		}
	}
	return false
}

// vpnProbeResolverUsableFor：非 linux（Windows/macOS 等）由 Go 走 OS 解析器；linux 看 resolv.conf。
// 真机 GOOS=linux/arm64（Android）没有 /etc/resolv.conf → 需 --dns / AH_NET_DIR/dns.up。
func vpnProbeResolverUsableFor(goos, resolvConf string) bool {
	if goos != "linux" {
		return true
	}
	return resolvConfHasNameserver(resolvConf)
}

func vpnProbeSystemResolverUsable() bool {
	return vpnProbeResolverUsableFor(runtime.GOOS, "/etc/resolv.conf")
}

// vpnProbeResolveDNS 选 DNS 解析服务器（返回值已归一化为 host:port；空 = Go 系统解析器）：
// 显式 --dns > AH_VPN_PROBE_DNS > $AH_NET_DIR/dns.up（模块 5353 当前上游）> ""。
// env/文件里的值非法时忽略，继续看下一层（显式 --dns 在 parse 阶段已严格校验）。
// dns.up 里的 127.0.0.1 / ::1（netmon 在 VPN DNS=auto/off 时写 "127.0.0.1" 表示走系统解析器，
// 不是真上游）当作「无自定义 DNS」忽略，避免把 127.0.0.1:53 当 DNS 造成误判。
func vpnProbeResolveDNS(explicit string) string {
	if explicit != "" {
		return explicit
	}
	if s := strings.TrimSpace(os.Getenv("AH_VPN_PROBE_DNS")); s != "" {
		if a, err := normalizeDNSServer(s); err == nil {
			return a
		}
	}
	p := filepath.Join(envOr("AH_NET_DIR", "/data/local/tmp/ah_net"), "dns.up")
	if b, err := os.ReadFile(p); err == nil {
		if a, err := normalizeDNSServer(strings.TrimSpace(string(b))); err == nil {
			if !vpnProbeIsLoopback53(a) {
				return a
			}
		}
	}
	return ""
}

// vpnProbeIsLoopback53：host 是回环地址且端口是默认 53（dns.up 的 "127.0.0.1"）。
func vpnProbeIsLoopback53(addr string) bool {
	host, port, err := net.SplitHostPort(addr)
	if err != nil || port != "53" {
		return false
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// vpnProbeNeedsDNS：有任一 URL 的主机名不是 IP 字面量时才需要 DNS（测试里的 127.0.0.1 无需）。
// localhost 由 Go 解析器查 /etc/hosts（不依赖 resolv.conf），也不算。
func vpnProbeNeedsDNS(urls []string) bool {
	for _, raw := range urls {
		u, err := url.Parse(raw)
		if err != nil {
			continue
		}
		host := u.Hostname()
		if net.ParseIP(host) == nil && !strings.EqualFold(host, "localhost") {
			return true
		}
	}
	return false
}

var (
	vpnProbeRootsOnce sync.Once
	vpnProbeRoots     *x509.CertPool
)

// vpnProbeAppendPEMDir 把目录里每个 PEM 文件追加进 pool（Android CE 目录的文件按 hash 命名）。
// 返回成功追加过证书的文件数；目录不存在/不可读返回 0（不报错）。
func vpnProbeAppendPEMDir(pool *x509.CertPool, dir string) int {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0
	}
	added := 0
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		b, err := os.ReadFile(filepath.Join(dir, e.Name()))
		if err != nil || len(b) == 0 || len(b) > 1<<20 {
			continue
		}
		if pool.AppendCertsFromPEM(b) {
			added++
		}
	}
	return added
}

// vpnProbeSystemRoots 返回系统 roots（缓存）；linux 构建额外补 Android 系统 CA 目录。
func vpnProbeSystemRoots() *x509.CertPool {
	vpnProbeRootsOnce.Do(func() {
		pool, err := x509.SystemCertPool()
		if err != nil || pool == nil {
			pool = x509.NewCertPool()
		}
		if runtime.GOOS == "linux" || runtime.GOOS == "android" {
			// GOOS=linux 的 Android 静态二进制不会自动读这些目录（crypto/x509 只在 GOOS=android 加）。
			for _, dir := range []string{
				"/system/etc/security/cacerts",
				"/apex/com.android.conscrypt/cacerts",
			} {
				vpnProbeAppendPEMDir(pool, dir)
			}
		}
		vpnProbeRoots = pool
	})
	return vpnProbeRoots
}

// buildVPNProbeClient 构造一次探测用的 HTTP client：
//   - 不跟随重定向（CheckRedirect → ErrUseLastResponse，与 curl 默认一致，3xx 直接算成功）；
//   - 每次请求总超时 o.timeout（含自定义 DNS 查询/连接/TLS/响应头）；
//   - dnsAddr 非空时用自带的纯 Go 解析器把域名指到该 DNS（Android 无 resolv.conf 的关键）；
//   - 与旧 curl -4 对齐：域名只解析 A 记录、只连 IPv4（热点侧 IPv6 被阻断/不可靠）；
//     IP 字面量 URL 按原样连接（测试/显式 --url 用）。
func buildVPNProbeClient(o vpnProbeOptions, dnsAddr string, roots *x509.CertPool) *http.Client {
	resolver := net.DefaultResolver
	if dnsAddr != "" {
		server := dnsAddr
		resolver = &net.Resolver{
			PreferGo: true,
			Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
				d := net.Dialer{Timeout: o.timeout}
				if strings.HasSuffix(network, "tcp") {
					return d.DialContext(ctx, "tcp", server)
				}
				return d.DialContext(ctx, "udp", server)
			},
		}
	}
	dialer := &net.Dialer{Timeout: o.timeout, KeepAlive: 30 * time.Second}
	tr := &http.Transport{
		Proxy: http.ProxyFromEnvironment,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, err
			}
			if net.ParseIP(host) != nil {
				return dialer.DialContext(ctx, network, addr)
			}
			// 同旧 curl -4：域名只查 A 记录，避免 IPv6 黑洞/阻断拖慢或误判。
			ips, err := resolver.LookupIP(ctx, "ip4", host)
			if err != nil {
				return nil, err
			}
			var lastErr error
			for _, ip := range ips {
				if v4 := ip.To4(); v4 != nil {
					ip = v4
				}
				conn, derr := dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
				if derr == nil {
					return conn, nil
				}
				lastErr = derr
				if ctx.Err() != nil {
					break
				}
			}
			if lastErr == nil {
				lastErr = &net.DNSError{Err: "no IPv4 address", Name: host, IsNotFound: true}
			}
			return nil, lastErr
		},
		TLSClientConfig:       &tls.Config{RootCAs: roots},
		TLSHandshakeTimeout:   o.timeout,
		ResponseHeaderTimeout: o.timeout,
		DisableKeepAlives:     true,
	}
	return &http.Client{
		Transport: tr,
		Timeout:   o.timeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			// 返回 ErrUseLastResponse：拿到 3xx 响应本身（body 未读，调用方 Close），不追 Location。
			return http.ErrUseLastResponse
		},
	}
}

// probeVPN 执行 2-URL HTTP 探测（按 o.urls 顺序；首个 2xx/3xx/401/403/404 即成功并停止）。
// 返回 error 仅表示「探测无法执行」（无可用解析器等），不是探测失败；探测失败是 ok=false 且 err=nil。
func probeVPN(o vpnProbeOptions) (ok bool, code int, why string, err error) {
	if len(o.urls) == 0 {
		return false, 0, "", errors.New("no urls")
	}
	if o.timeout <= 0 {
		o.timeout = 3 * time.Second
	}
	dnsAddr := vpnProbeResolveDNS(o.dns)
	if dnsAddr == "" && vpnProbeNeedsDNS(o.urls) && !vpnProbeSystemResolverUsable() {
		return false, 0, "", errors.New("no usable DNS resolver (/etc/resolv.conf missing; use --dns or AH_VPN_PROBE_DNS)")
	}
	roots := o.rootCAs
	if roots == nil {
		roots = vpnProbeSystemRoots()
	}
	client := buildVPNProbeClient(o, dnsAddr, roots)
	defer client.CloseIdleConnections()

	why = ""
	code = 0
	for _, raw := range o.urls {
		label := vpnURLBase(raw)
		attemptCode := 0
		req, rerr := http.NewRequest(http.MethodGet, raw, nil)
		if rerr != nil && o.diag != nil {
			fmt.Fprintf(o.diag, "vpnprobe: %s: %v\n", raw, rerr)
		}
		if rerr == nil {
			req.Header.Set("User-Agent", "ah-netd-vpnprobe")
			resp, derr := client.Do(req)
			if derr == nil {
				attemptCode = resp.StatusCode
				_ = resp.Body.Close()
			} else if o.diag != nil {
				// 仅诊断用（stdout 契约不变）：设备上直接跑 CLI 时能看到 DNS/TLS/超时原因。
				fmt.Fprintf(o.diag, "vpnprobe: %s: %v\n", raw, derr)
			}
		}
		code = attemptCode
		why += fmt.Sprintf(" %s=%03d", label, attemptCode)
		if vpnProbeStatusAccepted(attemptCode) {
			return true, attemptCode, why, nil
		}
	}
	return false, code, why, nil
}

// formatVPNProbeResult 输出固定三行 KV（trailing newline）：
//
//	ok=1|0\ncode=NNN\nwhy= <label>=<NNN> ...\n
func formatVPNProbeResult(ok bool, code int, why string) string {
	okv := 0
	if ok {
		okv = 1
	}
	return fmt.Sprintf("ok=%d\ncode=%03d\nwhy=%s\n", okv, code, why)
}

// runVPNProbeCLI 处理 `ah-netd vpnprobe ...`：
//   - 0：探测完成，stdout 三行 KV 总是可解析（ok=1 或 ok=0）；
//   - 1：无法执行探测（无可用解析器/写 stdout 失败），stderr 有原因；
//   - 2：参数错（stderr）。
func runVPNProbeCLI(args []string) int {
	o, err := parseVPNProbeArgs(args)
	if err != nil {
		fmt.Fprintf(os.Stderr, "vpnprobe: %v\n", err)
		return 2
	}
	o.diag = os.Stderr // 单 URL 的超时/DNS/TLS 原因写 stderr（shell 2>/dev/null 丢弃；stdout 契约不变）
	ok, code, why, err := probeVPN(o)
	if err != nil {
		fmt.Fprintf(os.Stderr, "vpnprobe: %v\n", err)
		return 1
	}
	if _, err := os.Stdout.WriteString(formatVPNProbeResult(ok, code, why)); err != nil {
		return 1
	}
	return 0
}
