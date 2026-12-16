package api

import (
	"time"

	"bpb/core/psiphon"
	"bpb/core/session"
	"bpb/core/tor"
)

// Psiphon and Tor are cores the app controls: the core runs them as programs of their own beside
// Xray, one session of each at a time, and everything they do comes back as events (see package
// session) that the app polls, the same on every platform.

const (
	maxPollWait      = 5000 // ms, like events.poll
	defaultPollBatch = 256
	maxPollBatch     = 1000
)

type started struct {
	Session int  `json:"session"`
	Running bool `json:"running"`
}

type sessionState struct {
	Running bool `json:"running"`
	Session int  `json:"session,omitempty"`
}

func psiphonStart(c *Core, p psiphon.Options) (any, error) {
	s, err := c.psiphon.Start("psiphon", func(id int) (*session.Session, error) { return psiphon.Start(id, p) })
	if err != nil {
		return nil, err
	}
	return started{Session: s.ID, Running: true}, nil
}

func psiphonStop(c *Core, _ none) (any, error) {
	if err := c.psiphon.Stop(); err != nil {
		return nil, err
	}
	return running{false}, nil
}

func psiphonState(c *Core, _ none) (any, error) {
	return slotState(c.psiphon), nil
}

func psiphonPoll(c *Core, p pollParams) (any, error) {
	return pollSlot(c.psiphon, p), nil
}

func torStart(c *Core, p tor.Options) (any, error) {
	s, err := c.tor.Start("tor", func(id int) (*session.Session, error) { return tor.Start(id, p) })
	if err != nil {
		return nil, err
	}
	return started{Session: s.ID, Running: true}, nil
}

func torStop(c *Core, _ none) (any, error) {
	if err := c.tor.Stop(); err != nil {
		return nil, err
	}
	return running{false}, nil
}

func torState(c *Core, _ none) (any, error) {
	return slotState(c.tor), nil
}

func torPoll(c *Core, p pollParams) (any, error) {
	return pollSlot(c.tor, p), nil
}

func slotState(slot *session.Slot) sessionState {
	_, id, isRunning := slot.State()
	return sessionState{Running: isRunning, Session: id}
}

type pollParams struct {
	Session   int `json:"session"`
	TimeoutMs int `json:"timeoutMs"`
	Max       int `json:"max"`
}

// pollSlot waits up to the timeout for the session's next events, and returns up to Max of them.
func pollSlot(slot *session.Slot, p pollParams) any {
	wait := min(max(p.TimeoutMs, 0), maxPollWait)
	limit := p.Max
	if limit <= 0 {
		limit = defaultPollBatch
	}
	limit = min(limit, maxPollBatch)
	events, ended := slot.Poll(p.Session, time.Duration(wait)*time.Millisecond, limit)
	return struct {
		Events []session.Event `json:"events"`
		Ended  bool            `json:"ended"`
	}{events, ended}
}
