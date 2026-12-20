// guardcheck prints the length of the deliver.GuardPrefix string variable stored in a Go helper
// binary (ELF or Mach-O), read from the linker's data: 0 means the release ldflags emptied it.
// Why not `strings | grep sessiondrop-e2e-`: the linker leaves the original literal in the string pool
// of release builds too (checked on linux/amd64), so that count cannot tell the builds apart.
// Usage: go run scripts/guardcheck.go <binary>...    Exit 0 and one "<file>: guard length N" line each.
package main

import (
	"debug/elf"
	"debug/macho"
	"encoding/binary"
	"fmt"
	"os"
	"strings"
)

const symSuffix = "deliver.GuardPrefix"

type section struct {
	addr uint64
	data func() ([]byte, error)
	size uint64
}

func guardLen(path string) (uint64, error) {
	var addr uint64
	var secs []section
	if f, err := elf.Open(path); err == nil {
		defer f.Close()
		syms, err := f.Symbols()
		if err != nil {
			return 0, err
		}
		for _, s := range syms {
			if strings.HasSuffix(s.Name, symSuffix) {
				addr = s.Value
			}
		}
		for _, s := range f.Sections {
			if s.Flags&elf.SHF_ALLOC != 0 && s.Type != elf.SHT_NOBITS {
				secs = append(secs, section{s.Addr, s.Data, s.Size})
			}
		}
	} else if f, err := macho.Open(path); err == nil {
		defer f.Close()
		if f.Symtab == nil {
			return 0, fmt.Errorf("no symbol table")
		}
		for _, s := range f.Symtab.Syms {
			if strings.HasSuffix(s.Name, symSuffix) {
				addr = s.Value
			}
		}
		for _, s := range f.Sections {
			secs = append(secs, section{s.Addr, s.Data, s.Size})
		}
	} else {
		return 0, fmt.Errorf("neither ELF nor Mach-O")
	}
	if addr == 0 {
		return 0, fmt.Errorf("symbol *%s not found", symSuffix)
	}
	for _, s := range secs {
		if addr >= s.addr && addr+16 <= s.addr+s.size {
			d, err := s.data()
			if err != nil {
				return 0, err
			}
			off := addr - s.addr
			return binary.LittleEndian.Uint64(d[off+8 : off+16]), nil
		}
	}
	return 0, fmt.Errorf("symbol address %#x is in no data section", addr)
}

func main() {
	rc := 0
	for _, p := range os.Args[1:] {
		n, err := guardLen(p)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n", p, err)
			rc = 1
			continue
		}
		fmt.Printf("%s: guard length %d\n", p, n)
	}
	os.Exit(rc)
}
