package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"bpb/core/connection"
	"bpb/core/logs"
	"bpb/core/psiphon"
	"bpb/core/session"
	"bpb/core/snispoof"
	sshproxy "bpb/core/ssh"
	"bpb/core/tor"
)

// The connection: the app asks for one with vpn.start and polls what happens to it with vpn.poll.
// Its flow (SSH, Xray, an exit, a check, and the teardown in reverse) is package connection's, the
// same on every platform; the app brings only what is its own: the Xray config, the TUN device
// (Android) and the launch settings of the exit.

type vpnStartParams struct {
	Config  json.RawMessage  `json:"config"`
	TunFd   int32            `json:"tunFd,omitempty"`
	Verify  bool             `json:"verify,omitempty"`
	SSH     *sshproxy.Config `json:"ssh,omitempty"`
	Psiphon *psiphon.Options `json:"psiphon,omitempty"`
	Tor     *tor.Options     `json:"tor,omitempty"`

	SniSpoof *snispoof.Config `json:"sniSpoof,omitempty"`
}

func vpnStart(c *Core, p vpnStartParams) (any, error) {
	if err := c.requireInit(); err != nil {
		return nil, err
	}
	store, err := c.logStore()
	if err != nil {
		return nil, err
	}
	if isNull(p.Config) {
		return nil, errors.New("Xray configuration is required")
	}
	if p.Psiphon != nil && p.Tor != nil {
		return nil, errors.New("only one exit (psiphon or tor) can run at a time")
	}
	if c.vpn.State().State != connection.Disconnected {
		return nil, errors.New("a connection is already running")
	}
	config, err := withXrayLog(p.Config, store)
	if err != nil {
		return nil, err
	}
	steps := c.vpnSteps(p, config, store)
	if err := store.Clear(); err != nil {
		return nil, fmt.Errorf("clear logs: %w", err)
	}
	if err := c.vpn.Start(steps); err != nil {
		return nil, err
	}
	return empty, nil
}

// vpnSteps is what a connection does for the request. xrayConfig is the app's Xray config with
// its log pointed at the xray log.
func (c *Core) vpnSteps(p vpnStartParams, xrayConfig json.RawMessage, store *logs.Store) connection.Steps {
	steps := connection.Steps{StopXray: c.controller.Stop}

	if p.SSH != nil {
		settings := *p.SSH
		steps.StartSSH = func(context.Context) error {
			if _, err := sshStart(c, settings); err != nil {
				return fmt.Errorf("SSH Failed: %w", err)
			}
			return nil
		}
		steps.StopSSH = c.stopSSH
	}

	steps.StartXray = func(ctx context.Context) error {
		// Xray's start cannot be interrupted from outside, but Controller.Stop cancels it.
		stopOnCancel := context.AfterFunc(ctx, func() { _ = c.controller.Stop() })
		defer stopOnCancel()
		// The connection check is the flow's (Steps.Verify), not xray.start's early probe.
		_, err := startXray(c, startParams{Config: xrayConfig, TunFd: p.TunFd})
		return err
	}

	// The SNI spoofing forwarder lives exactly as long as the Xray that dials it.
	if p.SniSpoof != nil {
		settings, startXrayStep := *p.SniSpoof, steps.StartXray
		steps.StartXray = func(ctx context.Context) error {
			if _, err := snispoofStart(c, settings); err != nil {
				return fmt.Errorf("SNI spoofing failed: %w", err)
			}
			if err := startXrayStep(ctx); err != nil {
				c.stopSniSpoof()
				return err
			}
			return nil
		}
		steps.StopXray = func() error {
			defer c.stopSniSpoof()
			return c.controller.Stop()
		}
	}

	logName := ""
	switch {
	case p.Psiphon != nil:
		options := *p.Psiphon
		logName = "psiphon"
		steps.Display = "Psiphon"
		steps.StartExit = func(context.Context) (connection.Exit, error) {
			s, err := c.psiphon.Start("psiphon", func(id int) (*session.Session, error) { return psiphon.Start(id, options) })
			if err != nil {
				return nil, err
			}
			return &slotExit{slot: c.psiphon, id: s.ID}, nil
		}
	case p.Tor != nil:
		options := *p.Tor
		logName = "tor"
		steps.Display = "Tor"
		steps.StartExit = func(context.Context) (connection.Exit, error) {
			s, err := c.tor.Start("tor", func(id int) (*session.Session, error) { return tor.Start(id, options) })
			if err != nil {
				return nil, err
			}
			return &slotExit{slot: c.tor, id: s.ID}, nil
		}
	}
	if logName != "" {
		steps.LogLines = func(lines []string) { _ = store.Append(logName, lines) }
		steps.Status = func(message string) { _ = store.Status(logName, message) }
	}

	steps.Failed = func(err error) {
		message := "Connection failed: " + err.Error()
		_ = store.Status("xray", message)
		if logName != "" {
			_ = store.Status(logName, message)
		}
	}

	steps.Timing = func(summary string) { _ = store.Status("xray", summary) }

	if p.Verify {
		steps.Verify = func(ctx context.Context) error {
			// ctx ends when the connection ends or when the network changed and this result
			// would be stale. Only the probe may end then: stopping Xray here would leave every
			// later probe failing with "not running".
			if _, err := c.controller.MeasureDelayContext(ctx, defaultProbeURL); err != nil {
				return fmt.Errorf("connection verification failed: %w", err)
			}
			return nil
		}
	}
	return steps
}

// exitPollSlice is how long slotExit waits at a time, so a cancel is noticed within it.
const exitPollSlice = 100 * time.Millisecond

// slotExit is a session of a controlled core as the connection flow follows it.
type slotExit struct {
	slot *session.Slot
	id   int
}

func (x *slotExit) Poll(timeout time.Duration, limit int, cancel <-chan struct{}) ([]session.Event, bool) {
	deadline := time.Now().Add(timeout)
	for {
		wait := max(min(time.Until(deadline), exitPollSlice), 0)
		events, ended := x.slot.Poll(x.id, wait, limit)
		if len(events) > 0 || ended {
			return events, ended
		}
		select {
		case <-cancel:
			return []session.Event{}, false
		default:
		}
		if !time.Now().Before(deadline) {
			return []session.Event{}, false
		}
	}
}

func (x *slotExit) Stop() error { return x.slot.Stop() }

// endPolls ends every vpn.poll that is waiting, and later ones, for when the core is closing.
func (c *Core) endPolls() { c.closeOnce.Do(func() { close(c.closed) }) }

func vpnStop(c *Core, _ none) (any, error) {
	c.vpn.Stop()
	return empty, nil
}

func vpnState(c *Core, _ none) (any, error) {
	return c.vpn.State(), nil
}

// vpnNetworkChanged tells the connection that the network under it changed, so it checks again.
// It does nothing when no connection runs.
func vpnNetworkChanged(c *Core, _ none) (any, error) {
	c.vpn.NetworkChanged()
	return empty, nil
}

type vpnPollParams struct {
	TimeoutMs int `json:"timeoutMs"`
	Max       int `json:"max"`
}

func vpnPoll(c *Core, p vpnPollParams) (any, error) {
	wait := min(max(p.TimeoutMs, 0), maxPollWait)
	limit := p.Max
	if limit <= 0 {
		limit = defaultPollBatch
	}
	limit = min(limit, maxPollBatch)
	events, _ := c.vpn.Poll(time.Duration(wait)*time.Millisecond, limit, c.closed)
	return struct {
		Events []connection.Event `json:"events"`
	}{events}, nil
}

// withXrayLog points Xray's error and access logs at the xray log, keeping the rest of the config.
func withXrayLog(config json.RawMessage, store *logs.Store) (json.RawMessage, error) {
	path, err := store.Path("xray")
	if err != nil {
		return nil, err
	}
	return withLogFile(config, path)
}

func withLogFile(config json.RawMessage, path string) (json.RawMessage, error) {
	var root map[string]json.RawMessage
	if err := json.Unmarshal(config, &root); err != nil {
		return nil, fmt.Errorf("invalid Xray configuration: %w", err)
	}
	if root == nil {
		return nil, errors.New("Xray configuration must be a JSON object")
	}
	section := map[string]json.RawMessage{}
	if raw, found := root["log"]; found && !isNull(raw) {
		if err := json.Unmarshal(raw, &section); err != nil {
			return nil, fmt.Errorf("invalid log section of the Xray configuration: %w", err)
		}
	}
	file, err := json.Marshal(path)
	if err != nil {
		return nil, err
	}
	section["access"], section["error"] = file, file
	encodedSection, err := json.Marshal(section)
	if err != nil {
		return nil, err
	}
	root["log"] = encodedSection
	return json.Marshal(root)
}
