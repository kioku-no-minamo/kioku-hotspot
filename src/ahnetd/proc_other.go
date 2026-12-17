//go:build !linux

// src/ahnetd/proc_other.go —— 非 Linux 平台的进程/信号 stub（仅 --host 构建用）。

package main

import (
	"errors"
	"os"
	"os/exec"
)

func shutdownSignals() []os.Signal { return []os.Signal{os.Interrupt} }

func configureChildProcessGroup(cmd *exec.Cmd) {}

func terminateChildProcessGroup(cmd *exec.Cmd) {
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
}

func killChildProcessGroup(cmd *exec.Cmd) { terminateChildProcessGroup(cmd) }

func termProcess(pid int) error {
	p, err := os.FindProcess(pid)
	if err != nil {
		return err
	}
	return p.Kill()
}

func killProcess(pid int) error { return termProcess(pid) }

func termProcessGroup(pgid int) error {
	return errors.New("process groups are only supported on Linux")
}

func killProcessGroup(pgid int) error { return termProcessGroup(pgid) }
