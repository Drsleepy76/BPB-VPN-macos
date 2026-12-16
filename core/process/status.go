package process

import (
	"sync"
	"time"
)

// Phases of a controlled program.
const (
	PhaseStopped      = "stopped"      // not running (never started, or stopped on request)
	PhaseStarting     = "starting"     // running, not connected yet
	PhaseReady        = "ready"        // connected
	PhaseReconnecting = "reconnecting" // was connected, lost its connection, still running
	PhaseFailed       = "failed"       // ended by itself, or could not start: Error says why
)

// Status is what a controller reports. Seq grows with every change, so a client that polls
// with the last Seq it saw (see Tracker.Wait) never misses one.
type Status struct {
	Phase    string `json:"phase"`
	Progress int    `json:"progress,omitempty"` // Tor's bootstrap, 0-100
	Detail   string `json:"detail,omitempty"`   // what it is doing, for the home page ("Tor · Bootstrapped 45%")
	Error    string `json:"error,omitempty"`
	Seq      uint64 `json:"seq"`
}

// Running reports whether the program is running (starting, ready or reconnecting).
func (s Status) Running() bool {
	return s.Phase == PhaseStarting || s.Phase == PhaseReady || s.Phase == PhaseReconnecting
}

// Tracker holds a Status and lets clients wait for it to change. The zero value is stopped.
type Tracker struct {
	mu      sync.Mutex
	status  Status
	changed chan struct{}
}

// Get is the current status.
func (t *Tracker) Get() Status {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.withPhase()
}

func (t *Tracker) withPhase() Status {
	s := t.status
	if s.Phase == "" {
		s.Phase = PhaseStopped
	}
	return s
}

// Update changes the status with change, which sees the current one. Nothing is published, and
// Seq stays, if change leaves it as it was.
func (t *Tracker) Update(change func(*Status)) {
	t.mu.Lock()
	defer t.mu.Unlock()
	next := t.withPhase()
	change(&next)
	next.Seq = t.status.Seq
	if next == t.withPhase() {
		return
	}
	next.Seq++
	t.status = next
	if t.changed != nil {
		close(t.changed)
		t.changed = nil
	}
}

// Wait returns the status once its Seq is not since, or after timeout (or when cancel is
// closed) with whatever it is then.
func (t *Tracker) Wait(since uint64, timeout time.Duration, cancel <-chan struct{}) Status {
	deadline := time.NewTimer(timeout)
	defer deadline.Stop()
	for {
		t.mu.Lock()
		current := t.withPhase()
		if current.Seq != since {
			t.mu.Unlock()
			return current
		}
		if t.changed == nil {
			t.changed = make(chan struct{})
		}
		changed := t.changed
		t.mu.Unlock()
		select {
		case <-changed:
		case <-deadline.C:
			return t.Get()
		case <-cancel:
			return t.Get()
		}
	}
}
