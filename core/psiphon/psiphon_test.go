package psiphon

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"bpb/core/session"
)

// TestMain lets the test binary stand in for Psiphon: with BPB_FAKE_PSIPHON set it prints the
// config file it was given (-config file), says it is ready, and ends when its stdin closes.
func TestMain(m *testing.M) {
	if os.Getenv("BPB_FAKE_PSIPHON") == "" {
		os.Exit(m.Run())
	}
	config, _ := os.ReadFile(os.Args[2])
	fmt.Println(string(config))
	fmt.Println(`{"event":"ready"}`)
	_, _ = io.Copy(io.Discard, os.Stdin)
}

// newParser returns a parser whose session is in a slot, and a function that reads what it
// queued so far.
func newParser(t *testing.T) (*parser, func() []session.Event) {
	t.Helper()
	slot := session.NewSlot()
	var p *parser
	s, err := slot.Start("psiphon", func(id int) (*session.Session, error) {
		s := session.NewSession(id, "psiphon", "Psiphon")
		p = &parser{session: s}
		return s, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return p, func() []session.Event {
		events, _ := slot.Poll(s.ID, 0, 1000)
		return events
	}
}

// states is the events that are not log lines.
func states(events []session.Event) []session.Event {
	var result []session.Event
	for _, event := range events {
		if event.Type != session.EventLog {
			result = append(result, event)
		}
	}
	return result
}

func expectStates(t *testing.T, got []session.Event, want ...session.Event) {
	t.Helper()
	got = states(got)
	if len(got) != len(want) {
		t.Fatalf("events %+v, want %+v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("event %d is %+v, want %+v", i, got[i], want[i])
		}
	}
}

func TestValidate(t *testing.T) {
	dir := t.TempDir()
	binary := filepath.Join(dir, "psiphon")
	if err := os.WriteFile(binary, []byte("x"), 0o700); err != nil {
		t.Fatal(err)
	}
	config := json.RawMessage(`{"EgressRegion":""}`)
	cases := []struct {
		name string
		o    Options
		want string // "" for valid
	}{
		{"valid", Options{Binary: binary, DataDir: dir, Config: config}, ""},
		{"relative binary", Options{Binary: "libpsiphon.so", DataDir: dir, Config: config}, "Psiphon binary must be an absolute path"},
		{"missing binary", Options{Binary: filepath.Join(dir, "missing"), DataDir: dir, Config: config}, "Psiphon binary"},
		{"binary is a directory", Options{Binary: dir, DataDir: dir, Config: config}, "is a directory"},
		{"relative data directory", Options{Binary: binary, DataDir: "psiphon", Config: config}, "data directory must be an absolute path"},
		{"no config", Options{Binary: binary, DataDir: dir}, "configuration is required"},
		{"null config", Options{Binary: binary, DataDir: dir, Config: json.RawMessage(`null`)}, "configuration is required"},
		{"broken config", Options{Binary: binary, DataDir: dir, Config: json.RawMessage(`{`)}, "configuration is required"},
		{"config is not an object", Options{Binary: binary, DataDir: dir, Config: json.RawMessage(`[]`)}, "must be a JSON object"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := tc.o.validate()
			switch {
			case tc.want == "" && err != nil:
				t.Fatalf("rejected: %v", err)
			case tc.want != "" && (err == nil || !strings.Contains(err.Error(), tc.want)):
				t.Fatalf("error %v, want one with %q", err, tc.want)
			}
		})
	}
}

func TestParserFollowsPsiphon(t *testing.T) {
	p, events := newParser(t)

	p.line(`{"noticeType":"Info","data":{"message":"failed to connect to a: timeout"}}`)
	p.line(`{"noticeType":"Info","data":{"message":"failed to connect to b: refused"}}`)
	p.line(`{"event":"ready"}`)
	p.line(`{"noticeType":"Tunnels","data":{"count":0}}`)
	p.line(`{"noticeType":"Tunnels","data":{"count":0}}`) // already lost: nothing new
	p.line(`{"noticeType":"Tunnels","data":{"count":1}}`)
	p.line(`{"noticeType":"Tunnels","data":{"count":1}}`) // already back: nothing new
	p.line(`{"noticeType":"Info","data":{"message":"failed to connect to c"}}`)

	got := events()
	if logs := len(got) - len(states(got)); logs != 8 {
		t.Errorf("%d log events, want one per line (8)", logs)
	}
	expectStates(t, got,
		session.Event{Type: session.EventDetail, Detail: "Psiphon · 1 server failed"},
		session.Event{Type: session.EventDetail, Detail: "Psiphon · 2 servers failed"},
		session.Event{Type: session.EventDetail},
		session.Event{Type: session.EventReady},
		session.Event{Type: session.EventDetail, Detail: "Psiphon · Reconnecting…"},
		session.Event{Type: session.EventStatus, Message: "reconnecting"},
		session.Event{Type: session.EventDetail},
		session.Event{Type: session.EventStatus, Message: "reconnected"},
		// a failure once connected is not shown
	)
}

func TestParserIgnoresLostTunnelsBeforeReady(t *testing.T) {
	p, events := newParser(t)
	p.line(`{"noticeType":"Tunnels","data":{"count":0}}`)
	expectStates(t, events())
}

func TestParserKeepsTheReportedError(t *testing.T) {
	p, events := newParser(t)
	if got := p.reportedError(); got != "" {
		t.Fatalf("error %q before any", got)
	}
	p.line(`{"event":"error","message":"bad config"}`)
	if got := p.reportedError(); got != "bad config" {
		t.Errorf("error %q", got)
	}
	expectStates(t, events(), session.Event{Type: session.EventError, Message: "bad config"})
}

func TestParserSkipsLinesItCannotRead(t *testing.T) {
	p, events := newParser(t)
	p.line(`{"event":`)
	p.line(`{"noticeType":"Tunnels","data":`)
	p.line(`plain text`)
	expectStates(t, events())
}

func TestStartRunsPsiphonWithTheConfig(t *testing.T) {
	t.Setenv("BPB_FAKE_PSIPHON", "1")
	binary, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dataDir := filepath.Join(t.TempDir(), "psiphon") // Start creates it
	const config = `{"EgressRegion":"DE"}`
	slot := session.NewSlot()
	s, err := slot.Start("psiphon", func(id int) (*session.Session, error) {
		return Start(id, Options{Binary: binary, DataDir: dataDir, Config: json.RawMessage(config)})
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = slot.Stop() })

	var seen []session.Event
	deadline := time.Now().Add(10 * time.Second)
	ready := false
	for !ready && time.Now().Before(deadline) {
		batch, ended := slot.Poll(s.ID, 200*time.Millisecond, 100)
		seen = append(seen, batch...)
		for _, event := range batch {
			ready = ready || event.Type == session.EventReady
		}
		if ended && !ready {
			t.Fatalf("ended before it was ready: %+v", seen)
		}
	}
	if !ready {
		t.Fatalf("not ready in time: %+v", seen)
	}
	if first := seen[0]; first.Type != session.EventDetail || first.Detail != "Psiphon · Finding a server…" {
		t.Errorf("first event %+v", first)
	}
	echoed := false
	for _, event := range seen {
		echoed = echoed || (event.Type == session.EventLog && event.Line == config)
	}
	if !echoed {
		t.Errorf("Psiphon did not get the config unchanged: %+v", seen)
	}
	written, err := os.ReadFile(filepath.Join(dataDir, "config.json"))
	if err != nil || string(written) != config {
		t.Errorf("config.json %q, %v", written, err)
	}

	start := time.Now()
	if err := slot.Stop(); err != nil {
		t.Fatal(err)
	}
	if took := time.Since(start); took > 2*time.Second {
		t.Errorf("stop took %v", took)
	}
	rest, ended := slot.Poll(s.ID, time.Second, 100)
	if !ended || len(rest) == 0 || rest[len(rest)-1].Type != session.EventExited || rest[len(rest)-1].Message != "" {
		t.Errorf("after stop: %+v, ended %v", rest, ended)
	}
}
