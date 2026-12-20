package cc

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

const devbox = "../../testdata/cc/linux-devbox"

// fixtureHost builds a Host over a recorded Linux fixture rooted at dir/root.
func fixtureHost(t *testing.T, dir string) *Host {
	t.Helper()
	root, err := filepath.Abs(filepath.Join(dir, "root"))
	if err != nil {
		t.Fatal(err)
	}
	panes, err := os.ReadFile(filepath.Join(dir, "tmux-list-panes.txt"))
	if err != nil {
		t.Fatal(err)
	}
	env := map[string]string{}
	return &Host{
		Root:  root,
		Home:  "/home/dev",
		Procs: linuxProcs{Root: filepath.Join(root, "proc")},
		Tmux:  func(args ...string) ([]byte, error) { return panes, nil },
		IsSocket: func(p string) bool {
			_, err := os.Stat(filepath.Join(root, p))
			return err == nil
		},
		Getenv:  func(k string) string { return env[k] },
		Getppid: func() int { return 1 },
		Getwd:   func() (string, error) { return "/nowhere", nil },
	}
}

func byPID(ss []proto.Session) map[int]proto.Session {
	m := map[int]proto.Session{}
	for _, s := range ss {
		m[s.PID] = s
	}
	return m
}

func TestDiscoverFridayFixture(t *testing.T) {
	h := fixtureHost(t, devbox)
	ss, err := h.Discover()
	if err != nil {
		t.Fatal(err)
	}
	got := byPID(ss)
	// 511841: pid gone; 777777: pid exists but procStart differs (reused pid).
	for _, dead := range []int{511841, 777777} {
		if _, ok := got[dead]; ok {
			t.Errorf("dead session %d listed", dead)
		}
	}
	type want struct {
		name, cwd, mode, inbound, state string
		remote                          bool
		tmux                            *proto.TmuxTarget
		deliver                         []string
	}
	cases := map[int]want{
		1656558: {"sessiondrop", "/home/dev/src/sessiondrop", "interactive", "bypass-held", "busy", false, &proto.TmuxTarget{Session: "sessiondrop", Window: "1", Pane: "%4"}, []string{"tmux", "socket"}},
		1115245: {"webshop", "/home/dev/src/webshop", "interactive", "bypass-held", "busy", false, &proto.TmuxTarget{Session: "webshop", Window: "1", Pane: "%3"}, []string{"tmux", "socket"}},
		21562:   {"api", "/home/dev", "interactive", "bypass-held", "busy", false, &proto.TmuxTarget{Session: "api", Window: "1", Pane: "%2"}, []string{"tmux", "socket"}},
		// remote-control child: sdk-cli entrypoint but interactive; mode from its own args.
		3090: {"api", "/home/dev/api", "interactive", "bypass-held", "idle", true, nil, []string{"socket"}},
		// SDK child of the webshop session: inherited "tmux":"webshop:@2.%3" but has no tty.
		972648: {"webshop", "/home/dev/src/webshop", "headless", "unknown", "busy", false, nil, []string{"socket"}},
	}
	if len(got) != len(cases) {
		t.Errorf("got %d sessions, want %d: %+v", len(got), len(cases), ss)
	}
	for pid, w := range cases {
		s, ok := got[pid]
		if !ok {
			t.Errorf("session %d missing", pid)
			continue
		}
		if s.Name != w.name || s.CWD != w.cwd || s.Mode != w.mode || s.Inbound != w.inbound || s.State != w.state || s.Remote != w.remote {
			t.Errorf("%d: got name=%q cwd=%q mode=%q inbound=%q state=%q remote=%v", pid, s.Name, s.CWD, s.Mode, s.Inbound, s.State, s.Remote)
		}
		if (s.Tmux == nil) != (w.tmux == nil) || (s.Tmux != nil && *s.Tmux != *w.tmux) {
			t.Errorf("%d: tmux = %+v, want %+v", pid, s.Tmux, w.tmux)
		}
		if !slices.Equal(s.Deliver, w.deliver) {
			t.Errorf("%d: deliver = %v, want %v", pid, s.Deliver, w.deliver)
		}
		if !strings.HasPrefix(s.Key, "s_") || len(s.Key) != 18 || s.Kind != "claude-code" || s.CCVersion != "2.1.319" || !s.Socket {
			t.Errorf("%d: key=%q kind=%q ver=%q socket=%v", pid, s.Key, s.Kind, s.CCVersion, s.Socket)
		}
	}
	// Interactive sessions come before headless ones.
	if ss[len(ss)-1].Mode != "headless" {
		t.Errorf("headless session not last: %+v", ss[len(ss)-1])
	}
	if s := got[1656558]; s.StartedAt == "" || !strings.HasSuffix(s.StartedAt, "Z") {
		t.Errorf("startedAt = %q", s.StartedAt)
	}
}

func TestSessionKey(t *testing.T) {
	// sha256("linux:b:pid:[1]|42|100") computed independently with sha256sum; 16 hex = 64 bits.
	k := sessionKey("linux:b:pid:[1]", 42, "100")
	if len(k) != 18 || k[:8] != "s_c7ec7f" {
		t.Fatalf("key %q", k)
	}
	if sessionKey("d", 1, "2") == sessionKey("d", 1, "3") {
		t.Fatal("key ignores procStart")
	}
}

func TestLookupAndRefresh(t *testing.T) {
	h := fixtureHost(t, devbox)
	ss, _ := h.Discover()
	s := byPID(ss)[1115245]
	tg, err := h.Lookup(s.Key)
	if err != nil {
		t.Fatal(err)
	}
	if tg.TTY != "/dev/pts/4" || tg.SocketPath != "/run/user/1000/cc-socks/1115245.sock" || tg.Bypass != "yes" || tg.Accept {
		t.Errorf("target %+v", tg)
	}
	if st, _, ok := tg.Refresh(); !ok || st != "busy" {
		t.Errorf("refresh = %q %v", st, ok)
	}
	if _, err := h.Lookup("s_0000000000000000"); !errors.Is(err, ErrNoSession) {
		t.Errorf("lookup unknown: %v", err)
	}
}

func TestParseProcStat(t *testing.T) {
	p, err := parseProcStat("123 (we ird) (x)) S 77 123 123 34821 123 0 0 0 0 0 0 0 0 0 20 0 1 0 98765 0 0")
	if err != nil {
		t.Fatal(err)
	}
	if p.PID != 123 || p.PPID != 77 || p.Comm != "we ird) (x)" || p.Start != "98765" || p.TTY != "/dev/pts/5" {
		t.Errorf("%+v", p)
	}
}

func TestLinuxTTY(t *testing.T) {
	cases := map[int64]string{0: "", 34816: "/dev/pts/0", 34821: "/dev/pts/5", 1025: "", (137 << 8) | 3: "/dev/pts/259"}
	for n, want := range cases {
		if got := linuxTTY(n); got != want {
			t.Errorf("linuxTTY(%d) = %q, want %q", n, got, want)
		}
	}
}

func TestResolveTmux(t *testing.T) {
	ps := parsePanes("%3\t/dev/pts/4\tborsa\t1\t@2\n%4\t/dev/pts/5\tsessiondrop\t2\t@3\n")
	f := func(s string) *string { return &s }
	if r := resolveTmux(f("webshop:@2.%3"), "", ps); r != nil {
		t.Errorf("no tty must give no pane, got %+v", r)
	}
	if r := resolveTmux(f("webshop:@2.%3"), "/dev/pts/9", ps); r != nil {
		t.Errorf("field pane with other tty must not be used, got %+v", r)
	}
	if r := resolveTmux(nil, "/dev/pts/5", ps); r == nil || r.Pane != "%4" || r.Window != "2" || r.Session != "sessiondrop" {
		t.Errorf("tty fallback: %+v", r)
	}
	if r := resolveTmux(f("old:@9.%9"), "/dev/pts/4", ps); r == nil || r.Pane != "%3" {
		t.Errorf("stale field must fall back to tty: %+v", r)
	}
}

func TestDisplayName(t *testing.T) {
	tm := &proto.TmuxTarget{Session: "work"}
	cases := []struct {
		sf   sessionFile
		tm   *proto.TmuxTarget
		want string
	}{
		{sessionFile{Name: "mine", NameSource: "user", CWD: "/a/b"}, tm, "mine"},
		{sessionFile{Name: "b-3f", NameSource: "derived", CWD: "/a/b"}, tm, "work"},
		{sessionFile{Name: "b-3f", NameSource: "derived", CWD: "/a/b"}, nil, "b"},
	}
	for _, c := range cases {
		if got := displayName(c.sf, c.tm); got != c.want {
			t.Errorf("displayName(%+v) = %q, want %q", c.sf, got, c.want)
		}
	}
}

func TestPermissionClass(t *testing.T) {
	cases := []struct {
		own, parent []string
		sdk         bool
		mode, want  string
	}{
		{[]string{"claude", "--dangerously-skip-permissions"}, nil, false, "auto", "yes"},
		{[]string{"claude", "--permission-mode", "bypassPermissions"}, nil, false, "", "yes"},
		{[]string{"claude", "--permission-mode=bypassPermissions"}, nil, false, "", "yes"},
		{[]string{"claude", "--permission-mode", "auto"}, nil, false, "bypassPermissions", "no"},
		{[]string{"claude"}, nil, false, "auto", "no"},
		{[]string{"claude"}, nil, false, "bypassPermissions", "yes"},
		{[]string{"claude", "-p"}, nil, true, "auto", "unknown"},
		{[]string{"x", "--print"}, []string{"claude", "remote-control", "--permission-mode", "bypassPermissions"}, true, "", "yes"},
		{[]string{"claude", "--allow-dangerously-skip-permissions"}, nil, false, "", "no"},
	}
	for _, c := range cases {
		if got := permissionClass(c.own, c.parent, c.sdk, c.mode); got != c.want {
			t.Errorf("permissionClass(%v, %v, %v, %q) = %q, want %q", c.own, c.parent, c.sdk, c.mode, got, c.want)
		}
	}
	if !isRemoteControl([]string{"/home/u/.local/bin/claude", "remote-control", "--spawn"}) {
		t.Error("isRemoteControl")
	}
	if isRemoteControl([]string{"claude", "-p", "hello"}) {
		t.Error("isRemoteControl false positive")
	}
}

func TestReadSettingsPrecedence(t *testing.T) {
	root := t.TempDir()
	h := &Host{Root: root}
	write := func(p, s string) {
		full := filepath.Join(root, p)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(s), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("/cfg/settings.json", `{"crossSessionInbound":"accept","permissions":{"defaultMode":"bypassPermissions"}}`)
	if s := h.readSettings("", "/proj", "/cfg"); s.Inbound != "accept" || s.DefaultMode != "bypassPermissions" {
		t.Errorf("user settings: %+v", s)
	}
	write("/proj/.claude/settings.json", `{"crossSessionInbound":"prompt"}`)
	if s := h.readSettings("", "/proj", "/cfg"); s.Inbound != "prompt" || s.DefaultMode != "bypassPermissions" {
		t.Errorf("project overrides user: %+v", s)
	}
	write("/proj/.claude/settings.local.json", `{"crossSessionInbound":"accept"}`)
	if s := h.readSettings("", "/proj", "/cfg"); s.Inbound != "accept" {
		t.Errorf("local overrides project: %+v", s)
	}
	if s := h.readSettings(`{"crossSessionInbound":"deny"}`, "/proj", "/cfg"); s.Inbound != "deny" {
		t.Errorf("inline --settings wins: %+v", s)
	}
	write("/proj/extra.json", `{"crossSessionInbound":"x"}`)
	if s := h.readSettings("extra.json", "/proj", "/cfg"); s.Inbound != "x" {
		t.Errorf("relative --settings file: %+v", s)
	}
	if got := settingsArg([]string{"c", "--settings", "a.json"}, nil); got != "a.json" {
		t.Errorf("settingsArg = %q", got)
	}
	if got := settingsArg([]string{"c"}, []string{"c", "--settings={}"}); got != "{}" {
		t.Errorf("settingsArg parent = %q", got)
	}
}

func TestAcceptSessionInbound(t *testing.T) {
	dir := copyFixture(t, devbox)
	accept := filepath.Join(dir, "root", "home/dev/src/webshop/.claude/settings.local.json")
	if err := os.MkdirAll(filepath.Dir(accept), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(accept, []byte(`{"crossSessionInbound":"accept"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	ss, _ := fixtureHost(t, dir).Discover()
	if got := byPID(ss)[1115245].Inbound; got != "accept" {
		t.Errorf("inbound = %q, want accept", got)
	}
	if got := byPID(ss)[21562].Inbound; got != "bypass-held" {
		t.Errorf("other session inbound = %q", got)
	}
}

func TestCompatFixtureOK(t *testing.T) {
	rep := fixtureHost(t, devbox).Compat()
	if !rep.OK || !rep.Socket || !rep.Tmux || !slices.Equal(rep.CCVersions, []string{"2.1.319"}) {
		t.Errorf("compat %+v", rep)
	}
}

// TestCompatMutated: a Claude Code that renamed fields must switch levels off, not fail.
func TestCompatMutated(t *testing.T) {
	mutate := func(t *testing.T, edit func(map[string]any)) *Host {
		dir := copyFixture(t, devbox)
		files, _ := filepath.Glob(filepath.Join(dir, "root/home/dev/.claude*/sessions/*.json"))
		for _, f := range files {
			b, _ := os.ReadFile(f)
			var m map[string]any
			if err := json.Unmarshal(b, &m); err != nil {
				t.Fatal(err)
			}
			edit(m)
			b, _ = json.Marshal(m)
			if err := os.WriteFile(f, b, 0o644); err != nil {
				t.Fatal(err)
			}
		}
		return fixtureHost(t, dir)
	}
	t.Run("status renamed", func(t *testing.T) {
		h := mutate(t, func(m map[string]any) { m["state"] = m["status"]; delete(m, "status") })
		rep := h.Compat()
		if rep.OK || rep.Tmux || rep.Socket || len(rep.Problems) == 0 {
			t.Errorf("compat %+v", rep)
		}
		ss, err := h.Discover()
		if err != nil || len(ss) != 5 {
			t.Fatalf("discover still works: %d %v", len(ss), err)
		}
		for _, s := range ss {
			if len(s.Deliver) != 0 || s.State != "unknown" || s.Socket {
				t.Errorf("%d: deliver=%v state=%q socket=%v", s.PID, s.Deliver, s.State, s.Socket)
			}
		}
	})
	t.Run("socket path renamed", func(t *testing.T) {
		h := mutate(t, func(m map[string]any) { m["socketPath"] = m["messagingSocketPath"]; delete(m, "messagingSocketPath") })
		rep := h.Compat()
		if rep.OK || rep.Socket || !rep.Tmux {
			t.Errorf("compat %+v", rep)
		}
		ss, _ := h.Discover()
		if s := byPID(ss)[1115245]; !slices.Equal(s.Deliver, []string{"tmux"}) || s.Socket {
			t.Errorf("deliver %v socket %v", s.Deliver, s.Socket)
		}
	})
	t.Run("sockets gone", func(t *testing.T) {
		dir := copyFixture(t, devbox)
		_ = os.RemoveAll(filepath.Join(dir, "root/run"))
		_ = os.RemoveAll(filepath.Join(dir, "root/tmp"))
		rep := fixtureHost(t, dir).Compat()
		if rep.OK || rep.Socket || !rep.Tmux {
			t.Errorf("compat %+v", rep)
		}
	})
	t.Run("untested version is only a note", func(t *testing.T) {
		rep := mutate(t, func(m map[string]any) { m["version"] = "9.9.9" }).Compat()
		if !rep.OK || !rep.Socket || !rep.Tmux || len(rep.Problems) != 1 {
			t.Errorf("compat %+v", rep)
		}
	})
	t.Run("pid field renamed", func(t *testing.T) {
		h := mutate(t, func(m map[string]any) { m["processId"] = m["pid"]; delete(m, "pid") })
		rep := h.Compat()
		if rep.OK || rep.Socket || rep.Tmux {
			t.Errorf("compat %+v", rep)
		}
		if ss, err := h.Discover(); err != nil || len(ss) != 0 {
			t.Errorf("discover: %d %v", len(ss), err)
		}
	})
	// Verifier D1: a field that changes type makes every file unreadable; compat must say so.
	t.Run("pid type changed", func(t *testing.T) {
		h := mutate(t, func(m map[string]any) { m["pid"] = fmt.Sprint(m["pid"]) })
		rep := h.Compat()
		if rep.OK || rep.Socket || rep.Tmux || len(rep.Problems) == 0 {
			t.Errorf("compat %+v", rep)
		}
		if ss, err := h.Discover(); err != nil || len(ss) != 0 {
			t.Errorf("discover: %d %v", len(ss), err)
		}
	})
}

func TestConfigDirFromProcessEnv(t *testing.T) {
	dir := copyFixture(t, devbox)
	root := filepath.Join(dir, "root")
	// Move the c5 config dir out of $HOME: only /proc/<pid>/environ can find it now.
	if err := os.MkdirAll(filepath.Join(root, "opt"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(filepath.Join(root, "home/dev/.claude-alt"), filepath.Join(root, "opt/cc5")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "proc/1656558/environ"), []byte("A=1\x00CLAUDE_CONFIG_DIR=/opt/cc5\x00"), 0o644); err != nil {
		t.Fatal(err)
	}
	ss, _ := fixtureHost(t, dir).Discover()
	if _, ok := byPID(ss)[1656558]; !ok {
		t.Error("session in CLAUDE_CONFIG_DIR outside home not found")
	}
}

func TestIdentify(t *testing.T) {
	h := fixtureHost(t, devbox)
	env := map[string]string{}
	h.Getenv = func(k string) string { return env[k] }

	env["CLAUDE_PID"] = "21562"
	h.Getppid = func() int { return 21562 } // CLAUDE_PID is an ancestor
	if s, err := h.Identify(); err != nil || s.PID != 21562 {
		t.Errorf("by CLAUDE_PID: %v %v", s, err)
	}
	h.Getppid = func() int { return 1 }
	// Not an ancestor: CLAUDE_PID is ignored (nothing else identifies the caller here).
	if s, err := h.Identify(); !errors.Is(err, ErrNoSession) {
		t.Errorf("forged CLAUDE_PID trusted: %v %v", s, err)
	}
	// Ancestor further up the chain: 3090 -> 1056 (stat ppid), CLAUDE_PID=1056 is not a session,
	// so use a child chain 3090 as grandparent through a fake caller pid.
	env["CLAUDE_PID"] = "999"
	env["CLAUDE_CODE_MESSAGING_SOCKET"] = "/tmp/cc-socks/3090.sock"
	// Not an ancestor either: a socket path from the environment is ignored as well.
	if s, err := h.Identify(); !errors.Is(err, ErrNoSession) {
		t.Errorf("forged socket trusted: %v %v", s, err)
	}
	h.Getppid = func() int { return 3090 }
	if s, err := h.Identify(); err != nil || s.PID != 3090 {
		t.Errorf("by socket: %v %v", s, err)
	}
	h.Getppid = func() int { return 1 }
	delete(env, "CLAUDE_CODE_MESSAGING_SOCKET")
	h.Getppid = func() int { return 3090 }
	if s, err := h.Identify(); err != nil || s.PID != 3090 {
		t.Errorf("by parent: %v %v", s, err)
	}
	h.Getppid = func() int { return 1 }
	h.Getwd = func() (string, error) { return "/home/dev/api/sub", nil }
	if s, err := h.Identify(); err != nil || s.PID != 3090 {
		t.Errorf("by cwd: %v %v", s, err)
	}
	h.Getwd = func() (string, error) { return "/home/dev/src/webshop", nil } // two sessions: ambiguous
	if _, err := h.Identify(); !errors.Is(err, ErrNoSession) {
		t.Errorf("ambiguous cwd: %v", err)
	}
}

// --- macOS (darwin) discovery on a synthetic fixture -------------------------------------

func darwinHost(t *testing.T) *Host {
	t.Helper()
	dir, _ := filepath.Abs("../../testdata/cc/darwin")
	run := func(env []string, name string, args ...string) ([]byte, error) {
		if name != "ps" {
			return nil, errors.New("unexpected " + name)
		}
		a := strings.Join(args, " ")
		if a == "-axwwE -o command=" {
			return os.ReadFile(filepath.Join(dir, "ps/axwwE.txt"))
		}
		pid := args[len(args)-1]
		kind := map[string]string{"-o ppid=,tty=,comm= -p": "ppid", "-o lstart= -p": "lstart", "-ww -o command= -p": "command"}[strings.TrimSuffix(a, " "+pid)]
		if kind == "lstart" && !(slices.Contains(env, "LC_ALL=C") && slices.Contains(env, "TZ=UTC")) {
			return nil, errors.New("lstart without LC_ALL=C TZ=UTC")
		}
		b, err := os.ReadFile(filepath.Join(dir, "ps", pid+"-"+kind+".txt"))
		if errors.Is(err, fs.ErrNotExist) {
			return nil, errors.New("exit status 1")
		}
		return b, err
	}
	panes, _ := os.ReadFile(filepath.Join(dir, "tmux-list-panes.txt"))
	root := filepath.Join(dir, "root")
	return &Host{
		Root:     root,
		Home:     "/Users/dev",
		Procs:    darwinProcs{Run: run},
		Tmux:     func(...string) ([]byte, error) { return panes, nil },
		IsSocket: func(p string) bool { _, err := os.Stat(filepath.Join(root, p)); return err == nil },
		Getenv:   func(string) string { return "" },
		Getppid:  func() int { return 1 },
		Getwd:    func() (string, error) { return "/", nil },
	}
}

func TestDiscoverDarwinFixture(t *testing.T) {
	ss, err := darwinHost(t).Discover()
	if err != nil {
		t.Fatal(err)
	}
	got := byPID(ss)
	if len(got) != 2 {
		t.Fatalf("got %d sessions: %+v", len(got), ss)
	}
	a := got[4242]
	if a.Name != "sessiondrop-e2e-mac" || a.Mode != "interactive" || a.Inbound != "bypass-held" || a.Tmux == nil || a.Tmux.Pane != "%1" || !slices.Equal(a.Deliver, []string{"tmux", "socket"}) {
		t.Errorf("4242: %+v tmux=%+v", a, a.Tmux)
	}
	b := got[5151]
	if b.Mode != "headless" || b.Tmux != nil || b.Inbound != "prompting" || b.Name != "webshop" || !slices.Equal(b.Deliver, []string{"socket"}) {
		t.Errorf("5151: %+v", b)
	}
	if _, ok := got[6000]; ok {
		t.Error("6000 has a different lstart: must be dead")
	}
}

func TestParseDarwin(t *testing.T) {
	p, err := parseDarwinPs(7, "  12 ttys003  /Applications/My App.app/Contents/MacOS/claude\n")
	if err != nil || p.PPID != 12 || p.TTY != "/dev/ttys003" || p.Exe != "/Applications/My App.app/Contents/MacOS/claude" {
		t.Errorf("%+v %v", p, err)
	}
	if p, _ := parseDarwinPs(7, "1 ?? /bin/x"); p.TTY != "" {
		t.Errorf("?? tty = %q", p.TTY)
	}
	b, _ := os.ReadFile("../../testdata/cc/darwin/ps/axwwE.txt")
	dirs := parseDarwinConfigDirs(string(b), "/Users/dev/.local/share/claude/versions")
	if !slices.Equal(dirs, []string{"/Users/dev/.claude-work"}) {
		t.Errorf("config dirs %v", dirs)
	}
}

// --- helpers -----------------------------------------------------------------------------

func copyFixture(t *testing.T, src string) string {
	t.Helper()
	dst := t.TempDir()
	err := filepath.WalkDir(src, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(src, p)
		out := filepath.Join(dst, rel)
		switch {
		case d.IsDir():
			return os.MkdirAll(out, 0o755)
		case d.Type()&fs.ModeSymlink != 0:
			target, err := os.Readlink(p)
			if err != nil {
				return err
			}
			return os.Symlink(target, out)
		default:
			b, err := os.ReadFile(p)
			if err != nil {
				return err
			}
			return os.WriteFile(out, b, 0o644)
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	return dst
}
