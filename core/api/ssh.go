package api

import (
	"errors"

	sshproxy "bpb/core/ssh"
)

// The SSH exit is a service of its own: the app starts it before Xray, whose config has an
// outbound to its SOCKS listener (127.0.0.1:1080), and stops it after Xray. It does not depend
// on Xray running, and Xray does not stop it.

func sshStart(c *Core, p sshproxy.Config) (any, error) {
	c.sshMu.Lock()
	defer c.sshMu.Unlock()
	if c.sshServer != nil {
		return nil, errors.New("SSH is already running")
	}
	server, err := sshproxy.Start(p)
	if err != nil {
		return nil, err
	}
	c.sshServer = server
	return running{true}, nil
}

func sshStop(c *Core, _ none) (any, error) {
	c.stopSSH()
	return running{false}, nil
}

func sshState(c *Core, _ none) (any, error) {
	c.sshMu.Lock()
	defer c.sshMu.Unlock()
	return running{c.sshServer != nil}, nil
}

// sshHostKey is the server's key (SHA256:…), pinned or learned on the first connection, for the
// app to remember; "" when SSH is not running or has no key yet.
func sshHostKey(c *Core, _ none) (any, error) {
	c.sshMu.Lock()
	server := c.sshServer
	c.sshMu.Unlock()
	return struct {
		HostKey string `json:"hostKey"`
	}{server.HostKey()}, nil
}

func (c *Core) stopSSH() {
	c.sshMu.Lock()
	server := c.sshServer
	c.sshServer = nil
	c.sshMu.Unlock()
	server.Stop() // a nil server is fine
}
