package store

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
	"github.com/escapeboy/sessiondrop/helper/internal/proto"
)

type recvOpts struct {
	cwd, key, name string
	size           int64
	sha            string
}

// CmdRecv: sessiondrop recv --session <key> --name <n> --size <n> --sha256 <hex>  (bytes on stdin).
func CmdRecv(args []string) int {
	fs := newFlagSet("recv")
	session := fs.String("session", "", "session key")
	name := fs.String("name", "", "file name")
	size := fs.Int64("size", -1, "size in bytes")
	sha := fs.String("sha256", "", "expected sha256 (hex)")
	if err := fs.Parse(args); err != nil {
		return proto.ExitUsage
	}
	if *session == "" || *name == "" || *size < 0 || *sha == "" {
		return proto.Fail(proto.ExitUsage, "recv: --session, --name, --size and --sha256 are required")
	}
	tgt, err := lookup(*session)
	if err != nil {
		if errors.Is(err, cc.ErrNoSession) {
			return proto.Fail(proto.ExitNoSession, "no such session %q", *session)
		}
		if errors.Is(err, cc.ErrAmbiguousSession) {
			return proto.Fail(proto.ExitNoSession, "%v", err)
		}
		return proto.Fail(proto.ExitIO, "session lookup: %v", err)
	}
	if _, err := EnsureHome(); err != nil {
		return proto.Fail(proto.ExitIO, "state dir: %v", err)
	}
	res, err := receive(stdin, recvOpts{cwd: tgt.Session.CWD, key: *session, name: *name, size: *size, sha: *sha})
	if err != nil {
		logf("recv-failed", SanitizeName(*name))
		return proto.Fail(proto.ExitIO, "recv: %v", err)
	}
	logf("recv", res.Path)
	if err := proto.Print(stdout, res); err != nil {
		return proto.ExitIO
	}
	return proto.ExitOK
}

// realDir makes sure p is a real directory (not a symlink): a missing p is created with Mkdir
// (0700) and re-checked with Lstat to close the create/replace race.
func realDir(p string) error {
	fi, err := os.Lstat(p)
	if os.IsNotExist(err) {
		if merr := os.Mkdir(p, 0o700); merr != nil && !os.IsExist(merr) {
			return merr
		}
		fi, err = os.Lstat(p)
	}
	if err != nil {
		return err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
		return fmt.Errorf("%s is not a real directory", p)
	}
	return nil
}

// CheckInboxDir refuses a directory in the per-cwd inbox path that another account could have
// prepared: it must be a real directory (not a symlink), owned by the current user, and not
// writable by group or others.
func CheckInboxDir(p string) error {
	fi, err := os.Lstat(p)
	if err != nil {
		return err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
		return fmt.Errorf("%s is not a real directory", p)
	}
	if st, ok := fi.Sys().(*syscall.Stat_t); ok && int(st.Uid) != os.Getuid() {
		return fmt.Errorf("%s is owned by uid %d, not by you", p, st.Uid)
	}
	if fi.Mode().Perm()&0o022 != 0 {
		return fmt.Errorf("%s is writable by group or others (mode %04o)", p, fi.Mode().Perm())
	}
	return nil
}

// CheckSessionDir decides whether <cwd>/.sessiondrop may be used at all. The checks on .sessiondrop
// and inbox happen before the file is opened; another account that can write to cwd could swap
// .sessiondrop for a symlink in between. So cwd must be ours and writable only by us, or carry the
// sticky bit (then others cannot rename or remove entries they do not own, like in /tmp).
func CheckSessionDir(cwd string) error {
	fi, err := os.Stat(cwd)
	if err != nil {
		return err
	}
	if !fi.IsDir() {
		return fmt.Errorf("%s is not a directory", cwd)
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok {
		return fmt.Errorf("%s: no owner information", cwd)
	}
	owner := int(st.Uid)
	// the owner of a sticky directory can still remove anything in it, so only ours or root's counts
	if fi.Mode()&os.ModeSticky != 0 && (owner == os.Getuid() || owner == 0) {
		return nil
	}
	if owner != os.Getuid() {
		return fmt.Errorf("%s is owned by uid %d, not by you", cwd, owner)
	}
	perm := fi.Mode().Perm()
	// group write is harmless when the group is the user's own private group (umask 002 with user
	// private groups, the Debian/Ubuntu default makes project folders 0775)
	if perm&0o020 != 0 && perm&0o002 == 0 && PrivateGroup(int(st.Gid)) {
		return nil
	}
	if perm&0o022 != 0 {
		return fmt.Errorf("%s is writable by group or others (mode %04o)", cwd, perm)
	}
	return nil
}

// Group and passwd files read by PrivateGroup; tests replace them.
var (
	GroupFile    = "/etc/group"
	PasswdFile   = "/etc/passwd"
	NsswitchFile = "/etc/nsswitch.conf"
	// userdb drop-in directories that nss-systemd also serves groups and memberships from
	UserdbDirs = []string{"/etc/userdb", "/run/userdb", "/run/host/userdb", "/usr/lib/userdb", "/usr/local/lib/userdb"}
)

// userdbGroups reports whether any userdb drop-in defines a group or a group membership. Then the
// two files are not the whole list, so a private group cannot be shown.
func userdbGroups() bool {
	for _, d := range UserdbDirs {
		ents, err := os.ReadDir(d)
		if err != nil {
			continue
		}
		for _, e := range ents {
			if n := e.Name(); strings.HasSuffix(n, ".group") || strings.HasSuffix(n, ".membership") {
				return true
			}
		}
	}
	return false
}

// localAccounts reports whether passwd and group come only from local sources, so that the two
// files are the whole list. LDAP, SSSD, winbind and the like are not readable here: fail closed.
func localAccounts() bool {
	b, err := os.ReadFile(NsswitchFile)
	if err != nil {
		return false
	}
	seen := map[string]bool{}
	for _, line := range strings.Split(string(b), "\n") {
		line, _, _ = strings.Cut(line, "#")
		db, srcs, ok := strings.Cut(line, ":")
		db = strings.TrimSpace(db)
		if !ok || (db != "passwd" && db != "group") {
			continue
		}
		seen[db] = true
		for _, src := range strings.Fields(srcs) {
			if strings.HasPrefix(src, "[") {
				continue // an action like [NOTFOUND=return]
			}
			switch src {
			case "files", "compat":
			case "systemd":
				if userdbGroups() {
					return false
				}
			default:
				return false
			}
		}
	}
	return seen["passwd"] && seen["group"]
}

// PrivateGroup reports whether gid is the current user's own group: the user's primary group, no
// other account has it as primary group, and it lists no member other than the user. Linux only:
// on macOS groups live in Directory Services, not in these files.
func PrivateGroup(gid int) bool {
	if runtime.GOOS != "linux" || gid != os.Getgid() || !localAccounts() {
		return false
	}
	g, uid := strconv.Itoa(gid), strconv.Itoa(os.Getuid())
	pw, err := os.ReadFile(PasswdFile)
	if err != nil {
		return false
	}
	name := ""
	for _, line := range strings.Split(string(pw), "\n") {
		if f := strings.Split(line, ":"); len(f) >= 4 && f[2] == uid {
			name = f[0]
		}
	}
	if name == "" {
		return false
	}
	for _, line := range strings.Split(string(pw), "\n") {
		f := strings.Split(line, ":")
		if len(f) >= 4 && f[3] == g && f[0] != name {
			return false
		}
	}
	gr, err := os.ReadFile(GroupFile)
	if err != nil {
		return false
	}
	entries := 0
	for _, line := range strings.Split(string(gr), "\n") {
		f := strings.Split(line, ":")
		if len(f) < 4 || f[2] != g {
			continue
		}
		entries++
		for _, m := range strings.Split(f[3], ",") {
			if m != "" && m != name {
				return false
			}
		}
	}
	return entries == 1
}

// ownedDirs is realDirs plus CheckInboxDir on each path: used for <cwd>/.sessiondrop/inbox.
func ownedDirs(paths ...string) error {
	for _, p := range paths {
		if err := realDir(p); err != nil {
			return err
		}
		if err := CheckInboxDir(p); err != nil {
			return err
		}
	}
	return nil
}

// realDirs applies realDir to each path in order.
func realDirs(paths ...string) error {
	for _, p := range paths {
		if err := realDir(p); err != nil {
			return err
		}
	}
	return nil
}

func openPart(dir string) (*os.File, string, error) {
	for i := 0; i < 10; i++ {
		p := filepath.Join(dir, ".part-"+randHex(6))
		f, err := os.OpenFile(p, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600)
		if err == nil {
			return f, p, nil
		}
		if !os.IsExist(err) {
			return nil, "", err
		}
	}
	return nil, "", errors.New("cannot create temporary file")
}

// recvOut is proto.RecvResult plus the reason the cwd inbox was not used (fallback only).
type recvOut struct {
	proto.RecvResult
}

func receive(r io.Reader, o recvOpts) (res recvOut, err error) {
	if o.size < 0 || o.size > MaxFileSize {
		return res, fmt.Errorf("size %d outside 0..%d", o.size, MaxFileSize)
	}
	want := strings.ToLower(o.sha)
	if b, e := hex.DecodeString(want); e != nil || len(b) != sha256.Size {
		return res, errors.New("invalid sha256")
	}
	if o.size > WarnFileSize {
		fmt.Fprintf(stderr, "%s (%d bytes)\n", warnNote, o.size)
	}

	var f *os.File
	var part, dir string
	fallback := false
	if filepath.IsAbs(o.cwd) {
		pd := filepath.Join(o.cwd, ".sessiondrop")
		dir = filepath.Join(pd, "inbox")
		if err = CheckSessionDir(o.cwd); err == nil {
			if err = ownedDirs(pd, dir); err == nil {
				f, part, err = openPart(dir)
			}
		}
	} else {
		err = errors.New("no usable cwd")
	}
	reason := ""
	if err != nil {
		reason = "cwd inbox unusable: " + err.Error()
		fmt.Fprintln(stderr, "recv: "+reason)
		fallback = true
		fb := filepath.Join(Home(), "inbox")
		dir = filepath.Join(fb, SanitizeName(o.key))
		if err = realDirs(fb, dir); err == nil {
			f, part, err = openPart(dir)
		}
		if err != nil {
			return res, err
		}
	}
	defer func() {
		if f != nil {
			f.Close()
		}
		if part != "" {
			os.Remove(part)
		}
	}()

	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(f, h), io.LimitReader(r, o.size+1))
	if err != nil {
		return res, fmt.Errorf("stream interrupted: %w", err)
	}
	if n != o.size {
		if n > o.size {
			return res, errors.New("stream longer than declared size")
		}
		return res, fmt.Errorf("stream ended after %d of %d bytes", n, o.size)
	}
	got := hex.EncodeToString(h.Sum(nil))
	if got != want {
		return res, errors.New("sha256 mismatch")
	}
	err = f.Close()
	f = nil
	if err != nil {
		return res, err
	}

	base := now().Format("20060102-150405") + "-" + SanitizeName(o.name)
	ext := filepath.Ext(base)
	stem := strings.TrimSuffix(base, ext)
	final := ""
	for i := 0; i < 10000; i++ {
		cand := base
		if i > 0 {
			cand = fmt.Sprintf("%s-%d%s", stem, i, ext)
		}
		p := filepath.Join(dir, cand)
		lerr := os.Link(part, p) // fails with EEXIST instead of overwriting
		if lerr == nil {
			final = p
			break
		}
		if !os.IsExist(lerr) {
			return res, lerr
		}
	}
	if final == "" {
		return res, errors.New("no free file name")
	}
	if !fallback {
		rememberInboxDir(dir)
	}
	return recvOut{RecvResult: proto.RecvResult{Path: final, Size: n, SHA256: got, Fallback: fallback, Reason: reason}}, nil
}

// rememberInboxDir records a per-cwd inbox so gc can clean it later.
func rememberInboxDir(dir string) {
	p := filepath.Join(Home(), "state", "inboxdirs")
	if b, err := os.ReadFile(p); err == nil {
		for _, l := range strings.Split(string(b), "\n") {
			if l == dir {
				return
			}
		}
	}
	f, err := os.OpenFile(p, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	fmt.Fprintln(f, dir)
}
