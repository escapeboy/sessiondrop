// Command sessiondrop is the per-machine helper (spec §3–§4). It is not a daemon and opens no port.
package main

import (
	"fmt"
	"os"

	"github.com/escapeboy/sessiondrop/helper/internal/cc"
	"github.com/escapeboy/sessiondrop/helper/internal/deliver"
	"github.com/escapeboy/sessiondrop/helper/internal/doctor"
	"github.com/escapeboy/sessiondrop/helper/internal/proto"
	"github.com/escapeboy/sessiondrop/helper/internal/setup"
	"github.com/escapeboy/sessiondrop/helper/internal/store"
	"github.com/escapeboy/sessiondrop/helper/internal/watch"
)

var commands = map[string]func([]string) int{
	"sessions":  cc.CmdSessions,
	"recv":      store.CmdRecv,
	"deliver":   deliver.CmdDeliver,
	"send":      store.CmdSend,
	"watch":     watch.CmdWatch,
	"fetch":     store.CmdFetch,
	"ack":       store.CmdAck,
	"setup":     setup.CmdSetup,
	"uninstall": setup.CmdUninstall,
	"doctor":    doctor.CmdDoctor,
	"gc":        store.CmdGC,
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: sessiondrop <version|sessions|recv|deliver|send|watch|fetch|ack|setup|uninstall|doctor|gc> [args]")
		os.Exit(proto.ExitUsage)
	}
	if os.Args[1] == "version" {
		_ = proto.Print(os.Stdout, map[string]any{"helper": proto.HelperVersion, "protocol": proto.ProtocolVersion, "adapter": cc.AdapterVersion})
		return
	}
	cmd, ok := commands[os.Args[1]]
	if !ok {
		os.Exit(proto.Fail(proto.ExitUsage, "unknown command %q", os.Args[1]))
	}
	os.Exit(cmd(os.Args[2:]))
}
