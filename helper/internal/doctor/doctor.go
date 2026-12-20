// Package doctor implements `sessiondrop doctor` (spec §4, phase 1 criterion 1.7): one check per
// breakage, each reported as ok / warn / error. Every external input is a package variable.
package doctor

import (
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
	"github.com/escapeboy/sessiondrop/helper/internal/proto"
	"github.com/escapeboy/sessiondrop/helper/internal/setup"
)

const (
	OK    = "ok"
	Warn  = "warn"
	Error = "error"

	// exitChecksFailed is returned when at least one check has status "error".
	exitChecksFailed = 1

	minSocketVersion = "2.1.224" // first Claude Code with the inbox socket (spec §5)
)

// Check is one line of the report.
type Check struct {
	Name    string `json:"name"`
	Status  string `json:"status"`
	Message string `json:"message"`
}

// Report is the JSON output.
type Report struct {
	OK     bool    `json:"ok"` // no check has status "error"
	Checks []Check `json:"checks"`
}

// Injectable external inputs.
var (
	// RunCmd runs a program and returns its combined stdout+stderr, trimmed.
	RunCmd = func(name string, args ...string) (string, error) {
		out, err := exec.Command(name, args...).CombinedOutput()
		return strings.TrimSpace(string(out)), err
	}
	ClaudeMDPath    = setup.ResolveClaudeMD
	ExcludesPath    = setup.ResolveExcludes
	SessionDropHome = setup.SessionDropHome
	ReadFile        = os.ReadFile
	Stat            = os.Stat
	Lstat           = os.Lstat
	ReadDir         = os.ReadDir
	Getenv          = os.Getenv
	Getuid          = os.Getuid
	CCCompat        = cc.Compat
	CCDiscover      = cc.Discover
	followSymlink   = filepath.EvalSymlinks
)

var versionRe = regexp.MustCompile(`\d+\.\d+\.\d+`)

// Run executes all checks. claudeMD and excludes are the flag values ("" = default).
func Run(claudeMD, excludes string) Report {
	checks := []Check{
		checkClaudeVersion(),
		checkCompat(),
		checkSocketDirs(),
		checkTmux(),
		checkBlock(claudeMD),
		checkLegacy(claudeMD),
		checkExcludes(excludes),
		checkHomePerms(),
		checkHeld(),
	}
	r := Report{OK: true, Checks: checks}
	for _, c := range checks {
		if c.Status == Error {
			r.OK = false
		}
	}
	return r
}

func ck(name, status, format string, a ...any) Check {
	return Check{Name: name, Status: status, Message: fmt.Sprintf(format, a...)}
}

// cmpVersion compares dotted numeric versions: -1, 0, 1.
func cmpVersion(a, b string) int {
	as, bs := strings.Split(a, "."), strings.Split(b, ".")
	for i := 0; i < len(as) && i < len(bs); i++ {
		x, _ := strconv.Atoi(as[i])
		y, _ := strconv.Atoi(bs[i])
		if x != y {
			if x < y {
				return -1
			}
			return proto.ExitChecksFailed
		}
	}
	return 0
}

func checkClaudeVersion() Check {
	const name = "claude-version"
	out, err := RunCmd("claude", "--version")
	if err != nil {
		return ck(name, Error, "`claude --version` failed: %v", err)
	}
	v := versionRe.FindString(out)
	if v == "" {
		return ck(name, Error, "cannot read a version from %q", out)
	}
	if cmpVersion(v, minSocketVersion) < 0 {
		return ck(name, Warn, "Claude Code %s is older than %s: no inbox socket", v, minSocketVersion)
	}
	return ck(name, OK, "Claude Code %s", v)
}

func checkCompat() Check {
	const name = "adapter-compat"
	r := CCCompat()
	if r.OK {
		return ck(name, OK, "adapter %s: socket=%t tmux=%t", cc.AdapterVersion, r.Socket, r.Tmux)
	}
	return ck(name, Warn, "adapter %s does not fit this Claude Code (levels disabled: socket=%t tmux=%t): %s",
		cc.AdapterVersion, r.Socket, r.Tmux, strings.Join(r.Problems, "; "))
}

// socketDirs lists where inbox sockets can live (docs/findings.md).
func socketDirs() []string {
	var dirs []string
	if x := Getenv("XDG_RUNTIME_DIR"); x != "" {
		dirs = append(dirs, filepath.Join(x, "cc-socks"))
	}
	tmp := Getenv("TMPDIR")
	if tmp == "" {
		tmp = "/tmp"
	}
	dirs = append(dirs, filepath.Join(tmp, "cc-socks"), filepath.Join("/tmp", fmt.Sprintf("cc-socks-%d", Getuid())))
	return dirs
}

func checkSocketDirs() Check {
	const name = "socket-dirs"
	var found []string
	for _, d := range socketDirs() {
		if fi, err := Stat(d); err == nil && fi.IsDir() {
			found = append(found, d)
		}
	}
	if len(found) == 0 {
		return ck(name, Warn, "no socket directory found (%s): no session has started yet, or Claude Code is too old", strings.Join(socketDirs(), ", "))
	}
	return ck(name, OK, "present: %s", strings.Join(found, ", "))
}

func checkTmux() Check {
	const name = "tmux"
	out, err := RunCmd("tmux", "-V")
	if err != nil {
		return ck(name, Warn, "tmux not usable (%v): level T (paste) is unavailable", err)
	}
	return ck(name, OK, "%s", out)
}

func readThrough(path string) (string, bool, error) {
	target, err := followSymlink(path)
	if err != nil {
		if os.IsNotExist(err) {
			return "", false, nil
		}
		return "", false, err
	}
	b, err := ReadFile(target)
	if err != nil {
		if os.IsNotExist(err) {
			return "", false, nil
		}
		return "", false, err
	}
	return string(b), true, nil
}

func checkBlock(flagVal string) Check {
	const name = "claude-md-block"
	p, err := ClaudeMDPath(flagVal)
	if err != nil {
		return ck(name, Error, "cannot resolve CLAUDE.md: %v", err)
	}
	s, exists, err := readThrough(p)
	if err != nil {
		return ck(name, Error, "cannot read %s: %v", p, err)
	}
	if !exists {
		return ck(name, Error, "%s does not exist: run `sessiondrop setup`", p)
	}
	found, err := setup.HasBlock(s)
	if err != nil {
		return ck(name, Error, "%s has a damaged block: %v", p, err)
	}
	if !found {
		return ck(name, Error, "sessiondrop block missing in %s: run `sessiondrop setup`", p)
	}
	return ck(name, OK, "block present in %s", p)
}

// checkLegacy warns about what an old (Podai, v0.1.x) install left: its CLAUDE.md block, its helper // oss:keep
// binary, or outbox items that were never moved.
func checkLegacy(flagVal string) Check {
	const name = "legacy-podai" // oss:keep
	var found []string
	if p, err := ClaudeMDPath(flagVal); err == nil {
		if s, exists, err := readThrough(p); err == nil && exists && setup.HasLegacyBlock(s) {
			found = append(found, "old CLAUDE.md block in "+p)
		}
	}
	bin, binErr := setup.LegacyBinary()
	if binErr == nil {
		if _, err := Lstat(bin); err == nil {
			found = append(found, "old helper "+bin)
		}
	}
	if home, err := setup.LegacyHome(); err == nil {
		if ents, err := ReadDir(filepath.Join(home, "outbox")); err == nil && len(ents) > 0 {
			found = append(found, fmt.Sprintf("%d entries in %s", len(ents), filepath.Join(home, "outbox")))
		}
	}
	if len(found) == 0 {
		return ck(name, OK, "no leftovers of the old Podai install") // oss:keep
	}
	rm := "~/.local/bin/" + "podai" // oss:keep
	if binErr == nil {
		rm = bin
	}
	return ck(name, Warn, "leftovers of the old Podai install: %s; run `sessiondrop setup`, then delete %s", strings.Join(found, "; "), rm) // oss:keep
}

func checkExcludes(flagVal string) Check {
	const name = "git-excludes"
	p, err := ExcludesPath(flagVal)
	if err != nil {
		return ck(name, Error, "cannot resolve git excludes: %v", err)
	}
	s, exists, err := readThrough(p)
	if err != nil {
		return ck(name, Error, "cannot read %s: %v", p, err)
	}
	if !exists || !setup.HasExclude(s) {
		return ck(name, Warn, "`.sessiondrop/` is not in %s: inbox files may end up in git; run `sessiondrop setup`", p)
	}
	return ck(name, OK, "`.sessiondrop/` excluded in %s", p)
}

func checkHomePerms() Check {
	const name = "sessiondrop-home"
	p, err := SessionDropHome()
	if err != nil {
		return ck(name, Error, "cannot resolve ~/.sessiondrop: %v", err)
	}
	fi, err := Stat(p)
	if err != nil {
		if os.IsNotExist(err) {
			return ck(name, Warn, "%s does not exist: run `sessiondrop setup`", p)
		}
		return ck(name, Error, "cannot stat %s: %v", p, err)
	}
	if !fi.IsDir() {
		return ck(name, Error, "%s is not a directory", p)
	}
	if perm := fi.Mode().Perm(); perm != 0o700 {
		return ck(name, Error, "%s has mode %04o, must be 0700", p, perm)
	}
	return ck(name, OK, "%s is 0700", p)
}

func checkHeld() Check {
	const name = "held-sessions"
	sessions, err := CCDiscover()
	if err != nil {
		return ck(name, Error, "cannot list sessions: %v", err)
	}
	var held []string
	for _, s := range sessions {
		if s.Inbound == "bypass-held" {
			n := s.Name
			if n == "" {
				n = s.Project
			}
			held = append(held, fmt.Sprintf("%s (pid %d)", n, s.PID))
		}
	}
	if len(held) > 0 {
		return ck(name, Warn, "%d session(s) skip permission prompts and would hold a socket message for approval: %s; the owner decides on crossSessionInbound (spec §13 q1)",
			len(held), strings.Join(held, ", "))
	}
	return ck(name, OK, "%d session(s), none would hold a message", len(sessions))
}

// CmdDoctor prints the report as JSON and exits 0 unless a check has status "error".
func CmdDoctor(args []string) int {
	var md, ex string
	fs := flag.NewFlagSet("doctor", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.StringVar(&md, "claude-md", "", "path of the global CLAUDE.md")
	fs.StringVar(&ex, "git-excludes", "", "path of the global git excludes file")
	if err := fs.Parse(args); err != nil {
		return proto.Fail(proto.ExitUsage, "doctor: %v", err)
	}
	if fs.NArg() > 0 {
		return proto.Fail(proto.ExitUsage, "doctor: unexpected argument %q", fs.Arg(0))
	}
	r := Run(md, ex)
	_ = proto.Print(os.Stdout, r)
	if !r.OK {
		return exitChecksFailed
	}
	return proto.ExitOK
}
