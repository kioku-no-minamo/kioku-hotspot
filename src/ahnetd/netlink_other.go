//go:build !linux

// src/ahnetd/netlink_other.go —— 非 Linux 平台的空 stub。
// 只用于 tools/build-netd.sh --host 在本机做 --version / 单测；
// 真正的 daemon 只在 Linux（Android aarch64）上运行，--check 会如实报错。

package main

import (
	"context"
	"errors"
	"runtime"
)

type netlinkSource struct{}

func openNetlinkSource() (eventSource, error) {
	return nil, errors.New("NETLINK_ROUTE is only available on Linux (current host: " + runtime.GOOS + ")")
}

func (s *netlinkSource) Close() error { return nil }

func (s *netlinkSource) run(ctx context.Context, q *eventQueue, notify chan<- struct{}) error {
	return errors.New("NETLINK_ROUTE is only available on Linux")
}

var _ eventSource = (*netlinkSource)(nil)
