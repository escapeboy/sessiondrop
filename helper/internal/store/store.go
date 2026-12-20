// Package store holds the on-disk state of the helper: inbox (recv), outbox (send/fetch/ack),
// the watch lock and gc (spec §4, §7). Standard library only.
package store

import (
	"crypto/rand"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
)

// Limits from spec §4.
const (
	MaxFileSize  int64 = 2 << 30
	WarnFileSize int64 = 200 << 20
	inboxSubdir        = ".sessiondrop/inbox"
	warnNote           = "warning: file larger than 200 MB"
)

// Package-level seams so tests can inject fakes (cc is a stub in part B's branch).
var (
	lookup             = cc.Lookup
	identify           = cc.Identify
	now                = time.Now
	stdin    io.Reader = os.Stdin
	stdout   io.Writer = os.Stdout
	stderr   io.Writer = os.Stderr
)

// Home returns the sessiondrop state root: $SESSIONDROP_HOME if set (tests), else ~/.sessiondrop.
func Home() string {
	if h := os.Getenv("SESSIONDROP_HOME"); h != "" {
		return h
	}
	h, err := os.UserHomeDir()
	if err != nil || h == "" {
		h = "."
	}
	return filepath.Join(h, ".sessiondrop")
}

// EnsureHome creates the root and its subdirectories with mode 0700.
func EnsureHome() (string, error) {
	home := Home()
	if err := os.MkdirAll(home, 0o700); err != nil {
		return "", err
	}
	for _, d := range []string{"outbox", "inbox", "state", "log"} {
		if err := os.MkdirAll(filepath.Join(home, d), 0o700); err != nil {
			return "", err
		}
	}
	_ = os.Chmod(home, 0o700)
	return home, nil
}

// Machine is the host name shown to clients.
func Machine() string {
	h, err := os.Hostname()
	if err != nil || h == "" {
		return "unknown"
	}
	return h
}

// Log records an action and a path in the helper log (spec §9: never contents).
func Log(action, path string) { logf(action, path) }

// logf appends "<time> <action> <path>" to ~/.sessiondrop/log/sessiondrop.log. Never contents.
func logf(action, path string) {
	dir := filepath.Join(Home(), "log")
	if os.MkdirAll(dir, 0o700) != nil {
		return
	}
	f, err := os.OpenFile(filepath.Join(dir, "sessiondrop.log"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	fmt.Fprintf(f, "%s %s %q\n", now().UTC().Format(time.RFC3339), action, path)
}

func randHex(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b)
}

// SanitizeName reduces a client-supplied name to its last path element restricted to
// [A-Za-z0-9._-] (spec §4). Leading dots are dropped; an empty result becomes "file".
func SanitizeName(name string) string {
	if i := strings.LastIndexAny(name, `/\`); i >= 0 {
		name = name[i+1:]
	}
	var b strings.Builder
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '.', r == '_', r == '-':
			b.WriteRune(r)
		default:
			b.WriteByte('_')
		}
	}
	s := strings.TrimLeft(b.String(), ".")
	if s == "" {
		s = "file"
	}
	if len(s) > 180 {
		s = s[:180]
	}
	return s
}

// parseInterleaved parses flags that may appear between positional arguments.
func parseInterleaved(fs *flag.FlagSet, args []string) ([]string, error) {
	var pos []string
	for {
		if err := fs.Parse(args); err != nil {
			return nil, err
		}
		rest := fs.Args()
		if len(rest) == 0 {
			return pos, nil
		}
		pos = append(pos, rest[0])
		args = rest[1:]
	}
}

func newFlagSet(name string) *flag.FlagSet {
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(stderr)
	return fs
}
