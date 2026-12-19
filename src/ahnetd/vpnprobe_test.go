package main

import (
	"bytes"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestParseVPNProbeArgs(t *testing.T) {
	o, err := parseVPNProbeArgs(nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(o.urls) != 2 || o.urls[0] != "https://www.gstatic.com/generate_204" || o.urls[1] != "https://ipinfo.io/" {
		t.Fatalf("default urls = %v", o.urls)
	}
	if o.timeout != 3*time.Second || o.dns != "" {
		t.Fatalf("defaults = timeout %v dns %q", o.timeout, o.dns)
	}

	o, err = parseVPNProbeArgs([]string{
		"--url", "http://127.0.0.1:8080/first",
		"--url=http://127.0.0.1:8080/second",
		"--timeout", "250ms",
		"--dns", "127.0.0.1:5353",
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(o.urls) != 2 || o.urls[0] != "http://127.0.0.1:8080/first" || o.urls[1] != "http://127.0.0.1:8080/second" {
		t.Fatalf("override urls = %v", o.urls)
	}
	if o.timeout != 250*time.Millisecond || o.dns != "127.0.0.1:5353" {
		t.Fatalf("overrides = timeout %v dns %q", o.timeout, o.dns)
	}

	// 数值秒数；裸 IP 的 --dns 自动补 :53；--url 只给一次即覆盖默认（不是追加默认）。
	o, err = parseVPNProbeArgs([]string{"--timeout=2", "--dns=1.1.1.1", "--url", "http://127.0.0.1:9/only"})
	if err != nil {
		t.Fatal(err)
	}
	if o.timeout != 2*time.Second || o.dns != "1.1.1.1:53" || len(o.urls) != 1 || o.urls[0] != "http://127.0.0.1:9/only" {
		t.Fatalf("single override = %+v", o)
	}
	if o, err = parseVPNProbeArgs([]string{"--dns", "[::1]:5353"}); err != nil || o.dns != "[::1]:5353" {
		t.Fatalf("ipv6 dns: %+v %v", o, err)
	}

	bad := [][]string{
		{"--url", "ftp://example.com/x"},
		{"--url", "example.com/x"},
		{"--url", ""},
		{"--url"},
		{"--timeout", "9s"},
		{"--timeout", "bogus"},
		{"--timeout"},
		{"--dns", "not-an-ip"},
		{"--dns", "127.0.0.1:0"},
		{"--dns"},
		{"--bogus"},
	}
	for _, args := range bad {
		if _, err := parseVPNProbeArgs(args); err == nil {
			t.Errorf("args %q should error", args)
		}
	}
}

func TestVPNProbeStatusAccepted(t *testing.T) {
	yes := []int{200, 204, 299, 300, 301, 302, 307, 308, 399, 401, 403, 404}
	no := []int{0, 100, 199, 400, 402, 405, 429, 500, 502, 503}
	for _, c := range yes {
		if !vpnProbeStatusAccepted(c) {
			t.Errorf("status %d should be accepted", c)
		}
	}
	for _, c := range no {
		if vpnProbeStatusAccepted(c) {
			t.Errorf("status %d should not be accepted", c)
		}
	}
}

func TestVPNURLBase(t *testing.T) {
	cases := map[string]string{
		"https://www.gstatic.com/generate_204": "generate_204",
		"https://ipinfo.io/":                   "ipinfo.io",
		"http://127.0.0.1:9/a/b/":              "b",
		"http://127.0.0.1:9/":                  "127.0.0.1",
		"http://127.0.0.1:9/a%20b":             "a_b",
		"http://[::1]:9/x?y=1":                 "x",
		"http://127.0.0.1:9/a=b":               "a_b",
		"http://127.0.0.1:9/path/last?q=1":     "last",
	}
	for raw, want := range cases {
		if got := vpnURLBase(raw); got != want {
			t.Errorf("vpnURLBase(%q) = %q, want %q", raw, got, want)
		}
	}
	if got := vpnURLBase("https://www.gstatic.com/generate_204"); got != "generate_204" {
		t.Errorf("default label = %q", got)
	}
}

// TestVPNProbeHTTPStatuses：httptest 覆盖 204/200/301/401/403/404/500/503。
func TestVPNProbeHTTPStatuses(t *testing.T) {
	cases := []struct {
		name   string
		path   string
		status int
		wantOK bool
	}{
		{"204", "/generate_204", 204, true},
		{"200", "/ok", 200, true},
		{"301 no follow", "/redir", 301, true},
		{"401", "/auth", 401, true},
		{"403", "/forbidden", 403, true},
		{"404", "/missing", 404, true},
		{"500", "/err", 500, false},
		{"503", "/unavail", 503, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			var hits int32
			var method string
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				atomic.AddInt32(&hits, 1)
				method = r.Method
				if c.status == 301 {
					w.Header().Set("Location", "/should-not-follow")
				}
				w.WriteHeader(c.status)
				if c.status != 204 {
					_, _ = w.Write([]byte("body"))
				}
			}))
			defer srv.Close()

			ok, code, why, err := probeVPN(vpnProbeOptions{
				urls:    []string{srv.URL + c.path},
				timeout: 2 * time.Second,
			})
			if err != nil {
				t.Fatalf("probeVPN: %v", err)
			}
			if ok != c.wantOK {
				t.Errorf("ok = %v, want %v (code=%d why=%q)", ok, c.wantOK, code, why)
			}
			if code != c.status {
				t.Errorf("code = %d, want %d", code, c.status)
			}
			wantWhy := fmt.Sprintf(" %s=%03d", strings.TrimPrefix(c.path, "/"), c.status)
			if why != wantWhy {
				t.Errorf("why = %q, want %q", why, wantWhy)
			}
			if method != http.MethodGet {
				t.Errorf("method = %q, want GET", method)
			}
			if hits != 1 {
				t.Errorf("hits = %d, want 1 (no redirect follow; stop on first URL)", hits)
			}
		})
	}
}

// TestVPNProbeFirstFailsSecondSucceeds：按顺序；首个 500 继续，第二个 200 成功即停。
func TestVPNProbeFirstFailsSecondSucceeds(t *testing.T) {
	var mu sync.Mutex
	var paths []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		paths = append(paths, r.URL.Path)
		mu.Unlock()
		switch r.URL.Path {
		case "/first":
			w.WriteHeader(http.StatusInternalServerError)
		case "/second":
			w.WriteHeader(http.StatusOK)
		case "/first-ok":
			w.WriteHeader(http.StatusNoContent)
		default:
			w.WriteHeader(http.StatusTeapot)
		}
	}))
	defer srv.Close()

	ok, code, why, err := probeVPN(vpnProbeOptions{
		urls:    []string{srv.URL + "/first", srv.URL + "/second"},
		timeout: 2 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !ok || code != 200 || why != " first=500 second=200" {
		t.Fatalf("first-fail-second-ok = ok:%v code:%d why:%q", ok, code, why)
	}
	mu.Lock()
	got := append([]string(nil), paths...)
	mu.Unlock()
	if len(got) != 2 || got[0] != "/first" || got[1] != "/second" {
		t.Fatalf("request order = %v, want [/first /second]", got)
	}

	// 首个成功即停：第二个 URL 不应被请求。
	mu.Lock()
	paths = nil
	mu.Unlock()
	ok, code, why, err = probeVPN(vpnProbeOptions{
		urls:    []string{srv.URL + "/first-ok", srv.URL + "/second"},
		timeout: 2 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !ok || code != 204 || why != " first-ok=204" {
		t.Fatalf("first-ok = ok:%v code:%d why:%q", ok, code, why)
	}
	mu.Lock()
	got = append([]string(nil), paths...)
	mu.Unlock()
	if len(got) != 1 || got[0] != "/first-ok" {
		t.Fatalf("requests after first success = %v, want [/first-ok]", got)
	}
}

// TestVPNProbeBothFail：两个 URL 都失败 → ok=0，code=最后一个状态码，why 记录两项。
func TestVPNProbeBothFail(t *testing.T) {
	var hits int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&hits, 1)
		switch r.URL.Path {
		case "/a":
			w.WriteHeader(http.StatusInternalServerError)
		case "/b":
			w.WriteHeader(http.StatusServiceUnavailable)
		default:
			w.WriteHeader(http.StatusOK)
		}
	}))
	defer srv.Close()

	ok, code, why, err := probeVPN(vpnProbeOptions{
		urls:    []string{srv.URL + "/a", srv.URL + "/b"},
		timeout: 2 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}
	if ok || code != 503 || why != " a=500 b=503" {
		t.Fatalf("both-fail = ok:%v code:%d why:%q", ok, code, why)
	}
	if hits != 2 {
		t.Fatalf("hits = %d, want 2", hits)
	}
}

// TestVPNProbeTimeout：超时 → 000、总耗时受限；首 URL 超时后第二个成功仍算成功。
func TestVPNProbeTimeout(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/slow" {
			time.Sleep(500 * time.Millisecond)
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	start := time.Now()
	ok, code, why, err := probeVPN(vpnProbeOptions{
		urls:    []string{srv.URL + "/slow"},
		timeout: 120 * time.Millisecond,
	})
	elapsed := time.Since(start)
	if err != nil {
		t.Fatal(err)
	}
	if ok || code != 0 || why != " slow=000" {
		t.Fatalf("timeout = ok:%v code:%d why:%q", ok, code, why)
	}
	if elapsed > 1500*time.Millisecond {
		t.Fatalf("timeout took too long: %v", elapsed)
	}

	// 首 URL 超时（000）→ 第二个 ok → 整体成功，code=200。
	start = time.Now()
	ok, code, why, err = probeVPN(vpnProbeOptions{
		urls:    []string{srv.URL + "/slow", srv.URL + "/fast"},
		timeout: 150 * time.Millisecond,
	})
	elapsed = time.Since(start)
	if err != nil {
		t.Fatal(err)
	}
	if !ok || code != 204 || why != " slow=000 fast=204" {
		t.Fatalf("slow-then-fast = ok:%v code:%d why:%q", ok, code, why)
	}
	if elapsed > 1500*time.Millisecond {
		t.Fatalf("slow-then-fast took too long: %v", elapsed)
	}
}

// TestVPNProbeConnectionRefused：连不上 → ok=0 code=000（无 HTTP 响应）。
func TestVPNProbeConnectionRefused(t *testing.T) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Skipf("listen: %v", err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()

	start := time.Now()
	var diag bytes.Buffer
	ok, code, why, err := probeVPN(vpnProbeOptions{
		urls:    []string{"http://" + addr + "/closed"},
		timeout: 800 * time.Millisecond,
		diag:    &diag,
	})
	if err != nil {
		t.Fatal(err)
	}
	if ok || code != 0 || why != " closed=000" {
		t.Fatalf("refused = ok:%v code:%d why:%q", ok, code, why)
	}
	if time.Since(start) > 3*time.Second {
		t.Fatalf("connection refused took too long: %v", time.Since(start))
	}
	if !strings.Contains(diag.String(), "/closed") {
		t.Fatalf("diag = %q, want URL/err diagnostic on stderr path", diag.String())
	}
}

// TestVPNProbeHTTPSAndRootCADir：HTTPS 用注入 roots；Android CA 目录加载助手可用。
func TestVPNProbeHTTPSAndRootCADir(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()
	srv.Config.ErrorLog = log.New(io.Discard, "", 0)

	// 把测试服务器证书写成 PEM（模拟 Android /system/etc/security/cacerts/<hash>.0）。
	dir := t.TempDir()
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw})
	if pemBytes == nil {
		t.Fatal("encode cert PEM failed")
	}
	if err := os.WriteFile(filepath.Join(dir, "vpnprobe-test.0"), pemBytes, 0o600); err != nil {
		t.Fatal(err)
	}

	pool := x509.NewCertPool()
	if n := vpnProbeAppendPEMDir(pool, dir); n != 1 {
		t.Fatalf("vpnProbeAppendPEMDir added %d certs, want 1", n)
	}
	if n := vpnProbeAppendPEMDir(pool, filepath.Join(dir, "no-such-dir")); n != 0 {
		t.Fatalf("missing dir added %d certs", n)
	}

	ok, code, why, err := probeVPN(vpnProbeOptions{
		urls:    []string{srv.URL + "/generate_204"},
		timeout: 2 * time.Second,
		rootCAs: pool,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !ok || code != 204 || why != " generate_204=204" {
		t.Fatalf("https with roots = ok:%v code:%d why:%q", ok, code, why)
	}

	// 空 roots 池必须验证失败（证明证书校验没有被跳过）。
	ok, code, why, err = probeVPN(vpnProbeOptions{
		urls:    []string{srv.URL + "/generate_204"},
		timeout: 2 * time.Second,
		rootCAs: x509.NewCertPool(),
	})
	if err != nil {
		t.Fatal(err)
	}
	if ok || code != 0 || why != " generate_204=000" {
		t.Fatalf("https with empty roots = ok:%v code:%d why:%q", ok, code, why)
	}
}

// dnsQuestionType 从查询报文取 QTYPE（仅测试用；A=1/AAAA=28）。
func dnsQuestionType(q []byte) uint16 {
	if len(q) < 12 {
		return 0
	}
	off := 12
	for off < len(q) {
		l := int(q[off])
		if l == 0 {
			off++
			break
		}
		if l&0xC0 != 0 {
			return 0
		}
		off += 1 + l
	}
	if off+4 > len(q) {
		return 0
	}
	return uint16(q[off])<<8 | uint16(q[off+1])
}

// vpnProbeTestDNSResponse 造一个不含 EDNS0 OPT 的响应：Go 的解析器查询会带 OPT
// （ARCOUNT=1），不能直接套 dnsprobe_test.go 的 makeResponse（它 echo `query[12:]`，
// 会把 OPT 留在 body 里但 ARCOUNT=0 → 响应畸形）；这里只 echo 问题段。
func vpnProbeTestDNSResponse(q []byte, rcode byte, answer [][4]byte) []byte {
	off := 12
	for off < len(q) {
		l := int(q[off])
		if l == 0 {
			off++
			break
		}
		if l&0xC0 != 0 {
			return nil
		}
		off += 1 + l
	}
	questionEnd := off + 4
	if questionEnd > len(q) {
		return nil
	}
	resp := make([]byte, 0, questionEnd+16*len(answer))
	resp = append(resp, q[:2]...) // ID
	resp = append(resp, 0x81, 0x80|rcode&0x0f)
	resp = append(resp, 0, 1) // QDCOUNT 1
	resp = append(resp, byte(len(answer)>>8), byte(len(answer)))
	resp = append(resp, 0, 0, 0, 0) // NS/AR
	resp = append(resp, q[12:questionEnd]...)
	for _, ip := range answer {
		resp = append(resp, 0xC0, 0x0C)  // name ptr -> question
		resp = append(resp, 0, 1, 0, 1)  // A / IN
		resp = append(resp, 0, 0, 0, 60) // TTL 60
		resp = append(resp, 0, 4)        // RDLENGTH
		resp = append(resp, ip[:]...)
	}
	return resp
}

// startVPNProbeTestDNS 起一个只答 A 的假 DNS（127.0.0.1；rcode=3 时答 NXDOMAIN）。
// AAAA 查询答 NOERROR/NODATA（无 answer），让 Go 解析器回落到 A。
func startVPNProbeTestDNS(t *testing.T, answer [4]byte, rcode byte) string {
	t.Helper()
	pc, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Skipf("udp listen: %v", err)
	}
	t.Cleanup(func() { _ = pc.Close() })
	go func() {
		buf := make([]byte, 1024)
		for {
			n, peer, err := pc.ReadFromUDP(buf)
			if err != nil {
				return
			}
			q := append([]byte(nil), buf[:n]...)
			var resp []byte
			if rcode != 0 {
				resp = vpnProbeTestDNSResponse(q, rcode, nil)
			} else if dnsQuestionType(q) == 1 {
				resp = vpnProbeTestDNSResponse(q, 0, [][4]byte{answer})
			} else {
				resp = vpnProbeTestDNSResponse(q, 0, nil)
			}
			if resp == nil {
				continue
			}
			_, _ = pc.WriteToUDP(resp, peer)
		}
	}()
	return pc.LocalAddr().(*net.UDPAddr).String()
}

func vpnProbeFakeHostURL(t *testing.T, srv *httptest.Server, host, path string) string {
	t.Helper()
	u, err := url.Parse(srv.URL)
	if err != nil {
		t.Fatal(err)
	}
	return "http://" + host + ":" + u.Port() + path
}

// TestVPNProbeCustomDNS：--dns 指定纯 Go DNS 解析（Android 无 /etc/resolv.conf 的替代）：
// A=127.0.0.1 时主机名 URL 成功；NXDOMAIN → 000。
func TestVPNProbeCustomDNS(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.Host, "vpnprobe.test:") {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	dnsAddr := startVPNProbeTestDNS(t, [4]byte{127, 0, 0, 1}, 0)
	ok, code, why, err := probeVPN(vpnProbeOptions{
		urls:    []string{vpnProbeFakeHostURL(t, srv, "vpnprobe.test", "/generate_204")},
		timeout: 2 * time.Second,
		dns:     dnsAddr,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !ok || code != 204 || why != " generate_204=204" {
		t.Fatalf("custom dns = ok:%v code:%d why:%q", ok, code, why)
	}

	// HTTPS + custom DNS：URL 主机名 example.com（httptest 证书的 SAN）经 fake DNS → 127.0.0.1，
	// 验证 TLS 仍按 URL 主机名做 SNI/证书校验（不是按拨号 IP）。
	tlsSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.Host, "example.com:") {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer tlsSrv.Close()
	tlsSrv.Config.ErrorLog = log.New(io.Discard, "", 0)
	tu, err := url.Parse(tlsSrv.URL)
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(tlsSrv.Certificate())
	ok, code, why, err = probeVPN(vpnProbeOptions{
		urls:    []string{"https://example.com:" + tu.Port() + "/generate_204"},
		timeout: 2 * time.Second,
		dns:     dnsAddr,
		rootCAs: pool,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !ok || code != 204 || why != " generate_204=204" {
		t.Fatalf("https custom dns = ok:%v code:%d why:%q", ok, code, why)
	}

	nxAddr := startVPNProbeTestDNS(t, [4]byte{127, 0, 0, 1}, 3)
	start := time.Now()
	ok, code, why, err = probeVPN(vpnProbeOptions{
		urls:    []string{vpnProbeFakeHostURL(t, srv, "does-not-exist.test", "/generate_204")},
		timeout: 2 * time.Second,
		dns:     nxAddr,
	})
	if err != nil {
		t.Fatal(err)
	}
	if ok || code != 0 || why != " generate_204=000" {
		t.Fatalf("dns nxdomain = ok:%v code:%d why:%q", ok, code, why)
	}
	if time.Since(start) > 2*time.Second {
		t.Fatalf("NXDOMAIN probe too slow: %v", time.Since(start))
	}
}

// TestVPNProbeDNSServerAutoDetect：未给 --dns 时读 $AH_NET_DIR/dns.up（设备上由 netmon 写）。
func TestVPNProbeDNSServerAutoDetect(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	dnsAddr := startVPNProbeTestDNS(t, [4]byte{127, 0, 0, 1}, 0)
	netDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(netDir, "dns.up"), []byte(" "+dnsAddr+" \n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("AH_NET_DIR", netDir)
	t.Setenv("AH_VPN_PROBE_DNS", "")

	if got := vpnProbeResolveDNS(""); got != dnsAddr {
		t.Fatalf("vpnProbeResolveDNS = %q, want %q", got, dnsAddr)
	}
	ok, code, why, err := probeVPN(vpnProbeOptions{
		urls:    []string{vpnProbeFakeHostURL(t, srv, "dns-up.test", "/generate_204")},
		timeout: 2 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !ok || code != 204 || why != " generate_204=204" {
		t.Fatalf("dns.up auto = ok:%v code:%d why:%q", ok, code, why)
	}

	// dns.up=127.0.0.1（vpn DNS auto/off 时 netmon 写的“走系统解析器”占位）→ 忽略；
	// 显式 --dns 127.0.0.1:53 仍然尊重。
	if err := os.WriteFile(filepath.Join(netDir, "dns.up"), []byte("127.0.0.1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := vpnProbeResolveDNS(""); got != "" {
		t.Fatalf("loopback dns.up should be ignored, got %q", got)
	}
	if got := vpnProbeResolveDNS("127.0.0.1:53"); got != "127.0.0.1:53" {
		t.Fatalf("explicit loopback --dns should be honored, got %q", got)
	}
}

func TestVPNProbeResolvConfDetection(t *testing.T) {
	if vpnProbeNeedsDNS([]string{"http://127.0.0.1:1/x", "http://[::1]:1/x"}) {
		t.Error("IP-literal URLs should not need DNS")
	}
	if vpnProbeNeedsDNS([]string{"http://localhost:1/x"}) {
		t.Error("localhost should not need DNS")
	}
	if !vpnProbeNeedsDNS([]string{"http://127.0.0.1:1/x", "https://ipinfo.io/"}) {
		t.Error("hostname URL should need DNS")
	}

	dir := t.TempDir()
	good := filepath.Join(dir, "resolv.good")
	if err := os.WriteFile(good, []byte("# comment\nnameserver 1.1.1.1\nnameserver 2001:db8::1%eth0\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	empty := filepath.Join(dir, "resolv.empty")
	if err := os.WriteFile(empty, []byte("# no servers\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	bad := filepath.Join(dir, "resolv.bad")
	if err := os.WriteFile(bad, []byte("nameserver not-an-ip\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if !resolvConfHasNameserver(good) {
		t.Error("good resolv.conf should be usable")
	}
	if resolvConfHasNameserver(empty) {
		t.Error("empty resolv.conf should be unusable")
	}
	if resolvConfHasNameserver(bad) {
		t.Error("bad nameserver should be unusable")
	}
	if resolvConfHasNameserver(filepath.Join(dir, "missing")) {
		t.Error("missing resolv.conf should be unusable")
	}
	// linux 且无 resolv.conf（Android 情形）→ 系统解析器不可用；非 linux 一律可用。
	if vpnProbeResolverUsableFor("linux", filepath.Join(dir, "missing")) {
		t.Error("linux without resolv.conf should be unusable")
	}
	if !vpnProbeResolverUsableFor("linux", good) {
		t.Error("linux with nameserver should be usable")
	}
	if !vpnProbeResolverUsableFor("windows", filepath.Join(dir, "missing")) {
		t.Error("non-linux should be usable")
	}
}

func captureVPNProbeStdout(t *testing.T, fn func()) string {
	t.Helper()
	old := os.Stdout
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan string, 1)
	go func() {
		b, _ := io.ReadAll(r)
		done <- string(b)
	}()
	os.Stdout = w
	defer func() { os.Stdout = old }()
	fn()
	_ = w.Close()
	os.Stdout = old
	return <-done
}

// TestRunVPNProbeCLI：exit 0 的 stdout 格式固定可解析（成功与失败都 exit 0）；坏参数 exit 2。
func TestRunVPNProbeCLI(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/bad" {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	var rc int
	out := captureVPNProbeStdout(t, func() {
		rc = runVPNProbeCLI([]string{"--url", srv.URL + "/ok", "--timeout", "2s"})
	})
	if rc != 0 {
		t.Fatalf("ok rc = %d, want 0", rc)
	}
	want := "ok=1\ncode=204\nwhy= ok=204\n"
	if out != want {
		t.Fatalf("ok stdout = %q, want %q", out, want)
	}

	out = captureVPNProbeStdout(t, func() {
		rc = runVPNProbeCLI([]string{"--url", srv.URL + "/bad", "--timeout", "2s"})
	})
	if rc != 0 {
		t.Fatalf("probe-failed rc = %d, want 0 (ok=0 is a result, not a command failure)", rc)
	}
	want = "ok=0\ncode=500\nwhy= bad=500\n"
	if out != want {
		t.Fatalf("fail stdout = %q, want %q", out, want)
	}

	if rc = runVPNProbeCLI([]string{"--bogus"}); rc != 2 {
		t.Fatalf("bad args rc = %d, want 2", rc)
	}
	if rc = runVPNProbeCLI([]string{"--dns", "not-an-ip"}); rc != 2 {
		t.Fatalf("bad dns rc = %d, want 2", rc)
	}
}
