package tor

import (
	"bufio"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"bpb/core/session"
)

// TestMain lets the test binary stand in for Tor: with BPB_FAKE_TOR set it prints the torrc it
// was given (-f file) and then runs until a signal ends it, ignoring its stdin like Tor does.
func TestMain(m *testing.M) {
	if os.Getenv("BPB_FAKE_TOR") == "" {
		os.Exit(m.Run())
	}
	torrc, _ := os.ReadFile(os.Args[2])
	fmt.Println(string(torrc))
	fmt.Println("up")
	time.Sleep(time.Hour)
}

// newParser returns a parser whose session is in a slot, and a function that reads what it
// queued so far.
func newParser(t *testing.T) (*parser, func() []session.Event) {
	t.Helper()
	slot := session.NewSlot()
	var p *parser
	s, err := slot.Start("tor", func(id int) (*session.Session, error) {
		s := session.NewSession(id, "tor", "Tor")
		p = &parser{session: s}
		return s, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return p, func() []session.Event {
		events, _ := slot.Poll(s.ID, 0, 1000)
		return events
	}
}

func states(events []session.Event) []session.Event {
	var result []session.Event
	for _, event := range events {
		if event.Type != session.EventLog {
			result = append(result, event)
		}
	}
	return result
}

func expectStates(t *testing.T, got []session.Event, want ...session.Event) {
	t.Helper()
	got = states(got)
	if len(got) != len(want) {
		t.Fatalf("events %+v, want %+v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("event %d is %+v, want %+v", i, got[i], want[i])
		}
	}
}

func TestValidate(t *testing.T) {
	dir := t.TempDir()
	binary := filepath.Join(dir, "tor")
	if err := os.WriteFile(binary, []byte("x"), 0o700); err != nil {
		t.Fatal(err)
	}
	valid := Options{
		Binary:      binary,
		DataDir:     dir,
		Torrc:       "SocksPort 0\n",
		ControlPort: 10831,
		CookiePath:  filepath.Join(dir, "data", "control_auth_cookie"),
	}
	with := func(change func(*Options)) Options {
		o := valid
		change(&o)
		return o
	}
	cases := []struct {
		name string
		o    Options
		want string // "" for valid
	}{
		{"valid", valid, ""},
		{"valid with a working directory", with(func(o *Options) { o.WorkingDir = dir }), ""},
		{"relative binary", with(func(o *Options) { o.Binary = "libtor.so" }), "Tor binary must be an absolute path"},
		{"missing binary", with(func(o *Options) { o.Binary = filepath.Join(dir, "missing") }), "Tor binary"},
		{"binary is a directory", with(func(o *Options) { o.Binary = dir }), "is a directory"},
		{"relative data directory", with(func(o *Options) { o.DataDir = "tor" }), "data directory must be an absolute path"},
		{"no torrc", with(func(o *Options) { o.Torrc = "" }), "configuration is required"},
		{"no control port", with(func(o *Options) { o.ControlPort = 0 }), "control port is required"},
		{"control port too high", with(func(o *Options) { o.ControlPort = 65536 }), "control port is required"},
		{"relative cookie", with(func(o *Options) { o.CookiePath = "control_auth_cookie" }), "cookie path must be an absolute path"},
		{"relative working directory", with(func(o *Options) { o.WorkingDir = "tor" }), "working directory must be an absolute path"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := tc.o.validate()
			switch {
			case tc.want == "" && err != nil:
				t.Fatalf("rejected: %v", err)
			case tc.want != "" && (err == nil || !strings.Contains(err.Error(), tc.want)):
				t.Fatalf("error %v, want one with %q", err, tc.want)
			}
		})
	}
}

func TestWithOwner(t *testing.T) {
	if got, want := withOwner("SocksPort 0\n", 42), "SocksPort 0\n__OwningControllerProcess 42\n"; got != want {
		t.Errorf("got %q, want %q", got, want)
	}
	if got, want := withOwner("SocksPort 0\r\n\r\n", 42), "SocksPort 0\n__OwningControllerProcess 42\n"; got != want {
		t.Errorf("got %q, want %q", got, want)
	}
	own := "__OwningControllerProcess 7\nSocksPort 0\n"
	if got := withOwner(own, 42); got != own {
		t.Errorf("an owner of the app's own was replaced: %q", got)
	}
}

func TestParseProgress(t *testing.T) {
	cases := []struct {
		line string
		want int
		ok   bool
	}{
		{`650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=45 TAG=loading_status SUMMARY="Loading"`, 45, true},
		{`250-status/bootstrap-phase=NOTICE BOOTSTRAP PROGRESS=100 TAG=done SUMMARY="Done"`, 100, true},
		{`650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=5`, 5, true},
		{`650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS= TAG=x`, 0, false},
		{`650 STATUS_CLIENT NOTICE BOOTSTRAP TAG=x`, 0, false},
	}
	for _, tc := range cases {
		got, ok := parseProgress(tc.line)
		if got != tc.want || ok != tc.ok {
			t.Errorf("%q: %d, %v; want %d, %v", tc.line, got, ok, tc.want, tc.ok)
		}
	}
}

func TestControlLinesFollowBootstrapAndCircuits(t *testing.T) {
	p, events := newParser(t)
	for _, line := range []string{
		`250-status/bootstrap-phase=NOTICE BOOTSTRAP PROGRESS=10 TAG=conn SUMMARY="Connecting"`,
		`650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=45 TAG=loading_status SUMMARY="Loading"`,
		`650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=30 TAG=late SUMMARY="Old news"`, // never goes back
		`650 STATUS_CLIENT NOTICE CIRCUIT_ESTABLISHED`,                               // nothing was lost
		`650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=100 TAG=done SUMMARY="Done"`,
		`650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=100 TAG=done SUMMARY="Done"`, // once
		`650 STATUS_CLIENT WARN CIRCUIT_NOT_ESTABLISHED REASON=DISCONNECTED`,
		`650 STATUS_CLIENT WARN CIRCUIT_NOT_ESTABLISHED REASON=DISCONNECTED`, // once
		`650 STATUS_CLIENT NOTICE CIRCUIT_ESTABLISHED`,
	} {
		p.handleControlLine(line)
	}
	expectStates(t, events(),
		session.Event{Type: session.EventDetail, Detail: "Tor · Bootstrapped 10%"},
		session.Event{Type: session.EventDetail, Detail: "Tor · Bootstrapped 45%"},
		session.Event{Type: session.EventDetail, Detail: "Tor · Bootstrapped 45%"},
		session.Event{Type: session.EventDetail},
		session.Event{Type: session.EventReady},
		session.Event{Type: session.EventDetail, Detail: "Tor · Reconnecting…"},
		session.Event{Type: session.EventStatus, Message: "reconnecting"},
		session.Event{Type: session.EventDetail},
		session.Event{Type: session.EventStatus, Message: "reconnected"},
	)
}

func TestOutputLinesAreLoggedAndErrorsKept(t *testing.T) {
	p, events := newParser(t)
	p.line("Jan 01 00:00:00.000 [notice] Bootstrapped 5%")
	if got := p.reportedError(); got != "" {
		t.Fatalf("error %q from a notice", got)
	}
	p.line("Jan 01 00:00:01.000 [err] Reading config failed")
	if got := p.reportedError(); got != "Reading config failed" {
		t.Errorf("error %q", got)
	}
	got := events()
	if len(got) != 2 || got[0].Type != session.EventLog || got[0].Line != "Jan 01 00:00:00.000 [notice] Bootstrapped 5%" {
		t.Errorf("events %+v", got)
	}
	expectStates(t, got) // an [err] line is the reason Tor ended, not an event of its own
}

func TestBridgeTransportFailureEndsTor(t *testing.T) {
	p, events := newParser(t)
	p.line("Jan 01 00:00:00.000 [warn] Managed proxy at 'lyrebird' failed at launch.")
	if got := p.reportedError(); got != bridgeFailure {
		t.Errorf("error %q", got)
	}
	p.line("Jan 01 00:00:01.000 [warn] Managed proxy at 'lyrebird' failed at launch.") // once
	expectStates(t, events(), session.Event{Type: session.EventError, Message: bridgeFailure})
}

// fakeControlPort answers the commands of controlSession on conn like Tor does, sends what
// follows GETINFO, and then closes the connection. The commands it got arrive on the channel.
func fakeControlPort(conn net.Conn, refuse bool, follow []string) <-chan string {
	commands := make(chan string, 16)
	go func() {
		defer close(commands)
		defer conn.Close()
		reader := bufio.NewReader(conn)
		for {
			line, err := reader.ReadString('\n')
			if err != nil {
				return
			}
			line = strings.TrimRight(line, "\r\n")
			commands <- line
			switch {
			case strings.HasPrefix(line, "AUTHENTICATE") && refuse:
				fmt.Fprint(conn, "515 Authentication failed\r\n")
				return
			case strings.HasPrefix(line, "GETINFO"):
				for _, reply := range follow {
					fmt.Fprint(conn, reply+"\r\n")
				}
				return
			default:
				fmt.Fprint(conn, "250 OK\r\n")
			}
		}
	}()
	return commands
}

func TestControlSessionLogsInTakesOwnershipAndFollows(t *testing.T) {
	p, events := newParser(t)
	client, server := net.Pipe()
	commands := fakeControlPort(server, false, []string{
		`250-status/bootstrap-phase=NOTICE BOOTSTRAP PROGRESS=45 TAG=loading_status SUMMARY="Loading"`,
		`250 OK`,
		`650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=100 TAG=done SUMMARY="Done"`,
	})
	if err := p.controlSession(client, "00ff"); err != nil {
		t.Fatalf("control session: %v", err)
	}
	var got []string
	for command := range commands {
		got = append(got, command)
	}
	want := []string{"AUTHENTICATE 00ff", "TAKEOWNERSHIP", "SETEVENTS STATUS_CLIENT", "GETINFO status/bootstrap-phase"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Errorf("commands %q, want %q", got, want)
	}
	expectStates(t, events(),
		session.Event{Type: session.EventDetail, Detail: "Tor · Bootstrapped 45%"},
		session.Event{Type: session.EventDetail},
		session.Event{Type: session.EventReady},
	)
}

func TestRefusedLoginEndsTor(t *testing.T) {
	p, events := newParser(t)
	client, server := net.Pipe()
	commands := fakeControlPort(server, true, nil)
	err := p.controlSession(client, "00ff")
	client.Close()
	if err == nil {
		t.Fatal("a refused login succeeded")
	}
	for range commands {
	}
	if got := p.reportedError(); got != "Tor control port login failed" {
		t.Errorf("error %q", got)
	}
	expectStates(t, events(), session.Event{Type: session.EventError, Message: "Tor control port login failed"})
}

func TestLostConnectionDoesNotEndTor(t *testing.T) {
	p, events := newParser(t)
	client, server := net.Pipe()
	server.Close() // the connection fails before Tor answers
	if err := p.controlSession(client, "00ff"); err == nil {
		t.Fatal("a failed connection succeeded")
	}
	if got := p.reportedError(); got != "" {
		t.Errorf("error %q: it will connect again", got)
	}
	expectStates(t, events())
}

func TestStartRunsTorWithTheTorrcAndItsOwner(t *testing.T) {
	t.Setenv("BPB_FAKE_TOR", "1")
	binary, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	cookie := filepath.Join(dir, "data", "control_auth_cookie")
	if err := os.MkdirAll(filepath.Dir(cookie), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cookie, []byte("stale"), 0o600); err != nil {
		t.Fatal(err)
	}
	slot := session.NewSlot()
	s, err := slot.Start("tor", func(id int) (*session.Session, error) {
		return Start(id, Options{
			Binary:      binary,
			DataDir:     filepath.Join(dir, "tor"),
			Torrc:       "SocksPort 0\n",
			ControlPort: 1, // nothing listens, and there is no cookie to log in with
			CookiePath:  cookie,
		})
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = slot.Stop() })

	if _, err := os.Stat(cookie); !os.IsNotExist(err) {
		t.Errorf("the cookie of the last run is still there: %v", err)
	}

	var seen []session.Event
	up := false
	deadline := time.Now().Add(10 * time.Second)
	for !up && time.Now().Before(deadline) {
		batch, ended := slot.Poll(s.ID, 200*time.Millisecond, 100)
		seen = append(seen, batch...)
		for _, event := range batch {
			up = up || (event.Type == session.EventLog && event.Line == "up")
		}
		if ended && !up {
			t.Fatalf("ended before it was up: %+v", seen)
		}
	}
	if !up {
		t.Fatalf("not up in time: %+v", seen)
	}
	if first := seen[0]; first.Type != session.EventDetail || first.Detail != "Tor · Bootstrapped 0%" {
		t.Errorf("first event %+v", first)
	}
	owner := fmt.Sprintf("__OwningControllerProcess %d", os.Getpid())
	found := false
	for _, event := range seen {
		found = found || (event.Type == session.EventLog && event.Line == owner)
	}
	if !found {
		t.Errorf("the torrc Tor ran with has no %q: %+v", owner, seen)
	}

	// Tor ignores its stdin: it must end by signal, not after the grace period.
	start := time.Now()
	if err := slot.Stop(); err != nil {
		t.Fatal(err)
	}
	if took := time.Since(start); took > 2*time.Second {
		t.Errorf("stop took %v", took)
	}
	rest, ended := slot.Poll(s.ID, time.Second, 100)
	if !ended || len(rest) == 0 || rest[len(rest)-1].Type != session.EventExited || rest[len(rest)-1].Message != "" {
		t.Errorf("after stop: %+v, ended %v", rest, ended)
	}
}
