package xray

import (
	"context"
	"testing"
	"time"
)

func TestCancelSetCancelsEverythingRegistered(t *testing.T) {
	var set cancelSet // the zero value is ready to use
	first, cancelFirst := context.WithCancel(context.Background())
	defer cancelFirst()
	second, cancelSecond := context.WithCancel(context.Background())
	defer cancelSecond()
	set.add(cancelFirst)
	set.add(cancelSecond)

	set.cancelAll()
	set.cancelAll() // again is fine

	if first.Err() == nil || second.Err() == nil {
		t.Fatalf("first = %v, second = %v", first.Err(), second.Err())
	}
}

func TestCancelSetLeavesRemovedWorkAlone(t *testing.T) {
	var set cancelSet
	kept, cancelKept := context.WithCancel(context.Background())
	defer cancelKept()
	removed, cancelRemoved := context.WithCancel(context.Background())
	defer cancelRemoved()
	set.add(cancelKept)
	remove := set.add(cancelRemoved)
	remove()
	remove() // more than once is fine

	set.cancelAll()

	if kept.Err() == nil {
		t.Fatal("registered work was not cancelled")
	}
	if removed.Err() != nil {
		t.Fatal("removed work was cancelled")
	}
}

func TestStopCancelsWorkInFlight(t *testing.T) {
	c := NewController()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	remove := c.cancels.add(cancel)
	defer remove()

	if err := c.Stop(); err != nil {
		t.Fatal(err)
	}
	if ctx.Err() == nil {
		t.Fatal("Stop did not cancel the work in flight")
	}
}

func TestProbeContextEndsWithStop(t *testing.T) {
	c := NewController()
	ctx, release := c.probeContext()
	defer release()
	if ctx.Err() != nil {
		t.Fatalf("a new probe is already over: %v", ctx.Err())
	}

	if err := c.Stop(); err != nil {
		t.Fatal(err)
	}
	if ctx.Err() == nil {
		t.Fatal("Stop did not end the probe")
	}
}

func TestProbeContextEndsWithItsParentAndStopsNothing(t *testing.T) {
	c := NewController()
	parent, cancelParent := context.WithCancel(context.Background())
	ctx, release := c.probeContextFrom(parent)
	defer release()

	cancelParent()
	if ctx.Err() == nil {
		t.Fatal("the probe outlived its parent")
	}
	// Only the probe ended: a probe registered later is not cancelled by it.
	next, releaseNext := c.probeContext()
	defer releaseNext()
	if next.Err() != nil {
		t.Fatalf("ending one probe ended another: %v", next.Err())
	}
}

func TestMeasureDelayContextWithoutInstanceFails(t *testing.T) {
	c := NewController()
	if _, err := c.MeasureDelayContext(context.Background(), "http://127.0.0.1/"); err == nil {
		t.Fatal("a probe with no running instance succeeded")
	}
}

func TestIsRunningDoesNotWaitForAStartInProgress(t *testing.T) {
	c := NewController()
	c.mu.Lock() // what a start in progress holds
	result := make(chan bool, 1)
	go func() { result <- c.IsRunning() }()
	select {
	case running := <-result:
		if running {
			t.Error("a controller with no instance is running")
		}
	case <-time.After(time.Second):
		t.Error("IsRunning waited for the lock")
	}
	c.mu.Unlock()
}
