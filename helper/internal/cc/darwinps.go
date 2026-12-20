package cc

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// darwinProcs reads processes through ps(1), the way Claude Code itself does on macOS.
// The parsing is plain Go without build tags so it is tested on Linux too; only the
// default constructor (proc_darwin.go) runs the real ps.
//
// procStart on macOS: Claude Code 2.1.319 computes it as the trimmed output of
// `LC_ALL=C TZ=UTC ps -o lstart= -p <pid>` (read from the 2.1.319 code; not measured on a Mac).
type darwinProcs struct {
	// Run runs name with args and extra environment and returns stdout.
	Run func(env []string, name string, args ...string) ([]byte, error)
}

func (d darwinProcs) Get(pid int) (*Proc, error) {
	ps := strconv.Itoa(pid)
	out, err := d.Run(nil, "ps", "-o", "ppid=,tty=,comm=", "-p", ps)
	if err != nil || strings.TrimSpace(string(out)) == "" {
		return nil, fmt.Errorf("pid %d: %w", pid, os.ErrNotExist)
	}
	p, err := parseDarwinPs(pid, string(out))
	if err != nil {
		return nil, err
	}
	ls, err := d.Run([]string{"LC_ALL=C", "TZ=UTC"}, "ps", "-o", "lstart=", "-p", ps)
	if err != nil {
		return nil, fmt.Errorf("pid %d: %w", pid, os.ErrNotExist)
	}
	p.Start = strings.TrimSpace(string(ls))
	if cmd, err := d.Run(nil, "ps", "-ww", "-o", "command=", "-p", ps); err == nil {
		p.Args = strings.Fields(string(cmd))
	}
	return p, nil
}

// parseDarwinPs parses one line of `ps -o ppid=,tty=,comm=`. comm on macOS is the executable
// path and may contain spaces, so it is the rest of the line.
func parseDarwinPs(pid int, out string) (*Proc, error) {
	line := strings.TrimSpace(strings.SplitN(out, "\n", 2)[0])
	f := strings.Fields(line)
	if len(f) < 3 {
		return nil, fmt.Errorf("ps: malformed line %q", line)
	}
	ppid, err := strconv.Atoi(f[0])
	if err != nil {
		return nil, fmt.Errorf("ps: ppid: %w", err)
	}
	// comm starts after the second field; keep its inner spaces.
	rest := strings.TrimSpace(line[strings.Index(line, f[1])+len(f[1]):])
	return &Proc{PID: pid, PPID: ppid, TTY: darwinTTY(f[1]), Comm: filepath.Base(rest), Exe: rest}, nil
}

// darwinTTY maps ps's tty column ("ttys003", "??") to a device path.
func darwinTTY(t string) string {
	if t == "" || t == "??" || t == "-" {
		return ""
	}
	if strings.HasPrefix(t, "/dev/") {
		return t
	}
	if !strings.HasPrefix(t, "tty") {
		t = "tty" + t
	}
	return "/dev/" + t
}

func (d darwinProcs) ConfigDirs(versionsDir string) []string {
	out, err := d.Run(nil, "ps", "-axwwE", "-o", "command=")
	if err != nil {
		return nil
	}
	return parseDarwinConfigDirs(string(out), versionsDir)
}

// parseDarwinConfigDirs reads `ps -axwwE -o command=` (command line followed by the
// environment) and returns CLAUDE_CONFIG_DIR of Claude Code processes: argv[0] under
// versionsDir, or named "claude" (macOS shows argv[0], which is often the ~/.local/bin link).
func parseDarwinConfigDirs(out, versionsDir string) []string {
	var dirs []string
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(line)
		if len(f) == 0 {
			continue
		}
		if !under(f[0], versionsDir) && filepath.Base(f[0]) != "claude" {
			continue
		}
		for _, tok := range f[1:] {
			if v, ok := strings.CutPrefix(tok, "CLAUDE_CONFIG_DIR="); ok && v != "" {
				dirs = append(dirs, v)
			}
		}
	}
	return dirs
}
