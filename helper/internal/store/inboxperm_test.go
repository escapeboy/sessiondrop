package store

import (
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
)

// Item 9: a per-cwd inbox directory that another account could write to is not used.
func TestRecvForeignModeDirsUseFallback(t *testing.T) {
	for _, tc := range []struct {
		name string
		mk   func(cwd string)
	}{
		{".sessiondrop 0777", func(cwd string) {
			os.Mkdir(filepath.Join(cwd, ".sessiondrop"), 0o700)
			os.Chmod(filepath.Join(cwd, ".sessiondrop"), 0o777)
		}},
		{"inbox 0770", func(cwd string) {
			os.MkdirAll(filepath.Join(cwd, ".sessiondrop", "inbox"), 0o700)
			os.Chmod(filepath.Join(cwd, ".sessiondrop", "inbox"), 0o770)
		}},
		{"inbox 0707", func(cwd string) {
			os.MkdirAll(filepath.Join(cwd, ".sessiondrop", "inbox"), 0o700)
			os.Chmod(filepath.Join(cwd, ".sessiondrop", "inbox"), 0o707)
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e := setup(t)
			tc.mk(e.cwd)
			code, r := recvCLI(t, "f.txt", []byte("abc"), sum([]byte("abc")))
			if code != 0 || !r.Fallback {
				t.Fatalf("exit %d fallback %v", code, r.Fallback)
			}
			if !strings.Contains(r.Reason, "writable by group or others") {
				t.Errorf("reason %q", r.Reason)
			}
			if filepath.Dir(r.Path) != filepath.Join(e.home, "inbox", "s_aaaaaa") {
				t.Errorf("path %s", r.Path)
			}
			if ents, _ := os.ReadDir(filepath.Join(e.cwd, ".sessiondrop", "inbox")); len(ents) != 0 {
				t.Errorf("wrote into the unsafe inbox: %v", ents)
			}
		})
	}
}

func TestCheckInboxDir(t *testing.T) {
	d := t.TempDir()
	good := filepath.Join(d, "good")
	os.Mkdir(good, 0o700)
	if err := CheckInboxDir(good); err != nil {
		t.Errorf("0700 dir refused: %v", err)
	}
	os.Chmod(good, 0o755)
	if err := CheckInboxDir(good); err != nil {
		t.Errorf("0755 dir refused: %v", err)
	}
	os.Chmod(good, 0o775)
	if err := CheckInboxDir(good); err == nil {
		t.Error("0775 dir accepted")
	}
	f := filepath.Join(d, "file")
	os.WriteFile(f, nil, 0o600)
	if err := CheckInboxDir(f); err == nil {
		t.Error("file accepted")
	}
	if err := CheckInboxDir(filepath.Join(d, "none")); err == nil {
		t.Error("missing accepted")
	}
}

// A session folder that others can write to (without the sticky bit) is not used at all: they could
// swap .sessiondrop for a symlink between the checks and the open. With the sticky bit it is used.
func TestRecvSessionDirWritableByOthers(t *testing.T) {
	e := setup(t)
	if err := os.Chmod(e.cwd, 0o777); err != nil {
		t.Fatal(err)
	}
	code, r := recvCLI(t, "f.txt", []byte("abc"), sum([]byte("abc")))
	if code != 0 || !r.Fallback || !strings.Contains(r.Reason, "writable by group or others") {
		t.Fatalf("exit %d fallback %v reason %q", code, r.Fallback, r.Reason)
	}
	if err := os.Chmod(e.cwd, os.ModePerm|os.ModeSticky); err != nil {
		t.Fatal(err)
	}
	code, r = recvCLI(t, "g.txt", []byte("abc"), sum([]byte("abc")))
	if code != 0 || r.Fallback {
		t.Fatalf("sticky cwd: exit %d fallback %v reason %q", code, r.Fallback, r.Reason)
	}
}

// A 0775 session folder is used when its group is the user's private group (Debian/Ubuntu default),
// and refused when another account shares the group.
func TestRecvSessionDirInPrivateGroup(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("private groups are read from /etc/group on Linux only")
	}
	gid, uid := strconv.Itoa(os.Getgid()), strconv.Itoa(os.Getuid())
	dir := t.TempDir()
	GroupFile, PasswdFile, NsswitchFile = filepath.Join(dir, "group"), filepath.Join(dir, "passwd"), filepath.Join(dir, "nss")
	t.Cleanup(func() { GroupFile, PasswdFile, NsswitchFile = "/etc/group", "/etc/passwd", "/etc/nsswitch.conf" })
	os.WriteFile(NsswitchFile, []byte("passwd: files systemd\ngroup: files [SUCCESS=merge] systemd\n"), 0o644)
	udb := filepath.Join(dir, "userdb")
	UserdbDirs = []string{udb}
	t.Cleanup(func() {
		UserdbDirs = []string{"/etc/userdb", "/run/userdb", "/run/host/userdb", "/usr/lib/userdb", "/usr/local/lib/userdb"}
	})
	os.WriteFile(PasswdFile, []byte("me:x:"+uid+":"+gid+"::/home/x:/bin/sh\n"), 0o644)

	e := setup(t)
	if err := os.Chmod(e.cwd, 0o775); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(GroupFile, []byte("grp:x:"+gid+":\n"), 0o644)
	code, r := recvCLI(t, "f.txt", []byte("abc"), sum([]byte("abc")))
	if code != 0 || r.Fallback {
		t.Fatalf("private group: exit %d fallback %v reason %q", code, r.Fallback, r.Reason)
	}
	os.WriteFile(GroupFile, []byte("grp:x:"+gid+":me,mallory\n"), 0o644)
	code, r = recvCLI(t, "g.txt", []byte("abc"), sum([]byte("abc")))
	if code != 0 || !r.Fallback {
		t.Fatalf("shared group: exit %d fallback %v reason %q", code, r.Fallback, r.Reason)
	}
	// two entries for the gid, or accounts from a directory service: not provably private
	os.WriteFile(GroupFile, []byte("grp:x:"+gid+":\ngrp2:x:"+gid+":\n"), 0o644)
	if PrivateGroup(os.Getgid()) {
		t.Error("two group entries with the gid counted as private")
	}
	os.WriteFile(GroupFile, []byte("grp:x:"+gid+":\n"), 0o644)
	os.WriteFile(NsswitchFile, []byte("passwd: files sss\ngroup: files sss\n"), 0o644)
	if PrivateGroup(os.Getgid()) {
		t.Error("an sss source counted as fully local")
	}
	// systemd with a userdb membership drop-in: groups may come from there, so not provable
	os.WriteFile(NsswitchFile, []byte("passwd: files systemd\ngroup: files systemd\n"), 0o644)
	if !PrivateGroup(os.Getgid()) {
		t.Error("files+systemd without userdb drop-ins should count as local")
	}
	os.MkdirAll(udb, 0o755)
	os.WriteFile(filepath.Join(udb, "mallory:grp.membership"), nil, 0o644)
	if PrivateGroup(os.Getgid()) {
		t.Error("a userdb membership drop-in was ignored")
	}
}

// A session folder owned by another account is refused, also with the sticky bit, unless root owns
// it. Needs root to give a folder away; CI runs it with sudo on the GitHub-hosted runner (helper.yml).
func TestCheckSessionDirForeignOwner(t *testing.T) {
	if os.Getuid() != 0 {
		t.Skip("needs root to chown")
	}
	d := t.TempDir()
	if err := os.Chown(d, 65534, 65534); err != nil {
		t.Fatal(err)
	}
	os.Chmod(d, 0o755)
	if err := CheckSessionDir(d); err == nil || !strings.Contains(err.Error(), "owned by uid 65534") {
		t.Errorf("foreign 0755 dir: %v", err)
	}
	os.Chmod(d, os.ModePerm|os.ModeSticky)
	if err := CheckSessionDir(d); err == nil {
		t.Error("foreign sticky dir accepted")
	}
	os.Chown(d, 0, 0)
	if err := CheckSessionDir(d); err != nil {
		t.Errorf("root-owned sticky dir refused: %v", err)
	}
}
