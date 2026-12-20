package cc

import (
	"strconv"
	"strings"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

// Identify finds the session of the calling process, in the order of findings §0.4:
// CLAUDE_PID → CLAUDE_CODE_MESSAGING_SOCKET → parent chain → cwd. TMUX_PANE is not used:
// it is inherited from whatever started the session.
func (h *Host) Identify() (*proto.Session, error) {
	ts, _, err := h.discover()
	if err != nil {
		return nil, err
	}
	// CLAUDE_PID comes from the environment, which any parent can set: trust it only when
	// that process is an ancestor of this one.
	if pid, err := strconv.Atoi(h.Getenv("CLAUDE_PID")); err == nil && h.isAncestor(pid) {
		for _, t := range ts {
			if t.Session.PID == pid {
				return &t.Session, nil
			}
		}
	}
	// The same holds for the socket path: it names a session only when that session is an ancestor.
	if sock := h.Getenv("CLAUDE_CODE_MESSAGING_SOCKET"); sock != "" {
		for _, t := range ts {
			if t.sessionRaw.MessagingSocketPath == sock && h.isAncestor(t.Session.PID) {
				return &t.Session, nil
			}
		}
	}
	byPID := map[int]*Target{}
	for _, t := range ts {
		byPID[t.Session.PID] = t
	}
	pid := h.Getppid()
	for i := 0; i < 64 && pid > 1; i++ {
		if t, ok := byPID[pid]; ok {
			return &t.Session, nil
		}
		p, err := h.Procs.Get(pid)
		if err != nil {
			break
		}
		pid = p.PPID
	}
	wd, err := h.Getwd()
	if err != nil {
		return nil, ErrNoSession
	}
	var best *Target
	bestLen, ties := -1, 0
	for _, t := range ts {
		c := t.Session.CWD
		if wd != c && !strings.HasPrefix(wd, strings.TrimSuffix(c, "/")+"/") {
			continue
		}
		switch {
		case len(c) > bestLen:
			best, bestLen, ties = t, len(c), 1
		case len(c) == bestLen:
			ties++
		}
	}
	if best == nil || ties > 1 {
		return nil, ErrNoSession
	}
	return &best.Session, nil
}

// isAncestor reports whether pid is on the parent chain of the calling process.
func (h *Host) isAncestor(pid int) bool {
	cur := h.Getppid()
	for i := 0; i < 64 && cur > 1; i++ {
		if cur == pid {
			return true
		}
		p, err := h.Procs.Get(cur)
		if err != nil {
			return false
		}
		cur = p.PPID
	}
	return false
}
