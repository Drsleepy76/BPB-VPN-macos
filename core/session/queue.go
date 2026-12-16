package session

import (
	"sync"
	"time"
)

// The types of Event.
const (
	// EventLog is one line of the program's output (Line).
	EventLog = "log"
	// EventDetail is what the program is doing (Detail), "" for nothing.
	EventDetail = "detail"
	// EventStatus is the core's own status line (Message).
	EventStatus = "status"
	// EventReady means connected and serving.
	EventReady = "ready"
	// EventError is an error the program reported (Message).
	EventError = "error"
	// EventExited is the last event: Message says why, "" when Stop ended the program.
	EventExited = "exited"
)

// Event is one thing a controlled program did, as the app polls it.
type Event struct {
	Type    string `json:"type"`
	Line    string `json:"line,omitempty"`
	Detail  string `json:"detail,omitempty"`
	Message string `json:"message,omitempty"`
}

// maxQueued bounds the unread events; log lines are dropped first (oldest first).
const maxQueued = 4096

// Queue holds events until the app polls them.
type Queue struct {
	mu     sync.Mutex
	events []Event
	closed bool
	wake   chan struct{}
}

// NewQueue returns an empty queue.
func NewQueue() *Queue { return &Queue{wake: make(chan struct{}, 1)} }

func (q *Queue) notify() {
	select {
	case q.wake <- struct{}{}:
	default:
	}
}

// Push adds an event; after Close it does nothing.
func (q *Queue) Push(e Event) {
	q.mu.Lock()
	if q.closed {
		q.mu.Unlock()
		return
	}
	if len(q.events) >= maxQueued {
		q.makeRoom()
	}
	q.events = append(q.events, e)
	q.mu.Unlock()
	q.notify()
}

// makeRoom drops the oldest log line, or the oldest event if there is no log line.
func (q *Queue) makeRoom() {
	for i := range q.events {
		if q.events[i].Type == EventLog {
			q.events = append(q.events[:i], q.events[i+1:]...)
			return
		}
	}
	q.events = q.events[1:]
}

// Close ends the queue: what is queued can still be polled.
func (q *Queue) Close() {
	q.mu.Lock()
	q.closed = true
	q.mu.Unlock()
	q.notify()
}

// Poll returns up to limit events, waiting up to timeout for the first. ended is true once the
// queue is closed and empty, or if cancel is closed.
func (q *Queue) Poll(timeout time.Duration, limit int, cancel <-chan struct{}) (events []Event, ended bool) {
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		q.mu.Lock()
		if n := len(q.events); n > 0 {
			if n > limit {
				n = limit
			}
			events = append([]Event(nil), q.events[:n]...)
			q.events = append([]Event(nil), q.events[n:]...)
			ended = q.closed && len(q.events) == 0
			q.mu.Unlock()
			return events, ended
		}
		closed := q.closed
		q.mu.Unlock()
		if closed {
			return []Event{}, true
		}
		select {
		case <-q.wake:
		case <-timer.C:
			return []Event{}, false
		case <-cancel:
			return []Event{}, true
		}
	}
}
