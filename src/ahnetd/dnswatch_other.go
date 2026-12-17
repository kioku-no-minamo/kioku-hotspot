//go:build !linux

// src/ahnetd/dnswatch_other.go —— 非 Linux 平台 stub（仅 --host 构建/单测用）。
package main

import "os/exec"

func startDetachedProcess(cmd *exec.Cmd) error {
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() { _ = cmd.Wait() }()
	return nil
}
