// Package session is what the controlled cores (packages psiphon and tor) have in common: one
// run of a program with its events queued for the app to poll, and a slot that allows one run at
// a time.
package session

import (
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"time"

	"bpb/core/process"
)

const defaultGrace = 3 * time.Second

// StopMode says how a session's program is ended.
type StopMode struct {
	// CloseStdin ends it by closing its stdin (Psiphon exits when it closes) rather than by
	// asking it to terminate.
	CloseStdin bool
	// Before runs first, if set: for what ends the program more gently than the signal, such
	// as closing the control connection Tor was told to take ownership by.
	Before func()
	// Grace is how long the program has to end before it is killed; 3 seconds if zero.
	Grace time.Duration
}

// Session is one run of a controlled program.
type Session struct {
	ID   int
	Name string

	display  string
	events   *Queue
	proc     *process.Process
	stopMode StopMode
	done     chan struct{}
	stopping atomic.Bool
}

// NewSession returns a session that ends its program by closing its stdin. display is the name
// in messages ("Psiphon").
func NewSession(id int, name, display string) *Session {
	return &Session{
		ID:       id,
		Name:     name,
		display:  display,
		events:   NewQueue(),
		stopMode: StopMode{CloseStdin: true, Grace: defaultGrace},
		done:     make(chan struct{}),
	}
}

// SetStopMode changes how Stop ends the program. Call it before Watch.
func (s *Session) SetStopMode(mode StopMode) {
	if mode.Grace <= 0 {
		mode.Grace = defaultGrace
	}
	s.stopMode = mode
}

// StopBySignal makes Stop ask the program to terminate (it is killed after the grace on
// Windows, which has no such request) instead of closing its stdin, for a program that does not
// exit when its stdin closes, like Tor. Call it before Watch.
func (s *Session) StopBySignal() {
	mode := s.stopMode
	mode.CloseStdin = false
	s.stopMode = mode
}

// Push queues an event for the app.
func (s *Session) Push(e Event) { s.events.Push(e) }

// Running reports whether the program has not ended yet.
func (s *Session) Running() bool {
	select {
	case <-s.done:
		return false
	default:
		return true
	}
}

// Watch follows proc until it ends, then queues the exited event, whose message is why it
// ended (lastError, or its exit code) or "" if Stop ended it, and ends the queue.
func (s *Session) Watch(proc *process.Process, lastError func() string) {
	s.proc = proc
	go func() {
		<-proc.Done()
		message := ""
		if !s.stopping.Load() {
			message = lastError()
			if message == "" {
				message = fmt.Sprintf("%s stopped (code %d)", s.display, proc.ExitCode())
			}
		}
		s.Push(Event{Type: EventExited, Message: message})
		s.events.Close()
		close(s.done)
	}()
}

// Stop ends the program and waits for it, for a few seconds more than its grace at most.
func (s *Session) Stop() error {
	s.stopping.Store(true)
	if s.stopMode.Before != nil {
		s.stopMode.Before()
	}
	err := s.proc.Stop(s.stopMode.CloseStdin, s.stopMode.Grace)
	select {
	case <-s.done:
	case <-time.After(5 * time.Second):
	}
	return err
}

// Slot holds the current session of one controlled core, and the one before it, whose last
// events may still be unread.
type Slot struct {
	mu     sync.Mutex
	nextID int
	cur    *Session
	last   *Session

	cancel     chan struct{}
	cancelOnce sync.Once
}

// NewSlot returns an empty slot.
func NewSlot() *Slot { return &Slot{cancel: make(chan struct{})} }

// Start runs launch for a new session, unless one is running already.
func (sl *Slot) Start(name string, launch func(id int) (*Session, error)) (*Session, error) {
	sl.mu.Lock()
	defer sl.mu.Unlock()
	if sl.cur != nil && sl.cur.Running() {
		return nil, errors.New(name + " is already running")
	}
	sl.nextID++
	s, err := launch(sl.nextID)
	if err != nil {
		return nil, err
	}
	sl.last, sl.cur = sl.cur, s
	return s, nil
}

// Stop ends the current session, if running.
func (sl *Slot) Stop() error {
	sl.mu.Lock()
	s := sl.cur
	sl.mu.Unlock()
	if s == nil || !s.Running() {
		return nil
	}
	return s.Stop()
}

// State is the current session, if it is running.
func (sl *Slot) State() (name string, session int, running bool) {
	sl.mu.Lock()
	defer sl.mu.Unlock()
	if sl.cur == nil || !sl.cur.Running() {
		return "", 0, false
	}
	return sl.cur.Name, sl.cur.ID, true
}

// Poll waits up to timeout for events of the session: at most limit of them. ended is true once
// the session is over and read to its end, or if it is unknown.
func (sl *Slot) Poll(session int, timeout time.Duration, limit int) (events []Event, ended bool) {
	sl.mu.Lock()
	var s *Session
	switch {
	case sl.cur != nil && sl.cur.ID == session:
		s = sl.cur
	case sl.last != nil && sl.last.ID == session:
		s = sl.last
	}
	sl.mu.Unlock()
	if s == nil {
		return []Event{}, true
	}
	return s.events.Poll(timeout, limit, sl.cancel)
}

// Cancel ends every pending and later Poll, for when the core is closing.
func (sl *Slot) Cancel() { sl.cancelOnce.Do(func() { close(sl.cancel) }) }
