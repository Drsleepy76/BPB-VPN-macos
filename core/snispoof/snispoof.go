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
	"time"

	"github.com/sagernet/sing-box/common/tlsspoof"
	xerrors "github.com/xtls/xray-core/common/errors"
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
			xerrors.LogWarning(s.ctx, "snispoof: accept: ", err)
			time.Sleep(100 * time.Millisecond)
			continue
		}
		s.wg.Add(1)
		go s.handle(client)
	}
}

func (s *Server) handle(client net.Conn) {
	defer s.wg.Done()
	defer client.Close()

	ctx, cancel := context.WithTimeout(s.ctx, dialTimeout)
	defer cancel()
	// Xray's system dialer, so the TUN's outbound interface binding applies to this dial too.
	server, err := internet.DialSystem(ctx, s.target, nil)
	if err != nil {
		xerrors.LogWarning(ctx, "snispoof: dial: ", err)
		return
	}
	defer server.Close()
	xerrors.LogWarning(ctx, "snispoof: connected ", server.LocalAddr(), " -> ", server.RemoteAddr())
	// Must wrap before anything is written to server.
	spoofed, err := s.wrap(server)
	if err != nil {
		xerrors.LogWarning(ctx, "snispoof: wrap: ", err)
		return
	}

	done := make(chan struct{}, 2)
	relay := func(dir string, dst io.Writer, src io.Reader) {
		n, err := io.Copy(dst, src)
		xerrors.LogWarning(s.ctx, "snispoof: ", dir, " ", n, " bytes, err: ", err)
		done <- struct{}{}
	}
	go relay("up", spoofed, client)
	go relay("down", client, server)

	finished := 0
	select {
	case <-done:
		finished = 1
	case <-s.ctx.Done():
	}
	client.Close()
	server.Close()
	for ; finished < 2; finished++ {
		<-done
	}
	spoofed.Close() // releases the spoofer if nothing was sent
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
