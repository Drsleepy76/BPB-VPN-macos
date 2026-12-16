package connection

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
)

func TestXrayStartFailure(t *testing.T) {
	rec := &recorder{}
	errBadConfig := errors.New("bad config")
	steps := baseSteps(rec)
	steps.StartXray = func(ctx context.Context) error {
		rec.add("xray start")
		return errBadConfig
	}
	steps.Failed = func(err error) {
		rec.add("failed:" + err.Error())
	}

	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}

	events := eventsUntil(t, m, Disconnected)
	if len(events) == 0 {
		t.Fatal("no events")
	}
	last := events[len(events)-1]
	if last.Error != errBadConfig.Error() {
		t.Fatalf("expected error %q, got %q", errBadConfig, last.Error)
	}

	want := []string{"ssh start", "xray start", "failed:bad config", "xray stop", "ssh stop"}
	if got := rec.list(); !slices.Equal(got, want) {
		t.Fatalf("calls = %v, want %v", got, want)
	}
}

func TestNormalStopNeverCallsFailed(t *testing.T) {
	rec := &recorder{}
	steps := baseSteps(rec)
	steps.Failed = func(err error) {
		t.Error("Failed was called during a normal stop")
	}

	m := New()
	if err := m.Start(steps); err != nil {
		t.Fatal(err)
	}
	eventsUntil(t, m, Connected)

	stopWithin(t, m)
	events := eventsUntil(t, m, Disconnected)
	if last := events[len(events)-1]; last.Error != "" {
		t.Fatalf("expected no error on stop, got %q", last.Error)
	}

	for _, call := range rec.list() {
		if strings.HasPrefix(call, "failed:") {
			t.Fatal("found failed: in calls")
		}
	}
}
