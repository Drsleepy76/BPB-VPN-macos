// Package tor runs Tor for the app and follows it through its control port, turning bootstrap
// progress and circuit changes into the events of a session (package session). The torrc is the
// app's, written as it is (plus the owner, see withOwner).
package tor

import (
	"bufio"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"bpb/core/process"
	"bpb/core/session"
)

// Options is what tor.start receives.
type Options struct {
	// Binary is the Tor program, an absolute path.
	Binary string `json:"binary"`
	// DataDir is where the torrc is written, an absolute path.
	DataDir string `json:"dataDir"`
	// Torrc is the complete torrc text. It must open the control port with cookie
	// authentication, with its DataDirectory holding CookiePath.
	Torrc string `json:"torrc"`
	// ControlPort is the torrc's control port.
	ControlPort int `json:"controlPort"`
	// CookiePath is Tor's control_auth_cookie, an absolute path.
	CookiePath string `json:"cookiePath"`
	// WorkingDir is where Tor runs ("" for the core's own); with bridges, next to the pluggable
	// transport programs.
	WorkingDir string `json:"workingDir"`
}

func (o Options) validate() error {
	if !filepath.IsAbs(o.Binary) {
		return errors.New("Tor binary must be an absolute path")
	}
	info, err := os.Stat(o.Binary)
	if err != nil {
		return fmt.Errorf("Tor binary: %w", err)
	}
	if info.IsDir() {
		return errors.New("Tor binary is a directory")
	}
	if !filepath.IsAbs(o.DataDir) {
		return errors.New("Tor data directory must be an absolute path")
	}
	if o.Torrc == "" {
		return errors.New("Tor configuration is required")
	}
	if o.ControlPort <= 0 || o.ControlPort > 65535 {
		return errors.New("Tor control port is required")
	}
	if !filepath.IsAbs(o.CookiePath) {
		return errors.New("Tor cookie path must be an absolute path")
	}
	if o.WorkingDir != "" && !filepath.IsAbs(o.WorkingDir) {
		return errors.New("Tor working directory must be an absolute path")
	}
	return nil
}

const (
	ownerOption   = "__OwningControllerProcess"
	stopGrace     = 3 * time.Second
	bridgeFailure = "Tor bridge transport failed to start. See the Tor log."
)

// withOwner adds the core's process as Tor's owner, so that Tor exits with the core even if the
// core dies before the control port has taken ownership of it (TAKEOWNERSHIP, see
// controlSession), which is only once Tor listens.
func withOwner(torrc string, pid int) string {
	if strings.Contains(torrc, ownerOption) {
		return torrc
	}
	return strings.TrimRight(torrc, "\r\n") + "\n" + ownerOption + " " + strconv.Itoa(pid) + "\n"
}

// Start writes the torrc and runs Tor. The session's events say how it goes; stopping it first
// closes the control connection that owns it.
func Start(id int, o Options) (*session.Session, error) {
	if err := o.validate(); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(o.DataDir, 0o700); err != nil {
		return nil, fmt.Errorf("Tor data directory: %w", err)
	}
	torrcPath := filepath.Join(o.DataDir, "torrc")
	if err := os.WriteFile(torrcPath, []byte(withOwner(o.Torrc, os.Getpid())), 0o600); err != nil {
		return nil, fmt.Errorf("Tor configuration: %w", err)
	}
	// A cookie from the last run is stale; Tor writes a new one when it starts.
	_ = os.Remove(o.CookiePath)
	s := session.NewSession(id, "tor", "Tor")
	p := &parser{session: s}
	s.SetStopMode(session.StopMode{Before: p.closeControl, Grace: stopGrace})
	s.Push(session.Event{Type: session.EventDetail, Detail: "Tor · Bootstrapped 0%"})
	proc, err := process.Start(process.Options{
		Path:   o.Binary,
		Args:   []string{"-f", torrcPath},
		Dir:    o.WorkingDir,
		Env:    process.GoResolverEnv(),
		OnLine: p.line,
	})
	if err != nil {
		return nil, err
	}
	p.setProc(proc)
	s.Watch(proc, p.reportedError)
	go p.followControl(o.ControlPort, o.CookiePath)
	return s, nil
}

// parser turns Tor's output and control events into events.
type parser struct {
	session *session.Session

	mu        sync.Mutex
	proc      *process.Process
	conn      net.Conn // the control connection, while there is one
	stopping  bool
	ended     bool // Tor is being ended because it cannot work
	lastError string
	progress  int
	connected bool
	lost      bool
}

func (p *parser) setProc(proc *process.Process) {
	p.mu.Lock()
	p.proc = proc
	ended := p.ended
	p.mu.Unlock()
	if ended {
		go func() { _ = proc.Stop(false, time.Second) }()
	}
}

func (p *parser) reportedError() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.lastError
}

// line handles one line of Tor's output.
func (p *parser) line(line string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.session.Push(session.Event{Type: session.EventLog, Line: line})
	if strings.Contains(line, "[err]") {
		if i := strings.Index(line, "] "); i >= 0 {
			p.lastError = line[i+2:]
		} else {
			p.lastError = line
		}
	}
	// Tor keeps running without its bridge transport, never connecting: end it, with this as
	// the reason.
	if strings.Contains(line, "Managed proxy at ") && strings.Contains(line, "failed at launch.") {
		p.failLocked(bridgeFailure)
	}
}

// fail ends Tor because it cannot work, with message as the reason.
func (p *parser) fail(message string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.failLocked(message)
}

func (p *parser) failLocked(message string) {
	if p.ended {
		return
	}
	p.ended = true
	p.lastError = message
	p.session.Push(session.Event{Type: session.EventError, Message: message})
	if proc := p.proc; proc != nil {
		go func() { _ = proc.Stop(false, time.Second) }()
	}
}

// closeControl closes the control connection, which Tor was told to shut down with, and keeps
// followControl from opening another.
func (p *parser) closeControl() {
	p.mu.Lock()
	p.stopping = true
	conn := p.conn
	p.mu.Unlock()
	if conn != nil {
		_ = conn.Close()
	}
}

func (p *parser) attach(conn net.Conn) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.stopping {
		return false
	}
	p.conn = conn
	return true
}

func (p *parser) detach() {
	p.mu.Lock()
	p.conn = nil
	p.mu.Unlock()
}

func (p *parser) finished() bool {
	p.mu.Lock()
	stopping := p.stopping
	p.mu.Unlock()
	if stopping {
		return true
	}
	select {
	case <-p.proc.Done():
		return true
	default:
		return false
	}
}

// followControl follows Tor through its control port until Tor ends: it waits for the cookie and
// the port, and connects again if the connection fails.
func (p *parser) followControl(port int, cookiePath string) {
	address := net.JoinHostPort("127.0.0.1", strconv.Itoa(port))
	for !p.finished() {
		if cookie, err := readCookie(cookiePath); err == nil {
			if conn, err := net.DialTimeout("tcp", address, time.Second); err == nil {
				if !p.attach(conn) {
					_ = conn.Close()
					return
				}
				err = p.controlSession(conn, cookie)
				p.detach()
				_ = conn.Close()
				if err == nil {
					return
				}
			}
		}
		select {
		case <-p.proc.Done():
			return
		case <-time.After(200 * time.Millisecond):
		}
	}
}

func readCookie(path string) (string, error) {
	b, err := os.ReadFile(path)
	if err != nil || len(b) != 32 {
		return "", errors.New("cookie not ready")
	}
	return hex.EncodeToString(b), nil
}

// refusal is an error reply of the control port ("515 Authentication failed").
type refusal string

func (r refusal) Error() string { return string(r) }

// controlSession logs in, takes ownership of Tor (it shuts down when this connection closes),
// and follows its bootstrap and circuits until the connection ends. nil means it ended cleanly.
func (p *parser) controlSession(conn net.Conn, cookie string) error {
	reader := bufio.NewScanner(conn)
	reader.Buffer(make([]byte, 0, 4096), 1024*1024)
	write := func(command string) error {
		_, err := fmt.Fprintf(conn, "%s\r\n", command)
		return err
	}
	expectOK := func() error {
		for reader.Scan() {
			line := reader.Text()
			if strings.HasPrefix(line, "250") {
				return nil
			}
			if strings.HasPrefix(line, "5") {
				return refusal(line)
			}
		}
		if err := reader.Err(); err != nil {
			return err
		}
		return errors.New("control connection closed")
	}
	if err := write("AUTHENTICATE " + cookie); err != nil {
		return err
	}
	if err := expectOK(); err != nil {
		// A refusal will not change; a connection that failed may.
		var refused refusal
		if errors.As(err, &refused) {
			p.fail("Tor control port login failed")
		}
		return err
	}
	for _, command := range []string{"TAKEOWNERSHIP", "SETEVENTS STATUS_CLIENT"} {
		if err := write(command); err != nil {
			return err
		}
		if err := expectOK(); err != nil {
			return err
		}
	}
	// The phase reached before the subscription; events follow from here.
	if err := write("GETINFO status/bootstrap-phase"); err != nil {
		return err
	}
	for reader.Scan() {
		p.handleControlLine(reader.Text())
	}
	return reader.Err()
}

func (p *parser) handleControlLine(line string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	switch {
	case strings.Contains(line, " BOOTSTRAP "):
		progress, ok := parseProgress(line)
		if !ok {
			return
		}
		if progress > p.progress {
			p.progress = progress
		}
		switch {
		case p.progress >= 100:
			if !p.connected {
				p.connected = true
				p.lost = false
				p.session.Push(session.Event{Type: session.EventDetail})
				p.session.Push(session.Event{Type: session.EventReady})
			}
		case !p.connected:
			p.session.Push(session.Event{Type: session.EventDetail, Detail: fmt.Sprintf("Tor · Bootstrapped %d%%", p.progress)})
		}
	case strings.Contains(line, "CIRCUIT_NOT_ESTABLISHED"):
		if p.connected && !p.lost {
			p.lost = true
			p.session.Push(session.Event{Type: session.EventDetail, Detail: "Tor · Reconnecting…"})
			p.session.Push(session.Event{Type: session.EventStatus, Message: "reconnecting"})
		}
	case strings.Contains(line, "CIRCUIT_ESTABLISHED"):
		if p.lost {
			p.lost = false
			p.session.Push(session.Event{Type: session.EventDetail})
			p.session.Push(session.Event{Type: session.EventStatus, Message: "reconnected"})
		}
	}
}

// parseProgress is the PROGRESS=n of a bootstrap line ("650 STATUS_CLIENT NOTICE BOOTSTRAP
// PROGRESS=45 TAG=…", or the same after "250-status/bootstrap-phase=").
func parseProgress(line string) (int, bool) {
	const key = "PROGRESS="
	i := strings.Index(line, key)
	if i < 0 {
		return 0, false
	}
	i += len(key)
	j := i
	for j < len(line) && line[j] >= '0' && line[j] <= '9' {
		j++
	}
	if j == i {
		return 0, false
	}
	v, err := strconv.Atoi(line[i:j])
	return v, err == nil
}
