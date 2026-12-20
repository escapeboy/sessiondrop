// Package cc is the only code that knows Claude Code internals (spec principle 5, ADR-0001).
package cc

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

// AdapterVersion names the Claude Code internals this adapter understands.
const AdapterVersion = "cc-2.1.319-a1"

// TestedVersions are the Claude Code versions the adapter was measured against (docs/findings.md).
// 2.1.353 (19.12.2026, isolated npm install): same session-file fields; discovery, levels T and S and
// `sessiondrop send` checked live.
var TestedVersions = []string{"2.1.319", "2.1.353"}

// Target is everything delivery needs about one live session.
type Target struct {
	Session    proto.Session
	SocketPath string // "" if none
	TTY        string // "/dev/pts/N" or ""
	Bypass     string // "yes" | "no" | "unknown": permission class from process args
	Accept     bool   // crossSessionInbound "accept" found in settings that apply

	CCName     string // Claude Code session name as set by the user (--name, /rename); "" if derived
	ConfigDir  string // config dir whose sessions/ holds the session file
	File       string // path of sessions/<pid>.json (host view, without Root)
	procStart  string
	host       *Host
	sessionRaw sessionFile
}

// CompatReport is what `doctor` shows about the adapter.
type CompatReport struct {
	CCVersions []string `json:"ccVersions"`
	OK         bool     `json:"ok"`
	Socket     bool     `json:"socket"` // level S usable with this Claude Code
	Tmux       bool     `json:"tmux"`   // level T usable
	Problems   []string `json:"problems,omitempty"`
}

var (
	ErrNoSession        = errors.New("no such session")
	ErrAmbiguousSession = errors.New("ambiguous session")
)

// Host is the view of the machine the adapter reads. Every absolute path is resolved under
// Root, so unit tests run on recorded fixtures (helper/testdata/cc/).
type Host struct {
	Root     string // "" on a real machine
	Home     string
	Procs    ProcSource
	Tmux     func(args ...string) ([]byte, error)
	IsSocket func(path string) bool // path is a host path (without Root)
	Getenv   func(string) string
	Getppid  func() int
	Getwd    func() (string, error)
}

// P maps a host path to the path to open.
func (h *Host) P(p string) string {
	if h.Root == "" {
		return p
	}
	return filepath.Join(h.Root, p)
}

// System returns the Host for the running machine.
func System() *Host {
	home, _ := os.UserHomeDir()
	return &Host{
		Home:  home,
		Procs: defaultProcSource(),
		Tmux: func(args ...string) ([]byte, error) {
			return exec.Command("tmux", args...).Output()
		},
		IsSocket: func(p string) bool {
			fi, err := os.Lstat(p)
			return err == nil && fi.Mode()&os.ModeSocket != 0
		},
		Getenv:  os.Getenv,
		Getppid: os.Getppid,
		Getwd:   os.Getwd,
	}
}

// Default is the host used by the package-level functions.
var Default = System()

func Discover() ([]proto.Session, error) { return Default.Discover() }
func Lookup(key string) (*Target, error) { return Default.Lookup(key) }

// Identify finds the session that the calling process (an agent's Bash tool) belongs to.
func Identify() (*proto.Session, error) { return Default.Identify() }
func Compat() CompatReport              { return Default.Compat() }

// Discover lists the live sessions.
func (h *Host) Discover() ([]proto.Session, error) {
	ts, _, err := h.discover()
	if err != nil {
		return nil, err
	}
	out := make([]proto.Session, 0, len(ts))
	for _, t := range ts {
		out = append(out, t.Session)
	}
	return out, nil
}

// Lookup finds a live session by key.
func (h *Host) Lookup(key string) (*Target, error) {
	ts, _, err := h.discover()
	if err != nil {
		return nil, err
	}
	return pickByKey(ts, key)
}

// pickByKey returns the one target with this key; two or more is an error, never a guess.
func pickByKey(ts []*Target, key string) (*Target, error) {
	var hit *Target
	for _, t := range ts {
		if t.Session.Key != key {
			continue
		}
		if hit != nil {
			return nil, fmt.Errorf("%w: session key %s is ambiguous (several sessions share it)", ErrAmbiguousSession, key)
		}
		hit = t
	}
	if hit == nil {
		return nil, ErrNoSession
	}
	return hit, nil
}

// Refresh re-reads the session file and returns the current state and waitingFor.
// ok is false when the session is gone.
func (t *Target) Refresh() (state, waitingFor string, ok bool) {
	sf, err := readSessionFile(t.host.P(t.File))
	if err != nil || sf.PID != t.Session.PID || sf.ProcStart != t.procStart {
		return "", "", false
	}
	return mapState(sf), sf.WaitingFor, true
}

// CmdSessions implements `sessiondrop sessions`.
func CmdSessions(args []string) int {
	if len(args) > 0 {
		return proto.Fail(proto.ExitUsage, "sessions: unexpected arguments %q", strings.Join(args, " "))
	}
	ss, err := Discover()
	if err != nil {
		return proto.Fail(proto.ExitIO, "sessions: %v", err)
	}
	if err := proto.Print(os.Stdout, map[string]any{"sessions": ss}); err != nil {
		return proto.ExitIO
	}
	return proto.ExitOK
}
