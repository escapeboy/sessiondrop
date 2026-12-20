package deliver

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

type call struct {
	stdin string
	args  []string
}

type fake struct {
	env      *env
	out      bytes.Buffer
	tmux     []call
	sent     []string // lines written to the socket
	states   []string // refresh results "state/waitingFor", consumed in order
	tmuxErr  error
	dialErr  error
	clock    time.Time
	target   *cc.Target
	lookedUp int
}

func newFake(t *testing.T, tg *cc.Target) *fake {
	f := &fake{target: tg, clock: time.Date(2026, 12, 19, 11, 45, 2, 0, time.UTC)}
	f.env = &env{
		lookup: func(key string) (*cc.Target, error) {
			f.lookedUp++
			if f.target == nil || key != f.target.Session.Key {
				return nil, cc.ErrNoSession
			}
			return f.target, nil
		},
		refresh: func(*cc.Target) (string, string, bool) {
			if len(f.states) == 0 {
				return f.target.Session.State, "", true
			}
			s := f.states[0]
			f.states = f.states[1:]
			st, wf, _ := strings.Cut(s, "/")
			return st, wf, true
		},
		tmux: func(stdin []byte, args ...string) error {
			f.tmux = append(f.tmux, call{string(stdin), args})
			return f.tmuxErr
		},
		dial: func(string) (net.Conn, error) {
			if f.dialErr != nil {
				return nil, f.dialErr
			}
			a, b := net.Pipe()
			go func() {
				line, _ := bufio.NewReader(b).ReadString('\n')
				f.sent = append(f.sent, line)
				b.Close()
			}()
			return a, nil
		},
		now:   func() time.Time { return f.clock },
		sleep: func(d time.Duration) { f.clock = f.clock.Add(d) },
		home:  t.TempDir(),
	}
	f.env.stdout = &f.out
	return f
}

func (f *fake) result(t *testing.T) result {
	t.Helper()
	var r result
	if err := json.Unmarshal(f.out.Bytes(), &r); err != nil {
		t.Fatalf("output %q: %v", f.out.String(), err)
	}
	return r
}

func (f *fake) waitSent(t *testing.T, n int) {
	t.Helper()
	for i := 0; i < 200 && len(f.sent) < n; i++ {
		time.Sleep(5 * time.Millisecond)
	}
	if len(f.sent) < n {
		t.Fatalf("socket got %d lines, want %d", len(f.sent), n)
	}
}

// testTarget is an idle interactive session in a sessiondrop-e2e- tmux session with a socket.
func testTarget(cwd string) *cc.Target {
	return &cc.Target{
		Session: proto.Session{
			Key: "s_abc123", Name: "sessiondrop-e2e-x", CWD: cwd, PID: 42, Mode: "interactive", State: "idle",
			Tmux:    &proto.TmuxTarget{Session: "sessiondrop-e2e-x", Window: "1", Pane: "%9"},
			Socket:  true,
			Deliver: []string{"tmux", "socket"},
		},
		SocketPath: "/run/user/1000/cc-socks/42.sock",
		Bypass:     "no",
		CCName:     "sessiondrop-e2e-x",
	}
}

func tempFile(t *testing.T, dir, name string, size int) string {
	t.Helper()
	p := filepath.Join(dir, name)
	if err := os.WriteFile(p, bytes.Repeat([]byte("a"), size), 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestGuardRefusesOtherSessions(t *testing.T) {
	if GuardPrefix != "sessiondrop-e2e-" {
		t.Fatalf("default GuardPrefix = %q", GuardPrefix)
	}
	cases := map[string]func(*cc.Target){
		"real session in tmux": func(tg *cc.Target) {
			tg.CCName = ""
			tg.Session.Name = "webshop"
			tg.Session.Tmux.Session = "webshop"
		},
		"derived name looks like a test": func(tg *cc.Target) {
			// a derived name is not set by the test: only --name / tmux session count
			tg.CCName = ""
			tg.Session.Name = "sessiondrop-e2e-x-3f"
			tg.Session.Tmux = nil
		},
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			tg := testTarget(t.TempDir())
			mutate(tg)
			f := newFake(t, tg)
			for _, mode := range []string{"auto", "tmux", "socket", "none"} {
				f.out.Reset()
				code := run(f.env, []string{"--session", tg.Session.Key, "--mode", mode, "--text", "hi"})
				if code != proto.ExitUndeliverable {
					t.Errorf("mode %s: exit %d, want 4", mode, code)
				}
				if r := f.result(t); r.Reason != "guard" || r.Level != "C" || r.Error == nil || r.Error.Code != 4 {
					t.Errorf("mode %s: %+v", mode, r)
				}
			}
			if len(f.tmux) != 0 || len(f.sent) != 0 {
				t.Errorf("guard leaked: tmux=%v sent=%v", f.tmux, f.sent)
			}
		})
	}
}

// An SDK child named sessiondrop-e2e-* may sit in someone else's tmux pane: T must still refuse.
func TestGuardTmuxPaneOutsidePrefix(t *testing.T) {
	tg := testTarget(t.TempDir())
	tg.Session.Tmux.Session = "webshop"
	f := newFake(t, tg)
	if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "tmux", "--text", "x"}); code != 4 {
		t.Fatalf("exit %d", code)
	}
	if r := f.result(t); r.Reason != "guard-tmux" {
		t.Errorf("%+v", r)
	}
	f.out.Reset()
	if code := run(f.env, []string{"--session", tg.Session.Key, "--text", "x"}); code != 0 {
		t.Fatalf("auto exit %d", code)
	}
	f.waitSent(t, 1)
	if r := f.result(t); r.Level != "S" || r.Reason != "guard-tmux" || len(f.tmux) != 0 {
		t.Errorf("%+v tmux=%v", r, f.tmux)
	}
}

func TestGuardDisabled(t *testing.T) {
	old := GuardPrefix
	GuardPrefix = ""
	defer func() { GuardPrefix = old }()
	tg := testTarget(t.TempDir())
	tg.CCName, tg.Session.Tmux.Session = "", "webshop"
	f := newFake(t, tg)
	if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "tmux", "--text", "x"}); code != 0 {
		t.Fatalf("exit %d: %s", code, f.out.String())
	}
}

func TestEncodeMessage(t *testing.T) {
	got := string(encodeMessage("[SessionDrop] a <b> & \"c\"\nред"))
	want := `{"type":"user","message":{"role":"user","content":"[SessionDrop] a <b> & \"c\"\nред"},"priority":"next"}` + "\n"
	if got != want {
		t.Fatalf("got  %s\nwant %s", got, want)
	}
	if strings.Count(got, "\n") != 1 {
		t.Error("not exactly one line")
	}
	for _, bad := range []string{"auth", "token", "cross-session-message", "from"} {
		if strings.Contains(got, bad) {
			t.Errorf("message contains %q", bad)
		}
	}
}

// setLang sets the locale of the machine the helper runs on.
func setLang(t *testing.T, lang string) {
	t.Helper()
	t.Setenv("LC_ALL", "")
	t.Setenv("LC_MESSAGES", "")
	t.Setenv("LANG", lang)
}

func TestBuildMessage(t *testing.T) {
	setLang(t, "bg_BG.UTF-8")
	cwd := "/home/dev/src/webshop"
	files := []fileInfo{
		{Path: "/home/dev/src/webshop/.sessiondrop/inbox/20261219-114502-screenshot.png", Size: 412 * 1024},
		{Path: "/home/k/.sessiondrop/inbox/s_1/20261219-114502-notes.txt", Size: 10},
	}
	got := buildMessage(files, "", "виж това", cwd)
	want := "[SessionDrop] Файлове от собственика:\n" +
		"- /home/dev/src/webshop/.sessiondrop/inbox/20261219-114502-screenshot.png (image/png, 412 KB)\n" +
		"- /home/k/.sessiondrop/inbox/s_1/20261219-114502-notes.txt (text/plain, 10 B; извън работната директория)\n" +
		"Бележка: виж това"
	if got != want {
		t.Errorf("got\n%s\nwant\n%s", got, want)
	}
	if got := buildMessage(nil, "здравей", "", cwd); got != "[SessionDrop] Текст от собственика:\nздравей" {
		t.Errorf("text only: %q", got)
	}
	if got := buildMessage(nil, "", "само бележка", cwd); got != "[SessionDrop] Бележка: само бележка" {
		t.Errorf("note only: %q", got)
	}
	for n, want := range map[int64]string{0: "0 B", 1023: "1023 B", 1024: "1 KB", 3 * 1024 * 1024 / 2: "1.5 MB", 3 << 30: "3.0 GB"} {
		if got := humanSize(n); got != want {
			t.Errorf("humanSize(%d) = %q, want %q", n, got, want)
		}
	}
}

func TestPasteSegments(t *testing.T) {
	cases := []struct {
		paths []string
		text  string
		want  []string
	}{
		{[]string{"/a/red.png"}, "", []string{"/a/red.png"}},
		{[]string{"/a/note.txt", "/a/red.PNG"}, "", []string{" /a/note.txt ", "/a/red.PNG"}},
		{[]string{"/a/red.png", "/a/note.txt", "/a/b.md"}, "", []string{"/a/red.png", " /a/note.txt /a/b.md "}},
		{[]string{"/a/x.jpg", "/a/y.webp"}, "виж", []string{"/a/x.jpg", "/a/y.webp", " виж"}},
		{[]string{"/a/n.txt"}, "виж", []string{" /a/n.txt ", "виж"}},
		{nil, "ред едно\nред две\n", []string{"ред едно\nред две\n"}},
	}
	for _, c := range cases {
		if got := pasteSegments(c.paths, c.text); !slices.Equal(got, c.want) {
			t.Errorf("pasteSegments(%q, %q) = %q, want %q", c.paths, c.text, got, c.want)
		}
	}
}

// T is load-buffer + paste-buffer -p -d, one paste per image, never send-keys.
func TestTmuxCommands(t *testing.T) {
	dir := t.TempDir()
	img := tempFile(t, dir, "red.png", 10)
	txt := tempFile(t, dir, "note.txt", 10)
	tg := testTarget(dir)
	f := newFake(t, tg)
	if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "tmux", "--path", txt, "--path", img}); code != 0 {
		t.Fatalf("exit %d: %s", code, f.out.String())
	}
	if r := f.result(t); r.Level != "T" || r.Held != "" {
		t.Errorf("%+v", r)
	}
	if len(f.tmux) != 4 {
		t.Fatalf("tmux calls %v", f.tmux)
	}
	var pasted []string
	for i, c := range f.tmux {
		if slices.Contains(c.args, "send-keys") {
			t.Fatalf("send-keys used: %v", c.args)
		}
		if i%2 == 0 {
			if c.args[0] != "load-buffer" || c.args[len(c.args)-1] != "-" {
				t.Errorf("call %d: %v", i, c.args)
			}
			pasted = append(pasted, c.stdin)
		} else {
			buf := f.tmux[i-1].args[2]
			want := []string{"paste-buffer", "-p", "-d", "-b", buf, "-t", "%9"}
			if !slices.Equal(c.args, want) || !strings.HasPrefix(buf, "sessiondrop-") {
				t.Errorf("call %d: %v, want %v", i, c.args, want)
			}
		}
	}
	if !slices.Equal(pasted, []string{" " + txt + " ", img}) {
		t.Errorf("pasted %q", pasted)
	}
}

func TestLadder(t *testing.T) {
	type tc struct {
		mode, action, state string
		tmux, socket        bool
		wantCode            int
		wantLevel, reason   string
	}
	cases := []tc{
		{"auto", "paste", "idle", true, true, 0, "T", ""},
		{"auto", "paste", "busy", true, true, 0, "T", ""},
		{"auto", "paste", "waiting", true, true, 0, "S", "session-waiting"},
		{"auto", "paste", "idle", false, true, 0, "S", "no-tmux-pane"},
		{"auto", "paste", "idle", false, false, 0, "C", "no-tmux-pane; no-socket"},
		{"auto", "send", "idle", true, true, 0, "S", ""},
		{"auto", "send", "idle", true, false, 0, "T", "no-socket"},
		{"auto", "send", "waiting", true, false, 0, "C", "no-socket; session-waiting"},
		{"tmux", "paste", "waiting", true, true, 4, "C", "session-waiting"},
		{"tmux", "paste", "unknown", true, true, 4, "C", "session-state-unknown"},
		{"tmux", "paste", "idle", false, true, 4, "C", "no-tmux-pane"},
		{"socket", "paste", "idle", true, false, 4, "C", "no-socket"},
		{"socket", "paste", "busy", true, true, 0, "S", ""},
		{"none", "paste", "idle", true, true, 0, "C", "mode-none"},
	}
	for _, c := range cases {
		tg := testTarget(t.TempDir())
		tg.Session.State = c.state
		tg.Session.Deliver = nil
		if !c.tmux {
			tg.Session.Tmux = nil
			tg.CCName = "sessiondrop-e2e-x"
		} else if c.state != "waiting" && c.state != "unknown" {
			tg.Session.Deliver = append(tg.Session.Deliver, "tmux")
		}
		if c.socket {
			tg.Session.Deliver = append(tg.Session.Deliver, "socket")
		} else {
			tg.SocketPath = ""
		}
		f := newFake(t, tg)
		code := run(f.env, []string{"--session", tg.Session.Key, "--mode", c.mode, "--action", c.action, "--text", "x"})
		r := f.result(t)
		if code != c.wantCode || r.Level != c.wantLevel || r.Reason != c.reason {
			t.Errorf("%+v: exit %d level %s reason %q", c, code, r.Level, r.Reason)
		}
	}
}

func TestFallsBackWhenTmuxFails(t *testing.T) {
	tg := testTarget(t.TempDir())
	f := newFake(t, tg)
	f.tmuxErr = errors.New("no server")
	if code := run(f.env, []string{"--session", tg.Session.Key, "--text", "x"}); code != 0 {
		t.Fatalf("exit %d", code)
	}
	f.waitSent(t, 1)
	if r := f.result(t); r.Level != "S" || !strings.HasPrefix(r.Reason, "t-error: no server") {
		t.Errorf("%+v", r)
	}
}

func TestUsageAndNoSession(t *testing.T) {
	f := newFake(t, testTarget(t.TempDir()))
	for _, args := range [][]string{
		{},
		{"--session", "s_abc123"},
		{"--session", "s_abc123", "--mode", "fax", "--text", "x"},
		{"--session", "s_abc123", "--action", "shout", "--text", "x"},
		{"--bogus"},
	} {
		if code := run(f.env, args); code != proto.ExitUsage {
			t.Errorf("%v: exit %d", args, code)
		}
	}
	if code := run(f.env, []string{"--session", "s_ffffff", "--text", "x"}); code != proto.ExitNoSession {
		t.Errorf("unknown session: exit %d", code)
	}
	if code := run(f.env, []string{"--session", "s_abc123", "--path", "/nonexistent/x"}); code != proto.ExitIO {
		t.Errorf("missing path: exit %d", code)
	}
}

func TestHeld(t *testing.T) {
	cases := []struct {
		name, bypass, state, mode string
		accept                    bool
		states                    []string
		want                      string
	}{
		{"prompting idle", "no", "idle", "interactive", false, nil, "no"},
		{"accept wins over bypass", "yes", "idle", "interactive", true, nil, "no"},
		{"bypass idle, prompt opens", "yes", "idle", "interactive", false, []string{"idle/", "waiting/permission prompt"}, "yes"},
		{"bypass idle, turn starts", "yes", "idle", "interactive", false, []string{"busy/"}, "no"},
		{"bypass idle, nothing seen", "yes", "idle", "interactive", false, nil, "expected"},
		{"bypass busy: no signal", "yes", "busy", "interactive", false, []string{"waiting/permission prompt"}, "expected"},
		{"bypass headless", "yes", "idle", "headless", false, []string{"waiting/permission prompt"}, "expected"},
		{"unknown class", "unknown", "idle", "interactive", false, nil, "unknown"},
		{"unknown class, prompt", "unknown", "idle", "interactive", false, []string{"waiting/permission prompt"}, "yes"},
		{"menu is not a held prompt", "yes", "idle", "interactive", false, []string{"waiting/dialog open"}, "expected"},
	}
	for _, c := range cases {
		tg := testTarget(t.TempDir())
		tg.Bypass, tg.Accept, tg.Session.State, tg.Session.Mode = c.bypass, c.accept, c.state, c.mode
		f := newFake(t, tg)
		f.states = c.states
		if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "socket", "--text", "x"}); code != 0 {
			t.Fatalf("%s: exit %d", c.name, code)
		}
		if r := f.result(t); r.Held != c.want || r.Level != "S" {
			t.Errorf("%s: held %q, want %q", c.name, r.Held, c.want)
		}
	}
}

func TestLongTextBecomesFile(t *testing.T) {
	setLang(t, "bg_BG.UTF-8")
	cwd := t.TempDir()
	tg := testTarget(cwd)
	f := newFake(t, tg)
	long := strings.Repeat("я", LongText+1) // characters, not bytes
	if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "socket", "--text", long, "--note", "дълъг"}); code != 0 {
		t.Fatalf("exit %d: %s", code, f.out.String())
	}
	f.waitSent(t, 1)
	r := f.result(t)
	want := filepath.Join(cwd, ".sessiondrop", "inbox", "20261219-114502-text.md")
	if !slices.Equal(r.Written, []string{want}) {
		t.Fatalf("written %v, want %s", r.Written, want)
	}
	b, err := os.ReadFile(want)
	if err != nil || string(b) != long {
		t.Fatalf("file content: %v", err)
	}
	if fi, _ := os.Stat(want); fi.Mode().Perm() != 0o600 {
		t.Errorf("mode %v", fi.Mode())
	}
	var m wireMessage
	if err := json.Unmarshal([]byte(f.sent[0]), &m); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(m.Message.Content, "яяя") || !strings.Contains(m.Message.Content, want+" (text/markdown, ") || !strings.Contains(m.Message.Content, "Бележка: дълъг") {
		t.Errorf("content %q", m.Message.Content)
	}
	// Same second again: no overwrite.
	f.out.Reset()
	run(f.env, []string{"--session", tg.Session.Key, "--mode", "socket", "--text", long})
	if r := f.result(t); len(r.Written) != 1 || !strings.HasSuffix(r.Written[0], "-text-1.md") {
		t.Errorf("second write %v", r.Written)
	}
	// Exactly LongText characters stays text.
	f.out.Reset()
	run(f.env, []string{"--session", tg.Session.Key, "--mode", "socket", "--text", strings.Repeat("я", LongText)})
	if r := f.result(t); len(r.Written) != 0 {
		t.Errorf("4000 chars written as file: %v", r.Written)
	}
}

func TestLongTextFallbackInbox(t *testing.T) {
	cwd := t.TempDir()
	if err := os.Chmod(cwd, 0o500); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(cwd, 0o700)
	if f, err := os.Create(filepath.Join(cwd, "probe")); err == nil { // running as root
		f.Close()
		t.Skip("directory permissions are not enforced")
	}
	tg := testTarget(cwd)
	f := newFake(t, tg)
	if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "none", "--text", strings.Repeat("x", LongText+1)}); code != 0 {
		t.Fatalf("exit %d: %s", code, f.out.String())
	}
	r := f.result(t)
	want := filepath.Join(f.env.home, ".sessiondrop", "inbox", "s_abc123", "20261219-114502-text.md")
	if r.Level != "C" || !slices.Equal(r.Written, []string{want}) {
		t.Errorf("%+v", r)
	}
}

// The real socket path: a Unix listener receives exactly one JSON line and EOF.
func TestSendSocketReal(t *testing.T) {
	dir, err := os.MkdirTemp("", "sessiondrop-sock")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	sock := filepath.Join(dir, "s.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	got := make(chan string, 1)
	go func() {
		c, err := ln.Accept()
		if err != nil {
			got <- err.Error()
			return
		}
		var b bytes.Buffer
		_, _ = b.ReadFrom(c) // until the helper closes the connection
		got <- b.String()
	}()
	e := systemEnv()
	if err := sendSocket(e, sock, "[SessionDrop] x"); err != nil {
		t.Fatal(err)
	}
	select {
	case s := <-got:
		if s != string(encodeMessage("[SessionDrop] x")) {
			t.Errorf("received %q", s)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no data")
	}
}

// Spec §9: the helper log keeps actions and paths, never the text.
func TestDeliverLogsActionAndPathsOnly(t *testing.T) {
	dir := t.TempDir()
	f := newFake(t, testTarget(dir))
	var logged []string
	f.env.log = func(action, path string) { logged = append(logged, action+"|"+path) }
	p := tempFile(t, dir, "a.txt", 3)
	if code := run(f.env, []string{"--session", "s_abc123", "--mode", "tmux", "--path", p, "--text", "SECRET-TEXT-123"}); code != 0 {
		t.Fatalf("code %d: %s", code, f.out.String())
	}
	if len(logged) != 1 || logged[0] != "deliver-T s_abc123|"+p {
		t.Fatalf("log %q", logged)
	}
	if strings.Contains(strings.Join(logged, "\n"), "SECRET-TEXT-123") {
		t.Fatal("log contains delivered text")
	}
}
