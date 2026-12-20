// Package setup implements `sessiondrop setup` and `sessiondrop uninstall` (spec §7, phase 1 criterion 1.6).
package setup

import (
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

// Injectable external inputs.
var (
	HomeDir = os.UserHomeDir
	Getenv  = os.Getenv
	// RunGit runs git with args and returns trimmed stdout.
	RunGit = func(args ...string) (string, error) {
		out, err := exec.Command("git", args...).Output()
		return strings.TrimSpace(string(out)), err
	}
)

// Options carry the paths; empty means the default.
type Options struct {
	ClaudeMD    string
	GitExcludes string
}

// FileReport describes what happened to one file.
type FileReport struct {
	Path   string `json:"path"`
	Target string `json:"target,omitempty"` // file that holds the bytes, if Path is a symlink
	Action string `json:"action"`           // added | updated | unchanged | removed | absent | created | kept
}

// Report is the JSON result of setup and uninstall.
type Report struct {
	ClaudeMD        FileReport      `json:"claudeMd"`
	GitExcludes     FileReport      `json:"gitExcludes"`
	SessionDropHome FileReport      `json:"sessiondropHome"` // created | unchanged | kept (uninstall keeps your data)
	Migration       []MigrationStep `json:"migration,omitempty"`
}

// ResolveClaudeMD returns the CLAUDE.md path: flag value or ~/.claude/CLAUDE.md.
func ResolveClaudeMD(flagVal string) (string, error) {
	if flagVal != "" {
		return flagVal, nil
	}
	h, err := HomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(h, ".claude", "CLAUDE.md"), nil
}

// ResolveExcludes returns the global git excludes path: flag value, `git config --global
// core.excludesFile`, $XDG_CONFIG_HOME/git/ignore, or ~/.config/git/ignore.
func ResolveExcludes(flagVal string) (string, error) {
	h, err := HomeDir()
	if err != nil {
		return "", err
	}
	if flagVal != "" {
		return expandHome(flagVal, h), nil
	}
	if v, err := RunGit("config", "--global", "--get", "core.excludesfile"); err == nil && v != "" {
		return expandHome(v, h), nil
	}
	if x := Getenv("XDG_CONFIG_HOME"); x != "" {
		return filepath.Join(x, "git", "ignore"), nil
	}
	return filepath.Join(h, ".config", "git", "ignore"), nil
}

// SessionDropHome returns ~/.sessiondrop.
func SessionDropHome() (string, error) {
	h, err := HomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(h, ".sessiondrop"), nil
}

var sessiondropSubdirs = []string{"outbox", "inbox", "state", "log"}

// Setup applies the block, the excludes entry and the ~/.sessiondrop tree. Idempotent.
func Setup(o Options) (*Report, error) {
	r := &Report{}
	md, err := ResolveClaudeMD(o.ClaudeMD)
	if err != nil {
		return nil, err
	}
	legacyMD := false
	oldBlock := ""
	r.ClaudeMD, err = editFile(md, 0o644, func(s string) (string, error) {
		_, _, found, ferr := findBlock(s, BlockStart, BlockEnd)
		if ferr != nil {
			return s, ferr
		}
		li, le, legacy, lerr := findBlock(s, legacyBlockStart, legacyBlockEnd)
		if lerr != nil {
			return s, lerr
		}
		switch {
		case legacy && found:
			// the new block is left as it is; the old one goes
			legacyMD = true
			oldBlock = s[li:le]
			return removeBlock(s, legacyBlockStart, legacyBlockEnd)
		case legacy:
			// the one case where setup rewrites: the old block becomes the new one, in place
			legacyMD = true
			oldBlock = s[li:le]
			return s[:li] + CurrentBlock() + s[le:], nil
		case found:
			// a block that is already there stays as it is, in whatever language and with whatever edits
			return s, nil
		}
		return insertBlock(s, CurrentBlock(), BlockStart, BlockEnd)
	}, true)
	if err != nil {
		return nil, err
	}
	if legacyMD {
		// the old block may carry the user's own edits: keep a copy next to the file
		backup := md + ".podai-block.bak" // oss:keep
		if werr := os.WriteFile(backup, []byte(oldBlock), 0o600); werr != nil {
			return nil, fmt.Errorf("saving the old block to %s: %w", backup, werr)
		}
		r.Migration = append(r.Migration, MigrationStep{Step: "claude-md-block", Path: md, Action: "replaced", Detail: "old marked block replaced by the SessionDrop block; the old text is in " + backup})
	}
	ex, err := ResolveExcludes(o.GitExcludes)
	if err != nil {
		return nil, err
	}
	// A plain pre-existing ".sessiondrop/" line already does the job; leave it alone.
	legacyEx := false
	r.GitExcludes, err = editFile(ex, 0o644, func(s string) (string, error) {
		legacyEx = hasLegacyExclude(s)
		if _, _, found, ferr := findBlock(s, excludeStart, excludeEnd); ferr == nil && !found && HasExclude(s) {
			return s, nil
		}
		return insertBlock(s, excludeBlock, excludeStart, excludeEnd)
	}, true)
	if err != nil {
		return nil, err
	}
	if legacyEx {
		r.Migration = append(r.Migration, MigrationStep{Step: "git-excludes", Path: ex, Action: "kept", Detail: "old " + legacyExcludeLine + " entry left as it is"})
	}
	r.SessionDropHome, err = ensureHome()
	if err != nil {
		return nil, err
	}
	r.Migration = append(r.Migration, migrateOutbox()...)
	r.Migration = append(r.Migration, legacyBinaryStep()...)
	return r, nil
}

// Uninstall removes the block and the excludes entry. ~/.sessiondrop is kept: it may hold files.
func Uninstall(o Options) (*Report, error) {
	r := &Report{}
	md, err := ResolveClaudeMD(o.ClaudeMD)
	if err != nil {
		return nil, err
	}
	legacyMD := false
	r.ClaudeMD, err = editFile(md, 0o644, func(s string) (string, error) {
		legacyMD = HasLegacyBlock(s)
		s, err := removeBlock(s, BlockStart, BlockEnd)
		if err != nil {
			return s, err
		}
		return removeBlock(s, legacyBlockStart, legacyBlockEnd)
	}, false)
	if err != nil {
		return nil, err
	}
	if legacyMD && r.ClaudeMD.Action == "removed" {
		r.Migration = append(r.Migration, MigrationStep{Step: "claude-md-block", Path: md, Action: "removed", Detail: "old marked block removed"})
	}
	ex, err := ResolveExcludes(o.GitExcludes)
	if err != nil {
		return nil, err
	}
	legacyEx := false
	r.GitExcludes, err = editFile(ex, 0o644, func(s string) (string, error) {
		legacyEx = strings.Contains(s, legacyExcludeStart)
		s, err := removeBlock(s, excludeStart, excludeEnd)
		if err != nil {
			return s, err
		}
		return removeBlock(s, legacyExcludeStart, legacyExcludeEnd)
	}, false)
	if err != nil {
		return nil, err
	}
	if legacyEx && r.GitExcludes.Action == "removed" {
		r.Migration = append(r.Migration, MigrationStep{Step: "git-excludes", Path: ex, Action: "removed", Detail: "old marked block removed"})
	}
	home, err := SessionDropHome()
	if err != nil {
		return nil, err
	}
	r.SessionDropHome = FileReport{Path: home, Action: "kept"}
	return r, nil
}

// editFile applies fn to the file behind path (following symlinks). With create=false a missing
// file is left missing.
func editFile(path string, defMode os.FileMode, fn func(string) (string, error), create bool) (FileReport, error) {
	rep := FileReport{Path: path}
	target, err := resolveTarget(path)
	if err != nil {
		return rep, err
	}
	if target != path {
		rep.Target = target
	}
	old, exists, err := readFile(target)
	if err != nil {
		return rep, err
	}
	if !exists && !create {
		rep.Action = "absent"
		return rep, nil
	}
	nw, err := fn(old)
	if err != nil {
		return rep, err
	}
	if exists && nw == old {
		rep.Action = "unchanged"
		return rep, nil
	}
	if err := writeAtomic(target, nw, defMode); err != nil {
		return rep, err
	}
	switch {
	case !create:
		rep.Action = "removed"
	case exists && strings.Contains(old, legacyBlockStart) && !strings.Contains(old, "sessiondrop:start"):
		rep.Action = "updated"
	case !exists || !strings.Contains(old, "sessiondrop:start"):
		rep.Action = "added"
	default:
		rep.Action = "updated"
	}
	return rep, nil
}

func ensureHome() (FileReport, error) {
	home, err := SessionDropHome()
	if err != nil {
		return FileReport{}, err
	}
	rep := FileReport{Path: home, Action: "unchanged"}
	for _, d := range append([]string{""}, sessiondropSubdirs...) {
		p := filepath.Join(home, d)
		fi, err := os.Stat(p)
		if err != nil {
			if err := os.MkdirAll(p, 0o700); err != nil {
				return rep, err
			}
			rep.Action = "created"
			continue
		}
		if fi.Mode().Perm() != 0o700 {
			if err := os.Chmod(p, 0o700); err != nil {
				return rep, err
			}
			rep.Action = "created"
		}
	}
	return rep, nil
}

func parse(name string, args []string) (Options, int, bool) {
	var o Options
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.StringVar(&o.ClaudeMD, "claude-md", "", "path of the global CLAUDE.md")
	fs.StringVar(&o.GitExcludes, "git-excludes", "", "path of the global git excludes file")
	if err := fs.Parse(args); err != nil {
		return o, proto.Fail(proto.ExitUsage, "%s: %v", name, err), false
	}
	if fs.NArg() > 0 {
		return o, proto.Fail(proto.ExitUsage, "%s: unexpected argument %q", name, fs.Arg(0)), false
	}
	return o, 0, true
}

func run(name string, args []string, fn func(Options) (*Report, error)) int {
	o, code, ok := parse(name, args)
	if !ok {
		return code
	}
	r, err := fn(o)
	if err != nil {
		return proto.Fail(proto.ExitIO, "%s: %v", name, err)
	}
	_ = proto.Print(os.Stdout, r)
	return proto.ExitOK
}

func CmdSetup(args []string) int     { return run("setup", args, Setup) }
func CmdUninstall(args []string) int { return run("uninstall", args, Uninstall) }
