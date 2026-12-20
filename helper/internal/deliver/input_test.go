package deliver

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

func TestStripInvisible(t *testing.T) {
	cases := map[string]string{
		"a​b‌‎‏":                               "ab",
		"a⁠⁡⁢⁣⁤":                               "a",
		"x\uFEFFy":                             "xy",
		"‪evil‮⁦⁩":                             "evil",
		"hi\U000E0049\U000E0067\U000E007F":     "hi",
		"s­oft":                                "soft",
		"v\U000E0100":                          "v",
		"plain Привет 👍 ❤️":                    "plain Привет 👍 ❤️",
		"👨‍👩‍👧":                                "👨‍👩‍👧", // ZWJ between emoji is kept
		"a‍b":                                  "ab",    // ZWJ between letters is not
		"‍👍":                                   "👍",
		"👍‍":                                   "👍",
		"x‍‍👍":                                 "x👍",
		"a\u3164b\u2800c\u115Fd\u034Fe\uFFA0f": "abcdef", // blank-looking letters outside Cf
	}
	for in, want := range cases {
		if got := sanitize(in); got != want {
			t.Errorf("sanitize(%q) = %q, want %q", in, got, want)
		}
	}
	if got := sanitizeTemplate("{note}‮​"); got != "{note}" {
		t.Errorf("template: %q", got)
	}
}

func TestInvisibleReachesNoTmuxAndNoPath(t *testing.T) {
	dir := t.TempDir()
	tg := testTarget(dir)
	f := newFake(t, tg)
	if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "tmux", "--text", "a‮b​c", "--note", "\U000E0041n"}); code != 0 {
		t.Fatalf("exit %d: %s", code, f.out.String())
	}
	for _, c := range f.tmux {
		if c.args[0] == "load-buffer" && strings.ContainsAny(c.stdin, "‮​\U000E0041") {
			t.Errorf("invisible character reached tmux: %q", c.stdin)
		}
	}
	f.out.Reset()
	if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "tmux", "--path", dir + "/a‮b"}); code != proto.ExitUsage {
		t.Errorf("path with bidi control: exit %d", code)
	}
}

func jsonRun(f *fake, stdin string, args ...string) int {
	f.env.stdin = strings.NewReader(stdin)
	return run(f.env, append([]string{"--session", "s_abc123"}, args...))
}

func loadedText(f *fake) string {
	var b strings.Builder
	for _, c := range f.tmux {
		if c.args[0] == "load-buffer" {
			b.WriteString(c.stdin)
		}
	}
	return b.String()
}

func TestInputJSON(t *testing.T) {
	t.Run("text and note like the flags", func(t *testing.T) {
		f := newFake(t, testTarget(t.TempDir()))
		if code := jsonRun(f, `{"text":"hello ‮ there\u001b[0m","note":"n"}`, "--mode", "tmux", "--input-json"); code != 0 {
			t.Fatalf("exit %d: %s", code, f.out.String())
		}
		g := newFake(t, testTarget(t.TempDir()))
		if code := run(g.env, []string{"--session", "s_abc123", "--mode", "tmux", "--text", "hello ‮ there\x1b[0m", "--note", "n"}); code != 0 {
			t.Fatal(code)
		}
		if loadedText(f) != loadedText(g) || loadedText(f) == "" {
			t.Errorf("json %q, flags %q", loadedText(f), loadedText(g))
		}
		if strings.ContainsAny(loadedText(f), "‮\x1b") {
			t.Errorf("unsanitized: %q", loadedText(f))
		}
	})
	t.Run("template", func(t *testing.T) {
		f := newFake(t, testTarget(t.TempDir()))
		if code := jsonRun(f, `{"text":"T","template":"{text}!"}`, "--mode", "socket", "--input-json"); code != 0 {
			t.Fatalf("exit %d: %s", code, f.out.String())
		}
		f.waitSent(t, 1)
		if !strings.Contains(f.sent[0], "[SessionDrop] T!") {
			t.Errorf("sent %q", f.sent[0])
		}
	})
	t.Run("all fields optional but something must be delivered", func(t *testing.T) {
		f := newFake(t, testTarget(t.TempDir()))
		if code := jsonRun(f, `{}`, "--mode", "tmux", "--input-json"); code != proto.ExitUsage {
			t.Errorf("empty object: exit %d", code)
		}
		p := tempFile(t, t.TempDir(), "a.txt", 3)
		if code := jsonRun(f, `{}`, "--mode", "tmux", "--input-json", "--path", p); code != 0 {
			t.Errorf("path only: exit %d: %s", code, f.out.String())
		}
	})
	t.Run("bad input", func(t *testing.T) {
		for name, in := range map[string]string{"empty": ``, "not json": `hi`, "array": `[1]`, "two objects": `{"text":"a"}{"text":"b"}`, "wrong type": `{"text":5}`} {
			f := newFake(t, testTarget(t.TempDir()))
			if code := jsonRun(f, in, "--mode", "tmux", "--input-json"); code != proto.ExitUsage {
				t.Errorf("%s: exit %d", name, code)
			}
			if len(f.tmux) != 0 {
				t.Errorf("%s: delivered", name)
			}
		}
	})
	t.Run("not combined with the flags", func(t *testing.T) {
		f := newFake(t, testTarget(t.TempDir()))
		if code := jsonRun(f, `{"text":"a"}`, "--mode", "tmux", "--input-json", "--text", "b"); code != proto.ExitUsage {
			t.Errorf("exit %d", code)
		}
	})
}

// A cwd inbox directory that another account could write to is not used (item 9).
func TestLongTextForeignModeInboxUsesFallback(t *testing.T) {
	cwd := t.TempDir()
	sd := filepath.Join(cwd, ".sessiondrop")
	if err := os.MkdirAll(filepath.Join(sd, "inbox"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(filepath.Join(sd, "inbox"), 0o777); err != nil {
		t.Fatal(err)
	}
	tg := testTarget(cwd)
	f := newFake(t, tg)
	long := strings.Repeat("x", LongText+1)
	if code := run(f.env, []string{"--session", tg.Session.Key, "--mode", "none", "--text", long}); code != 0 {
		t.Fatalf("exit %d: %s", code, f.out.String())
	}
	want := filepath.Join(f.env.home, ".sessiondrop", "inbox", "s_abc123", "20261219-114502-text.md")
	if r := f.result(t); !slices.Equal(r.Written, []string{want}) {
		t.Errorf("written %v, want %s", r.Written, want)
	}
	if got := dirEntries(t, filepath.Join(sd, "inbox")); len(got) != 0 {
		t.Errorf("wrote into the group/other-writable inbox: %v", got)
	}
}
