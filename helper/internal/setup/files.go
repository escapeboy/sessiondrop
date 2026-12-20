package setup

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// resolveTarget follows symlinks (also dangling ones) and returns the path that holds the bytes.
func resolveTarget(p string) (string, error) {
	for i := 0; i < 16; i++ {
		fi, err := os.Lstat(p)
		if err != nil {
			return p, nil // does not exist: write here
		}
		if fi.Mode()&os.ModeSymlink == 0 {
			return p, nil
		}
		l, err := os.Readlink(p)
		if err != nil {
			return "", err
		}
		if !filepath.IsAbs(l) {
			l = filepath.Join(filepath.Dir(p), l)
		}
		p = l
	}
	return "", fmt.Errorf("too many symlinks: %s", p)
}

// readFile returns content and whether the file exists.
func readFile(p string) (string, bool, error) {
	b, err := os.ReadFile(p)
	if errors.Is(err, os.ErrNotExist) {
		return "", false, nil
	}
	return string(b), err == nil, err
}

// writeAtomic writes data to p via a temp file in the same directory and a rename,
// keeping the mode of an existing file (defMode for a new one).
func writeAtomic(p string, data string, defMode os.FileMode) error {
	mode := defMode
	if fi, err := os.Stat(p); err == nil {
		mode = fi.Mode().Perm()
	}
	dir := filepath.Dir(p)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".sessiondrop-tmp-*")
	if err != nil {
		return err
	}
	name := tmp.Name()
	defer func() {
		if name != "" {
			os.Remove(name)
		}
	}()
	if _, err := tmp.WriteString(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Chmod(mode); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(name, p); err != nil {
		return err
	}
	name = ""
	return nil
}

func expandHome(p, home string) string {
	if p == "~" {
		return home
	}
	if strings.HasPrefix(p, "~/") {
		return filepath.Join(home, p[2:])
	}
	return p
}
