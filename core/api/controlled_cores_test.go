package api

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestControlledCoresRejectBadStarts(t *testing.T) {
	c := newClient(t)
	dir := t.TempDir()
	binary := filepath.Join(dir, "program")
	if err := os.WriteFile(binary, []byte("x"), 0o700); err != nil {
		t.Fatal(err)
	}
	psiphon := func(change map[string]any) map[string]any {
		params := map[string]any{"binary": binary, "dataDir": dir, "config": map[string]any{}}
		for key, value := range change {
			if value == nil {
				delete(params, key)
			} else {
				params[key] = value
			}
		}
		return params
	}
	tor := func(change map[string]any) map[string]any {
		params := map[string]any{
			"binary": binary, "dataDir": dir, "torrc": "SocksPort 0\n", "controlPort": 10831,
			"cookiePath": filepath.Join(dir, "control_auth_cookie"),
		}
		for key, value := range change {
			if value == nil {
				delete(params, key)
			} else {
				params[key] = value
			}
		}
		return params
	}
	cases := []struct {
		method string
		params map[string]any
		want   string
	}{
		{"psiphon.start", map[string]any{}, "absolute path"},
		{"psiphon.start", psiphon(map[string]any{"binary": "libpsiphon.so"}), "Psiphon binary must be an absolute path"},
		{"psiphon.start", psiphon(map[string]any{"binary": filepath.Join(dir, "missing")}), "Psiphon binary"},
		{"psiphon.start", psiphon(map[string]any{"dataDir": "psiphon"}), "data directory must be an absolute path"},
		{"psiphon.start", psiphon(map[string]any{"config": nil}), "configuration is required"},
		{"psiphon.start", psiphon(map[string]any{"config": []any{}}), "must be a JSON object"},
		// the app's name for the core only picks the method; the core rejects what it does not know
		{"psiphon.start", psiphon(map[string]any{"name": "psiphon"}), "unknown field"},
		{"tor.start", map[string]any{}, "absolute path"},
		{"tor.start", tor(map[string]any{"binary": "libtor.so"}), "Tor binary must be an absolute path"},
		{"tor.start", tor(map[string]any{"torrc": ""}), "configuration is required"},
		{"tor.start", tor(map[string]any{"controlPort": 0}), "control port is required"},
		{"tor.start", tor(map[string]any{"cookiePath": "control_auth_cookie"}), "cookie path must be an absolute path"},
		{"tor.start", tor(map[string]any{"workingDir": "tor"}), "working directory must be an absolute path"},
		{"tor.start", tor(map[string]any{"name": "tor"}), "unknown field"},
	}
	for _, tc := range cases {
		result := c.call(tc.method, tc.params)
		if result.Success || !strings.Contains(result.Error, tc.want) {
			t.Errorf("%s %v: %+v, want an error with %q", tc.method, tc.params, result, tc.want)
		}
	}
	for _, method := range []string{"psiphon.state", "tor.state"} {
		if state := decode[sessionState](t, c.mustCall(method, nil)); state.Running {
			t.Errorf("%s: running after rejected starts", method)
		}
	}
}

func TestControlledCoresWhenIdle(t *testing.T) {
	c := newClient(t)
	for _, name := range []string{"psiphon", "tor"} {
		if state := decode[sessionState](t, c.mustCall(name+".state", nil)); state.Running || state.Session != 0 {
			t.Errorf("%s.state: %+v", name, state)
		}
		if stopped := decode[running](t, c.mustCall(name+".stop", nil)); stopped.Running {
			t.Errorf("%s.stop: %+v", name, stopped)
		}
		polled := decode[struct {
			Events []json.RawMessage `json:"events"`
			Ended  bool              `json:"ended"`
		}](t, c.mustCall(name+".poll", map[string]any{"session": 7, "timeoutMs": 0}))
		if polled.Events == nil || len(polled.Events) != 0 || !polled.Ended {
			t.Errorf("%s.poll of an unknown session: %+v", name, polled)
		}
	}
}

func TestControlledCoresPollRejectsUnknownFields(t *testing.T) {
	c := newClient(t)
	for _, name := range []string{"psiphon", "tor"} {
		if result := c.call(name+".poll", map[string]any{"session": 1, "timeout": 5}); result.Success {
			t.Errorf("%s.poll accepted an unknown field", name)
		}
	}
}
