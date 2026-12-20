//go:build darwin

package cc

import (
	"os"
	"os/exec"
)

func defaultProcSource() ProcSource {
	return darwinProcs{Run: func(env []string, name string, args ...string) ([]byte, error) {
		c := exec.Command(name, args...)
		if len(env) > 0 {
			c.Env = append(os.Environ(), env...)
		}
		return c.Output()
	}}
}
