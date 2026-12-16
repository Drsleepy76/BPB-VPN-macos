package connection

import (
	"encoding/json"
	"testing"
	"time"
)

func connectedAt(n int64) Event { return Event{State: Connected, ConnectedAt: n} }

func TestQueueKeepsOrder(t *testing.T) {
	q := NewQueue()
	for i := int64(1); i <= 3; i++ {
		q.Push(connectedAt(i))
	}
	events, cancelled := q.Poll(time.Second, 10, nil)
	if cancelled || len(events) != 3 {
		t.Fatalf("events = %v, cancelled = %v", events, cancelled)
	}
	for i, e := range events {
		if e.ConnectedAt != int64(i+1) {
			t.Fatalf("event %d = %+v", i, e)
		}
	}
}

func TestQueueLimit(t *testing.T) {
	q := NewQueue()
	for i := int64(1); i <= 3; i++ {
		q.Push(connectedAt(i))
	}
	first, _ := q.Poll(time.Second, 2, nil)
	if len(first) != 2 {
		t.Fatalf("first = %v", first)
	}
	second, _ := q.Poll(time.Second, 2, nil)
	if len(second) != 1 || second[0].ConnectedAt != 3 {
		t.Fatalf("second = %v", second)
	}
}

func TestQueueReplacesDetailOnlyChanges(t *testing.T) {
	q := NewQueue()
	q.Push(Event{State: Connecting, Detail: "a"})
	q.Push(Event{State: Connecting, Detail: "b"})
	q.Push(Event{State: Connected})
	events, _ := q.Poll(time.Second, 10, nil)
	if len(events) != 2 || events[0].Detail != "b" || events[1].State != Connected {
		t.Fatalf("events = %+v", events)
	}
}

func TestQueuePollTimeout(t *testing.T) {
	events, cancelled := NewQueue().Poll(20*time.Millisecond, 10, nil)
	if events == nil || len(events) != 0 || cancelled {
		t.Fatalf("events = %#v, cancelled = %v", events, cancelled)
	}
}

func TestQueuePollWakesOnPush(t *testing.T) {
	q := NewQueue()
	result := make(chan []Event, 1)
	go func() {
		events, _ := q.Poll(2*time.Second, 10, nil)
		result <- events
	}()
	time.Sleep(10 * time.Millisecond)
	q.Push(connectedAt(7))
	select {
	case events := <-result:
		if len(events) != 1 || events[0].ConnectedAt != 7 {
			t.Fatalf("events = %+v", events)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Poll did not return after a push")
	}
}

func TestQueueCancel(t *testing.T) {
	cancel := make(chan struct{})
	close(cancel)
	start := time.Now()
	events, cancelled := NewQueue().Poll(time.Second, 10, cancel)
	if !cancelled || events == nil || len(events) != 0 {
		t.Fatalf("events = %#v, cancelled = %v", events, cancelled)
	}
	if time.Since(start) > 500*time.Millisecond {
		t.Fatal("Poll did not return at once")
	}
}

func TestQueueKeepsNewest256(t *testing.T) {
	q := NewQueue()
	for i := int64(1); i <= 300; i++ {
		q.Push(connectedAt(i))
	}
	events, _ := q.Poll(time.Second, 1000, nil)
	if len(events) != 256 || events[0].ConnectedAt != 45 || events[255].ConnectedAt != 300 {
		t.Fatalf("got %d events, first %d, last %d", len(events), events[0].ConnectedAt, events[len(events)-1].ConnectedAt)
	}
}

func TestEventJSON(t *testing.T) {
	encoded, err := json.Marshal(Event{State: Connected, ConnectedAt: 5})
	if err != nil {
		t.Fatal(err)
	}
	if string(encoded) != `{"state":"connected","connectedAt":5}` {
		t.Fatalf("encoded = %s", encoded)
	}
}
