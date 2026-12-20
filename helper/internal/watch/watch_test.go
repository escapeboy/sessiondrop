package watch

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
	"github.com/escapeboy/sessiondrop/helper/internal/store"
)

type harness struct {
	t      *testing.T
	events chan proto.Event
	inW    *io.PipeWriter
	done   chan error
	cancel context.CancelFunc
}

func start(t *testing.T) *harness {
	t.Helper()
	t.Setenv("SESSIONDROP_HOME", filepath.Join(t.TempDir(), "home"))
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	ctx, cancel := context.WithCancel(context.Background())
	h := &harness{t: t, events: make(chan proto.Event, 100), inW: inW, done: make(chan error, 1), cancel: cancel}
	go func() {
		h.done <- Run(ctx, inR, outW)
		outW.Close()
	}()
	go func() {
		sc := bufio.NewScanner(outR)
		for sc.Scan() {
			var e proto.Event
			if err := json.Unmarshal(sc.Bytes(), &e); err == nil {
				h.events <- e
			}
		}
		close(h.events)
	}()
	t.Cleanup(func() { cancel(); inW.Close() })
	return h
}

func (h *harness) next(typ string, within time.Duration) (proto.Event, bool) {
	h.t.Helper()
	timeout := time.After(within)
	for {
		select {
		case e, ok := <-h.events:
			if !ok {
				return proto.Event{}, false
			}
			if e.Type == typ {
				return e, true
			}
		case <-timeout:
			return proto.Event{}, false
		}
	}
}

func writeFile(t *testing.T, content string) string {
	p := filepath.Join(t.TempDir(), "f.txt")
	os.WriteFile(p, []byte(content), 0o644)
	return p
}

func TestHelloSessionsAndOutboxLatency(t *testing.T) {
	discover = func() ([]proto.Session, error) { return []proto.Session{{Key: "s_1", Name: "a"}}, nil }
	pollEvery = 250 * time.Millisecond
	h := start(t)
	if e, ok := h.next("hello", 2*time.Second); !ok || e.V != 1 || e.Machine == "" {
		t.Fatalf("no hello: %+v", e)
	}
	if e, ok := h.next("sessions", 2*time.Second); !ok || len(e.Sessions) != 1 {
		t.Fatalf("no sessions: %+v", e)
	}
	begin := time.Now()
	status, items, err := store.Send([]string{writeFile(t, "data")}, "n")
	if err != nil || status != "sent" {
		t.Fatalf("send: %v %q", err, status)
	}
	e, ok := h.next("outbox", 2*time.Second)
	lat := time.Since(begin)
	if !ok || len(e.Items) != 1 || e.Items[0].ID != items[0].ID {
		t.Fatalf("no outbox event within 2s: %+v", e)
	}
	t.Logf("outbox event %s after send", lat)
	if lat >= 2*time.Second {
		t.Errorf("latency %s", lat)
	}
}

func TestQueuedItemDeliveredOnNextWatch(t *testing.T) {
	discover = func() ([]proto.Session, error) { return nil, nil }
	t.Setenv("SESSIONDROP_HOME", filepath.Join(t.TempDir(), "home"))
	status, items, err := store.Send([]string{writeFile(t, "queued")}, "")
	if err != nil || status != "queued" {
		t.Fatalf("send: %v %q", err, status)
	}
	// start() would reset SESSIONDROP_HOME, so run inline with the same home.
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	go func() { Run(context.Background(), inR, outW); outW.Close() }()
	defer inW.Close()
	sc := bufio.NewScanner(outR)
	deadline := time.After(2 * time.Second)
	got := make(chan proto.Event, 1)
	go func() {
		for sc.Scan() {
			var e proto.Event
			json.Unmarshal(sc.Bytes(), &e)
			if e.Type == "outbox" {
				got <- e
				return
			}
		}
	}()
	select {
	case e := <-got:
		if len(e.Items) != 1 || e.Items[0].ID != items[0].ID {
			t.Errorf("wrong items %+v", e.Items)
		}
	case <-deadline:
		t.Fatal("queued item not delivered on watch start")
	}
}

func TestSessionsOnlyOnChange(t *testing.T) {
	var mu sync.Mutex
	cur := []proto.Session{{Key: "s_1"}}
	discover = func() ([]proto.Session, error) { mu.Lock(); defer mu.Unlock(); return cur, nil }
	oldD := discoverEvery
	discoverEvery = 30 * time.Millisecond
	defer func() { discoverEvery = oldD }()
	h := start(t)
	if _, ok := h.next("sessions", time.Second); !ok {
		t.Fatal("no initial sessions")
	}
	if e, ok := h.next("sessions", 300*time.Millisecond); ok {
		t.Fatalf("repeated sessions event without change: %+v", e)
	}
	mu.Lock()
	cur = []proto.Session{{Key: "s_1"}, {Key: "s_2"}}
	mu.Unlock()
	if e, ok := h.next("sessions", time.Second); !ok || len(e.Sessions) != 2 {
		t.Fatalf("change not reported: %+v", e)
	}
}

func TestPing(t *testing.T) {
	discover = func() ([]proto.Session, error) { return nil, nil }
	old := pingEvery
	pingEvery = 50 * time.Millisecond
	defer func() { pingEvery = old }()
	h := start(t)
	if _, ok := h.next("ping", time.Second); !ok {
		t.Fatal("no ping")
	}
}

func TestExitsOnStdinEOF(t *testing.T) {
	discover = func() ([]proto.Session, error) { return nil, nil }
	h := start(t)
	h.next("hello", time.Second)
	h.inW.Close()
	select {
	case err := <-h.done:
		if err != nil {
			t.Errorf("err %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("watch did not exit on stdin EOF")
	}
	if store.WatchLive() {
		t.Errorf("lock still held after exit")
	}
}

func TestExitsOnStdoutFailure(t *testing.T) {
	discover = func() ([]proto.Session, error) { return nil, nil }
	t.Setenv("SESSIONDROP_HOME", filepath.Join(t.TempDir(), "home"))
	oldP := pingEvery
	pingEvery = 20 * time.Millisecond
	defer func() { pingEvery = oldP }()
	inR, inW := io.Pipe()
	defer inW.Close()
	outR, outW := io.Pipe()
	outR.Close() // the peer is gone: every write fails
	done := make(chan error, 1)
	go func() { done <- Run(context.Background(), inR, outW) }()
	select {
	case err := <-done:
		if err == nil {
			t.Errorf("expected write error")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("watch did not exit on stdout failure")
	}
}
