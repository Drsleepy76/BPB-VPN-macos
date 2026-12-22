package snispoof

import (
	"io"
	"net"
	"testing"
	"time"
)

func TestForwardAndStop(t *testing.T) {
	echo, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	go func() {
		for {
			c, err := echo.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				io.Copy(c, c)
			}()
		}
	}()

	// The real spoofer needs administrator rights, so the test forwards without it.
	s, err := start(Config{Listen: "127.0.0.1:0", Connect: echo.Addr().String()},
		func(c net.Conn) (net.Conn, error) { return c, nil })
	if err != nil {
		t.Fatal(err)
	}
	defer s.Stop()

	c, err := net.Dial("tcp", s.listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := c.Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, 4)
	if _, err := io.ReadFull(c, got); err != nil || string(got) != "ping" {
		t.Fatalf("got %q, %v", got, err)
	}

	s.Stop() // must end the open connection too
	if _, err := c.Read(got); err == nil {
		t.Fatal("connection still open after Stop")
	}
}

func TestInvalidAddress(t *testing.T) {
	if _, err := start(Config{Listen: "127.0.0.1:0", Connect: "no-port"}, nil); err == nil {
		t.Fatal("expected an error")
	}
}
