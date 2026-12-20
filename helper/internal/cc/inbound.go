package cc

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

// isRemoteControl reports whether args are those of `claude remote-control`: the first
// non-flag argument after argv[0] is "remote-control".
func isRemoteControl(args []string) bool {
	for _, a := range args[min(1, len(args)):] {
		if strings.HasPrefix(a, "-") {
			continue
		}
		return a == "remote-control"
	}
	return false
}

// argMode returns "yes" or "no" if args fix the permission mode, "" if they say nothing.
func argMode(args []string) string {
	mode := ""
	for i, a := range args {
		switch {
		case a == "--dangerously-skip-permissions":
			return "yes"
		case a == "--permission-mode" && i+1 < len(args):
			mode = args[i+1]
		case strings.HasPrefix(a, "--permission-mode="):
			mode = strings.TrimPrefix(a, "--permission-mode=")
		}
	}
	switch mode {
	case "":
		return ""
	case "bypassPermissions":
		return "yes"
	default:
		return "no"
	}
}

// permissionClass decides whether a session bypasses permission prompts (ADR-0001).
// Own args win, then the parent's (remote-control children). Without either, a CLI session
// follows permissions.defaultMode from settings; an SDK or remote session's mode can be set
// in ways we cannot see, so it is "unknown".
func permissionClass(own, parent []string, sdkOrRemote bool, defaultMode string) string {
	if m := argMode(own); m != "" {
		return m
	}
	if m := argMode(parent); m != "" {
		return m
	}
	if sdkOrRemote {
		return "unknown"
	}
	if defaultMode == "bypassPermissions" {
		return "yes"
	}
	return "no"
}

// settingsArg returns the value of --settings from the session's args, else the parent's.
func settingsArg(own, parent []string) string {
	for _, args := range [][]string{own, parent} {
		for i, a := range args {
			if a == "--settings" && i+1 < len(args) {
				return args[i+1]
			}
			if v, ok := strings.CutPrefix(a, "--settings="); ok {
				return v
			}
		}
	}
	return ""
}

type effectiveSettings struct {
	Inbound     string // crossSessionInbound from the highest-precedence source that sets it
	DefaultMode string // permissions.defaultMode, same rule
}

type settingsDoc struct {
	CrossSessionInbound *string `json:"crossSessionInbound"`
	Permissions         *struct {
		DefaultMode *string `json:"defaultMode"`
	} `json:"permissions"`
}

// readSettings reads, without changing anything, the settings that apply to a session in
// precedence order: --settings (file or inline JSON), <cwd>/.claude/settings.local.json,
// <cwd>/.claude/settings.json, <configdir>/settings.json.
func (h *Host) readSettings(arg, cwd, configDir string) effectiveSettings {
	var docs [][]byte
	if arg != "" {
		if strings.HasPrefix(strings.TrimSpace(arg), "{") {
			docs = append(docs, []byte(arg))
		} else {
			p := arg
			if !filepath.IsAbs(p) {
				p = filepath.Join(cwd, p)
			}
			if b, err := os.ReadFile(h.P(p)); err == nil {
				docs = append(docs, b)
			}
		}
	}
	for _, p := range []string{
		filepath.Join(cwd, ".claude", "settings.local.json"),
		filepath.Join(cwd, ".claude", "settings.json"),
		filepath.Join(configDir, "settings.json"),
	} {
		if b, err := os.ReadFile(h.P(p)); err == nil {
			docs = append(docs, b)
		}
	}
	var es effectiveSettings
	inboundSet, modeSet := false, false
	for _, b := range docs {
		var d settingsDoc
		if json.Unmarshal(b, &d) != nil {
			continue
		}
		if !inboundSet && d.CrossSessionInbound != nil {
			es.Inbound, inboundSet = *d.CrossSessionInbound, true
		}
		if !modeSet && d.Permissions != nil && d.Permissions.DefaultMode != nil {
			es.DefaultMode, modeSet = *d.Permissions.DefaultMode, true
		}
	}
	return es
}
