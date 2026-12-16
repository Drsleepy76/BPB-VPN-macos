package connection

import (
	"context"
	"errors"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"bpb/core/session"
)

// recorder keeps the calls the steps get, in order.
type recorder struct {
	mu    sync.Mutex
	calls []string
}

func (r *recorder) add(call string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.calls = append(r.calls, call)
}

func (r *recorder) list() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return slices.Clone(r.calls)
}

// fakeExit is a controlled core whose events the test scripts. Stop ends it like a real one: with
// an exited event without a message, and the queue closed.
type fakeExit struct {
	events chan session.Event
	rec    *recorder
	once   sync.Once
}

func newFakeExit(rec *recorder) *fakeExit {
	return &fakeExit{events: make(chan session.Event, 64), rec: rec}
}

func (x *fakeExit) send(events ...session.Event) {
	for _, e := range events {
		x.events <- e
	}
}

func (x *fakeExit) Poll(timeout time.Duration, limit int, cancel <-chan struct{}) ([]session.Event, bool) {
	select {
	case e, ok := <-x.events:
		if !ok {
			return []session.Event{}, true
		}
		batch := []session.Event{e}
		for len(batch) < limit {
			select {
			case e, ok := <-x.events:
				if !ok {
					return batch, true
				}
				batch = append(batch, e)
			default:
				return batch, false
			}
		}
		return batch, false
	case <-time.After(timeout):
		return []session.Event{}, false
	case <-cancel:
		return []session.Event{}, false
	}
}

func (x *fakeExit) Stop() error {
	x.rec.add("exit stop")
	x.once.Do(func() {
		x.events <- session.Event{Type: session.EventExited}
		close(x.events)
	})
	return nil
}

func exitSteps(rec *recorder, exit *fakeExit) Steps {
	steps := baseSteps(rec)
	steps.StartExit = func(context.Context) (Exit, error) {
		rec.add("exit start")
		return exit, nil
	}
	return steps
}

func baseSteps(rec *recorder) Steps {
	return Steps{
		Display:   "Psiphon",
		StartSSH:  func(context.Context) error { rec.add("ssh start"); return nil },
		StopSSH:   func() { rec.add("ssh stop") },
		StartXray: func(context.Context) error { rec.add("xray start"); return nil },
		StopXray:  func() error { rec.add("xray stop"); return nil },
		Verify:    func(context.Context) error { rec.add("verify"); return nil },
		LogLines:  func(lines []string) { rec.add("log:" + strings.Join(lines, ",")) },
		Status:    func(message string) { rec.add("status:" + message) },
	}
}

// eventsUntil polls the manager until an event with state arrives, and returns everything seen.
func eventsUntil(t *testing.T, m *Manager, state State) []Event {
	t.Helper()
	var seen []Event
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		events, _ := m.Poll(50*time.Millisecond, 16, nil)
		seen = append(seen, events...)
		for _, e := range events {
			if e.State == state {
				return seen
			}
		}
	}
	t.Fatalf("no %s event; saw %+v", state, seen)
	return nil
}

func statesOf(events []Event) []State {
	states := make([]State, len(events))
	for i, e := range events {
		states[i] = e.State
	}
	return states
}

// distinct drops repeated neighbours: checking the connection adds connecting events that only
// carry a detail.
func distinct(states []State) []State {
	return slices.Compact(slices.Clone(states))
}

func waitFor(t *testing.T, what string, condition func() bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if condition() {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

// stopWithin fails the test if Stop takes longer than a moment.
func stopWithin(t *testing.T, m *Manager) {
	t.Helper()
	stopped := make(chan struct{})
	go func() {
		m.Stop()
		close(stopped)
	}()
	select {
	case <-stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("Stop did not return")
	}
}

func TestConnectsAndDisconnects(t *testing.T) {
	rec := &recorder{}
	m := New()
	if err := m.Start(baseSteps(rec)); err != nil {
		t.Fatal(err)
	}
	events := eventsUntil(t, m, Connected)
	if got := distinct(statesOf(events)); !slices.Equal(got, []State{Connecting, Connected}) {
		t.Fatalf("states = %v", got)
	}
	if events[1].ConnectedAt == 0 {
		t.Fatal("connected without a time")
	}

	stopWithin(t, m)
	events = eventsUntil(t, m, Disconnected)
	if got := statesOf(events); !slices.Equal(got, []State{Disconnecting, Disconnected}) {
		t.Fatalf("states = %v", got)
	}
	if events[1].Error != "" {
		t.Fatalf("error = %q", events[1].Error)
	}
	want := []string{"ssh start", "xray start", "verify", "xray stop", "ssh stop"}
	if got := rec.list(); !slices.Equal(got, want) {
		t.Fatalf("calls = %v", got)
	}
}

func TestExitDetailAndLogLinesComeThrough(t *testing.T) {
	rec := &recorder{}
	exit := newFakeExit(rec)
	exit.send(
		session.Event{Type: session.EventLog, Line: "a"},
		session.Event{Type: session.EventDetail, Detail: "Finding a server"},
		session.Event{Type: session.EventLog, Line: "b"},
		session.Event{Type: session.EventReady},
	)
	steps := exitSteps(rec, exit)
	steps.Verify = nil // a check would replace the exit's detail at once
	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	events := eventsUntil(t, m, Connected)
	sawDetail := false
	for _, e := range events {
		if e.State == Connecting && e.Detail == "Finding a server" {
			sawDetail = true
		}
	}
	if !sawDetail {
		t.Fatalf("events = %+v", events)
	}

	stopWithin(t, m)
	want := []string{
		"ssh start", "xray start", "exit start", "log:a,b", "status:connected",
		"exit stop", "xray stop", "ssh stop",
	}
	if got := rec.list(); !slices.Equal(got, want) {
		t.Fatalf("calls = %v", got)
	}
}

func TestLogLinesAndStatusKeepTheirOrder(t *testing.T) {
	rec := &recorder{}
	exit := newFakeExit(rec)
	exit.send(
		session.Event{Type: session.EventLog, Line: "a"},
		session.Event{Type: session.EventLog, Line: "b"},
		session.Event{Type: session.EventStatus, Message: "reconnecting"},
		session.Event{Type: session.EventLog, Line: "c"},
		session.Event{Type: session.EventReady},
	)
	m := New()
	if err := m.Start(exitSteps(rec, exit)); err != nil {
		t.Fatal(err)
	}
	eventsUntil(t, m, Connected)
	stopWithin(t, m)

	want := []string{
		"ssh start", "xray start", "exit start",
		"log:a,b", "status:reconnecting", "log:c", "status:connected", "verify",
	}
	if got := rec.list(); len(got) < len(want) || !slices.Equal(got[:len(want)], want) {
		t.Fatalf("calls = %v", got)
	}
}

func TestExitEndingBeforeReadyFailsTheConnection(t *testing.T) {
	rec := &recorder{}
	exit := newFakeExit(rec)
	exit.send(session.Event{Type: session.EventExited, Message: "Psiphon stopped (code 1)"})
	m := New()
	if err := m.Start(exitSteps(rec, exit)); err != nil {
		t.Fatal(err)
	}
	events := eventsUntil(t, m, Disconnected)
	last := events[len(events)-1]
	if last.Error != "Psiphon stopped (code 1)" {
		t.Fatalf("last = %+v", last)
	}
	want := []string{"ssh start", "xray start", "exit start", "exit stop", "xray stop", "ssh stop"}
	if got := rec.list(); !slices.Equal(got, want) {
		t.Fatalf("calls = %v", got)
	}
	if err := m.Start(baseSteps(&recorder{})); err != nil {
		t.Fatalf("a new connection after a failed one: %v", err)
	}
	stopWithin(t, m)
}

func TestExitErrorBeforeReadyIsFatal(t *testing.T) {
	rec := &recorder{}
	exit := newFakeExit(rec)
	exit.send(session.Event{Type: session.EventError, Message: "bad bridge"})
	m := New()
	if err := m.Start(exitSteps(rec, exit)); err != nil {
		t.Fatal(err)
	}
	events := eventsUntil(t, m, Disconnected)
	if last := events[len(events)-1]; last.Error != "bad bridge" {
		t.Fatalf("last = %+v", last)
	}
	if !slices.Contains(rec.list(), "status:bad bridge") {
		t.Fatalf("calls = %v", rec.list())
	}
}

func TestExitEndingWhileConnectedDisconnects(t *testing.T) {
	rec := &recorder{}
	exit := newFakeExit(rec)
	exit.send(session.Event{Type: session.EventReady})
	m := New()
	if err := m.Start(exitSteps(rec, exit)); err != nil {
		t.Fatal(err)
	}
	eventsUntil(t, m, Connected)

	exit.send(session.Event{Type: session.EventExited, Message: "Tor stopped (code 1)"})
	events := eventsUntil(t, m, Disconnected)
	if last := events[len(events)-1]; last.Error != "Tor stopped (code 1)" {
		t.Fatalf("last = %+v", last)
	}
	calls := rec.list()
	if tail := calls[len(calls)-3:]; !slices.Equal(tail, []string{"exit stop", "xray stop", "ssh stop"}) {
		t.Fatalf("calls = %v", calls)
	}
}

func TestStopDuringXrayStart(t *testing.T) {
	rec := &recorder{}
	steps := baseSteps(rec)
	started := make(chan struct{})
	steps.StartXray = func(ctx context.Context) error {
		rec.add("xray start")
		close(started)
		<-ctx.Done()
		return ctx.Err()
	}
	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	<-started

	stopWithin(t, m)
	events := eventsUntil(t, m, Disconnected)
	if got := statesOf(events); !slices.Equal(got, []State{Connecting, Disconnecting, Disconnected}) {
		t.Fatalf("states = %v", got)
	}
	if events[2].Error != "" {
		t.Fatalf("a stop is no failure: %q", events[2].Error)
	}
	want := []string{"ssh start", "xray start", "xray stop", "ssh stop"}
	if got := rec.list(); !slices.Equal(got, want) {
		t.Fatalf("calls = %v", got)
	}
}

func TestStopWhileWaitingForTheExit(t *testing.T) {
	rec := &recorder{}
	exit := newFakeExit(rec) // never gets ready
	m := New()
	if err := m.Start(exitSteps(rec, exit)); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "the exit to start", func() bool { return slices.Contains(rec.list(), "exit start") })

	stopWithin(t, m)
	calls := rec.list()
	if slices.Contains(calls, "verify") {
		t.Fatalf("verified a connection that was stopped: %v", calls)
	}
	if tail := calls[len(calls)-3:]; !slices.Equal(tail, []string{"exit stop", "xray stop", "ssh stop"}) {
		t.Fatalf("calls = %v", calls)
	}
	events := eventsUntil(t, m, Disconnected)
	if last := events[len(events)-1]; last.Error != "" {
		t.Fatalf("a stop is no failure: %q", last.Error)
	}
}

func TestXrayFailureStopsWhatStarted(t *testing.T) {
	rec := &recorder{}
	steps := baseSteps(rec)
	steps.StartXray = func(context.Context) error { rec.add("xray start"); return errors.New("bad config") }
	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	events := eventsUntil(t, m, Disconnected)
	if last := events[len(events)-1]; last.Error != "bad config" {
		t.Fatalf("last = %+v", last)
	}
	want := []string{"ssh start", "xray start", "xray stop", "ssh stop"}
	if got := rec.list(); !slices.Equal(got, want) {
		t.Fatalf("calls = %v", got)
	}
}

func TestOnlyOneConnectionAtATime(t *testing.T) {
	m := New()
	if err := m.Start(baseSteps(&recorder{})); err != nil {
		t.Fatal(err)
	}
	if err := m.Start(baseSteps(&recorder{})); err == nil {
		t.Fatal("a second Start succeeded")
	}
	stopWithin(t, m)
	if err := m.Start(baseSteps(&recorder{})); err != nil {
		t.Fatalf("Start after Stop: %v", err)
	}
	eventsUntil(t, m, Connected)
	stopWithin(t, m)
}

func TestStopWithNothingRunningDoesNothing(t *testing.T) {
	m := New()
	stopWithin(t, m)
	if events, _ := m.Poll(10*time.Millisecond, 10, nil); len(events) != 0 {
		t.Fatalf("events = %+v", events)
	}
}

func TestStateIsTheLatestEvent(t *testing.T) {
	m := New()
	if state := m.State(); state.State != Disconnected {
		t.Fatalf("initial state = %+v", state)
	}
	if err := m.Start(baseSteps(&recorder{})); err != nil {
		t.Fatal(err)
	}
	eventsUntil(t, m, Connected)
	if state := m.State(); state.State != Connected || state.ConnectedAt == 0 {
		t.Fatalf("state = %+v", state)
	}
	stopWithin(t, m)
	if state := m.State(); state.State != Disconnected {
		t.Fatalf("state after Stop = %+v", state)
	}
}
