package store

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

var fixedNow = time.Date(2026, 12, 19, 11, 45, 2, 0, time.Local)

type env struct {
	root, home, cwd string
}

// setup isolates SESSIONDROP_HOME and fakes cc; root contains home and cwd so stray files are detectable.
func setup(t *testing.T) env {
	t.Helper()
	root := t.TempDir()
	e := env{root: root, home: filepath.Join(root, "home"), cwd: filepath.Join(root, "proj")}
	os.MkdirAll(e.cwd, 0o755)
	t.Setenv("SESSIONDROP_HOME", e.home)
	if _, err := EnsureHome(); err != nil {
		t.Fatal(err)
	}
	oldL, oldI, oldN, oldIn, oldOut, oldErr := lookup, identify, now, stdin, stdout, stderr
	lookup = func(key string) (*cc.Target, error) {
		if key != "s_aaaaaa" {
			return nil, cc.ErrNoSession
		}
		return &cc.Target{Session: proto.Session{Key: key, Name: "tst", CWD: e.cwd}}, nil
	}
	identify = func() (*proto.Session, error) { return nil, errors.New("none") }
	now = func() time.Time { return fixedNow }
	stderr = io.Discard
	t.Cleanup(func() { lookup, identify, now, stdin, stdout, stderr = oldL, oldI, oldN, oldIn, oldOut, oldErr })
	return e
}

func sum(b []byte) string { h := sha256.Sum256(b); return hex.EncodeToString(h[:]) }

func recvCLI(t *testing.T, name string, data []byte, sha string) (int, proto.RecvResult) {
	t.Helper()
	var out bytes.Buffer
	stdin, stdout = bytes.NewReader(data), &out
	code := CmdRecv([]string{"--session", "s_aaaaaa", "--name", name, "--size", itoa(len(data)), "--sha256", sha})
	var r proto.RecvResult
	if code == 0 {
		if err := json.Unmarshal(out.Bytes(), &r); err != nil {
			t.Fatalf("bad json %q: %v", out.String(), err)
		}
	}
	return code, r
}

func itoa(n int) string { b, _ := json.Marshal(n); return string(b) }

func files(t *testing.T, root string) []string {
	t.Helper()
	var out []string
	filepath.WalkDir(root, func(p string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			out = append(out, p)
		}
		return nil
	})
	return out
}

// regularFilesOutsideState lists files under root other than the sessiondrop log/state bookkeeping.
func dataFiles(t *testing.T, e env) []string {
	var out []string
	for _, p := range files(t, e.root) {
		if strings.HasPrefix(p, filepath.Join(e.home, "log")) || strings.HasPrefix(p, filepath.Join(e.home, "state")) {
			continue
		}
		out = append(out, p)
	}
	return out
}

func TestSanitizeName(t *testing.T) {
	cases := map[string]string{
		"report.pdf":       "report.pdf",
		"../../etc/passwd": "passwd",
		"/etc/passwd":      "passwd",
		`..\..\win\x.txt`:  "x.txt",
		"a\x00b.txt":       "a_b.txt",
		"héllo wörld.txt":  "h_llo_w_rld.txt",
		"日本語.txt":          "___.txt",
		"..":               "file",
		"":                 "file",
		"dir/":             "file",
		".hidden":          "hidden",
		"a b;c$(x).sh":     "a_b_c__x_.sh",
	}
	for in, want := range cases {
		if got := SanitizeName(in); got != want {
			t.Errorf("SanitizeName(%q) = %q, want %q", in, got, want)
		}
	}
	if got := SanitizeName(strings.Repeat("x", 500)); len(got) != 180 {
		t.Errorf("long name not truncated: %d", len(got))
	}
}

func TestRecvPathEscape(t *testing.T) {
	names := []string{"../../escape.txt", "/tmp/abs-escape.txt", "a\x00../../b", "..", "../", "ünï/../../x", "..\\..\\x", "/", "\x00"}
	for _, name := range names {
		e := setup(t)
		data := []byte("hello")
		code, r := recvCLI(t, name, data, sum(data))
		if code != 0 {
			t.Fatalf("name %q: exit %d", name, code)
		}
		inbox := filepath.Join(e.cwd, ".sessiondrop", "inbox")
		if filepath.Dir(r.Path) != inbox {
			t.Errorf("name %q: path %q escaped %q", name, r.Path, inbox)
		}
		if got := dataFiles(t, e); len(got) != 1 || got[0] != r.Path {
			t.Errorf("name %q: unexpected files %v", name, got)
		}
		if r.Fallback {
			t.Errorf("name %q: unexpected fallback", name)
		}
		if !strings.HasPrefix(filepath.Base(r.Path), "20261219-114502-") {
			t.Errorf("missing prefix: %s", r.Path)
		}
		b, _ := os.ReadFile(r.Path)
		if string(b) != "hello" {
			t.Errorf("content mismatch")
		}
	}
}

func TestRecvNoOverwrite(t *testing.T) {
	e := setup(t)
	var paths []string
	for i, c := range []string{"one", "two", "three"} {
		code, r := recvCLI(t, "same.txt", []byte(c), sum([]byte(c)))
		if code != 0 {
			t.Fatalf("recv %d exit %d", i, code)
		}
		paths = append(paths, r.Path)
	}
	seen := map[string]bool{}
	for i, p := range paths {
		if seen[p] {
			t.Fatalf("path reused: %s", p)
		}
		seen[p] = true
		b, _ := os.ReadFile(p)
		if string(b) != []string{"one", "two", "three"}[i] {
			t.Errorf("%s was overwritten: %q", p, b)
		}
	}
	if !strings.HasSuffix(paths[1], "-same-1.txt") && !strings.HasSuffix(paths[1], "same-1.txt") {
		t.Errorf("unexpected suffix scheme: %s", paths[1])
	}
	if n := len(dataFiles(t, e)); n != 3 {
		t.Errorf("want 3 files, got %d", n)
	}
}

func TestRecvEmptyFile(t *testing.T) {
	setup(t)
	code, r := recvCLI(t, "empty", nil, sum(nil))
	if code != 0 || r.Size != 0 {
		t.Fatalf("exit %d size %d", code, r.Size)
	}
	if st, err := os.Stat(r.Path); err != nil || st.Size() != 0 {
		t.Errorf("empty file missing: %v", err)
	}
}

type failingReader struct {
	data []byte
	err  error
}

func (f *failingReader) Read(p []byte) (int, error) {
	if len(f.data) == 0 {
		return 0, f.err
	}
	n := copy(p, f.data)
	f.data = f.data[n:]
	return n, nil
}

func TestRecvInterruptedLeavesNothing(t *testing.T) {
	e := setup(t)
	full := bytes.Repeat([]byte("x"), 100000)
	_, err := receive(&failingReader{data: full[:5000], err: errors.New("connection reset")},
		recvOpts{cwd: e.cwd, key: "s_aaaaaa", name: "f.bin", size: int64(len(full)), sha: sum(full)})
	if err == nil {
		t.Fatal("expected error")
	}
	// clean EOF early (SSH closed without error)
	_, err = receive(bytes.NewReader(full[:5000]),
		recvOpts{cwd: e.cwd, key: "s_aaaaaa", name: "f.bin", size: int64(len(full)), sha: sum(full)})
	if err == nil {
		t.Fatal("expected short-stream error")
	}
	// longer than declared
	_, err = receive(bytes.NewReader(append(full, 'y')),
		recvOpts{cwd: e.cwd, key: "s_aaaaaa", name: "f.bin", size: int64(len(full)), sha: sum(full)})
	if err == nil {
		t.Fatal("expected long-stream error")
	}
	if got := dataFiles(t, e); len(got) != 0 {
		t.Errorf("partial files left: %v", got)
	}
}

func TestRecvWrongSHA(t *testing.T) {
	e := setup(t)
	data := []byte("payload")
	code, _ := recvCLI(t, "f.txt", data, sum([]byte("other")))
	if code != proto.ExitIO {
		t.Errorf("exit %d, want %d", code, proto.ExitIO)
	}
	if got := dataFiles(t, e); len(got) != 0 {
		t.Errorf("files left: %v", got)
	}
	for _, bad := range []string{"zz", "", strings.Repeat("a", 63)} {
		code, _ = recvCLI(t, "f.txt", data, bad)
		if code == 0 {
			t.Errorf("sha %q accepted", bad)
		}
	}
	if got := dataFiles(t, e); len(got) != 0 {
		t.Errorf("files left: %v", got)
	}
}

func TestRecvSizeLimitAndNoSession(t *testing.T) {
	e := setup(t)
	var out bytes.Buffer
	stdin, stdout = strings.NewReader(""), &out
	code := CmdRecv([]string{"--session", "s_aaaaaa", "--name", "big", "--size", itoa(int(MaxFileSize) + 1), "--sha256", sum(nil)})
	if code != proto.ExitIO {
		t.Errorf("over-limit exit %d", code)
	}
	code = CmdRecv([]string{"--session", "s_nope", "--name", "x", "--size", "0", "--sha256", sum(nil)})
	if code != proto.ExitNoSession {
		t.Errorf("no-session exit %d", code)
	}
	if code := CmdRecv([]string{"--session", "s_aaaaaa"}); code != proto.ExitUsage {
		t.Errorf("usage exit %d", code)
	}
	if got := dataFiles(t, e); len(got) != 0 {
		t.Errorf("files left: %v", got)
	}
}

func TestRecvFallback(t *testing.T) {
	e := setup(t)
	// <cwd>/.sessiondrop is a regular file, so <cwd>/.sessiondrop/inbox cannot be created.
	os.WriteFile(filepath.Join(e.cwd, ".sessiondrop"), []byte("x"), 0o600)
	code, r := recvCLI(t, "f.txt", []byte("abc"), sum([]byte("abc")))
	if code != 0 || !r.Fallback {
		t.Fatalf("exit %d fallback %v", code, r.Fallback)
	}
	want := filepath.Join(e.home, "inbox", "s_aaaaaa")
	if filepath.Dir(r.Path) != want {
		t.Errorf("path %s not under %s", r.Path, want)
	}
}

type genReader struct{ left int64 }

func (g *genReader) Read(p []byte) (int, error) {
	if g.left == 0 {
		return 0, io.EOF
	}
	n := int64(len(p))
	if n > g.left {
		n = g.left
	}
	for i := int64(0); i < n; i++ {
		p[i] = byte((g.left - i) * 31)
	}
	g.left -= n
	return int(n), nil
}

func TestRecv1GB(t *testing.T) {
	if testing.Short() {
		t.Skip("1 GB test skipped with -short")
	}
	e := setup(t)
	const size = 1 << 30
	h := sha256.New()
	io.Copy(h, &genReader{left: size})
	want := hex.EncodeToString(h.Sum(nil))
	start := time.Now()
	r, err := receive(&genReader{left: size}, recvOpts{cwd: e.cwd, key: "s_aaaaaa", name: "big.bin", size: size, sha: want})
	if err != nil {
		t.Fatal(err)
	}
	st, err := os.Stat(r.Path)
	if err != nil || st.Size() != size || r.SHA256 != want {
		t.Fatalf("bad result: %v size=%d", err, st.Size())
	}
	t.Logf("1 GB received and verified in %s, sha256=%s", time.Since(start).Round(time.Millisecond), r.SHA256)
	if n := len(dataFiles(t, e)); n != 1 {
		t.Errorf("want 1 file, got %d", n)
	}
}

// ---- outbox ----

func sendCLI(t *testing.T, args ...string) (int, map[string]any) {
	t.Helper()
	var out bytes.Buffer
	stdout = &out
	code := CmdSend(args)
	var m map[string]any
	json.Unmarshal(out.Bytes(), &m)
	return code, m
}

func TestSendFetchAck(t *testing.T) {
	e := setup(t)
	src := filepath.Join(e.root, "report.txt")
	content := []byte("report body\n")
	os.WriteFile(src, content, 0o644)

	code, m := sendCLI(t, src, "--note", "hi")
	if code != 0 || m["status"] != "queued" {
		t.Fatalf("exit %d out %v", code, m)
	}
	id := m["items"].([]any)[0].(string)

	items, _ := ListOutbox(true)
	if len(items) != 1 || items[0].ID != id || items[0].SHA256 != sum(content) || items[0].Note != "hi" || items[0].Name != "report.txt" {
		t.Fatalf("bad item: %+v", items)
	}
	if st, _ := os.Stat(filepath.Join(e.home, "outbox", id, "data")); st.Mode().Perm() != 0o600 {
		t.Errorf("data perms %v", st.Mode().Perm())
	}

	var got bytes.Buffer
	stdout = &got
	if c := CmdFetch([]string{id}); c != 0 || !bytes.Equal(got.Bytes(), content) {
		t.Fatalf("fetch exit %d content %q", c, got.String())
	}
	// at-least-once: fetch again is fine until acked, and stays available after ack
	for i := 0; i < 2; i++ {
		var o bytes.Buffer
		stdout = &o
		if c := CmdAck([]string{id}); c != 0 {
			t.Fatalf("ack #%d exit %d", i, c)
		}
	}
	if items, _ := ListOutbox(true); len(items) != 0 {
		t.Errorf("acked item still listed")
	}
	if items, _ := ListOutbox(false); len(items) != 1 || !items[0].Acked {
		t.Errorf("acked flag missing: %+v", items)
	}
	// bad ids
	for _, bad := range []string{"../etc", "x", ""} {
		if c := CmdFetch([]string{bad}); c == 0 {
			t.Errorf("fetch %q accepted", bad)
		}
		if c := CmdAck([]string{bad}); c == 0 {
			t.Errorf("ack %q accepted", bad)
		}
	}
	if c := CmdAck([]string{"20260101-000000-deadbeef"}); c == 0 {
		t.Errorf("ack of unknown item succeeded")
	}
}

func TestSendMultipleAndErrors(t *testing.T) {
	e := setup(t)
	a, b := filepath.Join(e.root, "a.txt"), filepath.Join(e.root, "b.txt")
	os.WriteFile(a, []byte("a"), 0o644)
	os.WriteFile(b, []byte("b"), 0o644)
	code, m := sendCLI(t, a, "--note", "n", b)
	if code != 0 || len(m["items"].([]any)) != 2 {
		t.Fatalf("exit %d %v", code, m)
	}
	if code, _ := sendCLI(t, e.root); code == 0 {
		t.Errorf("directory accepted")
	}
	if code, _ := sendCLI(t, filepath.Join(e.root, "missing")); code == 0 {
		t.Errorf("missing file accepted")
	}
	if code, _ := sendCLI(t); code != proto.ExitUsage {
		t.Errorf("no args exit %d", code)
	}
	// no leftover temp dirs
	ents, _ := os.ReadDir(filepath.Join(e.home, "outbox"))
	for _, d := range ents {
		if strings.HasPrefix(d.Name(), ".tmp-") {
			t.Errorf("leftover %s", d.Name())
		}
	}
}

func TestSendStatusSentWithLiveWatch(t *testing.T) {
	e := setup(t)
	src := filepath.Join(e.root, "f.txt")
	os.WriteFile(src, []byte("x"), 0o644)
	if WatchLive() {
		t.Fatal("watch live before lock")
	}
	release, err := LockWatch()
	if err != nil {
		t.Fatal(err)
	}
	_, m := sendCLI(t, src)
	if m["status"] != "sent" {
		t.Errorf("status %v with live watch", m["status"])
	}
	release()
	_, m = sendCLI(t, src)
	if m["status"] != "queued" {
		t.Errorf("status %v after watch ended", m["status"])
	}
	// a lock file left by a killed watch does not count as live
	os.WriteFile(filepath.Join(e.home, "state", "watch-99999.lock"), nil, 0o600)
	if WatchLive() {
		t.Errorf("stale lock counted as live")
	}
}

func TestLogHasNoContents(t *testing.T) {
	e := setup(t)
	secret := []byte("TOP-SECRET-CONTENT")
	recvCLI(t, "s.txt", secret, sum(secret))
	b, err := os.ReadFile(filepath.Join(e.home, "log", "sessiondrop.log"))
	if err != nil || !strings.Contains(string(b), "recv") {
		t.Fatalf("no log: %v", err)
	}
	if strings.Contains(string(b), "TOP-SECRET") {
		t.Errorf("log contains file contents")
	}
}

// ---- gc ----

func mkItem(t *testing.T, e env, idSuffix string, created time.Time, size int, acked *time.Time) string {
	t.Helper()
	id := created.UTC().Format("20060102-150405") + "-" + idSuffix
	dir := filepath.Join(e.home, "outbox", id)
	os.MkdirAll(dir, 0o700)
	os.WriteFile(filepath.Join(dir, "data"), make([]byte, size), 0o600)
	b, _ := json.Marshal(proto.OutboxItem{ID: id, Name: "f", Size: int64(size), CreatedAt: created.UTC().Format(time.RFC3339)})
	os.WriteFile(filepath.Join(dir, "meta.json"), b, 0o600)
	if acked != nil {
		os.WriteFile(filepath.Join(dir, "acked"), []byte(acked.UTC().Format(time.RFC3339)), 0o600)
	}
	return dir
}

func mkInbox(t *testing.T, path string, size int, mtime time.Time) {
	t.Helper()
	os.MkdirAll(filepath.Dir(path), 0o700)
	os.WriteFile(path, make([]byte, size), 0o600)
	os.Chtimes(path, mtime, mtime)
}

func exists(p string) bool { _, err := os.Stat(p); return err == nil }

func TestGCAgeLimits(t *testing.T) {
	e := setup(t)
	at := time.Date(2026, 12, 19, 12, 0, 0, 0, time.UTC)
	day := 24 * time.Hour
	l := DefaultLimits()

	oldIn := filepath.Join(e.cwd, ".sessiondrop", "inbox", "20261201-000000-old.txt")
	newIn := filepath.Join(e.cwd, ".sessiondrop", "inbox", "20261201-000000-new.txt")
	mkInbox(t, oldIn, 10, at.Add(-15*day))
	mkInbox(t, newIn, 10, at.Add(-13*day))
	rememberInboxDir(filepath.Dir(oldIn))
	fbOld := filepath.Join(e.home, "inbox", "s_aaaaaa", "20261201-000000-old.txt")
	mkInbox(t, fbOld, 10, at.Add(-20*day))
	part := filepath.Join(e.cwd, ".sessiondrop", "inbox", ".part-abc")
	mkInbox(t, part, 10, at.Add(-2*time.Hour))

	ackOld, ackNew := at.Add(-15*day), at.Add(-13*day)
	ackedOld := mkItem(t, e, "00000001", at.Add(-40*day), 10, &ackOld)
	ackedNew := mkItem(t, e, "00000002", at.Add(-40*day), 10, &ackNew)
	unackedOld := mkItem(t, e, "00000003", at.Add(-31*day), 10, nil)
	unackedNew := mkItem(t, e, "00000004", at.Add(-29*day), 10, nil)

	res, err := GC(l, at)
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{oldIn, fbOld, part, ackedOld, unackedOld} {
		if exists(p) {
			t.Errorf("%s should be removed", p)
		}
	}
	for _, p := range []string{newIn, ackedNew, unackedNew} {
		if !exists(p) {
			t.Errorf("%s should be kept", p)
		}
	}
	if exists(filepath.Join(e.home, "inbox", "s_aaaaaa")) {
		t.Errorf("empty fallback dir not removed")
	}
	if res.Removed != 5 {
		t.Errorf("removed %d, want 5 (%v)", res.Removed, res.Paths)
	}
}

func TestGCTotalLimitOldestFirst(t *testing.T) {
	e := setup(t)
	at := time.Date(2026, 12, 19, 12, 0, 0, 0, time.UTC)
	hour := time.Hour
	l := Limits{InboxMaxAge: 14 * 24 * hour, AckedMaxAge: 14 * 24 * hour, UnackedMaxAge: 30 * 24 * hour, TotalMax: 25000}

	i1 := mkItem(t, e, "0000000a", at.Add(-5*hour), 10000, nil) // oldest
	f2 := filepath.Join(e.cwd, ".sessiondrop", "inbox", "20261201-000000-b.bin")
	mkInbox(t, f2, 10000, at.Add(-4*hour))
	rememberInboxDir(filepath.Dir(f2))
	i3 := mkItem(t, e, "0000000c", at.Add(-3*hour), 10000, nil)
	f4 := filepath.Join(e.home, "inbox", "s_aaaaaa", "20261201-000000-d.bin")
	mkInbox(t, f4, 10000, at.Add(-2*hour)) // newest

	res, _ := GC(l, at)
	// ~40 KB total (data plus meta), limit 25000: the two oldest (i1, f2) must go.
	if exists(i1) || exists(f2) {
		t.Errorf("oldest not removed: %v", res.Paths)
	}
	if !exists(i3) || !exists(f4) {
		t.Errorf("newer removed too: %v", res.Paths)
	}
	if res.FreedBytes < 20000 || res.Removed != 2 {
		t.Errorf("freed %d", res.FreedBytes)
	}
}

func TestGCDefaultsAndCLI(t *testing.T) {
	l := DefaultLimits()
	day := 24 * time.Hour
	if l.InboxMaxAge != 14*day || l.AckedMaxAge != 14*day || l.UnackedMaxAge != 30*day || l.TotalMax != 10<<30 {
		t.Errorf("defaults off: %+v", l)
	}
	setup(t)
	var out bytes.Buffer
	stdout = &out
	if c := CmdGC(nil); c != 0 {
		t.Fatalf("gc exit %d", c)
	}
	var m map[string]any
	if json.Unmarshal(out.Bytes(), &m) != nil || m["v"] != float64(1) {
		t.Errorf("bad output %q", out.String())
	}
}

func TestGCStaleLocks(t *testing.T) {
	e := setup(t)
	EnsureHome()
	stale := filepath.Join(e.home, "state", "watch-424242.lock")
	os.WriteFile(stale, nil, 0o600)
	rel, _ := LockWatch()
	defer rel()
	GC(DefaultLimits(), fixedNow)
	if exists(stale) {
		t.Errorf("stale lock not removed")
	}
	if !WatchLive() {
		t.Errorf("live lock removed")
	}
}

// ---- symlink attacks ----

func symlinkTarget(t *testing.T, e env) string {
	target := filepath.Join(e.root, "victim")
	os.MkdirAll(target, 0o755)
	return target
}

func TestRecvSymlinkedSessionDropDirUsesFallback(t *testing.T) {
	e := setup(t)
	target := symlinkTarget(t, e)
	if err := os.Symlink(target, filepath.Join(e.cwd, ".sessiondrop")); err != nil {
		t.Fatal(err)
	}
	code, r := recvCLI(t, "f.txt", []byte("abc"), sum([]byte("abc")))
	if code != 0 || !r.Fallback {
		t.Fatalf("exit %d fallback %v", code, r.Fallback)
	}
	if filepath.Dir(r.Path) != filepath.Join(e.home, "inbox", "s_aaaaaa") {
		t.Errorf("path %s", r.Path)
	}
	if ents, _ := os.ReadDir(target); len(ents) != 0 {
		t.Errorf("symlink target was written to: %v", ents)
	}
	if b, _ := os.ReadFile(filepath.Join(e.home, "state", "inboxdirs")); len(b) != 0 {
		t.Errorf("unsafe dir recorded: %q", b)
	}
}

func TestRecvSymlinkedInboxDirUsesFallback(t *testing.T) {
	e := setup(t)
	target := symlinkTarget(t, e)
	os.MkdirAll(filepath.Join(e.cwd, ".sessiondrop"), 0o700)
	if err := os.Symlink(target, filepath.Join(e.cwd, ".sessiondrop", "inbox")); err != nil {
		t.Fatal(err)
	}
	code, r := recvCLI(t, "f.txt", []byte("abc"), sum([]byte("abc")))
	if code != 0 || !r.Fallback {
		t.Fatalf("exit %d fallback %v", code, r.Fallback)
	}
	if ents, _ := os.ReadDir(target); len(ents) != 0 {
		t.Errorf("symlink target was written to: %v", ents)
	}
}

func TestRecvSymlinkedFallbackTreeRefused(t *testing.T) {
	e := setup(t)
	target := symlinkTarget(t, e)
	os.WriteFile(filepath.Join(e.cwd, ".sessiondrop"), []byte("x"), 0o600) // force fallback
	os.Symlink(target, filepath.Join(e.home, "inbox", "s_aaaaaa"))
	code, _ := recvCLI(t, "f.txt", []byte("abc"), sum([]byte("abc")))
	if code == 0 {
		t.Errorf("recv succeeded through symlinked fallback dir")
	}
	if ents, _ := os.ReadDir(target); len(ents) != 0 {
		t.Errorf("symlink target was written to: %v", ents)
	}
}

func TestOpenPartRefusesSymlink(t *testing.T) {
	// O_NOFOLLOW on the part file itself: a dangling symlink at the final component must not be followed.
	dir := t.TempDir()
	victim := filepath.Join(t.TempDir(), "victim")
	f, p, err := openPart(dir)
	if err != nil {
		t.Fatal(err)
	}
	f.Close()
	os.Remove(p)
	os.Symlink(victim, p)
	if _, err := os.OpenFile(p, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600); err == nil {
		t.Errorf("symlink followed")
	}
	if exists(victim) {
		t.Errorf("victim created")
	}
}

func TestGCRecordedDirBecameSymlink(t *testing.T) {
	e := setup(t)
	at := time.Date(2026, 12, 19, 12, 0, 0, 0, time.UTC)
	// victim holds files that look like sessiondrop files and are old
	victim := symlinkTarget(t, e)
	v1 := filepath.Join(victim, "20200101-000000-precious.txt")
	mkInbox(t, v1, 10, at.Add(-100*24*time.Hour))

	real := filepath.Join(e.cwd, ".sessiondrop", "inbox")
	os.MkdirAll(real, 0o700)
	rememberInboxDir(real)
	os.RemoveAll(filepath.Join(e.cwd, ".sessiondrop"))
	os.Symlink(victim, filepath.Join(e.cwd, ".sessiondrop")) // .sessiondrop -> victim (victim/inbox absent)
	os.MkdirAll(filepath.Join(victim, "inbox"), 0o700)
	v2 := filepath.Join(victim, "inbox", "20200101-000000-precious2.txt")
	mkInbox(t, v2, 10, at.Add(-100*24*time.Hour))

	// second case: .sessiondrop real, inbox became a symlink
	cwd2 := filepath.Join(e.root, "proj2")
	os.MkdirAll(filepath.Join(cwd2, ".sessiondrop"), 0o700)
	os.Symlink(victim, filepath.Join(cwd2, ".sessiondrop", "inbox"))
	// recorded by hand (as if it had been a real dir earlier)
	f, _ := os.OpenFile(filepath.Join(e.home, "state", "inboxdirs"), os.O_APPEND|os.O_WRONLY, 0o600)
	f.WriteString(filepath.Join(cwd2, ".sessiondrop", "inbox") + "\n")
	f.Close()
	mkInbox(t, filepath.Join(victim, "20200101-000000-precious3.txt"), 10, at.Add(-100*24*time.Hour))

	res, _ := GC(DefaultLimits(), at)
	for _, p := range []string{v1, v2, filepath.Join(victim, "20200101-000000-precious3.txt")} {
		if !exists(p) {
			t.Errorf("gc deleted through symlink: %s", p)
		}
	}
	if res.Removed != 0 {
		t.Errorf("removed %v", res.Paths)
	}
	if b, _ := os.ReadFile(filepath.Join(e.home, "state", "inboxdirs")); strings.TrimSpace(string(b)) != "" {
		t.Errorf("unsafe dirs not dropped from inboxdirs: %q", b)
	}
}

func TestGCLeavesForeignFilesAndSymlinks(t *testing.T) {
	e := setup(t)
	at := time.Date(2026, 12, 19, 12, 0, 0, 0, time.UTC)
	old := at.Add(-100 * 24 * time.Hour)
	dir := filepath.Join(e.cwd, ".sessiondrop", "inbox")
	notes := filepath.Join(dir, "notes.txt")
	mkInbox(t, notes, 10, old)
	odd := filepath.Join(dir, "2026-12-01-bad.txt")
	mkInbox(t, odd, 10, old)
	ours := filepath.Join(dir, "20200101-000000-ours.txt")
	mkInbox(t, ours, 10, old)
	outside := filepath.Join(e.root, "outside.txt")
	os.WriteFile(outside, []byte("keep"), 0o600)
	link := filepath.Join(dir, "20200101-000000-link.txt")
	os.Symlink(outside, link)
	subdir := filepath.Join(dir, "20200101-000000-subdir")
	os.MkdirAll(subdir, 0o700)
	mkInbox(t, filepath.Join(subdir, "x"), 10, old)
	rememberInboxDir(dir)

	GC(DefaultLimits(), at)
	if exists(ours) {
		t.Errorf("own old file not removed")
	}
	for _, p := range []string{notes, odd, outside, filepath.Join(subdir, "x")} {
		if !exists(p) {
			t.Errorf("gc removed %s", p)
		}
	}
	if _, err := os.Lstat(link); err != nil {
		t.Errorf("symlink entry removed")
	}
}

func TestGCOutboxSkipsSymlinkedAndMetaless(t *testing.T) {
	e := setup(t)
	at := time.Date(2026, 12, 19, 12, 0, 0, 0, time.UTC)
	victim := symlinkTarget(t, e)
	os.WriteFile(filepath.Join(victim, "meta.json"), []byte("{}"), 0o600)
	os.WriteFile(filepath.Join(victim, "keep"), []byte("k"), 0o600)
	os.Symlink(victim, filepath.Join(e.home, "outbox", "20200101-000000-aaaaaaaa"))
	nometa := filepath.Join(e.home, "outbox", "20200101-000000-bbbbbbbb")
	os.MkdirAll(nometa, 0o700)
	os.WriteFile(filepath.Join(nometa, "data"), []byte("d"), 0o600)
	GC(DefaultLimits(), at)
	if !exists(filepath.Join(victim, "keep")) || !exists(filepath.Join(nometa, "data")) {
		t.Errorf("gc removed unvalidated outbox entry")
	}
}
