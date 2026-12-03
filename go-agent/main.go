package main

import (
	"crypto/tls"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"os/user"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/gorilla/websocket"
)

const agentVersion = "2.0.0-go"

type TerminalBackend interface {
	SetOnData(func([]byte))
	Write([]byte) error
	Resize(cols, rows int)
	Snapshot() []byte
	Close()
}

type wsMsg struct {
	Type         string   `json:"type"`
	Role         string   `json:"role,omitempty"`
	Name         string   `json:"name,omitempty"`
	Host         string   `json:"host,omitempty"`
	OS           string   `json:"os,omitempty"`
	Arch         string   `json:"arch,omitempty"`
	User         string   `json:"user,omitempty"`
	Version      string   `json:"version,omitempty"`
	Heartbeat    int      `json:"heartbeat,omitempty"`
	ScrollbackKB int      `json:"scrollback_kb,omitempty"`
	Token        string   `json:"token,omitempty"`
	Bin          any      `json:"bin,omitempty"`
	Caps         []string `json:"caps,omitempty"`
	Data         string   `json:"data,omitempty"`
	Reset        bool     `json:"reset,omitempty"`
	Hist         bool     `json:"hist,omitempty"`
	Cols         int      `json:"cols,omitempty"`
	Rows         int      `json:"rows,omitempty"`
	SID          string   `json:"sid,omitempty"`
	Target       string   `json:"target,omitempty"`
	OK           *bool    `json:"ok,omitempty"`
	Error        string   `json:"error,omitempty"`
	Reason       string   `json:"reason,omitempty"`
	PairRequired bool     `json:"pairRequired,omitempty"`
	Code         string   `json:"code,omitempty"`
	ID           string   `json:"id,omitempty"`
	SSHPort      int      `json:"sshPort,omitempty"`
	URL          string      `json:"url,omitempty"`
	SHA256       string      `json:"sha256,omitempty"`
	Restart      bool        `json:"restart,omitempty"`
	Metrics      *SysMetrics `json:"metrics,omitempty"`
}

func envOr(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

type AgentOptions struct {
	Name         string `json:"name"`
	URL          string `json:"url"`
	Token        string `json:"token"`
	Proxy        string `json:"proxy"`
	Heartbeat    int    `json:"heartbeat"`
	ScrollbackKB int    `json:"scrollback"`
	Shell        string `json:"shell"`
	StateDir     string `json:"stateDir"`
	SSHPass      string `json:"sshPass"`
	SSHKey       string `json:"sshKey"`
	NoSSH        bool   `json:"noSSH"`
	NoDaemon     bool   `json:"noDaemon"`
	Insecure     bool   `json:"insecure"`
}

func StartAgent(opts AgentOptions, stopCh chan struct{}) error {
	hostname, _ := os.Hostname()
	if hostname == "" {
		hostname = "unknown"
	}
	curUser := ""
	if u, err := user.Current(); err == nil {
		curUser = u.Username
	}
	homeDir, _ := os.UserHomeDir()
	if opts.StateDir == "" {
		opts.StateDir = envOr("REMOTE_BASH_STATE", filepath.Join(homeDir, ".remote-bash"))
	}
	if opts.Name == "" {
		opts.Name = envOr("REMOTE_BASH_NAME", hostname)
	}
	if opts.URL == "" {
		opts.URL = envOr("REMOTE_BASH_URL", "wss://edge02.10w123.com/workbench/wss")
	}
	if opts.Heartbeat <= 0 {
		opts.Heartbeat = 15
	}
	if opts.ScrollbackKB <= 0 {
		opts.ScrollbackKB = 4096
	}
	if opts.Token == "" && opts.StateDir != "" && opts.StateDir != "memory" {
		tokFile := filepath.Join(opts.StateDir, opts.Name+".token")
		if raw, err := os.ReadFile(tokFile); err == nil {
			opts.Token = strings.TrimSpace(string(raw))
		}
	}

	var proxyEnv []string
	if opts.Proxy != "" {
		proxyEnv = []string{
			"http_proxy=" + opts.Proxy,
			"https_proxy=" + opts.Proxy,
			"HTTP_PROXY=" + opts.Proxy,
			"HTTPS_PROXY=" + opts.Proxy,
			"NO_PROXY=localhost,127.0.0.1,::1",
		}
	}

	var ptySess TerminalBackend
	if !opts.NoDaemon && runtime.GOOS != "windows" {
		dc, err := NewDaemonClient(opts.StateDir, opts.Name, opts.Shell, opts.Proxy, opts.ScrollbackKB)
		if err != nil {
			return fmt.Errorf("connect/start pty daemon failed: %w", err)
		}
		ptySess = dc
	} else {
		p := NewPTYSession(opts.Shell, proxyEnv, opts.ScrollbackKB)
		if err := p.EnsureStarted(); err != nil {
			return fmt.Errorf("start pty failed: %w", err)
		}
		ptySess = p
	}
	defer ptySess.Close()

	var embSSH *EmbeddedSSH
	caps := []string{"pty", "upgrade", "bin-mux"}
	if !opts.NoSSH {
		var err error
		embSSH, err = NewEmbeddedSSH(opts.StateDir, opts.Shell, opts.SSHPass, opts.SSHKey)
		if err != nil {
			return fmt.Errorf("init embedded ssh failed: %w", err)
		}
		caps = append(caps, "ssh", "sftp", "tunnel")
	}

	backoff := 2 * time.Second
	for {
		select {
		case <-stopCh:
			return nil
		default:
		}

		replaced, err := runOnce(runConfig{
			name:         opts.Name,
			host:         hostname,
			user:         curUser,
			wsURL:        opts.URL,
			token:        opts.Token,
			proxyStr:     opts.Proxy,
			heartbeat:    opts.Heartbeat,
			scrollbackKB: opts.ScrollbackKB,
			caps:         caps,
			insecure:     opts.Insecure,
			ptySess:      ptySess,
			embSSH:       embSSH,
			stopCh:       stopCh,
		})
		if replaced {
			log.Printf("[agent] replaced by another instance, exiting")
			return nil
		}
		if err != nil {
			log.Printf("[agent] disconnected: %v (retrying in %v)", err, backoff)
		}

		select {
		case <-stopCh:
			return nil
		case <-time.After(backoff):
		}
		backoff *= 2
		if backoff > 30*time.Second {
			backoff = 30 * time.Second
		}
	}
}

func main() {
	hostname, _ := os.Hostname()
	if hostname == "" {
		hostname = "unknown"
	}
	homeDir, _ := os.UserHomeDir()
	defaultState := envOr("REMOTE_BASH_STATE", filepath.Join(homeDir, ".remote-bash"))

	name := flag.String("name", envOr("REMOTE_BASH_NAME", hostname), "client display name")
	wsURL := flag.String("url", envOr("REMOTE_BASH_URL", "wss://edge02.10w123.com/workbench/wss"), "workbench websocket URL")
	token := flag.String("token", envOr("REMOTE_BASH_TOKEN", ""), "agent auth token")
	proxyStr := flag.String("proxy", envOr("REMOTE_BASH_PROXY", os.Getenv("http_proxy")), "HTTP proxy URL")
	heartbeat := flag.Int("heartbeat", 15, "heartbeat interval seconds")
	scrollbackKB := flag.Int("scrollback", 4096, "scrollback buffer KB")
	shell := flag.String("shell", envOr("REMOTE_BASH_SHELL", ""), "shell executable")
	stateDir := flag.String("state-dir", defaultState, "state directory")
	sshPass := flag.String("ssh-pass", envOr("REMOTE_BASH_SSH_PASS", ""), "optional password to require for built-in SSH/SFTP")
	sshKey := flag.String("ssh-key", envOr("REMOTE_BASH_SSH_KEY", ""), "optional authorized_keys file for built-in SSH/SFTP")
	noSSH := flag.Bool("no-ssh", false, "disable built-in SSH/SFTP server")
	daemonMode := flag.Bool("daemon", false, "run as persistent PTY daemon only")
	noDaemon := flag.Bool("no-daemon", false, "run PTY in-process without persistent daemon")
	insecure := flag.Bool("insecure", false, "skip TLS certificate verification")
	flag.Parse()

	if *daemonMode {
		var proxyEnv []string
		if *proxyStr != "" {
			proxyEnv = []string{
				"http_proxy=" + *proxyStr,
				"https_proxy=" + *proxyStr,
				"HTTP_PROXY=" + *proxyStr,
				"HTTPS_PROXY=" + *proxyStr,
				"NO_PROXY=localhost,127.0.0.1,::1",
			}
		}
		if err := runDaemon(*stateDir, *name, *shell, proxyEnv, *scrollbackKB); err != nil {
			log.Fatalf("daemon exited: %v", err)
		}
		return
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	stopCh := make(chan struct{})
	go func() {
		<-sigCh
		close(stopCh)
	}()

	if err := StartAgent(AgentOptions{
		Name:         *name,
		URL:          *wsURL,
		Token:        *token,
		Proxy:        *proxyStr,
		Heartbeat:    *heartbeat,
		ScrollbackKB: *scrollbackKB,
		Shell:        *shell,
		StateDir:     *stateDir,
		SSHPass:      *sshPass,
		SSHKey:       *sshKey,
		NoSSH:        *noSSH,
		NoDaemon:     *noDaemon,
		Insecure:     *insecure,
	}, stopCh); err != nil {
		log.Fatal(err)
	}
}

type runConfig struct {
	name         string
	host         string
	user         string
	wsURL        string
	token        string
	proxyStr     string
	heartbeat    int
	scrollbackKB int
	caps         []string
	insecure     bool
	ptySess      TerminalBackend
	embSSH       *EmbeddedSSH
	stopCh       chan struct{}
}

func runOnce(cfg runConfig) (replaced bool, err error) {
	dialer := websocket.Dialer{
		HandshakeTimeout: 15 * time.Second,
		TLSClientConfig:  &tls.Config{InsecureSkipVerify: cfg.insecure},
	}
	if cfg.proxyStr != "" {
		if pu, perr := url.Parse(cfg.proxyStr); perr == nil {
			dialer.Proxy = http.ProxyURL(pu)
		}
	}

	conn, _, err := dialer.Dial(cfg.wsURL, nil)
	if err != nil {
		return false, err
	}
	defer conn.Close()

	var writeMu sync.Mutex
	sendJSON := func(v any) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		_ = conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
		return conn.WriteJSON(v)
	}
	sendPTYBinary := func(b []byte) error {
		frame := make([]byte, 1+len(b))
		frame[0] = 0x00
		copy(frame[1:], b)
		writeMu.Lock()
		defer writeMu.Unlock()
		_ = conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
		return conn.WriteMessage(websocket.BinaryMessage, frame)
	}
	sendStreamBinary := func(sidHex string, b []byte) error {
		sidBytes, err := hex.DecodeString(sidHex)
		if err != nil || len(sidBytes) != 8 {
			return sendJSON(wsMsg{
				Type: "stream-data",
				SID:  sidHex,
				Data: base64.StdEncoding.EncodeToString(b),
			})
		}
		frame := make([]byte, 9+len(b))
		frame[0] = 0x01
		copy(frame[1:9], sidBytes)
		copy(frame[9:], b)
		writeMu.Lock()
		defer writeMu.Unlock()
		_ = conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
		return conn.WriteMessage(websocket.BinaryMessage, frame)
	}

	// Send hello
	if err := sendJSON(wsMsg{
		Type:         "hello",
		Role:         "agent",
		Name:         cfg.name,
		Host:         cfg.host,
		OS:           runtime.GOOS,
		Arch:         runtime.GOARCH,
		User:         cfg.user,
		Version:      agentVersion,
		Heartbeat:    cfg.heartbeat,
		ScrollbackKB: cfg.scrollbackKB,
		Token:        cfg.token,
		Bin:          true,
		Caps:         cfg.caps,
		Metrics:      collectMetrics(),
	}); err != nil {
		return false, err
	}

	// Wait for hello ack
	_, rawAck, err := conn.ReadMessage()
	if err != nil {
		return false, err
	}
	var ack wsMsg
	if err := json.Unmarshal(rawAck, &ack); err != nil {
		return false, fmt.Errorf("invalid hello ack: %w", err)
	}
	if ack.OK != nil && !*ack.OK {
		if ack.PairRequired && ack.Code != "" {
			log.Printf("[agent] pairing required! code=%s (approve in workbench UI)", ack.Code)
		}
		return false, fmt.Errorf("hello rejected: %s", ack.Error)
	}
	log.Printf("[agent] connected id=%s name=%s sshPort=%d caps=%v", ack.ID, ack.Name, ack.SSHPort, cfg.caps)

	// Replay scrollback to server
	if snap := cfg.ptySess.Snapshot(); len(snap) > 0 {
		const chunkSize = 256 * 1024
		for off := 0; off < len(snap); off += chunkSize {
			end := off + chunkSize
			if end > len(snap) {
				end = len(snap)
			}
			_ = sendJSON(wsMsg{
				Type:  "data",
				Data:  base64.StdEncoding.EncodeToString(snap[off:end]),
				Reset: off == 0,
				Hist:  true,
			})
		}
	}

	// Wire live PTY output
	cfg.ptySess.SetOnData(func(chunk []byte) {
		_ = sendPTYBinary(chunk)
	})
	defer cfg.ptySess.SetOnData(nil)

	// Active multiplexed streams
	var streamsMu sync.Mutex
	streams := make(map[string]*streamConn)
	closeAllStreams := func() {
		streamsMu.Lock()
		for sid, sc := range streams {
			delete(streams, sid)
			_ = sc.Close()
		}
		streamsMu.Unlock()
	}
	defer closeAllStreams()

	// Heartbeat goroutine
	hbDone := make(chan struct{})
	defer close(hbDone)
	go func() {
		iv := time.Duration(cfg.heartbeat) * time.Second
		if iv < 5*time.Second {
			iv = 15 * time.Second
		}
		ticker := time.NewTicker(iv)
		defer ticker.Stop()
		for {
			select {
			case <-hbDone:
				return
			case <-cfg.stopCh:
				_ = sendJSON(wsMsg{Type: "bye"})
				_ = conn.Close()
				return
			case <-ticker.C:
				if err := sendJSON(wsMsg{Type: "ping", Metrics: collectMetrics()}); err != nil {
					_ = conn.Close()
					return
				}
			}
		}
	}()

	for {
		mt, payload, err := conn.ReadMessage()
		if err != nil {
			return false, err
		}
		if mt == websocket.BinaryMessage {
			if len(payload) >= 1 {
				switch payload[0] {
				case 0x00:
					_ = cfg.ptySess.Write(payload[1:])
				case 0x01:
					if len(payload) >= 9 {
						sid := hex.EncodeToString(payload[1:9])
						streamsMu.Lock()
						sc := streams[sid]
						streamsMu.Unlock()
						if sc != nil {
							sc.Feed(payload[9:])
						}
					}
				}
			}
			continue
		}
		var m wsMsg
		if err := json.Unmarshal(payload, &m); err != nil {
			continue
		}
		switch m.Type {
		case "input":
			if raw, err := base64.StdEncoding.DecodeString(m.Data); err == nil {
				_ = cfg.ptySess.Write(raw)
			}
		case "resize":
			cfg.ptySess.Resize(m.Cols, m.Rows)
		case "ping":
			_ = sendJSON(wsMsg{Type: "pong"})
		case "replaced":
			return true, nil
		case "bye":
			return false, fmt.Errorf("server bye")
		case "stream-open":
			if m.SID == "" {
				continue
			}
			isTCP := strings.HasPrefix(m.Target, "tcp:")
			if !isTCP && cfg.embSSH == nil {
				okFalse := false
				_ = sendJSON(wsMsg{Type: "stream-opened", SID: m.SID, OK: &okFalse, Error: "ssh disabled"})
				continue
			}
			sid := m.SID
			sc := newStreamConn(
				sid,
				func(b []byte) error {
					return sendStreamBinary(sid, b)
				},
				func() {
					streamsMu.Lock()
					delete(streams, sid)
					streamsMu.Unlock()
					_ = sendJSON(wsMsg{Type: "stream-close", SID: sid, Reason: "eof"})
				},
			)
			streamsMu.Lock()
			streams[sid] = sc
			streamsMu.Unlock()
			if isTCP {
				targetAddr := strings.TrimPrefix(m.Target, "tcp:")
				go func() {
					remote, err := net.DialTimeout("tcp", targetAddr, 10*time.Second)
					if err != nil {
						okFalse := false
						_ = sendJSON(wsMsg{Type: "stream-opened", SID: sid, OK: &okFalse, Error: err.Error()})
						_ = sc.Close()
						return
					}
					okTrue := true
					_ = sendJSON(wsMsg{Type: "stream-opened", SID: sid, OK: &okTrue})
					go func() {
						_, _ = io.Copy(remote, sc)
						_ = remote.Close()
					}()
					_, _ = io.Copy(sc, remote)
					_ = sc.Close()
				}()
			} else {
				okTrue := true
				_ = sendJSON(wsMsg{Type: "stream-opened", SID: sid, OK: &okTrue})
				go cfg.embSSH.HandleConn(sc)
			}

		case "stream-data":
			if m.SID == "" || m.Data == "" {
				continue
			}
			streamsMu.Lock()
			sc := streams[m.SID]
			streamsMu.Unlock()
			if sc != nil {
				if raw, err := base64.StdEncoding.DecodeString(m.Data); err == nil {
					sc.Feed(raw)
				}
			}

		case "stream-close":
			if m.SID == "" {
				continue
			}
			streamsMu.Lock()
			sc := streams[m.SID]
			delete(streams, m.SID)
			streamsMu.Unlock()
			if sc != nil {
				_ = sc.Close()
			}

		case "upgrade":
			if m.URL != "" {
				go performSelfUpgrade(m.URL, m.SHA256, m.Restart)
			}
		}
	}
}
