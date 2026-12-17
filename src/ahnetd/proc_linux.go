//go:build linux

// src/ahnetd/proc_linux.go —— Linux 进程/信号 primitives。

package main

import (
	"os"
	"os/exec"
	"syscall"
)

// shutdownSignals：TERM/INT 时优雅退出（停掉正在跑的 netctl 子进程组）并 exit 0。
func shutdownSignals() []os.Signal {
	return []os.Signal{syscall.SIGTERM, syscall.SIGINT}
}

// configureChildProcessGroup：netctl 子进程单独一个进程组，取消/超时能整组 TERM/KILL。
func configureChildProcessGroup(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
}

func terminateChildProcessGroup(cmd *exec.Cmd) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	if err := syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM); err != nil {
		_ = cmd.Process.Signal(syscall.SIGTERM)
	}
}

func killChildProcessGroup(cmd *exec.Cmd) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	if err := syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL); err != nil {
		_ = cmd.Process.Kill()
	}
}

func termProcess(pid int) error { return syscall.Kill(pid, syscall.SIGTERM) }
func killProcess(pid int) error { return syscall.Kill(pid, syscall.SIGKILL) }

func termProcessGroup(pgid int) error { return syscall.Kill(-pgid, syscall.SIGTERM) }
func killProcessGroup(pgid int) error { return syscall.Kill(-pgid, syscall.SIGKILL) }
