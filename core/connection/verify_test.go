package connection

import (
	"context"
	"errors"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"bpb/core/session"
)

// quick makes the waits between checks a millisecond or two.
func quick(steps Steps) Steps {
	steps.Backoff = func(int) time.Duration { return time.Millisecond }
	steps.RecheckDelay = 2 * time.Millisecond
	return steps
}

func TestDefaultBackoff(t *testing.T) {
	want := []time.Duration{2, 4, 8, 16, 30, 30, 30}
	for failures, seconds := range want {
		if got := defaultBackoff(failures); got != seconds*time.Second {
			t.Errorf("defaultBackoff(%d) = %v, want %v", failures, got, seconds*time.Second)
		}
	}
}

func TestVerificationRetriesUntilItPasses(t *testing.T) {
	var calls atomic.Int32
	var mu sync.Mutex
	var backoffs []int
	steps := quick(baseSteps(&recorder{}))
	steps.Verify = func(context.Context) error {
		if calls.Add(1) <= 2 {
			return errors.New("no internet")
		}
		return nil
	}
	steps.Backoff = func(failures int) time.Duration {
		mu.Lock()
		defer mu.Unlock()
		backoffs = append(backoffs, failures)
		return time.Millisecond
	}
	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	events := eventsUntil(t, m, Connected)
	stopWithin(t, m)

	if got := calls.Load(); got != 3 {
		t.Fatalf("checks = %d, want 3", got)
	}
	mu.Lock()
	got := slices.Clone(backoffs)
	mu.Unlock()
	if !slices.Equal(got, []int{0, 1}) {
		t.Fatalf("backoff was asked for failures %v, want [0 1]", got)
	}
	sawRetry := false
	for _, e := range events {
		if e.State == Connecting && e.Detail == detailRetrying {
			sawRetry = true
		}
	}
	if !sawRetry {
		t.Fatalf("no retry detail in %+v", events)
	}
}

func TestFailingVerificationNeverDisconnects(t *testing.T) {
	var calls atomic.Int32
	steps := quick(baseSteps(&recorder{}))
	steps.Verify = func(context.Context) error {
		calls.Add(1)
		return errors.New("no internet")
	}
	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "five checks", func() bool { return calls.Load() >= 5 })
	if state := m.State(); state.State != Connecting {
		t.Fatalf("state = %+v, want connecting", state)
	}

	stopWithin(t, m)
	events := eventsUntil(t, m, Disconnected)
	if slices.Contains(statesOf(events), Connected) {
		t.Fatalf("connected although no check passed: %+v", events)
	}
	if last := events[len(events)-1]; last.Error != "" {
		t.Fatalf("a failing check ended the connection with %q", last.Error)
	}
}

func TestNetworkChangedChecksAgain(t *testing.T) {
	var calls atomic.Int32
	steps := quick(baseSteps(&recorder{}))
	steps.Verify = func(context.Context) error {
		calls.Add(1)
		return nil
	}
	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	first := eventsUntil(t, m, Connected)
	connectedAt := first[len(first)-1].ConnectedAt

	m.NetworkChanged()
	events := eventsUntil(t, m, Connected)
	if !slices.Contains(statesOf(events), Connecting) {
		t.Fatalf("no connecting event while checking again: %+v", events)
	}
	if last := events[len(events)-1]; last.ConnectedAt != connectedAt || last.Detail != "" {
		t.Fatalf("last = %+v, want the same ConnectedAt %d and no detail", last, connectedAt)
	}
	if got := calls.Load(); got != 2 {
		t.Fatalf("checks = %d, want 2", got)
	}
	stopWithin(t, m)
}

func TestNetworkChangedWithNothingToCheckDoesNothing(t *testing.T) {
	New().NetworkChanged() // nothing runs

	t.Run("no Verify", func(t *testing.T) {
		steps := baseSteps(&recorder{})
		steps.Verify = nil
		m := New()
		if err := m.Start(steps); err != nil {
			t.Fatal(err)
		}
		eventsUntil(t, m, Connected)
		m.NetworkChanged()
		if events, _ := m.Poll(30*time.Millisecond, 10, nil); len(events) != 0 {
			t.Fatalf("events = %+v", events)
		}
		stopWithin(t, m)
	})

	t.Run("before the check", func(t *testing.T) {
		var calls atomic.Int32
		started := make(chan struct{})
		steps := quick(baseSteps(&recorder{}))
		steps.StartXray = func(ctx context.Context) error {
			close(started)
			<-ctx.Done()
			return ctx.Err()
		}
		steps.Verify = func(context.Context) error {
			calls.Add(1)
			return nil
		}
		m := New()
		if err := m.Start(steps); err != nil {
			t.Fatal(err)
		}
		<-started
		m.NetworkChanged()
		stopWithin(t, m)
		if got := calls.Load(); got != 0 {
			t.Fatalf("checks = %d, want none", got)
		}
	})
}

func TestStaleCheckIsDiscardedAfterNetworkChanged(t *testing.T) {
	var calls atomic.Int32
	var firstCancelled atomic.Bool
	firstStarted := make(chan struct{})
	steps := quick(baseSteps(&recorder{}))
	steps.Verify = func(ctx context.Context) error {
		if calls.Add(1) == 1 {
			close(firstStarted)
			<-ctx.Done()
			firstCancelled.Store(true)
			return ctx.Err()
		}
		return nil
	}
	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	select {
	case <-firstStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("the first check did not start")
	}

	m.NetworkChanged()
	events := eventsUntil(t, m, Connected)
	for _, e := range events {
		if e.Detail == detailRetrying {
			t.Fatalf("the stale check counted as a failure: %+v", events)
		}
	}
	waitFor(t, "the stale check to be cancelled", firstCancelled.Load)
	if got := calls.Load(); got != 2 {
		t.Fatalf("checks = %d, want 2", got)
	}
	stopWithin(t, m)
}

func TestExitDetailsAreHeldBackUntilTheCheckPassed(t *testing.T) {
	rec := &recorder{}
	exit := newFakeExit(rec)
	exit.send(session.Event{Type: session.EventReady})
	started := make(chan struct{})
	release := make(chan struct{})
	steps := quick(exitSteps(rec, exit))
	steps.Verify = func(ctx context.Context) error {
		close(started)
		select {
		case <-release:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	select {
	case <-started:
	case <-time.After(2 * time.Second):
		t.Fatal("the check did not start")
	}

	exit.send(session.Event{Type: session.EventDetail, Detail: "held"})
	time.Sleep(50 * time.Millisecond) // the flow reads it
	if detail := m.State().Detail; detail == "held" {
		t.Fatal("the exit's detail replaced the check's detail")
	}

	close(release)
	eventsUntil(t, m, Connected)
	exit.send(session.Event{Type: session.EventDetail, Detail: "shown"})
	waitFor(t, "the exit's detail after the check passed", func() bool { return m.State().Detail == "shown" })
	stopWithin(t, m)
}
