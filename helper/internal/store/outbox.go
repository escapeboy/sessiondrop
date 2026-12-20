package store

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"syscall"
	"time"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

var idRe = regexp.MustCompile(`^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}$`)

func outboxDir() string { return filepath.Join(Home(), "outbox") }

func itemDir(id string) (string, error) {
	if !idRe.MatchString(id) {
		return "", fmt.Errorf("invalid item id %q", id)
	}
	return filepath.Join(outboxDir(), id), nil
}

// ---- watch lock (a live `sessiondrop watch` holds an exclusive flock on state/watch-<pid>.lock) ----

// LockWatch marks a live watch. release must be called when the watch ends.
func LockWatch() (release func(), err error) {
	if _, err := EnsureHome(); err != nil {
		return nil, err
	}
	p := filepath.Join(Home(), "state", fmt.Sprintf("watch-%d.lock", os.Getpid()))
	f, err := os.OpenFile(p, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		return nil, err
	}
	return func() {
		os.Remove(p)
		f.Close() // releases the lock
	}, nil
}

// WatchLive reports whether some watch process currently holds a lock.
func WatchLive() bool {
	matches, _ := filepath.Glob(filepath.Join(Home(), "state", "watch-*.lock"))
	for _, p := range matches {
		if lockHeld(p) {
			return true
		}
	}
	return false
}

func lockHeld(p string) bool {
	f, err := os.Open(p)
	if err != nil {
		return false
	}
	defer f.Close()
	err = syscall.Flock(int(f.Fd()), syscall.LOCK_SH|syscall.LOCK_NB)
	if err == nil {
		syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
		return false
	}
	return errors.Is(err, syscall.EWOULDBLOCK)
}

// ---- send ----

// Send copies each path into the outbox. status is "sent" if a live watch exists, else "queued".
func Send(paths []string, note string) (status string, items []proto.OutboxItem, err error) {
	if _, err := EnsureHome(); err != nil {
		return "", nil, err
	}
	sessKey, sessName := "", ""
	if s, e := identify(); e == nil && s != nil {
		sessKey, sessName = s.Key, s.Name
	}
	for _, p := range paths {
		it, e := sendOne(p, note, sessKey, sessName)
		if e != nil {
			return "", items, e
		}
		items = append(items, it)
	}
	status = "queued"
	if WatchLive() {
		status = "sent"
	}
	return status, items, nil
}

func sendOne(src, note, sessKey, sessName string) (it proto.OutboxItem, err error) {
	in, err := os.Open(src)
	if err != nil {
		return it, err
	}
	defer in.Close()
	st, err := in.Stat()
	if err != nil {
		return it, err
	}
	if !st.Mode().IsRegular() {
		return it, fmt.Errorf("%s: not a regular file", src)
	}
	if st.Size() > MaxFileSize {
		return it, fmt.Errorf("%s: larger than 2 GB", src)
	}
	if st.Size() > WarnFileSize {
		fmt.Fprintf(stderr, "%s (%s)\n", warnNote, src)
	}
	id := now().UTC().Format("20060102-150405") + "-" + randHex(4)
	tmp := filepath.Join(outboxDir(), ".tmp-"+id)
	if err := os.Mkdir(tmp, 0o700); err != nil {
		return it, err
	}
	defer os.RemoveAll(tmp)
	out, err := os.OpenFile(filepath.Join(tmp, "data"), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return it, err
	}
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(out, h), in)
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return it, err
	}
	it = proto.OutboxItem{
		ID: id, Session: sessKey, SessionName: sessName, Machine: Machine(),
		Name: SanitizeName(filepath.Base(src)), Size: n, SHA256: hex.EncodeToString(h.Sum(nil)),
		Note: note, CreatedAt: now().UTC().Format(time.RFC3339),
	}
	b, _ := json.Marshal(it)
	if err := os.WriteFile(filepath.Join(tmp, "meta.json"), b, 0o600); err != nil {
		return it, err
	}
	final := filepath.Join(outboxDir(), id)
	if err := os.Rename(tmp, final); err != nil {
		return it, err
	}
	logf("send", final)
	return it, nil
}

// CmdSend: sessiondrop send <path>... [--note <text>]
func CmdSend(args []string) int {
	fs := newFlagSet("send")
	note := fs.String("note", "", "note for the owner")
	paths, err := parseInterleaved(fs, args)
	if err != nil {
		return proto.ExitUsage
	}
	if len(paths) == 0 {
		return proto.Fail(proto.ExitUsage, "send: at least one path is required")
	}
	status, items, err := Send(paths, *note)
	if err != nil {
		return proto.Fail(proto.ExitIO, "send: %v", err)
	}
	ids := make([]string, len(items))
	for i, it := range items {
		ids[i] = it.ID
	}
	if err := proto.Print(stdout, map[string]any{"status": status, "items": ids}); err != nil {
		return proto.ExitIO
	}
	return proto.ExitOK
}

// ---- list / fetch / ack ----

func ackedAt(dir string) (time.Time, bool) {
	p := filepath.Join(dir, "acked")
	st, err := os.Stat(p)
	if err != nil {
		return time.Time{}, false
	}
	if b, err := os.ReadFile(p); err == nil {
		if t, err := time.Parse(time.RFC3339, string(b)); err == nil {
			return t, true
		}
	}
	return st.ModTime(), true
}

// ListOutbox returns outbox items sorted by id; unackedOnly drops acknowledged ones.
func ListOutbox(unackedOnly bool) ([]proto.OutboxItem, error) {
	ents, err := os.ReadDir(outboxDir())
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	var items []proto.OutboxItem
	for _, e := range ents {
		if !e.IsDir() || !idRe.MatchString(e.Name()) {
			continue
		}
		dir := filepath.Join(outboxDir(), e.Name())
		b, err := os.ReadFile(filepath.Join(dir, "meta.json"))
		if err != nil {
			continue
		}
		var it proto.OutboxItem
		if json.Unmarshal(b, &it) != nil {
			continue
		}
		_, it.Acked = ackedAt(dir)
		if unackedOnly && it.Acked {
			continue
		}
		items = append(items, it)
	}
	sort.Slice(items, func(i, j int) bool { return items[i].ID < items[j].ID })
	return items, nil
}

// CmdFetch: sessiondrop fetch <id> writes the file bytes to stdout. Errors go to stderr (stdout is data).
func CmdFetch(args []string) int {
	if len(args) != 1 {
		fmt.Fprintln(stderr, "usage: sessiondrop fetch <id>")
		return proto.ExitUsage
	}
	dir, err := itemDir(args[0])
	if err != nil {
		fmt.Fprintln(stderr, "fetch:", err)
		return proto.ExitUsage
	}
	f, err := os.Open(filepath.Join(dir, "data"))
	if err != nil {
		fmt.Fprintln(stderr, "fetch:", err)
		return proto.ExitIO
	}
	defer f.Close()
	if _, err := io.Copy(stdout, f); err != nil {
		fmt.Fprintln(stderr, "fetch:", err)
		return proto.ExitIO
	}
	logf("fetch", dir)
	return proto.ExitOK
}

// CmdAck: sessiondrop ack <id> marks an item received. Idempotent.
func CmdAck(args []string) int {
	if len(args) != 1 {
		return proto.Fail(proto.ExitUsage, "usage: sessiondrop ack <id>")
	}
	dir, err := itemDir(args[0])
	if err != nil {
		return proto.Fail(proto.ExitUsage, "ack: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "meta.json")); err != nil {
		return proto.Fail(proto.ExitIO, "ack: no such item %q", args[0])
	}
	if _, ok := ackedAt(dir); !ok {
		if err := os.WriteFile(filepath.Join(dir, "acked"), []byte(now().UTC().Format(time.RFC3339)), 0o600); err != nil {
			return proto.Fail(proto.ExitIO, "ack: %v", err)
		}
		logf("ack", dir)
	}
	_ = proto.Print(stdout, map[string]any{"id": args[0], "acked": true})
	return proto.ExitOK
}
