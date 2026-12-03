//go:build !windows

package main

import (
	"io"
	"os"
	"os/exec"
	"sync"

	"github.com/creack/pty"
)

type PTYSession struct {
	shell   string
	env     []string
	maxBuf  int
	mu      sync.Mutex
	cmd     *exec.Cmd
	ptmx    *os.File
	buf     []byte
	onData  func([]byte)
	stopped bool
}

func NewPTYSession(shell string, env []string, scrollbackKB int) *PTYSession {
	if shell == "" {
		shell = os.Getenv("SHELL")
	}
	if shell == "" {
		shell = "/bin/bash"
	}
	if _, err := os.Stat(shell); err != nil {
		shell = "/bin/sh"
	}
	if scrollbackKB < 64 {
		scrollbackKB = 4096
	}
	return &PTYSession{
		shell:  shell,
		env:    env,
		maxBuf: scrollbackKB * 1024,
	}
}

func (p *PTYSession) SetOnData(fn func([]byte)) {
	p.mu.Lock()
	p.onData = fn
	p.mu.Unlock()
}

func (p *PTYSession) EnsureStarted() error {
	p.mu.Lock()
	if p.ptmx != nil {
		p.mu.Unlock()
		return nil
	}
	cmd := exec.Command(p.shell, "-l")
	cmd.Env = append(os.Environ(), p.env...)
	cmd.Env = append(cmd.Env, "TERM=xterm-256color")
	ptmx, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: 120, Rows: 36})
	if err != nil {
		// fallback without -l
		cmd = exec.Command(p.shell)
		cmd.Env = append(os.Environ(), p.env...)
		cmd.Env = append(cmd.Env, "TERM=xterm-256color")
		ptmx, err = pty.StartWithSize(cmd, &pty.Winsize{Cols: 120, Rows: 36})
		if err != nil {
			p.mu.Unlock()
			return err
		}
	}
	p.cmd = cmd
	p.ptmx = ptmx
	p.mu.Unlock()

	go p.readLoop(cmd, ptmx)
	return nil
}

func (p *PTYSession) readLoop(cmd *exec.Cmd, ptmx *os.File) {
	tmp := make([]byte, 32*1024)
	for {
		n, err := ptmx.Read(tmp)
		if n > 0 {
			chunk := make([]byte, n)
			copy(chunk, tmp[:n])
			p.mu.Lock()
			p.buf = append(p.buf, chunk...)
			if len(p.buf) > p.maxBuf {
				p.buf = p.buf[len(p.buf)-p.maxBuf:]
			}
			cb := p.onData
			p.mu.Unlock()
			if cb != nil {
				cb(chunk)
			}
		}
		if err != nil {
			break
		}
	}
	_ = ptmx.Close()
	_ = cmd.Wait()
	p.mu.Lock()
	if p.ptmx == ptmx {
		p.ptmx = nil
		p.cmd = nil
	}
	stopped := p.stopped
	p.mu.Unlock()
	if !stopped {
		_ = p.EnsureStarted()
	}
}

func (p *PTYSession) Write(data []byte) error {
	if err := p.EnsureStarted(); err != nil {
		return err
	}
	p.mu.Lock()
	ptmx := p.ptmx
	p.mu.Unlock()
	if ptmx == nil {
		return io.ErrClosedPipe
	}
	_, err := ptmx.Write(data)
	return err
}

func (p *PTYSession) Resize(cols, rows int) {
	p.mu.Lock()
	ptmx := p.ptmx
	p.mu.Unlock()
	if ptmx != nil && cols > 0 && rows > 0 {
		_ = pty.Setsize(ptmx, &pty.Winsize{Cols: uint16(cols), Rows: uint16(rows)})
	}
}

func (p *PTYSession) Snapshot() []byte {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.buf) == 0 {
		return nil
	}
	out := make([]byte, len(p.buf))
	copy(out, p.buf)
	return out
}

func (p *PTYSession) Close() {
	p.mu.Lock()
	p.stopped = true
	ptmx := p.ptmx
	cmd := p.cmd
	p.ptmx = nil
	p.cmd = nil
	p.mu.Unlock()
	if ptmx != nil {
		_ = ptmx.Close()
	}
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
}

// startSSHPty starts an interactive PTY shell for an SSH channel.
func startSSHPty(shell string, cols, rows int) (*exec.Cmd, *os.File, error) {
	if shell == "" {
		shell = os.Getenv("SHELL")
	}
	if shell == "" {
		shell = "/bin/bash"
	}
	if _, err := os.Stat(shell); err != nil {
		shell = "/bin/sh"
	}
	cmd := exec.Command(shell, "-l")
	cmd.Env = append(os.Environ(), "TERM=xterm-256color")
	if cols <= 0 {
		cols = 80
	}
	if rows <= 0 {
		rows = 24
	}
	f, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: uint16(cols), Rows: uint16(rows)})
	if err != nil {
		cmd = exec.Command(shell)
		cmd.Env = append(os.Environ(), "TERM=xterm-256color")
		f, err = pty.StartWithSize(cmd, &pty.Winsize{Cols: uint16(cols), Rows: uint16(rows)})
	}
	return cmd, f, err
}

func resizeSSHPty(f *os.File, cols, rows int) {
	if f != nil && cols > 0 && rows > 0 {
		_ = pty.Setsize(f, &pty.Winsize{Cols: uint16(cols), Rows: uint16(rows)})
	}
}
