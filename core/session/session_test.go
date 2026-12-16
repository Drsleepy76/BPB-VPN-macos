package session

import (
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"testing"
	"time"

	"bpb/core/process"
)

// TestMain lets the test binary stand in for a program the core controls: the tests start it with
// BPB_FAKE_CHILD set to how it behaves.
func TestMain(m *testing.M) {
	switch os.Getenv("BPB_FAKE_CHILD") {
	case "":
		os.Exit(m.Run())
	case "stdin": // like Psiphon: it ends when its stdin closes
		fmt.Println("up")
		_, _ = io.Copy(io.Discard, os.Stdin)
	case "ignore-stdin": // like Tor: only a signal (or a kill) ends it
		fmt.Println("up")
		time.Sleep(time.Hour)
	case "fail": // it ends by itself
		fmt.Println("boom")
		os.Exit(3)
	}
}

// launch starts the stand-in as a session whose own last error is lastError.
func launch(t *testing.T, id int, mode string, signalStop bool, lastError string) *Session {
	t.Helper()
	t.Setenv("BPB_FAKE_CHILD", mode)
	binary, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	s := NewSession(id, "fake", "Fake")
	if signalStop {
		s.StopBySignal()
	}
	proc, err := process.Start(process.Options{
		Path:   binary,
		OnLine: func(line string) { s.Push(Event{Type: EventLog, Line: line}) },
	})
	if err != nil {
		t.Fatal(err)
	}
	s.Watch(proc, func() string { return lastError })
	return s
}

func startFake(t *testing.T, slot *Slot, mode string, signalStop bool, lastError string) *Session {
	t.Helper()
	s, err := slot.Start("fake", func(id int) (*Session, error) {
		return launch(t, id, mode, signalStop, lastError), nil
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = slot.Stop() })
	return s
}

// collect reads the session's events up to and including the first one that satisfies until.
func collect(t *testing.T, slot *Slot, session int, until func(Event) bool) []Event {
	t.Helper()
	var all []Event
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		batch, ended := slot.Poll(session, 200*time.Millisecond, 100)
		for _, event := range batch {
			all = append(all, event)
			if until(event) {
				return all
			}
		}
		if ended {
			t.Fatalf("the session ended before the awaited event: %+v", all)
		}
	}
	t.Fatalf("timed out; events so far: %+v", all)
	return nil
}

func ofType(eventType string) func(Event) bool {
	return func(e Event) bool { return e.Type == eventType }
}

func logLine(text string) func(Event) bool {
	return func(e Event) bool { return e.Type == EventLog && e.Line == text }
}

func TestStopClosesStdin(t *testing.T) {
	slot := NewSlot()
	s := startFake(t, slot, "stdin", false, "")
	collect(t, slot, s.ID, logLine("up"))

	start := time.Now()
	if err := slot.Stop(); err != nil {
		t.Fatal(err)
	}
	if took := time.Since(start); took > 2*time.Second {
		t.Errorf("stop took %v: the program did not end when its stdin closed", took)
	}
	rest := collect(t, slot, s.ID, ofType(EventExited))
	if last := rest[len(rest)-1]; last.Message != "" {
		t.Errorf("a stop the app asked for reported %q", last.Message)
	}
	if _, ended := slot.Poll(s.ID, time.Second, 10); !ended {
		t.Error("the session did not end")
	}
	if _, _, running := slot.State(); running {
		t.Error("still running after stop")
	}
	if s.Running() {
		t.Error("the session says it is running")
	}
}

func TestStopBySignalDoesNotWaitForStdin(t *testing.T) {
	slot := NewSlot()
	s := startFake(t, slot, "ignore-stdin", true, "")
	collect(t, slot, s.ID, logLine("up"))

	start := time.Now()
	if err := slot.Stop(); err != nil {
		t.Fatal(err)
	}
	// Closing stdin would have left the program running for the whole grace period (3s).
	if took := time.Since(start); took > 2*time.Second {
		t.Errorf("stop took %v", took)
	}
	rest := collect(t, slot, s.ID, ofType(EventExited))
	if last := rest[len(rest)-1]; last.Message != "" {
		t.Errorf("a stop the app asked for reported %q", last.Message)
	}
}

func TestStopOfARunningSessionTwice(t *testing.T) {
	slot := NewSlot()
	s := startFake(t, slot, "stdin", false, "")
	collect(t, slot, s.ID, logLine("up"))
	errs := make(chan error, 2)
	for i := 0; i < 2; i++ {
		go func() { errs <- slot.Stop() }()
	}
	for i := 0; i < 2; i++ {
		if err := <-errs; err != nil {
			t.Errorf("stop: %v", err)
		}
	}
}

func TestUnexpectedExitMessage(t *testing.T) {
	cases := []struct {
		name      string
		lastError string
		want      string
	}{
		{"its own error", "bad config", "bad config"},
		{"no error", "", "Fake stopped (code 3)"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			slot := NewSlot()
			s := startFake(t, slot, "fail", false, tc.lastError)
			events := collect(t, slot, s.ID, ofType(EventExited))
			if got := events[len(events)-1].Message; got != tc.want {
				t.Errorf("exited with %q, want %q", got, tc.want)
			}
		})
	}
}

func TestSlotRunsOneSessionAtATime(t *testing.T) {
	slot := NewSlot()
	first := startFake(t, slot, "stdin", false, "")
	collect(t, slot, first.ID, logLine("up"))

	_, err := slot.Start("fake", func(id int) (*Session, error) {
		t.Error("a second session was launched")
		return nil, errors.New("unreachable")
	})
	if err == nil || !strings.Contains(err.Error(), "fake is already running") {
		t.Fatalf("second start: %v", err)
	}
	name, id, running := slot.State()
	if !running || name != "fake" || id != first.ID {
		t.Errorf("state %q %d %v", name, id, running)
	}

	if err := slot.Stop(); err != nil {
		t.Fatal(err)
	}
	second := startFake(t, slot, "stdin", false, "")
	if second.ID == first.ID {
		t.Fatalf("both sessions are %d", first.ID)
	}
	// The one before it can still be read to its end.
	events, ended := slot.Poll(first.ID, time.Second, 100)
	if !ended || len(events) == 0 || events[len(events)-1].Type != EventExited {
		t.Errorf("first session: events %+v, ended %v", events, ended)
	}
}

func TestSlotStartFailureLeavesItFree(t *testing.T) {
	slot := NewSlot()
	if _, err := slot.Start("fake", func(int) (*Session, error) { return nil, errors.New("no binary") }); err == nil {
		t.Fatal("a failed launch was accepted")
	}
	if _, _, running := slot.State(); running {
		t.Error("running after a failed launch")
	}
	startFake(t, slot, "stdin", false, "")
}

func TestSlotWithoutASession(t *testing.T) {
	slot := NewSlot()
	if err := slot.Stop(); err != nil {
		t.Errorf("stop: %v", err)
	}
	if _, _, running := slot.State(); running {
		t.Error("running")
	}
	events, ended := slot.Poll(3, 0, 10)
	if events == nil || len(events) != 0 || !ended {
		t.Fatalf("events %#v, ended %v", events, ended)
	}
}

func TestSlotCancelEndsPolls(t *testing.T) {
	slot := NewSlot()
	s := startFake(t, slot, "stdin", false, "")
	collect(t, slot, s.ID, logLine("up"))
	slot.Cancel()
	slot.Cancel() // more than once is fine
	start := time.Now()
	events, ended := slot.Poll(s.ID, 5*time.Second, 10)
	if len(events) != 0 || !ended || time.Since(start) > time.Second {
		t.Fatalf("events %+v, ended %v after %v", events, ended, time.Since(start))
	}
}
