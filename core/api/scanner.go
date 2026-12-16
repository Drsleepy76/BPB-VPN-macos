package api

import (
	"encoding/json"
	"errors"
)

func scannerStart(c *Core, options json.RawMessage) (any, error) {
	if err := c.requireInit(); err != nil {
		return nil, err
	}
	if isNull(options) {
		return nil, errors.New("scanner options are required")
	}
	if c.controller.IsRunning() {
		return nil, errors.New("disconnect VPN before scanning")
	}
	return done(c.scan.StartScan(string(options)))
}

func scannerPause(c *Core, _ none) (any, error)  { return done(c.scan.PauseScan()) }
func scannerResume(c *Core, _ none) (any, error) { return done(c.scan.ResumeScan()) }
func scannerStop(c *Core, _ none) (any, error)   { return done(c.scan.StopScan()) }

func scannerState(c *Core, _ none) (any, error) {
	return running{c.scan.IsRunning()}, nil
}

type scannerPollParams struct {
	TimeoutMs int `json:"timeoutMs"`
}

type polled struct {
	Event json.RawMessage `json:"event"`
}

// pollEvents waits up to the timeout for the next scanner event.
func pollEvents(c *Core, p scannerPollParams) (any, error) {
	event := c.scan.PollEvent(p.TimeoutMs)
	if event == "" {
		return polled{}, nil
	}
	return polled{Event: json.RawMessage(event)}, nil
}
