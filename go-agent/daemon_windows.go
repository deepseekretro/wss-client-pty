//go:build windows

package main

import "fmt"

func runDaemon(stateDir, name, shell string, env []string, scrollbackKB int) error {
	return fmt.Errorf("daemon mode is not supported on Windows")
}

func NewDaemonClient(stateDir, name, shell, proxyStr string, scrollbackKB int) (TerminalBackend, error) {
	return nil, fmt.Errorf("daemon mode is not supported on Windows")
}
