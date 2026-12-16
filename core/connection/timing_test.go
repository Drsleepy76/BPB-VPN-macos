package connection

import (
	"regexp"
	"sync"
	"testing"
	"time"

	"bpb/core/session"
)

// timings collects the summaries Steps.Timing gets.
type timings struct {
	mu   sync.Mutex
	list []string
}

func (s *timings) add(summary string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.list = append(s.list, summary)
}

func (s *timings) all() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.list...)
}

func TestTimingNamesTheStartedStages(t *testing.T) {
	rec := &recorder{}
	exit := newFakeExit(rec)
	steps := exitSteps(rec, exit)
	got := &timings{}
	steps.Timing = got.add

	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	exit.send(session.Event{Type: session.EventReady})
	eventsUntil(t, m, Connected)
	stopWithin(t, m)

	summaries := got.all()
	if len(summaries) != 1 {
		t.Fatalf("summaries = %q, want exactly one", summaries)
	}
	pattern := regexp.MustCompile(`^Stopped in \S+ \(exit \S+, xray \S+, ssh \S+\)$`)
	if !pattern.MatchString(summaries[0]) {
		t.Fatalf("summary = %q", summaries[0])
	}
}

func TestTimingOmitsStagesThatNeverStarted(t *testing.T) {
	rec := &recorder{}
	steps := baseSteps(rec)
	steps.StartSSH, steps.StopSSH = nil, nil
	got := &timings{}
	steps.Timing = got.add

	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	eventsUntil(t, m, Connected)
	stopWithin(t, m)

	summaries := got.all()
	if len(summaries) != 1 {
		t.Fatalf("summaries = %q, want exactly one", summaries)
	}
	pattern := regexp.MustCompile(`^Stopped in \S+ \(xray \S+\)$`)
	if !pattern.MatchString(summaries[0]) {
		t.Fatalf("summary = %q, want only xray", summaries[0])
	}
}

func TestTimingIsBeforeTheLastEvent(t *testing.T) {
	steps := baseSteps(&recorder{})
	got := &timings{}
	steps.Timing = got.add

	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	eventsUntil(t, m, Connected)
	stopWithin(t, m)
	eventsUntil(t, m, Disconnected)

	if len(got.all()) != 1 {
		t.Fatalf("summaries = %q, want one by the time disconnected was seen", got.all())
	}
}

func TestNoTimingStepIsFine(t *testing.T) {
	m := New()
	if err := m.Start(baseSteps(&recorder{})); err != nil {
		t.Fatal(err)
	}
	eventsUntil(t, m, Connected)
	stopWithin(t, m)
	eventsUntil(t, m, Disconnected)
}

func TestFormatDuration(t *testing.T) {
	cases := map[time.Duration]string{
		0:                      "0ms",
		300 * time.Millisecond: "300ms",
		850*time.Millisecond + 400*time.Microsecond: "850ms",
		1234 * time.Millisecond:                     "1.234s",
	}
	for d, want := range cases {
		if got := formatDuration(d); got != want {
			t.Errorf("formatDuration(%v) = %q, want %q", d, got, want)
		}
	}
}
