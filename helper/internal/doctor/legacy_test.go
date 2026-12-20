package doctor

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLegacyCheckHealthyIsOK(t *testing.T) {
	e := healthy(t)
	expect(t, e, "legacy-podai", OK, "no leftovers") // oss:keep
}

func TestLegacyBlockWarns(t *testing.T) {
	e := healthy(t)
	b, _ := os.ReadFile(e.md)
	old := "<!-- podai:start -->\nold\n<!-- podai:end -->\n" // oss:keep
	if err := os.WriteFile(e.md, append([]byte(old), b...), 0o644); err != nil {
		t.Fatal(err)
	}
	r := expect(t, e, "legacy-podai", Warn, "old CLAUDE.md block")                                                            // oss:keep
	if m := find(t, r, "legacy-podai").Message; !strings.Contains(m, "sessiondrop setup") || !strings.Contains(m, "delete") { // oss:keep
		t.Errorf("no fix in %q", m)
	}
	if !r.OK {
		t.Error("a legacy warning must not fail the report")
	}
}

func TestLegacyBinaryWarns(t *testing.T) {
	e := healthy(t)
	bin := filepath.Join(e.home, ".local", "bin", "podai") // oss:keep
	if err := os.MkdirAll(filepath.Dir(bin), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(bin, []byte("x"), 0o755); err != nil {
		t.Fatal(err)
	}
	expect(t, e, "legacy-podai", Warn, bin) // oss:keep
}

// Only items setup would move count: received ("acked") ones stay behind and are not a leftover to act on.
func TestLegacyOutboxWarnsOnlyAboutUnreceivedItems(t *testing.T) {
	e := healthy(t)
	box := filepath.Join(e.home, ".podai", "outbox") // oss:keep
	item := func(id string, acked bool) {
		d := filepath.Join(box, id)
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(d, "meta.json"), []byte("{}"), 0o600); err != nil {
			t.Fatal(err)
		}
		if acked {
			if err := os.WriteFile(filepath.Join(d, "acked"), []byte("x"), 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := os.MkdirAll(box, 0o700); err != nil {
		t.Fatal(err)
	}
	expect(t, e, "legacy-podai", OK, "no leftovers") // oss:keep
	item("20261201-100000-aaaaaaaa", true)
	expect(t, e, "legacy-podai", OK, "no leftovers") // oss:keep
	item("20261201-100001-bbbbbbbb", false)
	expect(t, e, "legacy-podai", Warn, "1 unreceived item(s) in "+box) // oss:keep
}
