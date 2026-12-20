// Package watch implements `sessiondrop watch`: a JSONL event stream that lives as long as the SSH
// connection that started it. No port, no daemonising (spec §2, §4).
package watch

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
	"github.com/escapeboy/sessiondrop/helper/internal/proto"
	"github.com/escapeboy/sessiondrop/helper/internal/store"
)

var (
	discover      = cc.Discover
	discoverEvery = 2 * time.Second
	pollEvery     = 250 * time.Millisecond
	pingEvery     = 15 * time.Second
)

// CmdWatch: sessiondrop watch. Ends when stdin reaches EOF, stdout cannot be written, or on a signal.
func CmdWatch(args []string) int {
	if len(args) != 0 {
		return proto.Fail(proto.ExitUsage, "usage: sessiondrop watch")
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGHUP, syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	if err := Run(ctx, os.Stdin, os.Stdout); err != nil {
		return proto.ExitIO
	}
	return proto.ExitOK
}

// Run streams events to out until ctx ends, in reaches EOF (nil error) or a write fails (error).
func Run(ctx context.Context, in io.Reader, out io.Writer) error {
	release, err := store.LockWatch()
	if err != nil {
		return err
	}
	defer release()

	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		_, _ = io.Copy(io.Discard, in)
		cancel()
	}()

	emit := func(e proto.Event) error {
		e.V = proto.ProtocolVersion
		e.Time = time.Now().UTC().Format(time.RFC3339)
		return proto.Print(out, e)
	}
	if err := emit(proto.Event{Type: "hello", Helper: proto.HelperVersion, Machine: store.Machine()}); err != nil {
		return err
	}

	announced := map[string]bool{}
	pollOutbox := func() error {
		items, err := store.ListOutbox(true)
		if err != nil {
			return nil
		}
		var fresh []proto.OutboxItem
		for _, it := range items {
			if !announced[it.ID] {
				announced[it.ID] = true
				fresh = append(fresh, it)
			}
		}
		if len(fresh) == 0 {
			return nil
		}
		return emit(proto.Event{Type: "outbox", Items: fresh})
	}
	var last string
	haveLast := false
	pollSessions := func() error {
		ss, err := discover()
		if err != nil {
			return nil
		}
		if ss == nil {
			ss = []proto.Session{}
		}
		b, _ := json.Marshal(ss)
		if haveLast && string(b) == last {
			return nil
		}
		haveLast, last = true, string(b)
		return emit(proto.Event{Type: "sessions", Sessions: ss})
	}

	if err := pollSessions(); err != nil {
		return err
	}
	if err := pollOutbox(); err != nil {
		return err
	}
	dT, oT, pT := time.NewTicker(discoverEvery), time.NewTicker(pollEvery), time.NewTicker(pingEvery)
	defer dT.Stop()
	defer oT.Stop()
	defer pT.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-oT.C:
			err = pollOutbox()
		case <-dT.C:
			err = pollSessions()
		case <-pT.C:
			err = emit(proto.Event{Type: "ping"})
		}
		if err != nil {
			return err
		}
	}
}
