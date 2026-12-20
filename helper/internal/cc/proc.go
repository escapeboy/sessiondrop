package cc

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// Proc is what the adapter needs about one process.
type Proc struct {
	PID   int
	PPID  int
	Start string // process start identity, computed exactly as Claude Code computes procStart
	TTY   string // "/dev/pts/N" (Linux), "/dev/ttysNNN" (macOS) or ""
	Exe   string
	Comm  string
	Args  []string
}

// ProcSource reads processes. Implementations: linuxProcs (/proc) and darwinProcs (ps).
type ProcSource interface {
	// Get returns the process or an error wrapping os.ErrNotExist.
	Get(pid int) (*Proc, error)
	// ConfigDirs returns CLAUDE_CONFIG_DIR of processes whose executable is under versionsDir.
	ConfigDirs(versionsDir string) []string
}

// linuxProcs reads a /proc tree rooted at Root ("/proc" on a real machine).
type linuxProcs struct{ Root string }

func (l linuxProcs) Get(pid int) (*Proc, error) {
	dir := filepath.Join(l.Root, strconv.Itoa(pid))
	b, err := os.ReadFile(filepath.Join(dir, "stat"))
	if err != nil {
		return nil, err
	}
	p, err := parseProcStat(string(b))
	if err != nil {
		return nil, err
	}
	if cl, err := os.ReadFile(filepath.Join(dir, "cmdline")); err == nil {
		p.Args = splitNul(cl)
	}
	p.Exe, _ = os.Readlink(filepath.Join(dir, "exe"))
	return p, nil
}

func (l linuxProcs) ConfigDirs(versionsDir string) []string {
	ents, err := os.ReadDir(l.Root)
	if err != nil {
		return nil
	}
	var out []string
	for _, e := range ents {
		if _, err := strconv.Atoi(e.Name()); err != nil {
			continue
		}
		dir := filepath.Join(l.Root, e.Name())
		exe, err := os.Readlink(filepath.Join(dir, "exe"))
		if err != nil || !under(exe, versionsDir) {
			continue
		}
		env, err := os.ReadFile(filepath.Join(dir, "environ"))
		if err != nil {
			continue
		}
		for _, kv := range splitNul(env) {
			if v, ok := strings.CutPrefix(kv, "CLAUDE_CONFIG_DIR="); ok && v != "" {
				out = append(out, v)
			}
		}
	}
	return out
}

// parseProcStat parses /proc/<pid>/stat. comm may contain spaces and parentheses, so fields
// are counted from the last ')'. procStart is field 22 (starttime), as Claude Code reads it.
func parseProcStat(s string) (*Proc, error) {
	open := strings.IndexByte(s, '(')
	close := strings.LastIndexByte(s, ')')
	if open < 0 || close < open {
		return nil, errors.New("stat: malformed")
	}
	pid, err := strconv.Atoi(strings.TrimSpace(s[:open]))
	if err != nil {
		return nil, fmt.Errorf("stat: pid: %w", err)
	}
	f := strings.Fields(s[close+1:]) // f[0] is field 3 (state)
	if len(f) < 20 {
		return nil, errors.New("stat: short")
	}
	ppid, _ := strconv.Atoi(f[1])
	ttyNr, _ := strconv.ParseInt(f[4], 10, 64)
	return &Proc{PID: pid, PPID: ppid, Comm: s[open+1 : close], TTY: linuxTTY(ttyNr), Start: f[19]}, nil
}

// linuxTTY turns stat's tty_nr into a /dev/pts path. Only pseudo-terminals are mapped
// (tmux panes are always pts); anything else is "".
func linuxTTY(n int64) string {
	if n <= 0 {
		return ""
	}
	major := (n >> 8) & 0xfff
	minor := (n & 0xff) | ((n >> 12) & 0xfff00)
	if major >= 136 && major <= 143 {
		return fmt.Sprintf("/dev/pts/%d", (major-136)*256+minor)
	}
	return ""
}

func splitNul(b []byte) []string {
	b = bytes.TrimRight(b, "\x00")
	if len(b) == 0 {
		return nil
	}
	parts := bytes.Split(b, []byte{0})
	out := make([]string, len(parts))
	for i, p := range parts {
		out[i] = string(p)
	}
	return out
}

func under(p, dir string) bool {
	rel, err := filepath.Rel(dir, p)
	return err == nil && rel != "." && !strings.HasPrefix(rel, "..")
}
