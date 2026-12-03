package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"encoding/pem"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sync"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
)

// streamAddr implements net.Addr for virtual multiplexed WSS streams.
type streamAddr string

func (a streamAddr) Network() string { return "wss-stream" }
func (a streamAddr) String() string  { return string(a) }

// streamConn adapts a multiplexed WebSocket stream to net.Conn for ssh.NewServerConn.
type streamConn struct {
	sid     string
	pr      *io.PipeReader
	pw      *io.PipeWriter
	sendFn  func([]byte) error
	closeFn func()
	once    sync.Once
}

func newStreamConn(sid string, sendFn func([]byte) error, closeFn func()) *streamConn {
	pr, pw := io.Pipe()
	return &streamConn{
		sid:     sid,
		pr:      pr,
		pw:      pw,
		sendFn:  sendFn,
		closeFn: closeFn,
	}
}

func (c *streamConn) Feed(data []byte) {
	_, _ = c.pw.Write(data)
}

func (c *streamConn) Read(b []byte) (int, error) {
	return c.pr.Read(b)
}

func (c *streamConn) Write(b []byte) (int, error) {
	if err := c.sendFn(b); err != nil {
		return 0, err
	}
	return len(b), nil
}

func (c *streamConn) Close() error {
	c.once.Do(func() {
		_ = c.pw.Close()
		_ = c.pr.Close()
		if c.closeFn != nil {
			c.closeFn()
		}
	})
	return nil
}

func (c *streamConn) LocalAddr() net.Addr                { return streamAddr("agent:" + c.sid) }
func (c *streamConn) RemoteAddr() net.Addr               { return streamAddr("workbench:" + c.sid) }
func (c *streamConn) SetDeadline(t time.Time) error      { return nil }
func (c *streamConn) SetReadDeadline(t time.Time) error  { return nil }
func (c *streamConn) SetWriteDeadline(t time.Time) error { return nil }

type EmbeddedSSH struct {
	config *ssh.ServerConfig
	shell  string
}

func NewEmbeddedSSH(stateDir, shell, sshPass, sshKeyPath string) (*EmbeddedSSH, error) {
	var allowedKeys map[string]bool
	if sshKeyPath != "" {
		raw, err := os.ReadFile(sshKeyPath)
		if err != nil {
			return nil, fmt.Errorf("read ssh-key %s: %w", sshKeyPath, err)
		}
		allowedKeys = make(map[string]bool)
		for len(raw) > 0 {
			pub, _, _, rest, err := ssh.ParseAuthorizedKey(raw)
			if err != nil {
				break
			}
			allowedKeys[string(pub.Marshal())] = true
			raw = rest
		}
	}

	strictAuth := sshPass != "" || len(allowedKeys) > 0
	cfg := &ssh.ServerConfig{
		NoClientAuth: !strictAuth,
		PasswordCallback: func(conn ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			if !strictAuth {
				return nil, nil
			}
			if sshPass != "" && string(password) == sshPass {
				return nil, nil
			}
			return nil, fmt.Errorf("invalid password")
		},
		PublicKeyCallback: func(conn ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if !strictAuth {
				// 隧道已由 Workbench 鉴权，允许任意公钥无感直连（兼容 ~/.ssh/id_ed25519_frpc）
				return nil, nil
			}
			if allowedKeys[string(key.Marshal())] {
				return nil, nil
			}
			return nil, fmt.Errorf("unauthorized public key")
		},
	}

	hostSigner, err := loadOrCreateHostKey(stateDir)
	if err != nil {
		return nil, err
	}
	cfg.AddHostKey(hostSigner)

	return &EmbeddedSSH{config: cfg, shell: shell}, nil
}

func loadOrCreateHostKey(stateDir string) (ssh.Signer, error) {
	if stateDir == "" || stateDir == "memory" {
		_, priv, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			return nil, err
		}
		return ssh.NewSignerFromKey(priv)
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return nil, err
	}
	keyPath := filepath.Join(stateDir, "host_ed25519")
	if raw, err := os.ReadFile(keyPath); err == nil {
		if signer, err := ssh.ParsePrivateKey(raw); err == nil {
			return signer, nil
		}
	}
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	pemBlock, err := ssh.MarshalPrivateKey(priv, "rb-agent host key")
	if err != nil {
		return nil, err
	}
	pemBytes := pem.EncodeToMemory(pemBlock)
	_ = os.WriteFile(keyPath, pemBytes, 0o600)
	return ssh.NewSignerFromKey(priv)
}

func (s *EmbeddedSSH) HandleConn(conn net.Conn) {
	defer conn.Close()
	sshConn, chans, reqs, err := ssh.NewServerConn(conn, s.config)
	if err != nil {
		log.Printf("[ssh] handshake failed: %v", err)
		return
	}
	defer sshConn.Close()
	go ssh.DiscardRequests(reqs)

	for newChannel := range chans {
		switch newChannel.ChannelType() {
		case "session":
			ch, requests, err := newChannel.Accept()
			if err != nil {
				continue
			}
			go s.handleSession(ch, requests)
		case "direct-tcpip":
			go s.handleDirectTCPIP(newChannel)
		default:
			_ = newChannel.Reject(ssh.UnknownChannelType, "unsupported channel type")
		}
	}
}

type directTCPIPPayload struct {
	Host       string
	Port       uint32
	OriginHost string
	OriginPort uint32
}

func (s *EmbeddedSSH) handleDirectTCPIP(newChannel ssh.NewChannel) {
	var p directTCPIPPayload
	if err := ssh.Unmarshal(newChannel.ExtraData(), &p); err != nil {
		_ = newChannel.Reject(ssh.ConnectionFailed, "invalid direct-tcpip payload")
		return
	}
	dest := net.JoinHostPort(p.Host, fmt.Sprintf("%d", p.Port))
	remote, err := net.DialTimeout("tcp", dest, 10*time.Second)
	if err != nil {
		_ = newChannel.Reject(ssh.ConnectionFailed, err.Error())
		return
	}
	ch, reqs, err := newChannel.Accept()
	if err != nil {
		_ = remote.Close()
		return
	}
	go ssh.DiscardRequests(reqs)
	go func() {
		_, _ = io.Copy(remote, ch)
		_ = remote.Close()
	}()
	go func() {
		_, _ = io.Copy(ch, remote)
		_ = ch.Close()
	}()
}

func (s *EmbeddedSSH) handleSession(ch ssh.Channel, in <-chan *ssh.Request) {
	defer ch.Close()
	cols, rows := 80, 24
	wantPty := false
	var ptyFile *os.File

	for req := range in {
		switch req.Type {
		case "pty-req":
			wantPty = true
			if len(req.Payload) >= 4 {
				termLen := binary.BigEndian.Uint32(req.Payload[:4])
				off := 4 + int(termLen)
				if len(req.Payload) >= off+8 {
					cols = int(binary.BigEndian.Uint32(req.Payload[off : off+4]))
					rows = int(binary.BigEndian.Uint32(req.Payload[off+4 : off+8]))
				}
			}
			_ = req.Reply(true, nil)

		case "window-change":
			if len(req.Payload) >= 8 {
				cols = int(binary.BigEndian.Uint32(req.Payload[0:4]))
				rows = int(binary.BigEndian.Uint32(req.Payload[4:8]))
				resizeSSHPty(ptyFile, cols, rows)
			}
			if req.WantReply {
				_ = req.Reply(true, nil)
			}

		case "env":
			_ = req.Reply(true, nil)

		case "shell":
			_ = req.Reply(true, nil)
			if wantPty && runtime.GOOS != "windows" {
				cmd, f, err := startSSHPty(s.shell, cols, rows)
				if err != nil {
					_, _ = fmt.Fprintf(ch.Stderr(), "start pty failed: %v\r\n", err)
					sendExitStatus(ch, 1)
					return
				}
				ptyFile = f
				go func() {
					_, _ = io.Copy(f, ch)
					_ = f.Close()
				}()
				_, _ = io.Copy(ch, f)
				_ = cmd.Wait()
				sendExitStatus(ch, exitCode(cmd))
				return
			}
			// Non-PTY shell fallback
			cmd := s.shellCmd("")
			runPipeCommand(ch, cmd)
			return

		case "exec":
			if len(req.Payload) < 4 {
				_ = req.Reply(false, nil)
				return
			}
			cmdLen := binary.BigEndian.Uint32(req.Payload[:4])
			if len(req.Payload) < 4+int(cmdLen) {
				_ = req.Reply(false, nil)
				return
			}
			cmdStr := string(req.Payload[4 : 4+cmdLen])
			_ = req.Reply(true, nil)
			cmd := s.shellCmd(cmdStr)
			runPipeCommand(ch, cmd)
			return

		case "subsystem":
			if len(req.Payload) < 4 {
				_ = req.Reply(false, nil)
				continue
			}
			subLen := binary.BigEndian.Uint32(req.Payload[:4])
			if len(req.Payload) < 4+int(subLen) {
				_ = req.Reply(false, nil)
				continue
			}
			sub := string(req.Payload[4 : 4+subLen])
			if sub != "sftp" {
				_ = req.Reply(false, nil)
				continue
			}
			_ = req.Reply(true, nil)
			srv, err := sftp.NewServer(ch)
			if err != nil {
				log.Printf("[sftp] init error: %v", err)
				return
			}
			if err := srv.Serve(); err != nil && err != io.EOF {
				log.Printf("[sftp] serve error: %v", err)
			}
			_ = srv.Close()
			return

		default:
			if req.WantReply {
				_ = req.Reply(false, nil)
			}
		}
	}
}

func (s *EmbeddedSSH) shellCmd(command string) *exec.Cmd {
	if runtime.GOOS == "windows" {
		if command == "" {
			return exec.Command("cmd.exe")
		}
		return exec.Command("cmd.exe", "/c", command)
	}
	sh := s.shell
	if sh == "" {
		sh = "/bin/bash"
	}
	if _, err := os.Stat(sh); err != nil {
		sh = "/bin/sh"
	}
	if command == "" {
		return exec.Command(sh)
	}
	return exec.Command(sh, "-c", command)
}

func runPipeCommand(ch ssh.Channel, cmd *exec.Cmd) {
	stdin, err := cmd.StdinPipe()
	if err != nil {
		_, _ = fmt.Fprintf(ch.Stderr(), "stdin pipe failed: %v\n", err)
		sendExitStatus(ch, 127)
		return
	}
	cmd.Stdout = ch
	cmd.Stderr = ch.Stderr()
	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		_, _ = fmt.Fprintf(ch.Stderr(), "exec failed: %v\n", err)
		sendExitStatus(ch, 127)
		return
	}
	go func() {
		_, _ = io.Copy(stdin, ch)
		_ = stdin.Close()
	}()
	_ = cmd.Wait()
	_ = stdin.Close()
	sendExitStatus(ch, exitCode(cmd))
}

func exitCode(cmd *exec.Cmd) uint32 {
	if cmd == nil || cmd.ProcessState == nil {
		return 0
	}
	code := cmd.ProcessState.ExitCode()
	if code < 0 {
		return 1
	}
	return uint32(code)
}

func sendExitStatus(ch ssh.Channel, code uint32) {
	var b [4]byte
	binary.BigEndian.PutUint32(b[:], code)
	_, _ = ch.SendRequest("exit-status", false, b[:])
}
