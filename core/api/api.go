package api

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
	"sync/atomic"

	"bpb/core/connection"
	"bpb/core/logs"
	"bpb/core/session"
	"bpb/core/snispoof"
	sshproxy "bpb/core/ssh"
	"bpb/core/xray"
)

// Core is one BPB core: at most one connection (SSH, Xray and an exit), or a scan, or the
// services on their own (Xray, SSH, Psiphon, Tor). It is safe for concurrent use.
type Core struct {
	controller  *xray.Controller
	scan        *xray.ScannerBridge
	psiphon     *session.Slot
	tor         *session.Slot
	vpn         *connection.Manager
	initialized atomic.Bool

	// closed ends the polls that wait for events when the core closes.
	closed    chan struct{}
	closeOnce sync.Once

	sshMu     sync.Mutex
	sshServer *sshproxy.Server

	spoofMu     sync.Mutex
	spoofServer *snispoof.Server

	logsMu sync.Mutex
	logs   *logs.Store
}

// New returns a core that does nothing until it gets requests.
func New() *Core {
	return &Core{
		controller: xray.NewController(),
		scan:       xray.NewScannerBridge(),
		psiphon:    session.NewSlot(),
		tor:        session.NewSlot(),
		vpn:        connection.New(),
		closed:     make(chan struct{}),
	}
}

// NewCore is New under the name gomobile turns into a constructor: scripts/build_core.py binds
// this package for Android, where the app makes its core with Core().
func NewCore() *Core {
	return New()
}

// Invoke runs one request (see the package comment) and returns its response.
func (c *Core) Invoke(request string) string {
	return encode(c.handle([]byte(request)))
}

// Close stops the connection, controlled cores, Xray, the SSH service and the scan, if running.
func (c *Core) Close() error {
	c.scan.CloseScan()
	c.endPolls()
	c.vpn.Stop() // tears the connection down in order; what follows is for the services run alone
	psiphonErr := c.psiphon.Stop()
	torErr := c.tor.Stop()
	err := c.controller.Stop()
	c.stopSSH() // after Xray, whose outbound may go through it
	c.stopSniSpoof()
	var errs []error
	if psiphonErr != nil {
		errs = append(errs, fmt.Errorf("stop psiphon: %w", psiphonErr))
	}
	if torErr != nil {
		errs = append(errs, fmt.Errorf("stop tor: %w", torErr))
	}
	if err != nil {
		errs = append(errs, fmt.Errorf("stop Xray: %w", err))
	}
	return errors.Join(errs...)
}

type request struct {
	ID     json.RawMessage `json:"id,omitempty"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params,omitempty"`
}

type response struct {
	ID      json.RawMessage `json:"id,omitempty"`
	Success bool            `json:"success"`
	Data    any             `json:"data,omitempty"`
	Error   string          `json:"error,omitempty"`
}

// empty is the data of a method that has nothing to return.
var empty = struct{}{}

type none struct{}

type handler func(c *Core, params json.RawMessage) (any, error)

// method adapts run to a handler that decodes its params (strictly) into P first.
func method[P any](run func(*Core, P) (any, error)) handler {
	return func(c *Core, raw json.RawMessage) (any, error) {
		var params P
		if len(raw) > 0 && !bytes.Equal(raw, []byte("null")) {
			if err := decodeStrict(raw, &params); err != nil {
				return nil, fmt.Errorf("invalid params: %w", err)
			}
		}
		return run(c, params)
	}
}

var methods = map[string]handler{
	"core.init":    method(initCore),
	"core.version": method(version),

	"xray.start":         method(startXray),
	"xray.stop":          method(stopXray),
	"xray.state":         method(xrayState),
	"xray.delay":         method(xrayDelay),
	"xray.myip":          method(xrayMyIP),
	"xray.traffic":       method(xrayTraffic),
	"xray.browserDialer": method(setBrowserDialer),

	"ssh.start":   method(sshStart),
	"ssh.stop":    method(sshStop),
	"ssh.state":   method(sshState),
	"ssh.hostKey": method(sshHostKey),

	"snispoof.start": method(snispoofStart),
	"snispoof.stop":  method(snispoofStop),
	"snispoof.state": method(snispoofState),

	"psiphon.start": method(psiphonStart),
	"psiphon.stop":  method(psiphonStop),
	"psiphon.state": method(psiphonState),
	"psiphon.poll":  method(psiphonPoll),
	"tor.start":     method(torStart),
	"tor.stop":      method(torStop),
	"tor.state":     method(torState),
	"tor.poll":      method(torPoll),

	"vpn.start":          method(vpnStart),
	"vpn.stop":           method(vpnStop),
	"vpn.state":          method(vpnState),
	"vpn.poll":           method(vpnPoll),
	"vpn.networkChanged": method(vpnNetworkChanged),

	"geo.cidrs":   method(geoCIDRs),
	"dns.check":   method(dnsCheck),
	"ech.gateway": method(echGateway),

	"scanner.start":  method(scannerStart),
	"scanner.pause":  method(scannerPause),
	"scanner.resume": method(scannerResume),
	"scanner.stop":   method(scannerStop),
	"scanner.state":  method(scannerState),
	"events.poll":    method(pollEvents),
}

func (c *Core) handle(raw []byte) (result response) {
	var req request
	if err := decodeStrict(raw, &req); err != nil {
		return response{Error: "invalid request"}
	}
	defer func() {
		// A panic must not take the app (Android) or the executable down with it.
		if r := recover(); r != nil {
			result = response{ID: req.ID, Error: fmt.Sprintf("internal error: %v", r)}
		}
	}()
	run, found := methods[req.Method]
	if !found {
		return response{ID: req.ID, Error: "unsupported method"}
	}
	data, err := run(c, req.Params)
	if err != nil {
		return response{ID: req.ID, Error: err.Error()}
	}
	return response{ID: req.ID, Success: true, Data: data}
}

func encode(result response) string {
	encoded, err := json.Marshal(result)
	if err != nil {
		return `{"success":false,"error":"could not encode response"}`
	}
	return string(encoded)
}

// decodeStrict decodes exactly one JSON value, with no unknown fields.
func decodeStrict(raw []byte, v any) error {
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(v); err != nil {
		return err
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return errors.New("unexpected data after the JSON value")
	}
	return nil
}

// done is the result of a method whose underlying call reports failure as a message ("" is
// success).
func done(message string) (any, error) {
	if message != "" {
		return nil, errors.New(message)
	}
	return empty, nil
}

func (c *Core) requireInit() error {
	if !c.initialized.Load() {
		return errors.New("core is not initialized: call core.init first")
	}
	return nil
}
