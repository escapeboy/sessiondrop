package store

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

// Limits are the gc limits of spec §4.
type Limits struct {
	InboxMaxAge   time.Duration
	AckedMaxAge   time.Duration // outbox, after ack
	UnackedMaxAge time.Duration // outbox, never acked
	TotalMax      int64         // bytes over inbox + outbox; oldest removed first
}

func DefaultLimits() Limits {
	day := 24 * time.Hour
	return Limits{InboxMaxAge: 14 * day, AckedMaxAge: 14 * day, UnackedMaxAge: 30 * day, TotalMax: 10 << 30}
}

type GCResult struct {
	Removed    int      `json:"removed"`
	FreedBytes int64    `json:"freedBytes"`
	Paths      []string `json:"paths"`
}

type gcEnt struct {
	path    string
	dir     bool // outbox item directory (RemoveAll); inbox files use Remove
	size    int64
	t       time.Time
	expired bool
}

func dirSize(dir string) int64 {
	var n int64
	filepath.WalkDir(dir, func(_ string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			if fi, e := d.Info(); e == nil {
				n += fi.Size()
			}
		}
		return nil
	})
	return n
}

var inboxFileRe = regexp.MustCompile(`^[0-9]{8}-[0-9]{6}-[A-Za-z0-9._-]+$`)

func isRealDir(p string) bool {
	fi, err := os.Lstat(p)
	return err == nil && fi.IsDir() && fi.Mode()&os.ModeSymlink == 0
}

// validInboxDir: <x>/.sessiondrop/inbox where both components are real directories (never symlinks).
func validInboxDir(dir string) bool {
	if filepath.Base(dir) != "inbox" || filepath.Base(filepath.Dir(dir)) != ".sessiondrop" {
		return false
	}
	return isRealDir(filepath.Dir(dir)) && isRealDir(dir)
}

// inboxDirs returns the recorded per-cwd inboxes that are still safe to scan. Entries that
// became symlinks or non-directories are dropped from state/inboxdirs.
func inboxDirs() []string {
	p := filepath.Join(Home(), "state", "inboxdirs")
	b, err := os.ReadFile(p)
	if err != nil {
		return nil
	}
	seen := map[string]bool{}
	var dirs []string
	dropped := false
	for _, l := range strings.Split(string(b), "\n") {
		if l == "" || seen[l] {
			continue
		}
		seen[l] = true
		if validInboxDir(l) {
			dirs = append(dirs, l)
		} else if _, err := os.Lstat(l); err == nil {
			dropped = true // exists but unsafe
		} else {
			dropped = true // gone
		}
	}
	if dropped {
		_ = os.WriteFile(p, []byte(strings.Join(dirs, "\n")+"\n"), 0o600)
	}
	return dirs
}

// collectInboxFiles lists only regular files (never symlinks) named like sessiondrop's own files.
func collectInboxFiles(dir string, at time.Time, l Limits, out *[]gcEnt) {
	ents, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, e := range ents {
		name := e.Name()
		part := strings.HasPrefix(name, ".part-")
		if !part && !inboxFileRe.MatchString(name) {
			continue
		}
		fi, err := e.Info() // lstat semantics
		if err != nil || !fi.Mode().IsRegular() {
			continue
		}
		age := at.Sub(fi.ModTime())
		exp := age > l.InboxMaxAge
		if part {
			exp = age > time.Hour // leftover of a killed recv
		}
		*out = append(*out, gcEnt{path: filepath.Join(dir, name), size: fi.Size(), t: fi.ModTime(), expired: exp})
	}
}

func validMeta(dir string) bool {
	p := filepath.Join(dir, "meta.json")
	fi, err := os.Lstat(p)
	if err != nil || !fi.Mode().IsRegular() {
		return false
	}
	b, err := os.ReadFile(p)
	if err != nil {
		return false
	}
	var it proto.OutboxItem
	return json.Unmarshal(b, &it) == nil && it.ID == filepath.Base(dir)
}

// GC removes expired inbox files and outbox items, then trims to TotalMax oldest first.
func GC(l Limits, at time.Time) (GCResult, error) {
	res := GCResult{Paths: []string{}}
	var ents []gcEnt

	home := Home()
	if sub, err := os.ReadDir(filepath.Join(home, "inbox")); err == nil {
		for _, s := range sub {
			if s.IsDir() && isRealDir(filepath.Join(home, "inbox")) { // DirEntry.IsDir is false for symlinks
				collectInboxFiles(filepath.Join(home, "inbox", s.Name()), at, l, &ents)
			}
		}
	}
	for _, d := range inboxDirs() {
		collectInboxFiles(d, at, l, &ents)
	}

	if obs, err := os.ReadDir(outboxDir()); err == nil {
		for _, e := range obs {
			if !e.IsDir() || !idRe.MatchString(e.Name()) {
				continue
			}
			dir := filepath.Join(outboxDir(), e.Name())
			fi, err := e.Info()
			if err != nil || !isRealDir(dir) || !validMeta(dir) {
				continue
			}
			created := fi.ModTime()
			if b, err := os.ReadFile(filepath.Join(dir, "meta.json")); err == nil {
				var it proto.OutboxItem
				if json.Unmarshal(b, &it) == nil {
					if t, err := time.Parse(time.RFC3339, it.CreatedAt); err == nil {
						created = t
					}
				}
			}
			ref, maxAge := created, l.UnackedMaxAge
			if t, ok := ackedAt(dir); ok {
				ref, maxAge = t, l.AckedMaxAge
			}
			ents = append(ents, gcEnt{path: dir, dir: true, size: dirSize(dir), t: ref, expired: at.Sub(ref) > maxAge})
		}
	}

	remove := func(e gcEnt) {
		var rerr error
		if e.dir {
			if isRealDir(e.path) && validMeta(e.path) {
				rerr = os.RemoveAll(e.path)
			} else {
				rerr = os.ErrInvalid
			}
		} else if fi, err := os.Lstat(e.path); err != nil || !fi.Mode().IsRegular() {
			rerr = os.ErrInvalid
		} else {
			rerr = os.Remove(e.path)
		}
		if rerr == nil {
			res.Removed++
			res.FreedBytes += e.size
			res.Paths = append(res.Paths, e.path)
			logf("gc", e.path)
			if parent := filepath.Dir(e.path); filepath.Dir(parent) == filepath.Join(home, "inbox") {
				os.Remove(parent) // only succeeds when empty
			}
		}
	}
	var keep []gcEnt
	var total int64
	for _, e := range ents {
		if e.expired {
			remove(e)
		} else {
			keep = append(keep, e)
			total += e.size
		}
	}
	sort.Slice(keep, func(i, j int) bool { return keep[i].t.Before(keep[j].t) })
	for _, e := range keep {
		if total <= l.TotalMax {
			break
		}
		remove(e)
		total -= e.size
	}

	// stale lock files of watch processes that were killed
	locks, _ := filepath.Glob(filepath.Join(home, "state", "watch-*.lock"))
	for _, p := range locks {
		if !lockHeld(p) {
			os.Remove(p)
		}
	}
	return res, nil
}

// CmdGC: sessiondrop gc
func CmdGC(args []string) int {
	if len(args) != 0 {
		return proto.Fail(proto.ExitUsage, "usage: sessiondrop gc")
	}
	if _, err := EnsureHome(); err != nil {
		return proto.Fail(proto.ExitIO, "state dir: %v", err)
	}
	res, err := GC(DefaultLimits(), now())
	if err != nil {
		return proto.Fail(proto.ExitIO, "gc: %v", err)
	}
	_ = proto.Print(stdout, res)
	return proto.ExitOK
}
