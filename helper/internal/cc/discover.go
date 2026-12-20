package cc

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

// sessionFile is <configdir>/sessions/<pid>.json as written by Claude Code 2.1.319.
type sessionFile struct {
	PID                 int     `json:"pid"`
	ProcStart           string  `json:"procStart"`
	CWD                 string  `json:"cwd"`
	StartedAt           int64   `json:"startedAt"`
	Version             string  `json:"version"`
	Entrypoint          string  `json:"entrypoint"`
	PIDDomain           string  `json:"pidDomain"`
	Tmux                *string `json:"tmux"`
	MessagingSocketPath string  `json:"messagingSocketPath"`
	Name                string  `json:"name"`
	NameSource          string  `json:"nameSource"`
	Status              string  `json:"status"`
	WaitingFor          string  `json:"waitingFor"`

	keys map[string]bool
}

// Fields the adapter relies on (ADR-0001, "Последици"). tmux and waitingFor may be absent.
var (
	coreFields   = []string{"pid", "procStart", "cwd"}
	socketFields = []string{"messagingSocketPath", "entrypoint", "name", "nameSource", "version", "status"}
	tmuxFields   = []string{"status"}
	knownStatus  = map[string]string{"idle": "idle", "busy": "busy", "waiting": "waiting", "shell": "busy"}
	sessionName  = regexp.MustCompile(`^[0-9]+\.json$`)
)

func readSessionFile(path string) (sessionFile, error) {
	var sf sessionFile
	b, err := os.ReadFile(path)
	if err != nil {
		return sf, err
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(b, &raw); err != nil {
		return sf, err
	}
	if err := json.Unmarshal(b, &sf); err != nil {
		return sf, err
	}
	sf.keys = make(map[string]bool, len(raw))
	for k := range raw {
		sf.keys[k] = true
	}
	return sf, nil
}

func mapState(sf sessionFile) string {
	if s, ok := knownStatus[sf.Status]; ok {
		return s
	}
	return "unknown"
}

// sessionKey is "s_" + the first 16 hex digits (64 bits) of sha256(pidDomain|pid|procStart).
// 64 bits make a forged session file with a colliding key infeasible.
func sessionKey(pidDomain string, pid int, procStart string) string {
	sum := sha256.Sum256([]byte(fmt.Sprintf("%s|%d|%s", pidDomain, pid, procStart)))
	return "s_" + hex.EncodeToString(sum[:])[:16]
}

// isClaudeProc reports whether p really is Claude Code: the native installer binary under
// <home>/.local/share/claude/versions/, an executable named claude/claude.exe, or comm "claude".
func isClaudeProc(p *Proc, home string) bool {
	if p.Exe != "" {
		if under(p.Exe, filepath.Join(home, ".local/share/claude/versions")) {
			return true
		}
		if b := filepath.Base(p.Exe); b == "claude" || b == "claude.exe" {
			return true
		}
	}
	return p.Comm == "claude"
}

// displayName follows spec §5: the Claude Code name if the user set it, else the tmux
// session, else the last directory of cwd.
func displayName(sf sessionFile, tm *proto.TmuxTarget) string {
	if sf.NameSource == "user" && sf.Name != "" {
		return sf.Name
	}
	if tm != nil && tm.Session != "" {
		return tm.Session
	}
	return filepath.Base(sf.CWD)
}

// configDirs = ~/.claude*/ with a sessions/ subdir ∪ CLAUDE_CONFIG_DIR of Claude Code processes.
func (h *Host) configDirs() []string {
	seen := map[string]bool{}
	var out []string
	add := func(d string) {
		d = filepath.Clean(d)
		if seen[d] {
			return
		}
		if fi, err := os.Stat(h.P(filepath.Join(d, "sessions"))); err != nil || !fi.IsDir() {
			return
		}
		seen[d] = true
		out = append(out, d)
	}
	matches, _ := filepath.Glob(h.P(filepath.Join(h.Home, ".claude*")))
	for _, m := range matches {
		rel := m
		if h.Root != "" {
			rel = "/" + strings.TrimPrefix(m, filepath.Clean(h.Root)+"/")
		}
		add(rel)
	}
	for _, d := range h.Procs.ConfigDirs(filepath.Join(h.Home, ".local/share/claude/versions")) {
		add(d)
	}
	sort.Strings(out)
	return out
}

type pane struct{ ID, TTY, Session, WindowIndex, WindowID string }

const paneFormat = "#{pane_id}\t#{pane_tty}\t#{session_name}\t#{window_index}\t#{window_id}"

func parsePanes(out string) []pane {
	var ps []pane
	for _, line := range strings.Split(out, "\n") {
		f := strings.Split(line, "\t")
		if len(f) != 5 {
			continue
		}
		ps = append(ps, pane{ID: f[0], TTY: f[1], Session: f[2], WindowIndex: f[3], WindowID: f[4]})
	}
	return ps
}

func (h *Host) panes() []pane {
	if h.Tmux == nil {
		return nil
	}
	out, err := h.Tmux("list-panes", "-a", "-F", paneFormat)
	if err != nil {
		return nil
	}
	return parsePanes(string(out))
}

// resolveTmux finds the pane of a session. The `tmux` field ("sess:@w.%p") is used only when
// that pane's tty is the process's tty: SDK children of a session in tmux inherit $TMUX and
// write the parent's pane into their file (observed: entrypoint sdk-py, no tty). A process
// without a tty has no pane.
func resolveTmux(field *string, tty string, ps []pane) *proto.TmuxTarget {
	if tty == "" {
		return nil
	}
	var hit *pane
	if field != nil {
		if i := strings.LastIndexByte(*field, '.'); i >= 0 {
			id := (*field)[i+1:]
			for k := range ps {
				if ps[k].ID == id && ps[k].TTY == tty {
					hit = &ps[k]
				}
			}
		}
	}
	if hit == nil {
		for k := range ps {
			if ps[k].TTY == tty {
				hit = &ps[k]
				break
			}
		}
	}
	if hit == nil {
		return nil
	}
	return &proto.TmuxTarget{Session: hit.Session, Window: hit.WindowIndex, Pane: hit.ID}
}

func missing(keys map[string]bool, want []string) []string {
	var m []string
	for _, k := range want {
		if !keys[k] {
			m = append(m, k)
		}
	}
	return m
}

// discover reads every live session and computes the compatibility report on the same data.
func (h *Host) discover() ([]*Target, CompatReport, error) {
	rep := CompatReport{OK: true, Socket: true, Tmux: true}
	addProblem := func(disable bool, socket, tmux bool, format string, a ...any) {
		p := fmt.Sprintf(format, a...)
		if !slices.Contains(rep.Problems, p) {
			rep.Problems = append(rep.Problems, p)
		}
		if disable {
			rep.OK = false
		}
		if socket {
			rep.Socket = false
		}
		if tmux {
			rep.Tmux = false
		}
	}
	panes := h.panes()
	var ts []*Target
	seenPID := map[int]bool{}
	versions := map[string]bool{}
	declared, present := 0, 0
	parsed, unreadable := 0, 0
	for _, dir := range h.configDirs() {
		ents, err := os.ReadDir(h.P(filepath.Join(dir, "sessions")))
		if err != nil {
			continue
		}
		for _, e := range ents {
			if !sessionName.MatchString(e.Name()) {
				continue
			}
			file := filepath.Join(dir, "sessions", e.Name())
			sf, err := readSessionFile(h.P(file))
			if err != nil {
				// A file being rewritten can be read half-way; a format change shows up on every file.
				unreadable++
				continue
			}
			parsed++
			if m := missing(sf.keys, coreFields); len(m) > 0 {
				addProblem(true, true, true, "session file without %s", strings.Join(m, ", "))
				continue
			}
			if e.Name() != fmt.Sprintf("%d.json", sf.PID) {
				addProblem(false, false, false, "session file %s claims another pid (%d): ignored", e.Name(), sf.PID)
				continue
			}
			p, err := h.Procs.Get(sf.PID)
			if err != nil || p.Start != sf.ProcStart || seenPID[sf.PID] {
				continue // dead or stale: liveness is pid + procStart only
			}
			if !isClaudeProc(p, h.Home) {
				addProblem(false, false, false, "session file %s names pid %d, which is not Claude Code: ignored", e.Name(), sf.PID)
				continue
			}
			seenPID[sf.PID] = true
			if m := missing(sf.keys, socketFields); len(m) > 0 {
				addProblem(true, true, false, "session file without %s: level S disabled", strings.Join(m, ", "))
			}
			if m := missing(sf.keys, tmuxFields); len(m) > 0 {
				addProblem(true, false, true, "session file without %s: level T disabled", strings.Join(m, ", "))
			}
			if _, ok := knownStatus[sf.Status]; sf.keys["status"] && !ok {
				addProblem(false, false, false, "unknown status %q", sf.Status)
			}
			if sf.Version != "" {
				versions[sf.Version] = true
			}
			t := h.buildTarget(sf, p, dir, file, panes)
			if sf.MessagingSocketPath != "" {
				declared++
				if t.SocketPath != "" {
					present++
				}
			}
			ts = append(ts, t)
		}
	}
	if unreadable > 0 && unreadable >= parsed {
		addProblem(true, true, true, "%d of %d session files unreadable (format changed?): levels S and T disabled", unreadable, unreadable+parsed)
	}
	if declared > 0 && present == 0 {
		addProblem(true, true, false, "no session socket found at messagingSocketPath: level S disabled")
	}
	for v := range versions {
		rep.CCVersions = append(rep.CCVersions, v)
		if !slices.Contains(TestedVersions, v) {
			addProblem(false, false, false, "Claude Code %s is not a tested version (%s)", v, strings.Join(TestedVersions, ", "))
		}
	}
	sort.Strings(rep.CCVersions)
	for _, t := range ts {
		applyLevels(t, rep)
	}
	sort.SliceStable(ts, func(i, j int) bool {
		a, b := ts[i].Session, ts[j].Session
		if (a.Mode == "headless") != (b.Mode == "headless") {
			return a.Mode != "headless"
		}
		if a.Name != b.Name {
			return a.Name < b.Name
		}
		return a.PID < b.PID
	})
	return ts, rep, nil
}

func (h *Host) buildTarget(sf sessionFile, p *Proc, dir, file string, panes []pane) *Target {
	var parent *Proc
	if p.PPID > 1 {
		parent, _ = h.Procs.Get(p.PPID)
	}
	remote := parent != nil && isRemoteControl(parent.Args)
	mode := "interactive"
	if !remote && strings.HasPrefix(sf.Entrypoint, "sdk-") {
		mode = "headless"
	}
	tm := resolveTmux(sf.Tmux, p.TTY, panes)
	t := &Target{
		TTY:        p.TTY,
		ConfigDir:  dir,
		File:       file,
		procStart:  sf.ProcStart,
		host:       h,
		sessionRaw: sf,
	}
	if sf.NameSource == "user" {
		t.CCName = sf.Name
	}
	if sf.MessagingSocketPath != "" && h.IsSocket != nil && h.IsSocket(sf.MessagingSocketPath) {
		t.SocketPath = sf.MessagingSocketPath
	}
	var parentArgs []string
	if remote {
		parentArgs = parent.Args
	}
	st := h.readSettings(settingsArg(p.Args, parentArgs), sf.CWD, dir)
	t.Bypass = permissionClass(p.Args, parentArgs, mode != "interactive" || remote, st.DefaultMode)
	t.Accept = st.Inbound == "accept"
	inbound := "unknown"
	switch {
	case t.Accept:
		inbound = "accept"
	case t.Bypass == "yes":
		inbound = "bypass-held"
	case t.Bypass == "no":
		inbound = "prompting"
	}
	started := ""
	if sf.StartedAt > 0 {
		started = time.UnixMilli(sf.StartedAt).UTC().Format(time.RFC3339)
	}
	t.Session = proto.Session{
		Key:        sessionKey(sf.PIDDomain, sf.PID, sf.ProcStart),
		Kind:       "claude-code",
		Name:       displayName(sf, tm),
		CWD:        sf.CWD,
		Project:    filepath.Base(sf.CWD),
		PID:        sf.PID,
		StartedAt:  started,
		Mode:       mode,
		Remote:     remote,
		State:      mapState(sf),
		WaitingFor: sf.WaitingFor,
		CCVersion:  sf.Version,
		Tmux:       tm,
		Inbound:    inbound,
	}
	return t
}

// applyLevels fills Socket and Deliver from what the session has and what Compat allows.
// T is not offered while the session waits (ADR-0001: pasted text is lost) or its state is unknown.
func applyLevels(t *Target, rep CompatReport) {
	s := &t.Session
	s.Socket = t.SocketPath != "" && rep.Socket
	s.Deliver = []string{}
	if s.Tmux != nil && rep.Tmux && s.State != "waiting" && s.State != "unknown" {
		s.Deliver = append(s.Deliver, "tmux")
	}
	if s.Socket {
		s.Deliver = append(s.Deliver, "socket")
	}
}

// Compat checks the installed Claude Code against what the adapter expects. It never fails:
// on a mismatch it turns the affected level off.
func (h *Host) Compat() CompatReport {
	_, rep, err := h.discover()
	if err != nil {
		return CompatReport{Problems: []string{err.Error()}}
	}
	if rep.CCVersions == nil {
		rep.CCVersions = []string{}
	}
	return rep
}
