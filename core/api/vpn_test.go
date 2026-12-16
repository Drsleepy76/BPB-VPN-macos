package api

import (
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"bpb/core/connection"
	"bpb/core/session"
)

var _ connection.Exit = (*slotExit)(nil)

type polledEvents struct {
	Events []connection.Event `json:"events"`
}

// initWithLogs initializes the core with a log directory and returns the directory.
func (c *client) initWithLogs() string {
	c.t.Helper()
	dir := filepath.Join(c.t.TempDir(), "logs")
	c.mustCall("core.init", map[string]any{"assetDir": c.t.TempDir(), "logDir": dir})
	return dir
}

// eventsUntilDisconnected polls vpn.poll until a disconnected event comes, and returns every
// event seen.
func (c *client) eventsUntilDisconnected() []connection.Event {
	c.t.Helper()
	var seen []connection.Event
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		polled := decode[polledEvents](c.t, c.mustCall("vpn.poll", map[string]any{"timeoutMs": 200}))
		seen = append(seen, polled.Events...)
		for _, e := range polled.Events {
			if e.State == connection.Disconnected {
				return seen
			}
		}
	}
	c.t.Fatalf("the connection did not disconnect; events: %+v", seen)
	return nil
}

func hasState(events []connection.Event, state connection.State) bool {
	for _, e := range events {
		if e.State == state {
			return true
		}
	}
	return false
}

func (c *client) mustFail(method string, params any, want string) {
	c.t.Helper()
	result := c.call(method, params)
	if result.Success {
		c.t.Fatalf("%s succeeded, want an error with %q", method, want)
	}
	if !strings.Contains(result.Error, want) {
		c.t.Fatalf("%s: error %q does not contain %q", method, result.Error, want)
	}
}

func TestVpnStartNeedsInit(t *testing.T) {
	c := newClient(t)
	c.mustFail("vpn.start", map[string]any{"config": map[string]any{}}, "not initialized")
}

func TestVpnStartNeedsALogDirectory(t *testing.T) {
	c := newClient(t)
	c.initialize() // no logDir
	c.mustFail("vpn.start", map[string]any{"config": map[string]any{}}, "log directory is not set")
}

func TestInitRejectsARelativeLogDirectory(t *testing.T) {
	c := newClient(t)
	c.mustFail("core.init", map[string]any{"assetDir": t.TempDir(), "logDir": "logs"}, "absolute")
}

func TestVpnStartRejectsBadRequests(t *testing.T) {
	c := newClient(t)
	c.initWithLogs()
	c.mustFail("vpn.start", map[string]any{}, "configuration is required")
	c.mustFail("vpn.start", map[string]any{
		"config":  map[string]any{},
		"psiphon": map[string]any{},
		"tor":     map[string]any{},
	}, "only one exit")
	c.mustFail("vpn.start", map[string]any{"config": map[string]any{}, "bogus": 1}, "invalid params")

	state := decode[connection.Event](t, c.mustCall("vpn.state", nil))
	if state.State != connection.Disconnected {
		t.Fatalf("state after rejected requests = %+v", state)
	}
}

func TestVpnStateAndPollWhenIdle(t *testing.T) {
	c := newClient(t)
	c.initWithLogs()
	if state := decode[connection.Event](t, c.mustCall("vpn.state", nil)); state.State != connection.Disconnected {
		t.Fatalf("state = %+v", state)
	}
	raw := c.mustCall("vpn.poll", map[string]any{"timeoutMs": 20})
	if !strings.Contains(string(raw), `"events":[]`) {
		t.Fatalf("poll data = %s, want an empty array", raw)
	}
}

func TestVpnNetworkChangedWithNothingRunning(t *testing.T) {
	c := newClient(t)
	c.mustCall("vpn.networkChanged", nil) // before init, too
	c.initWithLogs()
	c.mustCall("vpn.networkChanged", nil)
	if state := decode[connection.Event](t, c.mustCall("vpn.state", nil)); state.State != connection.Disconnected {
		t.Fatalf("state = %+v", state)
	}
}

func TestVpnFailedStartReportsTheErrorAndCanBeRetried(t *testing.T) {
	c := newClient(t)
	c.initWithLogs()
	failing := map[string]any{"config": map[string]any{"inbounds": 5}, "tunFd": 1}

	c.mustCall("vpn.start", failing)
	events := c.eventsUntilDisconnected()
	last := events[len(events)-1]
	if last.State != connection.Disconnected || !strings.Contains(last.Error, "config") {
		t.Fatalf("last event = %+v", last)
	}
	if !hasState(events, connection.Connecting) || !hasState(events, connection.Disconnecting) {
		t.Fatalf("events = %+v", events)
	}
	if state := decode[connection.Event](t, c.mustCall("vpn.state", nil)); state.State != connection.Disconnected {
		t.Fatalf("state = %+v", state)
	}

	c.mustCall("vpn.start", failing) // accepted again
	c.eventsUntilDisconnected()
	c.mustCall("vpn.stop", nil)
}

func TestWithLogFile(t *testing.T) {
	type configured struct {
		Log      map[string]any `json:"log"`
		Inbounds []any          `json:"inbounds"`
	}
	const path = `C:\logs\xray.log`

	got, err := withLogFile(json.RawMessage(`{"log":{"loglevel":"warning","dnsLog":true},"inbounds":[]}`), path)
	if err != nil {
		t.Fatal(err)
	}
	config := decode[configured](t, got)
	if config.Log["loglevel"] != "warning" || config.Log["dnsLog"] != true ||
		config.Log["access"] != path || config.Log["error"] != path || config.Inbounds == nil {
		t.Fatalf("config = %s", got)
	}

	for _, input := range []string{`{}`, `{"log":null}`} {
		got, err := withLogFile(json.RawMessage(input), path)
		if err != nil {
			t.Fatalf("%s: %v", input, err)
		}
		if log := decode[configured](t, got).Log; log["access"] != path || log["error"] != path {
			t.Fatalf("%s -> %s", input, got)
		}
	}

	for _, input := range []string{`[]`, `null`, `5`, `{"log":5}`} {
		if got, err := withLogFile(json.RawMessage(input), path); err == nil {
			t.Fatalf("%s was accepted: %s", input, got)
		}
	}
}

func TestSlotExitEndsForAnUnknownSession(t *testing.T) {
	exit := &slotExit{slot: session.NewSlot(), id: 7}
	start := time.Now()
	events, ended := exit.Poll(2*time.Second, 10, nil)
	if !ended || events == nil || len(events) != 0 {
		t.Fatalf("events = %#v, ended = %v", events, ended)
	}
	if time.Since(start) > time.Second {
		t.Fatal("Poll waited for a session that does not exist")
	}
}
