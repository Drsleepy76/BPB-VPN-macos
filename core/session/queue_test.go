package session

import (
	"testing"
	"time"
)

func TestQueueDropsLogLinesBeforeStateChanges(t *testing.T) {
	q := NewQueue()
	q.Push(Event{Type: EventDetail, Detail: "first"})
	for i := 0; i < maxQueued+10; i++ {
		q.Push(Event{Type: EventLog, Line: "line"})
	}
	events, _ := q.Poll(0, 2*maxQueued, nil)
	if len(events) != maxQueued {
		t.Fatalf("%d events, want %d", len(events), maxQueued)
	}
	if events[0].Type != EventDetail {
		t.Fatalf("the detail was dropped: first event is %+v", events[0])
	}
}

func TestQueueDropsTheOldestEventWhenThereAreOnlyStateChanges(t *testing.T) {
	q := NewQueue()
	for i := 0; i < maxQueued+1; i++ {
		q.Push(Event{Type: EventStatus, Message: "m"})
	}
	events, _ := q.Poll(0, 2*maxQueued, nil)
	if len(events) != maxQueued {
		t.Fatalf("%d events, want %d", len(events), maxQueued)
	}
}

func TestQueuePollWaitsForAnEvent(t *testing.T) {
	q := NewQueue()
	go func() {
		time.Sleep(20 * time.Millisecond)
		q.Push(Event{Type: EventReady})
	}()
	events, ended := q.Poll(5*time.Second, 10, nil)
	if len(events) != 1 || events[0].Type != EventReady || ended {
		t.Fatalf("events %+v, ended %v", events, ended)
	}
}

func TestQueuePollTimesOutWithAnEmptyList(t *testing.T) {
	events, ended := NewQueue().Poll(10*time.Millisecond, 10, nil)
	if events == nil || len(events) != 0 || ended {
		t.Fatalf("events %#v, ended %v", events, ended)
	}
}

func TestQueueEndsOnceClosedAndRead(t *testing.T) {
	q := NewQueue()
	q.Push(Event{Type: EventExited})
	q.Close()
	q.Push(Event{Type: EventLog, Line: "too late"})
	events, ended := q.Poll(time.Second, 10, nil)
	if len(events) != 1 || events[0].Type != EventExited || !ended {
		t.Fatalf("events %+v, ended %v", events, ended)
	}
	events, ended = q.Poll(time.Second, 10, nil)
	if events == nil || len(events) != 0 || !ended {
		t.Fatalf("events %#v, ended %v", events, ended)
	}
}

func TestQueueLimitLeavesTheRest(t *testing.T) {
	q := NewQueue()
	for i := 0; i < 5; i++ {
		q.Push(Event{Type: EventLog, Line: string(rune('a' + i))})
	}
	events, ended := q.Poll(0, 2, nil)
	if len(events) != 2 || events[0].Line != "a" || events[1].Line != "b" || ended {
		t.Fatalf("events %+v, ended %v", events, ended)
	}
	events, _ = q.Poll(0, 10, nil)
	if len(events) != 3 || events[0].Line != "c" {
		t.Fatalf("rest %+v", events)
	}
}

func TestQueuePollStopsWhenCancelled(t *testing.T) {
	cancel := make(chan struct{})
	close(cancel)
	start := time.Now()
	events, ended := NewQueue().Poll(5*time.Second, 10, cancel)
	if len(events) != 0 || !ended {
		t.Fatalf("events %+v, ended %v", events, ended)
	}
	if time.Since(start) > time.Second {
		t.Fatal("a cancelled poll kept waiting")
	}
}
