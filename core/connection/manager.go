package connection

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"bpb/core/session"
)

const (
	pollWait  = time.Second
	pollBatch = 256
)

// Exit is a controlled core (Psiphon or Tor) as the flow sees it.
type Exit interface {
	// Poll waits up to timeout for the exit's next events, at most limit of them, and returns
	// early when cancel is closed. ended is true once the exit is over and its events are read.
	Poll(timeout time.Duration, limit int, cancel <-chan struct{}) (events []session.Event, ended bool)
	// Stop ends the exit and waits for it.
	Stop() error
}

// Steps are what a connection does, in this order: SSH, Xray, the exit, a verification. A nil
// step is skipped. Each Start step gets a context that ends when the connection is stopped or
// has failed, and must return soon after.
type Steps struct {
	// Display names the exit in messages ("Psiphon").
	Display string

	StartSSH  func(ctx context.Context) error
	StopSSH   func()
	StartXray func(ctx context.Context) error
	StopXray  func() error
	StartExit func(ctx context.Context) (Exit, error)
	Verify    func(ctx context.Context) error

	// LogLines gets what the exit prints, in order, in batches.
	LogLines func(lines []string)
	// Status gets the exit's own status and error messages, in order with the log lines.
	Status func(message string)
	// Failed is called once, before the teardown, when the connection ended with a failure (not
	// for a stop).
	Failed func(err error)
	// Timing is called once at the end of the teardown, before the last event, with a line that
	// tells how long it took in all and per stage, e.g. "Stopped in 1.2s (exit 300ms, xray 850ms,
	// ssh 0ms)". Only the stages that were started are named.
	Timing func(summary string)

	// Verify above is ONE check of the connection. When it is set, it runs once Xray (and the exit)
	// is up, again after every failure, and again when the network changes; a failure never ends
	// the connection, and the state stays connecting while the check has not passed. Backoff is
	// how long to wait after the failures-th failed check (nil: 2, 4, 8, 16, then 30 seconds);
	// RecheckDelay is the wait before checking again after NetworkChanged (0: 500 ms).
	Backoff      func(failures int) time.Duration
	RecheckDelay time.Duration
}

// Manager runs one connection at a time and keeps the events the app polls.
type Manager struct {
	mu    sync.Mutex
	queue *Queue
	last  Event
	flow  *flow
}

// New returns a manager with no connection: its state is disconnected.
func New() *Manager {
	return &Manager{queue: NewQueue(), last: Event{State: Disconnected}}
}

// push records e as the latest state and queues it.
func (m *Manager) push(e Event) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.last = e
	m.queue.Push(e)
}

// State is the latest event.
func (m *Manager) State() Event {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.last
}

// Poll returns the next events, see Queue.Poll.
func (m *Manager) Poll(timeout time.Duration, limit int, cancel <-chan struct{}) ([]Event, bool) {
	return m.queue.Poll(timeout, limit, cancel)
}

// Start begins a connection and returns at once: its progress comes as events. It fails if a
// connection is running, being established or being torn down.
func (m *Manager) Start(steps Steps) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.flow != nil {
		return errors.New("a connection is already running")
	}
	ctx, cancel := context.WithCancel(context.Background())
	f := &flow{m: m, steps: steps, ctx: ctx, cancel: cancel, done: make(chan struct{}), state: Connecting}
	m.flow = f
	go f.run()
	return nil
}

// Stop ends the connection, whatever stage it is in, and returns when everything is torn down.
// The disconnecting event is queued before it waits. It does nothing when there is none.
func (m *Manager) Stop() {
	m.mu.Lock()
	f := m.flow
	m.mu.Unlock()
	if f == nil {
		return
	}
	f.requestStop()
	<-f.done
}

// NetworkChanged tells the connection that the network under it changed: it checks again. It
// does nothing when no connection runs, has no Verify, or has not reached the check yet.
func (m *Manager) NetworkChanged() {
	m.mu.Lock()
	f := m.flow
	m.mu.Unlock()
	if f != nil {
		f.networkChanged()
	}
}

// finish queues the last event of f and frees the manager for the next connection.
func (m *Manager) finish(f *flow, e Event) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.last = e
	m.queue.Push(e)
	if m.flow == f {
		m.flow = nil
	}
}

// flow is one connection.
type flow struct {
	m      *Manager
	steps  Steps
	ctx    context.Context
	cancel context.CancelFunc
	done   chan struct{}

	// Only the run goroutine touches these.
	sshStarted  bool
	xrayStarted bool

	mu            sync.Mutex
	disconnecting bool
	failure       error
	state         State
	connectedAt   int64
	verifying     bool // the check has not passed: the exit's details are held back
	verifier      *verifier
	verifyDone    chan struct{} // closed when the verifier has ended
}

func (f *flow) display() string {
	if f.steps.Display != "" {
		return f.steps.Display
	}
	return "the exit"
}

// emit queues a state, unless the connection is already coming down.
func (f *flow) emit(state State, detail string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.disconnecting {
		return
	}
	f.state = state
	f.m.push(f.event(detail))
}

// setDetail queues what the exit is doing, in the current state.
func (f *flow) setDetail(detail string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.disconnecting || f.verifying {
		return
	}
	f.m.push(f.event(detail))
}

// event is the current state with detail. The caller holds f.mu.
func (f *flow) event(detail string) Event {
	e := Event{State: f.state, Detail: detail}
	if f.state == Connected {
		e.ConnectedAt = f.connectedAt
	}
	return e
}

// markConnected queues connected. The time of the first one is kept for later ones.
func (f *flow) markConnected() {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.disconnecting {
		return
	}
	f.verifying = false
	if f.connectedAt == 0 {
		f.connectedAt = time.Now().UnixMilli()
	}
	f.state = Connected
	f.m.push(f.event(""))
}

// beginDisconnect queues the disconnecting event, once, and keeps later states from being queued.
func (f *flow) beginDisconnect() {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.disconnecting {
		return
	}
	f.disconnecting = true
	f.m.push(Event{State: Disconnecting})
}

// requestStop is what Stop does at once, before anything is torn down.
func (f *flow) requestStop() {
	f.beginDisconnect()
	f.cancel()
}

// fail ends the connection with err, unless it is already ending: the first failure counts, and
// what a stop causes is no failure.
func (f *flow) fail(err error) {
	f.mu.Lock()
	if f.failure != nil || f.disconnecting || f.ctx.Err() != nil {
		f.mu.Unlock()
		return
	}
	f.failure = err
	f.mu.Unlock()
	f.cancel()
}

func (f *flow) status(message string) {
	if f.steps.Status != nil {
		f.steps.Status(message)
	}
}

func (f *flow) run() {
	defer close(f.done)
	exit := f.connect()
	f.teardown(exit)
}

// connect starts every stage, then watches the exit until the connection ends. It returns the
// exit it started, if any.
func (f *flow) connect() (exit Exit) {
	defer func() {
		if r := recover(); r != nil {
			f.fail(fmt.Errorf("internal error: %v", r))
		}
	}()
	s := f.steps
	f.emit(Connecting, "")

	if s.StartSSH != nil {
		f.sshStarted = true
		if err := s.StartSSH(f.ctx); err != nil {
			f.fail(err)
			return nil
		}
	}
	if f.ctx.Err() != nil {
		return nil
	}
	if s.StartXray != nil {
		f.xrayStarted = true
		if err := s.StartXray(f.ctx); err != nil {
			f.fail(err)
			return nil
		}
	}
	if f.ctx.Err() != nil {
		return nil
	}
	if s.StartExit != nil {
		started, err := s.StartExit(f.ctx)
		if err != nil {
			f.fail(err)
			return nil
		}
		exit = started
		if exit != nil && !f.waitForExit(exit) {
			return exit
		}
	}
	if f.ctx.Err() != nil {
		return exit
	}
	if s.Verify == nil {
		f.markConnected()
	} else {
		f.startVerifier()
	}
	f.watch(exit)
	return exit
}

// waitForExit follows the exit until it is ready. It reports false if the connection ended
// instead: the exit failed or stopped, or the connection was stopped.
func (f *flow) waitForExit(exit Exit) bool {
	ready := false
	for !ready {
		events, ended := exit.Poll(pollWait, pollBatch, f.ctx.Done())
		var err error
		ready, err = f.applyExit(events, ready)
		if err != nil {
			f.fail(err)
			return false
		}
		if f.ctx.Err() != nil {
			return false
		}
		if ended && !ready {
			f.fail(fmt.Errorf("%s stopped", f.display()))
			return false
		}
	}
	return true
}

// watch follows the exit while connected, until the connection ends. With no exit it just waits.
func (f *flow) watch(exit Exit) {
	if exit == nil {
		<-f.ctx.Done()
		return
	}
	for f.ctx.Err() == nil {
		events, ended := exit.Poll(pollWait, pollBatch, f.ctx.Done())
		if _, err := f.applyExit(events, true); err != nil {
			f.fail(err)
			return
		}
		if ended {
			f.fail(fmt.Errorf("%s stopped", f.display()))
			return
		}
	}
}

// applyExit handles one batch of the exit's events in order. It returns whether the exit is ready
// now, and the error that ends the connection, if the batch has one: the exit exited with a
// reason, or reported an error before it was ready.
func (f *flow) applyExit(events []session.Event, ready bool) (bool, error) {
	var lines []string
	flush := func() {
		if len(lines) > 0 && f.steps.LogLines != nil {
			f.steps.LogLines(lines)
		}
		lines = nil
	}
	defer flush()
	for _, e := range events {
		switch e.Type {
		case session.EventLog:
			lines = append(lines, e.Line)
		case session.EventDetail:
			f.setDetail(e.Detail)
		case session.EventStatus:
			flush()
			f.status(e.Message)
		case session.EventError:
			flush()
			f.status(e.Message)
			if !ready {
				return ready, errors.New(e.Message)
			}
		case session.EventReady:
			flush()
			f.status("connected")
			ready = true
		case session.EventExited:
			if e.Message != "" {
				return ready, errors.New(e.Message)
			}
		}
	}
	return ready, nil
}

// formatDuration rounds d to milliseconds: "0ms", "850ms", "1.234s".
func formatDuration(d time.Duration) string {
	d = d.Round(time.Millisecond)
	if d < time.Second {
		return fmt.Sprintf("%dms", d.Milliseconds())
	}
	return d.String()
}

// teardown stops what was started, in reverse order, and queues the last event: disconnected,
// with the failure that ended the connection, if there was one.
func (f *flow) teardown(exit Exit) {
	begin := time.Now()
	f.beginDisconnect()
	f.mu.Lock()
	failure := f.failure
	f.mu.Unlock()
	if failure != nil && f.steps.Failed != nil {
		f.steps.Failed(failure)
	}
	var stages []string // what took how long, in the order the stages are stopped
	stage := func(name string, since time.Time) {
		stages = append(stages, name+" "+formatDuration(time.Since(since)))
	}
	if exit != nil {
		at := time.Now()
		if err := exit.Stop(); err != nil {
			f.status(fmt.Sprintf("stopping %s: %v", f.display(), err))
		}
		stage("exit", at)
	}
	if f.xrayStarted && f.steps.StopXray != nil {
		at := time.Now()
		_ = f.steps.StopXray()
		stage("xray", at)
	}
	if f.sshStarted && f.steps.StopSSH != nil {
		at := time.Now()
		f.steps.StopSSH()
		stage("ssh", at)
	}
	f.mu.Lock()
	verifyDone := f.verifyDone
	f.mu.Unlock()
	if verifyDone != nil {
		<-verifyDone // ends with the context; stopping Xray ended a check in flight
	}
	if f.steps.Timing != nil {
		summary := "Stopped in " + formatDuration(time.Since(begin))
		if len(stages) > 0 {
			summary += " (" + strings.Join(stages, ", ") + ")"
		}
		f.steps.Timing(summary)
	}
	last := Event{State: Disconnected}
	if failure != nil {
		last.Error = failure.Error()
	}
	f.m.finish(f, last)
}
