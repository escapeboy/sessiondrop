// Package proto holds the helper's wire protocol (spec §4): JSON on stdout with "v": 1,
// exit codes, and the shapes every command and the Mac client share.
package proto

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
)

const (
	ProtocolVersion = 1
)

// HelperVersion is set at build time with -ldflags "-X .../proto.HelperVersion=v0.1.0".
var HelperVersion = "dev"

// Exit codes (spec §4).
const (
	ExitOK            = 0
	ExitUsage         = 2
	ExitNoSession     = 3
	ExitUndeliverable = 4
	ExitIO            = 5
	// ExitChecksFailed: `sessiondrop doctor` found at least one error (not in spec §4; doctor only).
	ExitChecksFailed = 1
)

// Session is one element of `sessiondrop sessions` (spec §4, extended by ADR-0001).
type Session struct {
	Key        string      `json:"key"`
	Kind       string      `json:"kind"` // "claude-code"
	Name       string      `json:"name"`
	CWD        string      `json:"cwd"`
	Project    string      `json:"project"`
	PID        int         `json:"pid"`
	StartedAt  string      `json:"startedAt"`        // RFC 3339 UTC
	Mode       string      `json:"mode"`             // "interactive" | "headless"
	Remote     bool        `json:"remote,omitempty"` // child of `claude remote-control`
	State      string      `json:"state"`            // "idle" | "busy" | "waiting" | "unknown"
	WaitingFor string      `json:"waitingFor,omitempty"`
	CCVersion  string      `json:"ccVersion"`
	Tmux       *TmuxTarget `json:"tmux"`
	Socket     bool        `json:"socket"`
	Deliver    []string    `json:"deliver"` // subset of "tmux", "socket"
	Inbound    string      `json:"inbound"` // "prompting" | "bypass-held" | "accept" | "unknown"
}

type TmuxTarget struct {
	Session string `json:"session"`
	Window  string `json:"window"`
	Pane    string `json:"pane"` // "%12"
}

// DeliverResult is the output of `sessiondrop deliver`.
type DeliverResult struct {
	Level   string   `json:"level"`             // "T" | "S" | "C"
	Held    string   `json:"held,omitempty"`    // S only: "yes" | "expected" | "no" | "unknown"
	Reason  string   `json:"reason,omitempty"`  // why a higher level was skipped or failed
	Written []string `json:"written,omitempty"` // files deliver created on the machine (long text as .md)
}

// RecvResult is the output of `sessiondrop recv`.
type RecvResult struct {
	Path     string `json:"path"`
	Size     int64  `json:"size"`
	SHA256   string `json:"sha256"`
	Fallback bool   `json:"fallback"`
	Reason   string `json:"reason,omitempty"` // why the cwd inbox was not used
}

// OutboxItem is one file an agent sent with `sessiondrop send`.
type OutboxItem struct {
	ID          string `json:"id"`
	Session     string `json:"session"` // session key, "" if unknown
	SessionName string `json:"sessionName"`
	Machine     string `json:"machine"`
	Name        string `json:"name"`
	Size        int64  `json:"size"`
	SHA256      string `json:"sha256"`
	Note        string `json:"note,omitempty"`
	CreatedAt   string `json:"createdAt"`
	Acked       bool   `json:"acked"`
}

// Event is one JSONL line of `sessiondrop watch`.
type Event struct {
	V        int          `json:"v"`
	Type     string       `json:"type"` // "hello" | "sessions" | "outbox" | "ping"
	Helper   string       `json:"helper,omitempty"`
	Machine  string       `json:"machine,omitempty"`
	Sessions []Session    `json:"sessions,omitempty"`
	Items    []OutboxItem `json:"items,omitempty"`
	Time     string       `json:"time"`
}

// Print writes v as one JSON object with "v":1 merged in.
func Print(w io.Writer, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	var m map[string]json.RawMessage
	if err := json.Unmarshal(b, &m); err != nil {
		// not an object: wrap it
		m = map[string]json.RawMessage{"data": b}
	}
	m["v"] = json.RawMessage(fmt.Sprint(ProtocolVersion))
	out, err := json.Marshal(m)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintf(w, "%s\n", out)
	return err
}

// Fail prints {"v":1,"error":{"code":...,"message":...}} to stdout and returns code.
func Fail(code int, format string, a ...any) int {
	_ = Print(os.Stdout, map[string]any{"error": map[string]any{"code": code, "message": fmt.Sprintf(format, a...)}})
	return code
}

// MarshalJSON always includes "sessions" (possibly empty) on a "sessions" event,
// so a client can tell "no sessions" from "field not sent".
func (e Event) MarshalJSON() ([]byte, error) {
	type plain Event
	if e.Type != "sessions" {
		return json.Marshal(plain(e))
	}
	ss := e.Sessions
	if ss == nil {
		ss = []Session{}
	}
	return json.Marshal(struct {
		plain
		Sessions []Session `json:"sessions"`
	}{plain(e), ss})
}
