package setup

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// The product used to be called Podai (v0.1.x). Everything that finds, replaces or removes what // oss:keep
// that version installed goes by these names. Each literal carries oss:keep for the rename script.
const (
	legacyBlockStart   = "<!-- podai:start -->" // oss:keep
	legacyBlockEnd     = "<!-- podai:end -->"   // oss:keep
	legacyExcludeStart = "# podai:start"        // oss:keep
	legacyExcludeEnd   = "# podai:end"          // oss:keep
	legacyHomeName     = ".podai"               // oss:keep
	legacyBinName      = "podai"                // oss:keep
	legacyExcludeLine  = ".podai/"              // oss:keep
)

var outboxIDRe = regexp.MustCompile(`^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}$`)

// MigrationStep is one thing setup or uninstall did about an old (Podai) install. // oss:keep
type MigrationStep struct {
	Step   string `json:"step"`             // claude-md-block | git-excludes | outbox | legacy-binary
	Path   string `json:"path,omitempty"`   // file or directory concerned
	Action string `json:"action"`           // replaced | removed | moved | skipped | kept | failed
	Detail string `json:"detail,omitempty"` // why, or the error
}

// HasLegacyBlock reports whether s still has the old CLAUDE.md block (a start marker is enough:
// a damaged old block is also something to clean up).
func HasLegacyBlock(s string) bool { return strings.Contains(s, legacyBlockStart) }

// hasLegacyExclude reports whether the excludes file holds the old marked block or a plain old line.
func hasLegacyExclude(s string) bool {
	if strings.Contains(s, legacyExcludeStart) {
		return true
	}
	for _, l := range strings.Split(s, "\n") {
		switch strings.TrimSpace(l) {
		case legacyExcludeLine, legacyHomeName, "/" + legacyExcludeLine, "/" + legacyHomeName:
			return true
		}
	}
	return false
}

// LegacyHome returns ~/.podai. // oss:keep
func LegacyHome() (string, error) {
	h, err := HomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(h, legacyHomeName), nil
}

// LegacyBinary returns ~/.local/bin/podai. // oss:keep
func LegacyBinary() (string, error) {
	h, err := HomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(h, ".local", "bin", legacyBinName), nil
}

// PendingLegacyOutbox lists the ids of the old outbox items that were never received: a directory
// with a meta.json and no "acked" marker. These are the items `setup` moves; doctor warns only about them.
func PendingLegacyOutbox() (box string, ids []string, err error) {
	oldHome, err := LegacyHome()
	if err != nil {
		return "", nil, err
	}
	box = filepath.Join(oldHome, "outbox")
	ents, err := os.ReadDir(box)
	if err != nil {
		return box, nil, err
	}
	for _, e := range ents {
		id := e.Name()
		if !outboxIDRe.MatchString(id) {
			continue
		}
		src := filepath.Join(box, id)
		if fi, err := os.Lstat(src); err != nil || !fi.IsDir() {
			continue // a symlink or a file is not an item
		}
		if _, err := os.Stat(filepath.Join(src, "meta.json")); err != nil {
			continue
		}
		if _, err := os.Stat(filepath.Join(src, "acked")); err == nil {
			continue // already received: not pending
		}
		ids = append(ids, id)
	}
	return box, ids, nil
}

// migrateOutbox moves the pending (not yet acknowledged) outbox items of the old install into the
// new outbox. An item whose id already exists there is skipped. Nothing is ever deleted.
func migrateOutbox() []MigrationStep {
	oldBox, ids, err := PendingLegacyOutbox()
	if err != nil {
		return nil
	}
	newHome, err := SessionDropHome()
	if err != nil {
		return nil
	}
	newBox := filepath.Join(newHome, "outbox")
	var steps []MigrationStep
	for _, id := range ids {
		src, dst := filepath.Join(oldBox, id), filepath.Join(newBox, id)
		step := MigrationStep{Step: "outbox", Path: src}
		if _, err := os.Lstat(dst); err == nil {
			step.Action, step.Detail = "skipped", "an item with this id already exists in "+newBox
		} else if !errors.Is(err, os.ErrNotExist) {
			step.Action, step.Detail = "failed", err.Error()
		} else if err := os.Rename(src, dst); err != nil {
			step.Action, step.Detail = "failed", err.Error()
		} else {
			step.Action, step.Detail = "moved", "to "+dst
		}
		steps = append(steps, step)
	}
	return steps
}

// legacyBinaryStep reports a leftover old helper (never deleted by setup).
func legacyBinaryStep() []MigrationStep {
	p, err := LegacyBinary()
	if err != nil {
		return nil
	}
	if _, err := os.Lstat(p); err != nil {
		return nil
	}
	return []MigrationStep{{Step: "legacy-binary", Path: p, Action: "kept", Detail: fmt.Sprintf("delete %s when nothing uses it any more", p)}}
}
