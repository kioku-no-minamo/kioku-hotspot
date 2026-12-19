// dnslab — 极简 UDP DNS 实验室上游（docs/42：strict-order 慢主上游实验）。
// 仅用于实验/取证，不随模块打包：可给指定延迟与固定 A 回答，验证 dnsmasq 2.93 的
// --strict-order / --all-servers / --fast-dns-retry 在“主上游慢、备上游快”时的行为。
//
//	go build -o dnslab ./tests/lab/dnslab
//	dnslab -listen 127.0.0.1:15354 -delay 2s -answer 10.0.0.1
package main

import (
	"encoding/binary"
	"flag"
	"fmt"
	"net"
	"os"
	"time"
)

func qname(p []byte) string {
	i := 12
	labels := []byte{}
	for i < len(p) {
		n := int(p[i])
		if n == 0 || i+1+n > len(p) {
			break
		}
		labels = append(labels, p[i+1:i+1+n]...)
		labels = append(labels, '.')
		i += 1 + n
	}
	return string(labels)
}

func main() {
	listen := flag.String("listen", "127.0.0.1:15354", "UDP listen address")
	delay := flag.Duration("delay", 0, "delay before answering")
	answer := flag.String("answer", "10.0.0.1", "IPv4 A answer")
	flag.Parse()
	ip := net.ParseIP(*answer).To4()
	if ip == nil {
		fmt.Fprintln(os.Stderr, "bad -answer")
		os.Exit(2)
	}
	pc, err := net.ListenPacket("udp", *listen)
	if err != nil {
		fmt.Fprintln(os.Stderr, "listen:", err)
		os.Exit(1)
	}
	defer pc.Close()
	fmt.Fprintf(os.Stdout, "dnslab listen=%s delay=%s answer=%s\n", *listen, *delay, *answer)
	buf := make([]byte, 1500)
	for {
		n, addr, err := pc.ReadFrom(buf)
		if err != nil {
			continue
		}
		q := append([]byte(nil), buf[:n]...)
		go func(q []byte, addr net.Addr) {
			name := qname(q)
			start := time.Now()
			if *delay > 0 {
				time.Sleep(*delay)
			}
			if len(q) < 12 {
				return
			}
			// 找问题段末尾（不解析压缩，正常 query 无压缩）。
			i := 12
			for i < len(q) && q[i] != 0 {
				i += 1 + int(q[i])
			}
			i++ // zero len
			if i+4 > len(q) {
				return
			}
			i += 4
			resp := make([]byte, 0, i+16)
			resp = append(resp, q[:12]...)
			resp[2] = 0x81
			resp[3] = 0x80
			binary.BigEndian.PutUint16(resp[6:8], 1) // ANCOUNT
			resp = append(resp, q[12:i]...)
			resp = append(resp, 0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4)
			resp = append(resp, ip...)
			_, _ = pc.WriteTo(resp, addr)
			fmt.Fprintf(os.Stdout, "%s %s delay=%s took=%dms\n", time.Now().Format("15:04:05.000"), name, *delay, time.Since(start).Milliseconds())
		}(q, addr)
	}
}
