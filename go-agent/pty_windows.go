//go:build windows

package main

import (
	"io"
	"os"
	"os/exec"
	"sync"
)

type PTYSession struct {
	shell   string
	env     []string
	maxBuf  int
	mu      sync.Mutex
	cmd     *exec.Cmd
	stdin   io.WriteCloser
	buf     []byte
	onData  func([]byte)
	stopped bool
}

func NewPTYSession(shell string, env []string, scrollbackKB int) *PTYSession {
	if shell == "" {
		shell = "cmd.exe"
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
	if p.stdin != nil {
		p.mu.Unlock()
		return nil
	}
	cmd := exec.Command(p.shell)
	cmd.Env = append(os.Environ(), p.env...)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		p.mu.Unlock()
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		p.mu.Unlock()
		return err
	}
	cmd.Stderr = cmd.Stdout
	if err := cmd.Start(); err != nil {
		p.mu.Unlock()
		return err
	}
	p.cmd = cmd
	p.stdin = stdin
	p.mu.Unlock()

	go func() {
		tmp := make([]byte, 32*1024)
		for {
			n, err := stdout.Read(tmp)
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
		_ = cmd.Wait()
		p.mu.Lock()
		p.stdin = nil
		p.cmd = nil
		p.mu.Unlock()
	}()
	return nil
}

func (p *PTYSession) Write(data []byte) error {
	if err := p.EnsureStarted(); err != nil {
		return err
	}
	p.mu.Lock()
	in := p.stdin
	p.mu.Unlock()
	if in == nil {
		return io.ErrClosedPipe
	}
	_, err := in.Write(data)
	return err
}

func (p *PTYSession) Resize(cols, rows int) {}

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
	cmd := p.cmd
	p.stdin = nil
	p.cmd = nil
	p.mu.Unlock()
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
}

func startSSHPty(shell string, cols, rows int) (*exec.Cmd, *os.File, error) {
	return nil, nil, io.ErrUnexpectedEOF
}

func resizeSSHPty(f *os.File, cols, rows int) {}
