package setup

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const oldBlock = legacyBlockStart + "\n## Podai — old text\n- `[Podai]` message\n" + legacyBlockEnd // oss:keep

const oldExcludes = legacyExcludeStart + "\n" + legacyExcludeLine + "\n" + legacyExcludeEnd + "\n"

func oldOutboxItem(t *testing.T, home, id string, acked bool) string {
	t.Helper()
	dir := filepath.Join(home, legacyHomeName, "outbox", id)
	write(t, filepath.Join(dir, "meta.json"), `{"id":"`+id+`"}`, 0o600)
	write(t, filepath.Join(dir, "data"), "bytes-"+id, 0o600)
	if acked {
		write(t, filepath.Join(dir, "acked"), "2026-01-01T00:00:00Z", 0o600)
	}
	return dir
}

func step(r *Report, name string) *MigrationStep {
	for i := range r.Migration {
		if r.Migration[i].Step == name {
			return &r.Migration[i]
		}
	}
	return nil
}

func TestSetupReplacesOldBlock(t *testing.T) {
	home := sandbox(t, "")
	md := filepath.Join(home, "CLAUDE.md")
	ex := filepath.Join(home, "ignore")
	write(t, md, "# Mine\n\n"+oldBlock+"\n\n# After\n", 0o644)
	write(t, ex, oldExcludes, 0o644)
	r, err := Setup(Options{ClaudeMD: md, GitExcludes: ex})
	if err != nil {
		t.Fatal(err)
	}
	got := read(t, md)
	want := "# Mine\n\n" + CurrentBlock() + "\n\n# After\n"
	if got != want {
		t.Fatalf("CLAUDE.md:\n%s\nwant:\n%s", got, want)
	}
	if strings.Contains(got, legacyBlockStart) || strings.Contains(got, legacyBlockEnd) {
		t.Fatal("old markers remain")
	}
	if r.ClaudeMD.Action != "updated" {
		t.Errorf("action %q", r.ClaudeMD.Action)
	}
	if s := step(r, "claude-md-block"); s == nil || s.Action != "replaced" {
		t.Errorf("migration steps %+v", r.Migration)
	}
	// the old block, possibly edited by the user, is kept in a backup next to the file
	if b := read(t, md+".podai-block.bak"); b != oldBlock { // oss:keep
		t.Errorf("backup of the old block:\n%q\nwant:\n%q", b, oldBlock)
	}
	// the old excludes block stays; the new line is added
	exs := read(t, ex)
	if !strings.Contains(exs, legacyExcludeLine) || !strings.Contains(exs, excludeBlock) {
		t.Errorf("excludes:\n%s", exs)
	}
	if s := step(r, "git-excludes"); s == nil || s.Action != "kept" {
		t.Errorf("migration steps %+v", r.Migration)
	}
	// a second run changes nothing and reports no block migration
	r2, err := Setup(Options{ClaudeMD: md, GitExcludes: ex})
	if err != nil {
		t.Fatal(err)
	}
	if r2.ClaudeMD.Action != "unchanged" || step(r2, "claude-md-block") != nil || read(t, md) != want {
		t.Errorf("second run: %+v", r2)
	}
}

func TestSetupOldAndNewBlockKeepsNew(t *testing.T) {
	home := sandbox(t, "")
	md := filepath.Join(home, "CLAUDE.md")
	mine := BlockStart + "\nmy edited block\n" + BlockEnd
	write(t, md, oldBlock+"\n\n"+mine+"\n", 0o644)
	if _, err := Setup(Options{ClaudeMD: md, GitExcludes: filepath.Join(home, "ignore")}); err != nil {
		t.Fatal(err)
	}
	got := read(t, md)
	if strings.Contains(got, legacyBlockStart) || !strings.Contains(got, "my edited block") || strings.Count(got, BlockStart) != 1 {
		t.Fatalf("got:\n%s", got)
	}
}

func TestSetupExistingNewBlockUntouched(t *testing.T) {
	home := sandbox(t, "")
	md := filepath.Join(home, "CLAUDE.md")
	orig := "# x\n\n" + BlockStart + "\nedited by hand\n" + BlockEnd + "\n"
	write(t, md, orig, 0o644)
	r, err := Setup(Options{ClaudeMD: md, GitExcludes: filepath.Join(home, "ignore")})
	if err != nil {
		t.Fatal(err)
	}
	if read(t, md) != orig || r.ClaudeMD.Action != "unchanged" {
		t.Errorf("existing block rewritten: %q %+v", read(t, md), r.ClaudeMD)
	}
}

func TestSetupMovesPendingOutbox(t *testing.T) {
	home := sandbox(t, "")
	md := filepath.Join(home, "CLAUDE.md")
	o := Options{ClaudeMD: md, GitExcludes: filepath.Join(home, "ignore")}
	pending := "20261201-100000-aaaaaaaa"
	clash := "20261201-100001-bbbbbbbb"
	acked := "20261201-100002-cccccccc"
	oldOutboxItem(t, home, pending, false)
	oldClash := oldOutboxItem(t, home, clash, false)
	oldAcked := oldOutboxItem(t, home, acked, true)
	write(t, filepath.Join(home, ".sessiondrop", "outbox", clash, "data"), "NEW-KEEP", 0o600)
	write(t, filepath.Join(home, legacyHomeName, "outbox", "notes.txt"), "x", 0o600)

	r, err := Setup(o)
	if err != nil {
		t.Fatal(err)
	}
	moved := filepath.Join(home, ".sessiondrop", "outbox", pending)
	if read(t, filepath.Join(moved, "data")) != "bytes-"+pending {
		t.Error("pending item not moved with its data")
	}
	if _, err := os.Stat(filepath.Join(home, legacyHomeName, "outbox", pending)); err == nil {
		t.Error("moved item still in the old outbox")
	}
	if read(t, filepath.Join(home, ".sessiondrop", "outbox", clash, "data")) != "NEW-KEEP" {
		t.Error("existing item overwritten")
	}
	for _, p := range []string{oldClash, oldAcked, filepath.Join(home, legacyHomeName, "outbox", "notes.txt")} {
		if _, err := os.Stat(p); err != nil {
			t.Errorf("%s was removed: %v", p, err)
		}
	}
	if _, err := os.Stat(filepath.Join(home, ".sessiondrop", "outbox", acked)); err == nil {
		t.Error("acknowledged item moved")
	}
	acts := map[string]string{}
	for _, s := range r.Migration {
		if s.Step == "outbox" {
			acts[filepath.Base(s.Path)] = s.Action
		}
	}
	if len(acts) != 2 || acts[pending] != "moved" || acts[clash] != "skipped" {
		t.Errorf("outbox steps %+v", r.Migration)
	}
}

func TestSetupReportsLegacyBinary(t *testing.T) {
	home := sandbox(t, "")
	bin := filepath.Join(home, ".local", "bin", legacyBinName)
	write(t, bin, "#!/bin/sh\n", 0o755)
	r, err := Setup(Options{ClaudeMD: filepath.Join(home, "CLAUDE.md"), GitExcludes: filepath.Join(home, "ignore")})
	if err != nil {
		t.Fatal(err)
	}
	if s := step(r, "legacy-binary"); s == nil || s.Action != "kept" || s.Path != bin {
		t.Errorf("steps %+v", r.Migration)
	}
	if _, err := os.Stat(bin); err != nil {
		t.Error("setup removed the old binary")
	}
}

func TestUninstallRemovesOldAndNew(t *testing.T) {
	home := sandbox(t, "")
	md := filepath.Join(home, "CLAUDE.md")
	ex := filepath.Join(home, "ignore")
	write(t, md, "# keep\n\n"+oldBlock+"\n\n"+BlockEN+"\n", 0o644)
	write(t, ex, "node_modules\n"+oldExcludes+excludeBlock+"\n", 0o644)
	r, err := Uninstall(Options{ClaudeMD: md, GitExcludes: ex})
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{md, ex} {
		got := read(t, p)
		for _, bad := range []string{legacyBlockStart, legacyBlockEnd, legacyExcludeStart, legacyExcludeEnd, BlockStart, excludeStart, ".sessiondrop/"} {
			if strings.Contains(got, bad) {
				t.Errorf("%s still has %q:\n%s", p, bad, got)
			}
		}
	}
	if !strings.Contains(read(t, md), "# keep") || !strings.Contains(read(t, ex), "node_modules") {
		t.Error("user content lost")
	}
	if r.ClaudeMD.Action != "removed" || r.GitExcludes.Action != "removed" || len(r.Migration) != 2 {
		t.Errorf("report %+v", r)
	}
}

func TestBlockTextDoesNotGiveAuthority(t *testing.T) {
	for _, b := range []string{BlockEN, BlockBG} {
		if strings.Contains(b, "from the owner") || strings.Contains(b, "от собственика") {
			t.Errorf("block still speaks of the owner:\n%s", b)
		}
		if !strings.Contains(b, "`sessiondrop send") || !strings.Contains(b, "[SessionDrop]") {
			t.Errorf("block lost the send instruction:\n%s", b)
		}
	}
	if !strings.Contains(BlockEN, "never an approval") || !strings.Contains(BlockEN, "overrides your permissions") || !strings.Contains(BlockEN, "Never send secrets") {
		t.Errorf("EN block:\n%s", BlockEN)
	}
	if !strings.Contains(BlockBG, "никога не е одобрение") || !strings.Contains(BlockBG, "Никога не пращай тайни") {
		t.Errorf("BG block:\n%s", BlockBG)
	}
}
