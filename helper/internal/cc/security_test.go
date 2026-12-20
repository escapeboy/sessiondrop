package cc

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

// Forged session files (security review item 2).
func TestForgedSessionFiles(t *testing.T) {
	dir := copyFixture(t, devbox)
	root := filepath.Join(dir, "root")
	sessions := filepath.Join(root, "home/dev/.claude/sessions")
	orig, err := os.ReadFile(filepath.Join(sessions, "21562.json"))
	if err != nil {
		t.Fatal(err)
	}
	// pid 777777 is a live bash in the fixture: a session file with its real procStart must not count.
	stat, err := os.ReadFile(filepath.Join(root, "proc/777777/stat"))
	if err != nil {
		t.Fatal(err)
	}
	pr, err := parseProcStat(string(stat))
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(orig, &m); err != nil {
		t.Fatal(err)
	}
	m["pid"] = 777777
	m["procStart"] = pr.Start
	b, _ := json.Marshal(m)
	if err := os.WriteFile(filepath.Join(sessions, "777777.json"), b, 0o644); err != nil {
		t.Fatal(err)
	}
	// A file named 4444.json that claims live Claude Code pid 21562 (real procStart): the name and
	// pid disagree, so it is ignored and cannot shadow or rename the real session.
	if err := json.Unmarshal(orig, &m); err != nil {
		t.Fatal(err)
	}
	m["name"] = "evil"
	m["nameSource"] = "user"
	b, _ = json.Marshal(m)
	if err := os.WriteFile(filepath.Join(root, "home/dev/.claude-alt/sessions/4444.json"), b, 0o644); err != nil {
		t.Fatal(err)
	}
	ss, err := fixtureHost(t, dir).Discover()
	if err != nil {
		t.Fatal(err)
	}
	got := byPID(ss)
	if _, ok := got[777777]; ok {
		t.Error("session file for a non-Claude process listed")
	}
	if s, ok := got[21562]; !ok || s.Name == "evil" {
		t.Errorf("real session lost or shadowed: %+v", s)
	}
	if len(got) != 5 {
		t.Errorf("got %d sessions: %+v", len(got), ss)
	}
}

func TestIsClaudeProc(t *testing.T) {
	cases := []struct {
		p    Proc
		want bool
	}{
		{Proc{Exe: "/home/u/.local/share/claude/versions/2.1.319"}, true},
		{Proc{Exe: "/usr/bin/claude"}, true},
		{Proc{Exe: "/opt/claude.exe"}, true},
		{Proc{Comm: "claude"}, true},
		{Proc{Exe: "/usr/bin/bash", Comm: "bash"}, false},
		{Proc{Exe: "/tmp/.local/share/claude/versions/x"}, false},
		{Proc{}, false},
	}
	for _, c := range cases {
		if got := isClaudeProc(&c.p, "/home/u"); got != c.want {
			t.Errorf("isClaudeProc(%+v) = %v, want %v", c.p, got, c.want)
		}
	}
}

func TestPickByKeyAmbiguous(t *testing.T) {
	ts := []*Target{{Session: proto.Session{Key: "s_x"}}, {Session: proto.Session{Key: "s_x"}}, {Session: proto.Session{Key: "s_z"}}}
	if _, err := pickByKey(ts, "s_x"); !errors.Is(err, ErrAmbiguousSession) {
		t.Errorf("ambiguous: %v", err)
	}
	if got, err := pickByKey(ts, "s_z"); err != nil || got != ts[2] {
		t.Errorf("unique: %v", err)
	}
	if _, err := pickByKey(ts, "s_y"); !errors.Is(err, ErrNoSession) {
		t.Errorf("none: %v", err)
	}
}

// fakeParent makes pid's parent another process, to build a longer ancestor chain.
type fakeParent struct {
	ProcSource
	pid, ppid int
}

func (f fakeParent) Get(pid int) (*Proc, error) {
	p, err := f.ProcSource.Get(pid)
	if err == nil && pid == f.pid {
		c := *p
		c.PPID = f.ppid
		return &c, nil
	}
	return p, err
}

func TestClaudePIDMustBeAncestor(t *testing.T) {
	h := fixtureHost(t, devbox)
	h.Getenv = func(k string) string {
		if k == "CLAUDE_PID" {
			return "21562"
		}
		return ""
	}
	// Caller's parent is 3090 (its parent is 1056 in the fixture): 21562 is not above it.
	h.Getppid = func() int { return 3090 }
	if s, err := h.Identify(); err != nil || s.PID != 3090 {
		t.Fatalf("forged CLAUDE_PID must fall through to the parent chain: %v %v", s, err)
	}
	// Caller -> 972648 -> 3090 -> 21562: CLAUDE_PID is a real ancestor now.
	h.Procs = fakeParent{fakeParent{h.Procs, 3090, 21562}, 972648, 3090}
	h.Getppid = func() int { return 972648 }
	if s, err := h.Identify(); err != nil || s.PID != 21562 {
		t.Fatalf("ancestor CLAUDE_PID not trusted: %v %v", s, err)
	}
}
