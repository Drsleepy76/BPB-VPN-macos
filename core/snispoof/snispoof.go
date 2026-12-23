// Package snispoof is a local TCP forwarder that injects a fake ClientHello, carrying a decoy
// SNI, ahead of the first bytes each client sends. It uses sing-box's tlsspoof.
package snispoof

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/sagernet/sing-box/common/tlsspoof"
	xlog "github.com/xtls/xray-core/common/log"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
)

const dialTimeout = 20 * time.Second

// Config is the params of snispoof.start.
type Config struct {
	Listen  string `json:"listen"`           // local address, such as 127.0.0.1:40443
	Connect string `json:"connect"`          // server host:port
	SNI     string `json:"sni"`              // decoy server name
	Method  string `json:"method,omitempty"` // "" is wrong-sequence
}

type wrapFunc func(net.Conn) (net.Conn, error)

// Server is a running forwarder.
type Server struct {
	listener net.Listener
	target   xnet.Destination
	wrap     wrapFunc
	ctx      context.Context
	cancel   context.CancelFunc
	wg       sync.WaitGroup
	lastID   atomic.Uint64 // numbers connections in the log
}

// Start listens and forwards until Stop. It needs the privileges of raw packet injection.
func Start(c Config) (*Server, error) {
	if !tlsspoof.PlatformSupported {
		return nil, errors.New("SNI spoofing is not supported on this platform")
	}
	if c.SNI == "" {
		return nil, errors.New("the decoy SNI is required")
	}
	method, err := tlsspoof.ParseMethod(c.Method)
	if err != nil {
		return nil, err
	}
	return start(c, func(conn net.Conn) (net.Conn, error) {
		return tlsspoof.NewConn(conn, method, c.SNI)
	})
}

func start(c Config, wrap wrapFunc) (*Server, error) {
	target, err := xnet.ParseDestination("tcp:" + c.Connect)
	if err != nil || target.Port == 0 {
		return nil, fmt.Errorf("invalid server address %q", c.Connect)
	}
	listener, err := net.Listen("tcp", c.Listen)
	if err != nil {
		return nil, err
	}
	s := &Server{listener: listener, target: target, wrap: wrap}
	s.ctx, s.cancel = context.WithCancel(context.Background())
	s.wg.Add(1)
	go s.serve()
	return s, nil
}

func (s *Server) serve() {
	defer s.wg.Done()
	for {
		client, err := s.listener.Accept()
		if err != nil {
			if s.ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return
			}
			logf(xlog.Severity_Warning, "accept failed: %v", err)
			time.Sleep(100 * time.Millisecond)
			continue
		}
		s.wg.Add(1)
		go s.handle(client)
	}
}

// copied is how one direction of a connection ended.
type copied struct {
	up    bool
	bytes int64
	err   error
}

func (s *Server) handle(client net.Conn) {
	defer s.wg.Done()
	defer client.Close()
	id, started := s.lastID.Add(1), time.Now()

	ctx, cancel := context.WithTimeout(s.ctx, dialTimeout)
	defer cancel()
	// Xray's system dialer, so the TUN's outbound interface binding applies to this dial too.
	server, err := internet.DialSystem(ctx, s.target, nil)
	if err != nil {
		if s.ctx.Err() == nil {
			logf(xlog.Severity_Warning, "#%d dial %s failed: %v", id, s.target.NetAddr(), err)
		}
		return
	}
	defer server.Close()
	// Must wrap before anything is written to server.
	spoofed, err := s.wrap(server)
	if err != nil {
		logf(xlog.Severity_Warning, "#%d spoofer failed: %v", id, err)
		return
	}
	logf(xlog.Severity_Debug, "#%d connected %s -> %s", id, server.LocalAddr(), server.RemoteAddr())

	done := make(chan copied, 2)
	relay := func(up bool, dst io.Writer, src io.Reader) {
		n, err := io.Copy(dst, src)
		done <- copied{up, n, err}
	}
	go relay(true, spoofed, client)
	go relay(false, client, server)

	// Only the direction that ends first says why: closing both sockets fails the other one.
	var first, second copied
	stopped := false
	select {
	case first = <-done:
	case <-s.ctx.Done():
		stopped = true
	}
	client.Close()
	server.Close()
	if stopped {
		first = <-done
	}
	second = <-done
	spoofed.Close() // releases the spoofer if nothing was sent

	sent, received := first.bytes, second.bytes
	if !first.up {
		sent, received = received, sent
	}
	severity, reason := xlog.Severity_Info, "closed"
	switch {
	case stopped || s.ctx.Err() != nil:
		reason = "stopped"
	case sent > 0 && received == 0:
		severity, reason = xlog.Severity_Warning, "no reply from server"
		if first.err != nil {
			reason += ": " + first.err.Error()
		}
	case first.err != nil:
		reason = first.err.Error()
	}
	logf(severity, "#%d %s (sent %d, received %d bytes, %s)",
		id, reason, sent, received, time.Since(started).Round(100*time.Millisecond))
}

// logf writes to Xray's log. Its errors package isn't used: it mangles caller names of other
// modules.
func logf(severity xlog.Severity, format string, args ...any) {
	xlog.Record(&xlog.GeneralMessage{
		Severity: severity,
		Content:  "[SNI SPOOF] " + fmt.Sprintf(format, args...),
	})
}

// Stop closes the listener and every connection. A nil Server is fine.
func (s *Server) Stop() {
	if s == nil {
		return
	}
	s.cancel()
	s.listener.Close()
	s.wg.Wait()
}
