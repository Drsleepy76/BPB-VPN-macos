// Package connection is the connection flow the app drives: SSH, Xray and an exit (Psiphon or
// Tor) started in order, verified, watched and torn down in reverse, with every stage
// cancellable. The app polls its state changes as events.
package connection

import (
	"sync"
	"time"
)

// State is what the app shows.
type State string

const (
	// Connecting means the connection is being established.
	Connecting State = "connecting"
	// Connected means the connection is up and running.
	Connected State = "connected"
	// Disconnecting means the connection is being torn down.
	Disconnecting State = "disconnecting"
	// Disconnected means the connection is down.
	Disconnected State = "disconnected"
)

// Event is one change of the connection, as the app polls it.
type Event struct {
	State       State  `json:"state"`
	Error       string `json:"error,omitempty"`       // why it disconnected, "" for a normal end
	Detail      string `json:"detail,omitempty"`      // what the exit (Psiphon/Tor) is doing, "" for nothing
	ConnectedAt int64  `json:"connectedAt,omitempty"` // Unix milliseconds, set while connected
}

const (
	maxQueued    = 256
	defaultBatch = 64
)

// Queue holds events until the app polls them.
type Queue struct {
	mu     sync.Mutex
	events []Event
	wake   chan struct{}
}

// NewQueue returns an empty queue.
func NewQueue() *Queue {
	return &Queue{wake: make(chan struct{}, 1)}
}

func (q *Queue) notify() {
	select {
	case q.wake <- struct{}{}:
	default:
	}
}

// Push adds an event. If the newest unread event has the same State, Error and ConnectedAt and
// only its Detail differs, e replaces it instead. At most 256 events are kept: when the queue is
// full the oldest is dropped.
func (q *Queue) Push(e Event) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if n := len(q.events); n > 0 {
		last := q.events[n-1]
		if last.State == e.State && last.Error == e.Error && last.ConnectedAt == e.ConnectedAt {
			q.events[n-1] = e
			q.notify()
			return
		}
	}
	if len(q.events) >= maxQueued {
		q.events = q.events[1:]
	}
	q.events = append(q.events, e)
	q.notify()
}

// Poll returns up to limit events (limit <= 0 means 64), waiting up to timeout for the first one.
// cancelled is true when cancel was closed first (events is then empty and non-nil); on a timeout
// events is empty and non-nil and cancelled is false. cancel may be nil.
func (q *Queue) Poll(timeout time.Duration, limit int, cancel <-chan struct{}) (events []Event, cancelled bool) {
	if limit <= 0 {
		limit = defaultBatch
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		q.mu.Lock()
		if n := min(len(q.events), limit); n > 0 {
			events = append([]Event(nil), q.events[:n]...)
			q.events = append([]Event(nil), q.events[n:]...)
			if len(q.events) > 0 {
				q.notify() // another poller must not be left waiting
			}
			q.mu.Unlock()
			return events, false
		}
		q.mu.Unlock()

		select {
		case <-q.wake:
		case <-timer.C:
			return []Event{}, false
		case <-cancel:
			return []Event{}, true
		}
	}
}
