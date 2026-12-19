// dhcpdiscover —— 离线实验室小工具：在设备上发 DHCPDISCOVER/DHCPINFORM，读回 DHCPOFFER/ACK 的 option 6（DNS）。
//
// 用途（docs/52）：验证 Android 热点 DHCP 服务器实际下发的 DNS option6，而不必让 PC 重新租约。
// 关键点：必须用 SO_BINDTODEVICE 绑到 AP 接口（wlan2），否则 255.255.255.255 会走默认路由（蜂窝）
// 被上游运营商 DHCP 服务器回答（10.165.133.200，option6=218.104.78.2/58.242.2.2）。
// 只在 Linux/Android 上构建：
//
//	GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o /tmp/dhcpdiscover tests/lab/dhcpdiscover/main.go
//	adb push /tmp/dhcpdiscover /data/local/tmp/ && adb shell su -c '/data/local/tmp/dhcpdiscover -iface wlan2 -msg 1 -mac 02:11:22:33:44:55 -ciaddr 0.0.0.0 -flags 0x8000'
//
// 输出：DHCPOFFER/ACK 的 yiaddr/serverid/OPTION6_DNS；不申请租约、不改系统状态（DISCOVER 只拿 offer）。
// 不打包进模块（tests/lab 不入 manifest）；仅用于真机诊断/复现。
package main

import (
	"context"
	"encoding/binary"
	"flag"
	"fmt"
	"net"
	"os"
	"strings"
	"syscall"
	"time"
)

func ip4(s string) []byte {
	ip := net.ParseIP(s).To4()
	if ip == nil {
		panic("bad ip " + s)
	}
	return ip
}

func main() {
	macStr := flag.String("mac", "", "client mac")
	ciStr := flag.String("ciaddr", "", "client ip")
	flags := flag.Uint("flags", 0x8000, "bootp flags")
	server := flag.String("server", "255.255.255.255", "dest server")
	iface := flag.String("iface", "", "bind device")
	msg := flag.Int("msg", 8, "dhcp msg type")
	flag.Parse()
	mac, _ := net.ParseMAC(*macStr)
	ci := ip4(*ciStr)
	pkt := make([]byte, 0, 300)
	pkt = append(pkt, 1, 1, 6, 0)
	xid := make([]byte, 4)
	binary.BigEndian.PutUint32(xid, 0x41483333)
	pkt = append(pkt, xid...)
	pkt = append(pkt, 0, 0)
	fb := make([]byte, 2)
	binary.BigEndian.PutUint16(fb, uint16(*flags))
	pkt = append(pkt, fb...)
	pkt = append(pkt, ci...)
	pkt = append(pkt, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
	ch := make([]byte, 16)
	copy(ch, mac)
	pkt = append(pkt, ch...)
	pkt = append(pkt, make([]byte, 64)...)
	pkt = append(pkt, make([]byte, 128)...)
	pkt = append(pkt, 0x63, 0x82, 0x53, 0x63)
	pkt = append(pkt, 53, 1, byte(*msg))
	pkt = append(pkt, 61, 7, 1)
	pkt = append(pkt, mac...)
	pkt = append(pkt, 50, 4)
	pkt = append(pkt, ci...)
	pkt = append(pkt, 55, 8, 1, 3, 6, 15, 28, 51, 58, 59)
	pkt = append(pkt, 255)
	lc := net.ListenConfig{Control: func(network, address string, c syscall.RawConn) error {
		var serr error
		c.Control(func(fd uintptr) {
			if *iface != "" {
				serr = syscall.SetsockoptString(int(fd), syscall.SOL_SOCKET, syscall.SO_BINDTODEVICE, *iface)
			}
		})
		return serr
	}}
	pc, err := lc.ListenPacket(context.Background(), "udp4", "0.0.0.0:68")
	if err != nil {
		fmt.Println("listen68 err:", err)
		return
	}
	conn := pc.(*net.UDPConn)
	defer conn.Close()
	dst := &net.UDPAddr{IP: ip4(*server), Port: 67}
	for attempt := 0; attempt < 3; attempt++ {
		if _, err := conn.WriteToUDP(pkt, dst); err != nil {
			fmt.Println("send err:", err)
		} else {
			fmt.Println("sent to", dst.String(), "flags", *flags, "iface", *iface)
		}
		conn.SetReadDeadline(time.Now().Add(3 * time.Second))
		buf := make([]byte, 1500)
		n, addr, err := conn.ReadFromUDP(buf)
		if err != nil {
			fmt.Println("attempt", attempt, "read:", err)
			continue
		}
		data := buf[:n]
		if n < 240 || data[0] != 2 {
			fmt.Println("unexpected from", addr, "n", n)
			continue
		}
		fmt.Println("reply from", addr.String(), "xid", fmt.Sprintf("%x", data[4:8]), "yiaddr", net.IP(data[16:20]), "siaddr", net.IP(data[20:24]))
		i := 240
		for i < len(data) {
			c := data[i]
			i++
			if c == 0 {
				continue
			}
			if c == 255 {
				break
			}
			if i >= len(data) {
				break
			}
			l := int(data[i])
			i++
			if i+l > len(data) {
				break
			}
			v := data[i : i+l]
			i += l
			switch c {
			case 53:
				fmt.Println("msgtype", v[0])
			case 54:
				fmt.Println("serverid", net.IP(v).String())
			case 6:
				ips := []string{}
				for j := 0; j+3 < len(v); j += 4 {
					ips = append(ips, net.IP(v[j:j+4]).String())
				}
				fmt.Println("OPTION6_DNS", strings.Join(ips, ","))
			case 15:
				fmt.Println("domain", string(v))
			}
		}
		return
	}
	os.Exit(1)
}
