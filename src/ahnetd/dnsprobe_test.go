package main

import (
	"encoding/binary"
	"io"
	"net"
	"testing"
	"time"
)

// makeResponse 由查询报文生成响应（echo 问题段），rcode 可设；answers 以指针 C00C 指回问题名。
func makeResponse(query []byte, rcode byte, aRecords [][4]byte) []byte {
	resp := make([]byte, 0, len(query)+16*len(aRecords)+16)
	resp = append(resp, query[:2]...) // ID
	resp = append(resp, 0x81, 0x80|rcode&0x0f)
	resp = append(resp, 0, 1) // QDCOUNT 1
	an := len(aRecords)
	resp = append(resp, byte(an>>8), byte(an))
	resp = append(resp, 0, 0, 0, 0) // NS/AR
	resp = append(resp, query[12:]...)
	for _, ip := range aRecords {
		resp = append(resp, 0xC0, 0x0C)  // name ptr -> question
		resp = append(resp, 0, 1, 0, 1)  // A / IN
		resp = append(resp, 0, 0, 0, 60) // TTL 60
		resp = append(resp, 0, 4)        // RDLENGTH
		resp = append(resp, ip[:]...)
	}
	return resp
}

func TestParseDNSProbeArgs(t *testing.T) {
	o, err := parseDNSProbeArgs(nil)
	if err != nil {
		t.Fatal(err)
	}
	if o.server != "192.168.1.1" || o.port != 5353 || o.name != "one.one.one.one" || o.timeout != time.Second || o.tcp {
		t.Fatalf("defaults = %+v", o)
	}
	o, err = parseDNSProbeArgs([]string{"--server", "127.0.0.1", "--port=5354", "--name", "example.com", "--timeout", "0.3s", "--tcp", "--rtt"})
	if err != nil {
		t.Fatal(err)
	}
	if o.server != "127.0.0.1" || o.port != 5354 || o.name != "example.com" || o.timeout != 300*time.Millisecond || !o.tcp || !o.rtt {
		t.Fatalf("overrides = %+v", o)
	}
	if o, err = parseDNSProbeArgs([]string{"--timeout", "2"}); err != nil || o.timeout != 2*time.Second {
		t.Fatalf("numeric timeout: %+v %v", o, err)
	}
	for _, bad := range [][]string{
		{"--port", "0"}, {"--port", "70000"}, {"--port", "x"}, {"--timeout", "9s"},
		{"--timeout", "bogus"}, {"--name", "a..b"}, {"--bogus"},
		{"--server"}, {"--server", ""},
	} {
		if _, err := parseDNSProbeArgs(bad); err == nil {
			t.Errorf("args %v should error", bad)
		}
	}
	if _, err := parseDNSProbeArgs([]string{"--name", "a..b"}); err == nil {
		t.Error("empty label should error")
	}
}

func TestBuildDNSQuery(t *testing.T) {
	q, err := buildDNSQuery("one.one.one.one", 0x1234)
	if err != nil {
		t.Fatal(err)
	}
	if len(q) != 12+1+3+1+3+1+3+1+3+1+4 {
		t.Fatalf("query len = %d", len(q))
	}
	if binary.BigEndian.Uint16(q[0:2]) != 0x1234 || q[2] != 0x01 || q[3] != 0x00 || binary.BigEndian.Uint16(q[4:6]) != 1 {
		t.Fatalf("header = % x", q[:12])
	}
	wantTail := []byte{0, 1, 0, 1}
	if string(q[len(q)-4:]) != string(wantTail) {
		t.Fatalf("qtype/class tail = % x", q[len(q)-4:])
	}
	// 带尾点等价
	q2, err := buildDNSQuery("one.one.one.one.", 0x1234)
	if err != nil || string(q2) != string(q) {
		t.Fatalf("trailing dot mismatch: %v", err)
	}
	for _, bad := range []string{"", ".", "a..b", "a b", string(make([]byte, 260))} {
		if _, err := buildDNSQuery(bad, 1); err == nil {
			t.Errorf("name %q should error", bad)
		}
	}
}

func TestParseDNSResponse(t *testing.T) {
	q, _ := buildDNSQuery("one.one.one.one", 0xbeef)
	resp := makeResponse(q, 0, [][4]byte{{1, 1, 1, 1}, {1, 0, 0, 1}})
	ans, rcode, err := parseDNSResponse(resp, 0xbeef)
	if err != nil || rcode != 0 || len(ans) != 2 || ans[0] != "1.1.1.1" || ans[1] != "1.0.0.1" {
		t.Fatalf("parse = %v rcode=%d err=%v", ans, rcode, err)
	}
	// 错误 ID / 非响应 / 截断
	if _, _, err := parseDNSResponse(resp, 0x1234); err == nil {
		t.Error("id mismatch should error")
	}
	bad := append([]byte{}, resp...)
	bad[2] &^= 0x80 // QR=0
	if _, _, err := parseDNSResponse(bad, 0xbeef); err == nil {
		t.Error("QR=0 should error")
	}
	if _, _, err := parseDNSResponse(resp[:8], 0xbeef); err == nil {
		t.Error("short packet should error")
	}
	if _, _, err := parseDNSResponse(resp[:len(resp)-2], 0xbeef); err == nil {
		t.Error("truncated rdata should error")
	}
	// NXDOMAIN：返回 rcode=3（CLI/调用方按错误处理）
	nx := makeResponse(q, 3, nil)
	if _, rc, err := parseDNSResponse(nx, 0xbeef); err != nil || rc != 3 {
		t.Fatalf("NXDOMAIN rcode=%d err=%v", rc, err)
	}
	// 压缩指针 CNAME + A：CNAME 被跳过、A 被取出。
	cname := make([]byte, 0, 64)
	cname = append(cname, q[:2]...)
	cname = append(cname, 0x81, 0x80, 0, 1, 0, 2, 0, 0, 0, 0)
	cname = append(cname, q[12:]...)
	cname = append(cname, 0xC0, 0x0C, 0, 5, 0, 1, 0, 0, 0, 30, 0, 5, 3, 'f', 'o', 'o', 0)
	cname = append(cname, 0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 30, 0, 4, 1, 1, 1, 1)
	ans, rc, err := parseDNSResponse(cname, 0xbeef)
	if err != nil || rc != 0 || len(ans) != 1 || ans[0] != "1.1.1.1" {
		t.Fatalf("CNAME parse = %v rc=%d err=%v", ans, rc, err)
	}
}

func TestProbeDNSUDPAndTCP(t *testing.T) {
	// UDP 服务器：读一个查询 → 返回 A 1.1.1.1/1.0.0.1。
	pc, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Skipf("udp listen: %v", err)
	}
	defer pc.Close()
	uaddr := pc.LocalAddr().(*net.UDPAddr)
	go func() {
		buf := make([]byte, 512)
		n, peer, err := pc.ReadFromUDP(buf)
		if err != nil {
			return
		}
		resp := makeResponse(buf[:n], 0, [][4]byte{{1, 1, 1, 1}, {1, 0, 0, 1}})
		_, _ = pc.WriteToUDP(resp, peer)
	}()
	ans, err := probeDNS(dnsProbeOptions{server: "127.0.0.1", port: uaddr.Port, name: "one.one.one.one", timeout: 800 * time.Millisecond})
	if err != nil || len(ans) != 2 || ans[0] != "1.1.1.1" || ans[1] != "1.0.0.1" {
		t.Fatalf("UDP probe = %v err=%v", ans, err)
	}

	// UDP 答错：仍然返回 A（由 shell dns_answer_ok 判 fail；raw 非空 → 试 TCP）。
	pc2, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Skipf("udp listen: %v", err)
	}
	defer pc2.Close()
	uaddr2 := pc2.LocalAddr().(*net.UDPAddr)
	go func() {
		buf := make([]byte, 512)
		n, peer, err := pc2.ReadFromUDP(buf)
		if err != nil {
			return
		}
		_, _ = pc2.WriteToUDP(makeResponse(buf[:n], 0, [][4]byte{{157, 240, 7, 20}}), peer)
	}()
	ans, err = probeDNS(dnsProbeOptions{server: "127.0.0.1", port: uaddr2.Port, name: "one.one.one.one", timeout: 800 * time.Millisecond})
	if err != nil || len(ans) != 1 || ans[0] != "157.240.7.20" {
		t.Fatalf("wrong answer probe = %v err=%v", ans, err)
	}

	// NXDOMAIN → error（无 raw）。
	pc3, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Skipf("udp listen: %v", err)
	}
	defer pc3.Close()
	uaddr3 := pc3.LocalAddr().(*net.UDPAddr)
	go func() {
		buf := make([]byte, 512)
		n, peer, err := pc3.ReadFromUDP(buf)
		if err != nil {
			return
		}
		_, _ = pc3.WriteToUDP(makeResponse(buf[:n], 3, nil), peer)
	}()
	if _, err := probeDNS(dnsProbeOptions{server: "127.0.0.1", port: uaddr3.Port, name: "one.one.one.one", timeout: 800 * time.Millisecond}); err == nil {
		t.Fatal("NXDOMAIN should be error")
	}

	// 无响应（绑定但不读）→ timeout error；超时应明显小于默认 1s（用 120ms）。
	pc4, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Skipf("udp listen: %v", err)
	}
	defer pc4.Close()
	uaddr4 := pc4.LocalAddr().(*net.UDPAddr)
	start := time.Now()
	if _, err := probeDNS(dnsProbeOptions{server: "127.0.0.1", port: uaddr4.Port, name: "one.one.one.one", timeout: 120 * time.Millisecond}); err == nil {
		t.Fatal("no-response should error")
	}
	if d := time.Since(start); d > 1500*time.Millisecond {
		t.Fatalf("timeout too slow: %s", d)
	}

	// TCP 服务器：2 字节长度前缀。
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Skipf("tcp listen: %v", err)
	}
	defer ln.Close()
	taddr := ln.Addr().(*net.TCPAddr)
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		var lb [2]byte
		if _, err := io.ReadFull(c, lb[:]); err != nil {
			return
		}
		n := int(binary.BigEndian.Uint16(lb[:]))
		q := make([]byte, n)
		if _, err := io.ReadFull(c, q); err != nil {
			return
		}
		resp := makeResponse(q, 0, [][4]byte{{1, 1, 1, 1}, {1, 0, 0, 1}})
		out := append([]byte{byte(len(resp) >> 8), byte(len(resp))}, resp...)
		_, _ = c.Write(out)
	}()
	ans, err = probeDNS(dnsProbeOptions{server: "127.0.0.1", port: taddr.Port, name: "one.one.one.one", timeout: 900 * time.Millisecond, tcp: true})
	if err != nil || len(ans) != 2 || ans[0] != "1.1.1.1" {
		t.Fatalf("TCP probe = %v err=%v", ans, err)
	}
}

func TestRunDNSProbeCLIUsage(t *testing.T) {
	if rc := runDNSProbeCLI([]string{"--port", "not-a-port"}); rc != 2 {
		t.Fatalf("bad args rc=%d want 2", rc)
	}
	if rc := runDNSProbeCLI([]string{"--unknown"}); rc != 2 {
		t.Fatalf("unknown arg rc=%d want 2", rc)
	}
}
