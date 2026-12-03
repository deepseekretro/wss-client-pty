//go:build !windows

package main

import (
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	frameData     byte = 0x01
	frameResize   byte = 0x02
	frameSnapshot byte = 0x03
)

func daemonSockPath(stateDir, name string) string {
	safe := strings.Map(func(r rune) rune {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == '.' {
			return r
		}
		return '_'
	}, name)
	if safe == "" {
		safe = "default"
	}
	return filepath.Join(stateDir, safe+".sock")
}

func writeFrame(w io.Writer, typ byte, payload []byte) error {
	var hdr [5]byte
	hdr[0] = typ
	binary.BigEndian.PutUint32(hdr[1:5], uint32(len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		_, err := w.Write(payload)
		return err
	}
	return nil
}

func readFrame(r io.Reader) (byte, []byte, error) {
	var hdr [5]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, err
	}
	typ := hdr[0]
	n := binary.BigEndian.Uint32(hdr[1:5])
	if n > 64*1024*1024 {
		return 0, nil, fmt.Errorf("frame too large: %d", n)
	}
	buf := make([]byte, n)
	if n > 0 {
		if _, err := io.ReadFull(r, buf); err != nil {
			return 0, nil, err
		}
	}
	return typ, buf, nil
}

// runDaemon runs as a detached persistent process holding the PTY and serving a Unix socket.
func runDaemon(stateDir, name, shell string, env []string, scrollbackKB int) error {
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return err
	}
	sockPath := daemonSockPath(stateDir, name)
	// If another daemon is already healthy on this socket, exit cleanly.
	if c, err := net.DialTimeout("unix", sockPath, 500*time.Millisecond); err == nil {
		_ = c.Close()
		return nil
	}
	_ = os.Remove(sockPath)

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return err
	}
	_ = os.Chmod(sockPath, 0o600)
	defer func() {
		_ = ln.Close()
		_ = os.Remove(sockPath)
	}()

	ptySess := NewPTYSession(shell, env, scrollbackKB)
	if err := ptySess.EnsureStarted(); err != nil {
		return err
	}
	defer ptySess.Close()

	var connMu sync.Mutex
	var activeConn net.Conn
	var writeMu sync.Mutex

	ptySess.SetOnData(func(chunk []byte) {
		connMu.Lock()
		c := activeConn
		connMu.Unlock()
		if c == nil {
			return
		}
		writeMu.Lock()
		err := writeFrame(c, frameData, chunk)
		writeMu.Unlock()
		if err != nil {
			_ = c.Close()
		}
	})

	log.Printf("[daemon] listening on %s (pid=%d)", sockPath, os.Getpid())
	for {
		c, err := ln.Accept()
		if err != nil {
			return err
		}
		connMu.Lock()
		if activeConn != nil {
			_ = activeConn.Close()
		}
		activeConn = c
		connMu.Unlock()

		// Send current scrollback snapshot immediately to the newly attached client.
		if snap := ptySess.Snapshot(); len(snap) > 0 {
			writeMu.Lock()
			_ = writeFrame(c, frameSnapshot, snap)
			writeMu.Unlock()
		}

		go func(conn net.Conn) {
			defer func() {
				_ = conn.Close()
				connMu.Lock()
				if activeConn == conn {
					activeConn = nil
				}
				connMu.Unlock()
			}()
			for {
				typ, payload, err := readFrame(conn)
				if err != nil {
					return
				}
				switch typ {
				case frameData:
					_ = ptySess.Write(payload)
				case frameResize:
					if len(payload) >= 4 {
						cols := int(binary.BigEndian.Uint16(payload[0:2]))
						rows := int(binary.BigEndian.Uint16(payload[2:4]))
						ptySess.Resize(cols, rows)
					}
				}
			}
		}(c)
	}
}

// DaemonClient connects to (and auto-spawns) the persistent PTY daemon over Unix socket.
type DaemonClient struct {
	stateDir     string
	name         string
	shell        string
	proxyStr     string
	scrollbackKB int

	mu       sync.Mutex
	conn     net.Conn
	snap     []byte
	onData   func([]byte)
	stopped  bool
}

func NewDaemonClient(stateDir, name, shell, proxyStr string, scrollbackKB int) (*DaemonClient, error) {
	dc := &DaemonClient{
		stateDir:     stateDir,
		name:         name,
		shell:        shell,
		proxyStr:     proxyStr,
		scrollbackKB: scrollbackKB,
	}
	if err := dc.connectOrSpawn(); err != nil {
		return nil, err
	}
	return dc, nil
}

func (d *DaemonClient) spawnDaemon() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	args := []string{
		"--daemon",
		"--name", d.name,
		"--state-dir", d.stateDir,
		"--scrollback", fmt.Sprintf("%d", d.scrollbackKB),
	}
	if d.shell != "" {
		args = append(args, "--shell", d.shell)
	}
	if d.proxyStr != "" {
		args = append(args, "--proxy", d.proxyStr)
	}
	cmd := exec.Command(exe, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	cmd.Stdin = nil
	cmd.Stdout = nil
	cmd.Stderr = nil
	return cmd.Start()
}

func (d *DaemonClient) connectOrSpawn() error {
	sockPath := daemonSockPath(d.stateDir, d.name)
	c, err := net.DialTimeout("unix", sockPath, 1*time.Second)
	if err != nil {
		if serr := d.spawnDaemon(); serr != nil {
			return fmt.Errorf("spawn daemon failed: %w", serr)
		}
		for i := 0; i < 40; i++ {
			time.Sleep(100 * time.Millisecond)
			c, err = net.DialTimeout("unix", sockPath, 500*time.Millisecond)
			if err == nil {
				break
			}
		}
		if err != nil {
			return fmt.Errorf("connect daemon socket %s failed: %w", sockPath, err)
		}
	}

	d.mu.Lock()
	d.conn = c
	d.mu.Unlock()

	go d.readLoop(c)
	return nil
}

func (d *DaemonClient) readLoop(c net.Conn) {
	for {
		typ, payload, err := readFrame(c)
		if err != nil {
			break
		}
		d.mu.Lock()
		switch typ {
		case frameSnapshot:
			d.snap = append([]byte(nil), payload...)
			d.mu.Unlock()
		case frameData:
			d.snap = append(d.snap, payload...)
			maxBytes := d.scrollbackKB * 1024
			if maxBytes < 64*1024 {
				maxBytes = 4096 * 1024
			}
			if len(d.snap) > maxBytes {
				d.snap = d.snap[len(d.snap)-maxBytes:]
			}
			cb := d.onData
			d.mu.Unlock()
			if cb != nil {
				cb(payload)
			}
		default:
			d.mu.Unlock()
		}
	}
	_ = c.Close()

	// Auto-heal if daemon died while client is still running.
	for {
		d.mu.Lock()
		stopped := d.stopped
		d.mu.Unlock()
		if stopped {
			return
		}
		time.Sleep(1 * time.Second)
		if err := d.connectOrSpawn(); err == nil {
			log.Printf("[agent] reattached to PTY daemon")
			return
		}
	}
}

func (d *DaemonClient) SetOnData(fn func([]byte)) {
	d.mu.Lock()
	d.onData = fn
	d.mu.Unlock()
}

func (d *DaemonClient) Write(data []byte) error {
	d.mu.Lock()
	c := d.conn
	d.mu.Unlock()
	if c == nil {
		return io.ErrClosedPipe
	}
	return writeFrame(c, frameData, data)
}

func (d *DaemonClient) Resize(cols, rows int) {
	d.mu.Lock()
	c := d.conn
	d.mu.Unlock()
	if c == nil || cols <= 0 || rows <= 0 {
		return
	}
	var b [4]byte
	binary.BigEndian.PutUint16(b[0:2], uint16(cols))
	binary.BigEndian.PutUint16(b[2:4], uint16(rows))
	_ = writeFrame(c, frameResize, b[:])
}

func (d *DaemonClient) Snapshot() []byte {
	d.mu.Lock()
	defer d.mu.Unlock()
	if len(d.snap) == 0 {
		return nil
	}
	out := make([]byte, len(d.snap))
	copy(out, d.snap)
	return out
}

func (d *DaemonClient) Close() {
	d.mu.Lock()
	d.stopped = true
	c := d.conn
	d.conn = nil
	d.mu.Unlock()
	// Only close client socket; daemon and PTY stay alive!
	if c != nil {
		_ = c.Close()
	}
}
