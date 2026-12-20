//go:build !darwin

package cc

func defaultProcSource() ProcSource { return linuxProcs{Root: "/proc"} }
