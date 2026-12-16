package xray

import (
	"context"
	"errors"
	"sync"
	"time"
)

// ErrStartCancelled is what a start returns when Stop ended it before the instance was up.
var ErrStartCancelled = errors.New("start cancelled")

// probeTimeout is how long a probe through the running instance may take.
const probeTimeout = 12 * time.Second

// cancelSet holds the cancel functions of work in flight, so Stop can end all of it at once. The
// zero value is ready to use.
type cancelSet struct {
	mu   sync.Mutex
	next int
	fns  map[int]context.CancelFunc
}

// add registers cancel and returns a function that unregisters it, for when the work ends. The
// function can be called more than once.
func (s *cancelSet) add(cancel context.CancelFunc) (remove func()) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.fns == nil {
		s.fns = make(map[int]context.CancelFunc)
	}
	id := s.next
	s.next++
	s.fns[id] = cancel
	return func() {
		s.mu.Lock()
		delete(s.fns, id)
		s.mu.Unlock()
	}
}

// cancelAll cancels everything registered. It can be called repeatedly and concurrently.
func (s *cancelSet) cancelAll() {
	s.mu.Lock()
	cancels := make([]context.CancelFunc, 0, len(s.fns))
	for _, cancel := range s.fns {
		cancels = append(cancels, cancel)
	}
	s.mu.Unlock()
	for _, cancel := range cancels {
		cancel()
	}
}

// probeContext is the context of a probe through the running instance: it times out, and Stop
// cancels it. The returned function releases it.
func (c *Controller) probeContext() (context.Context, func()) {
	return c.probeContextFrom(context.Background())
}

// probeContextFrom is probeContext that also ends when parent ends, without stopping anything.
func (c *Controller) probeContextFrom(parent context.Context) (context.Context, func()) {
	ctx, cancel := context.WithTimeout(parent, probeTimeout)
	remove := c.cancels.add(cancel)
	return ctx, func() {
		remove()
		cancel()
	}
}
