// Package psiphon runs Psiphon's tunnel core for the app and turns its output into the events
// of a session (package session). It runs the program, which the app ships; the config is the
// app's, written unchanged.
package psiphon

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"bpb/core/process"
	"bpb/core/session"
)

// Options is what psiphon.start receives.
type Options struct {
	// Binary is the Psiphon program, an absolute path.
	Binary string `json:"binary"`
	// DataDir is where the config is written and Psiphon runs, an absolute path.
	DataDir string `json:"dataDir"`
	// Config is the complete Psiphon config object.
	Config json.RawMessage `json:"config"`
}

func (o Options) validate() error {
	if !filepath.IsAbs(o.Binary) {
		return errors.New("Psiphon binary must be an absolute path")
	}
	info, err := os.Stat(o.Binary)
	if err != nil {
		return fmt.Errorf("Psiphon binary: %w", err)
	}
	if info.IsDir() {
		return errors.New("Psiphon binary is a directory")
	}
	if !filepath.IsAbs(o.DataDir) {
		return errors.New("Psiphon data directory must be an absolute path")
	}
	var config any
	if len(o.Config) == 0 || json.Unmarshal(o.Config, &config) != nil || config == nil {
		return errors.New("Psiphon configuration is required")
	}
	if _, ok := config.(map[string]any); !ok {
		return errors.New("Psiphon configuration must be a JSON object")
	}
	return nil
}

// Start writes the config and runs Psiphon. The session's events say how it goes; stopping it
// closes its stdin.
func Start(id int, o Options) (*session.Session, error) {
	if err := o.validate(); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(o.DataDir, 0o700); err != nil {
		return nil, fmt.Errorf("Psiphon data directory: %w", err)
	}
	configFile := filepath.Join(o.DataDir, "config.json")
	if err := os.WriteFile(configFile, o.Config, 0o600); err != nil {
		return nil, fmt.Errorf("Psiphon configuration: %w", err)
	}
	s := session.NewSession(id, "psiphon", "Psiphon")
	p := &parser{session: s}
	s.Push(session.Event{Type: session.EventDetail, Detail: "Psiphon · Finding a server…"})
	proc, err := process.Start(process.Options{
		Path:   o.Binary,
		Args:   []string{"-config", configFile},
		Dir:    o.DataDir,
		Env:    process.GoResolverEnv(),
		OnLine: p.line,
	})
	if err != nil {
		return nil, err
	}
	s.Watch(proc, p.reportedError)
	return s, nil
}

// parser turns Psiphon's output lines into events.
type parser struct {
	session   *session.Session
	mu        sync.Mutex
	failed    int
	connected bool
	lost      bool
	lastError string
}

func (p *parser) reportedError() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.lastError
}

func (p *parser) line(line string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.session.Push(session.Event{Type: session.EventLog, Line: line})
	switch {
	case strings.HasPrefix(line, `{"event"`):
		var event struct {
			Event   string `json:"event"`
			Message string `json:"message"`
		}
		if json.Unmarshal([]byte(line), &event) != nil {
			return
		}
		switch event.Event {
		case "ready":
			p.connected = true
			p.session.Push(session.Event{Type: session.EventDetail})
			p.session.Push(session.Event{Type: session.EventReady})
		case "error":
			p.lastError = event.Message
			p.session.Push(session.Event{Type: session.EventError, Message: event.Message})
		}
	case strings.Contains(line, `"message":"failed to connect to `):
		p.failed++
		if !p.connected {
			p.session.Push(session.Event{Type: session.EventDetail, Detail: failedDetail(p.failed)})
		}
	case strings.Contains(line, `"noticeType":"Tunnels"`):
		var notice struct {
			Data struct {
				Count int `json:"count"`
			} `json:"data"`
		}
		if json.Unmarshal([]byte(line), &notice) != nil {
			return
		}
		switch count := notice.Data.Count; {
		case count == 0 && p.connected && !p.lost:
			p.lost = true
			p.session.Push(session.Event{Type: session.EventDetail, Detail: "Psiphon · Reconnecting…"})
			p.session.Push(session.Event{Type: session.EventStatus, Message: "reconnecting"})
		case count > 0 && p.lost:
			p.lost = false
			p.session.Push(session.Event{Type: session.EventDetail})
			p.session.Push(session.Event{Type: session.EventStatus, Message: "reconnected"})
		}
	}
}

func failedDetail(failed int) string {
	if failed == 1 {
		return "Psiphon · 1 server failed"
	}
	return fmt.Sprintf("Psiphon · %d servers failed", failed)
}
