package api

import (
	"errors"

	"bpb/core/snispoof"
)

// SNI spoofing is a service of its own, like SSH: start it before Xray, whose outbound dials its
// listen address, and stop it after Xray.

func snispoofStart(c *Core, p snispoof.Config) (any, error) {
	// Raw packet injection needs the same rights as VPN mode.
	if err := requireAdministrator(); err != nil {
		return nil, errors.New("SNI spoofing needs administrator/root rights")
	}
	c.spoofMu.Lock()
	defer c.spoofMu.Unlock()
	if c.spoofServer != nil {
		return nil, errors.New("SNI spoofing is already running")
	}
	server, err := snispoof.Start(p)
	if err != nil {
		return nil, err
	}
	c.spoofServer = server
	return running{true}, nil
}

func snispoofStop(c *Core, _ none) (any, error) {
	c.stopSniSpoof()
	return running{false}, nil
}

func snispoofState(c *Core, _ none) (any, error) {
	c.spoofMu.Lock()
	defer c.spoofMu.Unlock()
	return running{c.spoofServer != nil}, nil
}

func (c *Core) stopSniSpoof() {
	c.spoofMu.Lock()
	server := c.spoofServer
	c.spoofServer = nil
	c.spoofMu.Unlock()
	server.Stop()
}
