//go:build linux

// src/ahnetd/netlink_linux.go —— NETLINK_ROUTE 事件源（Linux 专用）。
//
// socket(AF_NETLINK, SOCK_RAW|SOCK_CLOEXEC, NETLINK_ROUTE) + bind(nl_groups=netlinkGroupMask)，
// 之后只 recv（不 dump、不发请求）。读取 goroutine 不阻塞、不丢事件：每个 datagram
// 解析后聚合成 eventKind 位图塞进 eventQueue；reconcile 再慢也不会堵住内核队列。
// 接收缓冲放大到 1 MiB；真的 ENOBUFS / 超长截断时补 evResync（全量对账一次）。

package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"syscall"
	"time"
)

type netlinkSource struct {
	f *os.File
}

// openNetlinkSource 打开并绑定 NETLINK_ROUTE 多播组。
// 组：RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV4_ROUTE | RTMGRP_IPV4_RULE |
//
//	RTMGRP_IPV6_IFADDR | RTMGRP_IPV6_ROUTE | RTMGRP_IPV6_RULE
func openNetlinkSource() (eventSource, error) {
	fd, err := syscall.Socket(syscall.AF_NETLINK, syscall.SOCK_RAW|syscall.SOCK_CLOEXEC, syscall.NETLINK_ROUTE)
	if err != nil {
		return nil, fmt.Errorf("socket(AF_NETLINK, NETLINK_ROUTE): %w", err)
	}
	// 1 MiB 接收缓冲（内核会按 rmem_max 截断；失败不影响功能，忽略）。
	_ = syscall.SetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_RCVBUF, 1<<20)
	sa := &syscall.SockaddrNetlink{Family: syscall.AF_NETLINK, Groups: netlinkGroupMask}
	if err := syscall.Bind(fd, sa); err != nil {
		_ = syscall.Close(fd)
		return nil, fmt.Errorf("bind(NETLINK_ROUTE groups=0x%x): %w", netlinkGroupMask, err)
	}
	// 非阻塞 fd 交给 os.NewFile → Go runtime netpoll 管理，Close 能唤醒 Read 并干净退出。
	if err := syscall.SetNonblock(fd, true); err != nil {
		_ = syscall.Close(fd)
		return nil, fmt.Errorf("set nonblock: %w", err)
	}
	f := os.NewFile(uintptr(fd), "netlink-route")
	if f == nil {
		_ = syscall.Close(fd)
		return nil, errors.New("os.NewFile failed for netlink socket")
	}
	return &netlinkSource{f: f}, nil
}

func (s *netlinkSource) Close() error {
	if s == nil || s.f == nil {
		return nil
	}
	return s.f.Close()
}

// notify 非阻塞地踢一下主循环（channel 容量 1，多踢合并）。
func signalNotify(ch chan<- struct{}) {
	select {
	case ch <- struct{}{}:
	default:
	}
}

// run 是读取 goroutine：一直 recv，直到 socket 被关/读错误/ctx 取消。
// 返回值：ctx 取消或 fd 被 Close → nil；真正的读错误 → error（主循环记录并 exit 1）。
func (s *netlinkSource) run(ctx context.Context, q *eventQueue, notify chan<- struct{}) error {
	buf := make([]byte, netlinkRecvBuf)
	for {
		n, err := s.f.Read(buf)
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, os.ErrClosed) || errors.Is(err, net.ErrClosed) {
				return nil
			}
			if errors.Is(err, syscall.EINTR) {
				continue
			}
			if errors.Is(err, syscall.ENOBUFS) {
				// 内核队列溢出：可能丢了事件 → 补一次全量对账（不记原始事件，避免刷屏）。
				q.add(evResync, 1, time.Now().UnixNano())
				signalNotify(notify)
				continue
			}
			if errors.Is(err, syscall.EAGAIN) || errors.Is(err, syscall.EWOULDBLOCK) {
				// 理论上 netpoll 会挡住 EAGAIN；万一走到这里别空转。
				time.Sleep(20 * time.Millisecond)
				continue
			}
			return fmt.Errorf("read netlink: %w", err)
		}
		if n <= 0 {
			continue
		}
		now := time.Now().UnixNano()
		if n == len(buf) {
			// 一条 datagram 被缓冲截断：无法确认后面的消息，补一次全量对账。
			q.add(evResync, 1, now)
			signalNotify(notify)
		}
		sum := summarizeNetlink(buf[:n])
		if sum.bits != 0 {
			q.add(sum.bits, sum.count, now)
			signalNotify(notify)
		}
	}
}

var _ eventSource = (*netlinkSource)(nil)
