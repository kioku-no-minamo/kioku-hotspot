//go:build linux

// src/ahnetd/dnswatch_linux.go —— detached 子进程（setsid）：netmon dns restart 不应随
// ah-netd 的进程组/生命周期被 TERM；与 shell 看门狗 `setsid sh netmon.sh dns restart &` 等价。
package main

import (
	"os/exec"
	"syscall"
)

func startDetachedProcess(cmd *exec.Cmd) error {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() { _ = cmd.Wait() }()
	return nil
}
