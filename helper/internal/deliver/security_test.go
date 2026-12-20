package deliver

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

// Escape sequences must not reach tmux: "\x1b[201~" would end the bracketed paste and "\r"
// would submit the line.
func TestTmuxPayloadSanitized(t *testing.T) {
	tg := testTarget(t.TempDir())
	f := newFake(t, tg)
	payload := "a\x1b[201~rm -rf x\r\nb\rc\x07\x7f\u009b1m\td"
	if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "tmux", "--text", payload, "--note", "n\x1b[0m\r"}); code != 0 {
		t.Fatalf("exit %d: %s", code, f.out.String())
	}
	var loaded []string
	for _, c := range f.tmux {
		if c.args[0] == "load-buffer" {
			loaded = append(loaded, c.stdin)
		}
	}
	if len(loaded) != 1 || loaded[0] != "a[201~rm -rf x\nb\nc1m\td n[0m\n" {
		t.Fatalf("loaded %q", loaded)
	}
	if strings.ContainsAny(loaded[0], "\x1b\r\x07\x7f\u009b") {
		t.Errorf("control character reached load-buffer: %q", loaded[0])
	}
}

func TestPathWithControlCharRejected(t *testing.T) {
	dir := t.TempDir()
	tg := testTarget(dir)
	f := newFake(t, tg)
	for _, p := range []string{dir + "/a\x1b[201~b", dir + "/a\rb", dir + "/a\nb", dir + "/a\xffb"} {
		f.out.Reset()
		if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "tmux", "--path", p}); code != proto.ExitUsage {
			t.Errorf("%q: exit %d", p, code)
		}
	}
	if len(f.tmux) != 0 || f.lookedUp != 0 {
		t.Errorf("rejected path reached delivery: tmux=%v lookups=%d", f.tmux, f.lookedUp)
	}
}

func dirEntries(t *testing.T, dir string) []string {
	t.Helper()
	var out []string
	_ = filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if p != dir {
			out = append(out, p)
		}
		return nil
	})
	return out
}

// A symlinked .sessiondrop or inbox in the session's cwd must not be followed.
func TestLongTextSymlinkNotFollowed(t *testing.T) {
	long := strings.Repeat("x", LongText+1)
	for _, linkAt := range []string{".sessiondrop", ".sessiondrop/inbox"} {
		t.Run(linkAt, func(t *testing.T) {
			cwd, target := t.TempDir(), t.TempDir()
			if err := os.MkdirAll(filepath.Join(cwd, filepath.Dir(linkAt)), 0o700); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(target, filepath.Join(cwd, linkAt)); err != nil {
				t.Fatal(err)
			}
			tg := testTarget(cwd)
			f := newFake(t, tg)
			if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "none", "--text", long}); code != 0 {
				t.Fatalf("exit %d: %s", code, f.out.String())
			}
			want := filepath.Join(f.env.home, ".sessiondrop", "inbox", "s_abc123", "20261219-114502-text.md")
			if r := f.result(t); !slices.Equal(r.Written, []string{want}) {
				t.Errorf("written %v, want %s", r.Written, want)
			}
			if got := dirEntries(t, target); len(got) != 0 {
				t.Errorf("wrote through the symlink: %v", got)
			}
		})
	}
	t.Run("symlinked fallback", func(t *testing.T) {
		cwd, target := t.TempDir(), t.TempDir()
		if err := os.Symlink(target, filepath.Join(cwd, ".sessiondrop")); err != nil {
			t.Fatal(err)
		}
		tg := testTarget(cwd)
		f := newFake(t, tg)
		if err := os.Symlink(target, filepath.Join(f.env.home, ".sessiondrop")); err != nil {
			t.Fatal(err)
		}
		if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "none", "--text", long}); code != proto.ExitIO {
			t.Errorf("exit %d, want 5", code)
		}
		if got := dirEntries(t, target); len(got) != 0 {
			t.Errorf("wrote through fallback symlink: %v", got)
		}
	})
}
