package doctor

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
	"github.com/escapeboy/sessiondrop/helper/internal/proto"
	"github.com/escapeboy/sessiondrop/helper/internal/setup"
)

type env struct {
	home, md, ex string
}

// healthy builds a temp HOME where every check passes, with all package vars redirected.
func healthy(t *testing.T) *env {
	t.Helper()
	e := &env{home: t.TempDir()}
	e.md = filepath.Join(e.home, "CLAUDE.md")
	e.ex = filepath.Join(e.home, "ignore")
	runtime := filepath.Join(e.home, "run")
	if err := os.MkdirAll(filepath.Join(runtime, "cc-socks"), 0o700); err != nil {
		t.Fatal(err)
	}

	oh, og := setup.HomeDir, setup.Getenv
	setup.HomeDir = func() (string, error) { return e.home, nil }
	setup.Getenv = func(string) string { return "" }
	if _, err := setup.Setup(setup.Options{ClaudeMD: e.md, GitExcludes: e.ex}); err != nil {
		t.Fatal(err)
	}

	oRun, oGetenv, oCompat, oDisc := RunCmd, Getenv, CCCompat, CCDiscover
	oStat, oRead := Stat, ReadFile
	RunCmd = func(name string, args ...string) (string, error) {
		switch name {
		case "claude":
			return "2.1.319 (Claude Code)", nil
		case "tmux":
			return "tmux 3.3a", nil
		}
		return "", errors.New("unexpected command " + name)
	}
	Getenv = func(k string) string {
		switch k {
		case "XDG_RUNTIME_DIR":
			return runtime
		case "TMPDIR":
			return filepath.Join(e.home, "tmp")
		}
		return ""
	}
	CCCompat = func() cc.CompatReport { return cc.CompatReport{OK: true, Socket: true, Tmux: true} }
	CCDiscover = func() ([]proto.Session, error) {
		return []proto.Session{{Name: "a", PID: 1, Inbound: "prompting"}}, nil
	}
	t.Cleanup(func() {
		setup.HomeDir, setup.Getenv = oh, og
		RunCmd, Getenv, CCCompat, CCDiscover = oRun, oGetenv, oCompat, oDisc
		Stat, ReadFile = oStat, oRead
	})
	return e
}

func find(t *testing.T, r Report, name string) Check {
	t.Helper()
	for _, c := range r.Checks {
		if c.Name == name {
			return c
		}
	}
	t.Fatalf("no check %q", name)
	return Check{}
}

func TestAllHealthy(t *testing.T) {
	e := healthy(t)
	r := Run(e.md, e.ex)
	for _, c := range r.Checks {
		if c.Status != OK {
			t.Errorf("%s: %s %s", c.Name, c.Status, c.Message)
		}
	}
	if !r.OK || len(r.Checks) != 9 {
		t.Fatalf("ok=%v checks=%d", r.OK, len(r.Checks))
	}
}

func expect(t *testing.T, e *env, name, status, contains string) Report {
	t.Helper()
	r := Run(e.md, e.ex)
	c := find(t, r, name)
	if c.Status != status || !strings.Contains(c.Message, contains) {
		t.Fatalf("%s: got %s %q, want %s containing %q", name, c.Status, c.Message, status, contains)
	}
	anyErr := false
	for _, x := range r.Checks {
		anyErr = anyErr || x.Status == Error
	}
	if r.OK == anyErr {
		t.Fatalf("report ok=%v but anyError=%v", r.OK, anyErr)
	}
	if status == Error && r.OK {
		t.Fatal("an error check must fail the report")
	}
	return r
}

func TestClaudeVersionMissing(t *testing.T) {
	e := healthy(t)
	RunCmd = func(name string, args ...string) (string, error) {
		if name == "claude" {
			return "", errors.New("executable file not found")
		}
		return "tmux 3.3a", nil
	}
	expect(t, e, "claude-version", Error, "failed")
}

func TestClaudeVersionUnparsable(t *testing.T) {
	e := healthy(t)
	RunCmd = func(name string, args ...string) (string, error) { return "hello", nil }
	expect(t, e, "claude-version", Error, "cannot read a version")
}

func TestClaudeVersionTooOld(t *testing.T) {
	e := healthy(t)
	RunCmd = func(name string, args ...string) (string, error) { return "2.1.200 (Claude Code)", nil }
	expect(t, e, "claude-version", Warn, "older than")
}

func TestAdapterCompatBroken(t *testing.T) {
	e := healthy(t)
	CCCompat = func() cc.CompatReport {
		return cc.CompatReport{OK: false, Problems: []string{"sessions/<pid>.json lacks messagingSocketPath"}}
	}
	expect(t, e, "adapter-compat", Warn, "messagingSocketPath")
}

func TestSocketDirsMissing(t *testing.T) {
	e := healthy(t)
	Stat = func(string) (os.FileInfo, error) { return nil, os.ErrNotExist }
	expect(t, e, "socket-dirs", Warn, "no socket directory")
}

func TestTmuxMissing(t *testing.T) {
	e := healthy(t)
	RunCmd = func(name string, args ...string) (string, error) {
		if name == "tmux" {
			return "", errors.New("not found")
		}
		return "2.1.319", nil
	}
	expect(t, e, "tmux", Warn, "level T")
}

func TestBlockMissing(t *testing.T) {
	e := healthy(t)
	if _, err := setup.Uninstall(setup.Options{ClaudeMD: e.md, GitExcludes: e.ex}); err != nil {
		t.Fatal(err)
	}
	expect(t, e, "claude-md-block", Error, "block missing")
}

func TestBlockFileMissing(t *testing.T) {
	e := healthy(t)
	if err := os.Remove(e.md); err != nil {
		t.Fatal(err)
	}
	expect(t, e, "claude-md-block", Error, "does not exist")
}

func TestBlockDamaged(t *testing.T) {
	e := healthy(t)
	if err := os.WriteFile(e.md, []byte(setup.BlockStart+"\nno end\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	expect(t, e, "claude-md-block", Error, "damaged")
}

func TestBlockReadThroughSymlink(t *testing.T) {
	e := healthy(t)
	link := filepath.Join(e.home, "link.md")
	if err := os.Symlink(e.md, link); err != nil {
		t.Fatal(err)
	}
	e.md = link
	expect(t, e, "claude-md-block", OK, "present")
}

func TestExcludesMissing(t *testing.T) {
	e := healthy(t)
	if _, err := setup.Uninstall(setup.Options{ClaudeMD: e.md, GitExcludes: e.ex}); err != nil {
		t.Fatal(err)
	}
	expect(t, e, "git-excludes", Warn, "not in")
}

func TestExcludesFileMissing(t *testing.T) {
	e := healthy(t)
	if err := os.Remove(e.ex); err != nil {
		t.Fatal(err)
	}
	expect(t, e, "git-excludes", Warn, "not in")
}

func TestHomeMissing(t *testing.T) {
	e := healthy(t)
	if err := os.RemoveAll(filepath.Join(e.home, ".sessiondrop")); err != nil {
		t.Fatal(err)
	}
	expect(t, e, "sessiondrop-home", Warn, "does not exist")
}

func TestHomeWrongPerms(t *testing.T) {
	e := healthy(t)
	if err := os.Chmod(filepath.Join(e.home, ".sessiondrop"), 0o755); err != nil {
		t.Fatal(err)
	}
	expect(t, e, "sessiondrop-home", Error, "0755")
}

func TestHomeNotDir(t *testing.T) {
	e := healthy(t)
	p := filepath.Join(e.home, ".sessiondrop")
	if err := os.RemoveAll(p); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	expect(t, e, "sessiondrop-home", Error, "not a directory")
}

func TestHeldSessionsListed(t *testing.T) {
	e := healthy(t)
	CCDiscover = func() ([]proto.Session, error) {
		return []proto.Session{
			{Name: "webshop", PID: 11, Inbound: "bypass-held"},
			{Name: "quiet", PID: 12, Inbound: "accept"},
			{Project: "lukanet", PID: 13, Inbound: "bypass-held"},
		}, nil
	}
	r := expect(t, e, "held-sessions", Warn, "webshop (pid 11)")
	if c := find(t, r, "held-sessions"); !strings.Contains(c.Message, "lukanet (pid 13)") || strings.Contains(c.Message, "quiet") {
		t.Fatalf("message: %s", c.Message)
	}
	if !r.OK {
		t.Fatal("a warning must not fail the report")
	}
}

func TestDiscoverFails(t *testing.T) {
	e := healthy(t)
	CCDiscover = func() ([]proto.Session, error) { return nil, errors.New("boom") }
	expect(t, e, "held-sessions", Error, "boom")
}

func TestCmpVersion(t *testing.T) {
	for _, c := range []struct {
		a, b string
		want int
	}{{"2.1.319", "2.1.224", 1}, {"2.1.224", "2.1.224", 0}, {"2.0.999", "2.1.0", -1}, {"2.10.0", "2.9.0", 1}} {
		if got := cmpVersion(c.a, c.b); got != c.want {
			t.Errorf("%s vs %s: %d", c.a, c.b, got)
		}
	}
}

func TestCmdDoctorExitCodes(t *testing.T) {
	e := healthy(t)
	if code := CmdDoctor([]string{"--claude-md", e.md, "--git-excludes", e.ex}); code != 0 {
		t.Fatalf("healthy exit %d", code)
	}
	if err := os.Remove(e.md); err != nil {
		t.Fatal(err)
	}
	if code := CmdDoctor([]string{"--claude-md", e.md, "--git-excludes", e.ex}); code != exitChecksFailed {
		t.Fatalf("broken exit %d", code)
	}
	if code := CmdDoctor([]string{"--bogus"}); code != proto.ExitUsage {
		t.Fatalf("usage exit %d", code)
	}
}
