package connection

import (
	"context"
	"fmt"
	"time"
)

const (
	defaultRecheckDelay = 500 * time.Millisecond

	detailChecking = "Checking connection…"
	detailRetrying = "Failed · Retrying…"
)

// defaultBackoff is the wait after the failures-th failed check: 2, 4, 8, 16, then 30 seconds.
func defaultBackoff(failures int) time.Duration {
	seconds := min(int64(2)<<min(failures, 4), 30)
	return time.Duration(seconds) * time.Second
}

// verifier runs the connection check of a flow: check, check again with a growing wait while it
// fails, and check again when the network changed. It never ends the connection.
type verifier struct {
	f       *flow
	probe   func(ctx context.Context) error
	backoff func(failures int) time.Duration
	recheck time.Duration
	nudge   chan struct{} // the network changed; holds at most one
}

type wake int

const (
	wakeTimer wake = iota
	wakeNudge
	wakeStop
)

// sleep waits for delay (a negative delay waits for a nudge only) and says what ended the wait.
func (v *verifier) sleep(delay time.Duration) wake {
	if delay < 0 {
		select {
		case <-v.nudge:
			return wakeNudge
		case <-v.f.ctx.Done():
			return wakeStop
		}
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-timer.C:
		return wakeTimer
	case <-v.nudge:
		return wakeNudge
	case <-v.f.ctx.Done():
		return wakeStop
	}
}

// run checks until the connection ends. After a success it waits for the network to change.
func (v *verifier) run() {
	f := v.f
	f.setVerifying(detailChecking)
	failures := 0
	delay := time.Duration(0)
	for {
		switch v.sleep(delay) {
		case wakeStop:
			return
		case wakeNudge:
			failures = 0
			delay = v.recheck
			f.setVerifying(detailChecking)
			continue
		}

		probeCtx, cancel := context.WithCancel(f.ctx)
		result := make(chan error, 1)
		go func() {
			defer func() {
				if r := recover(); r != nil {
					result <- fmt.Errorf("internal error: %v", r)
				}
			}()
			result <- v.probe(probeCtx)
		}()
		var err error
		select {
		case err = <-result:
			cancel()
		case <-v.nudge:
			// The network changed while checking: that result would be stale. Start over.
			cancel()
			failures = 0
			delay = v.recheck
			f.setVerifying(detailChecking)
			continue
		case <-f.ctx.Done():
			cancel()
			return
		}
		if f.ctx.Err() != nil {
			return
		}
		if err == nil {
			failures = 0
			f.markConnected()
			delay = -1
			continue
		}
		f.setVerifying(detailRetrying)
		delay = v.backoff(failures)
		failures++
	}
}

// startVerifier begins checking the connection in the background.
func (f *flow) startVerifier() {
	v := &verifier{
		f:       f,
		probe:   f.steps.Verify,
		backoff: f.steps.Backoff,
		recheck: f.steps.RecheckDelay,
		nudge:   make(chan struct{}, 1),
	}
	if v.backoff == nil {
		v.backoff = defaultBackoff
	}
	if v.recheck <= 0 {
		v.recheck = defaultRecheckDelay
	}
	done := make(chan struct{})
	f.mu.Lock()
	f.verifier = v
	f.verifyDone = done
	f.mu.Unlock()
	go func() {
		defer close(done)
		v.run()
	}()
}

// setVerifying queues connecting with what the check is doing. Until the check passes the exit's
// own details are held back.
func (f *flow) setVerifying(detail string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.disconnecting {
		return
	}
	f.verifying = true
	f.state = Connecting
	f.m.push(f.event(detail))
}

// networkChanged asks the verifier, if there is one yet, to check again.
func (f *flow) networkChanged() {
	f.mu.Lock()
	v := f.verifier
	f.mu.Unlock()
	if v == nil {
		return
	}
	select {
	case v.nudge <- struct{}{}:
	default:
	}
}
