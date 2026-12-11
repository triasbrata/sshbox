// jeansh-agent keeps Claude Code agents alive on a host, independent of the
// app that started them. See README.md in this folder for the protocol.
package main

import (
	"fmt"
	"os"
)

// Version is the program's version; Protocol is bumped whenever the
// attach/envelope format changes in a way an older app cannot read.
const Protocol = 1

// Version is stamped by tools/build_agent.sh with the release's X.Y.Z
// (-ldflags -X main.Version=…), so an app of that release finds the same
// number here. A build with none says "dev", which the app does not read as a
// version at all, so such a build is replaced by the release's on the next
// connect rather than ever looking up to date.
var Version = "dev"

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(args []string) int {
	if len(args) == 0 {
		return usage()
	}
	rest := args[1:]
	switch args[0] {
	case "version":
		return printJSON(map[string]any{"version": Version, "protocol": Protocol})
	case "start":
		return cmdStart(rest)
	case "_serve":
		return cmdServe(rest)
	case "attach":
		return cmdAttach(rest)
	case "list":
		return cmdList(rest)
	case "stop":
		return cmdStop(rest)
	case "ws":
		return cmdWS(rest)
	case "sleep":
		return cmdSleep(rest)
	case "import":
		return cmdImport(rest)
	case "search":
		return cmdSearch(rest)
	}
	return usage()
}

func usage() int {
	fmt.Fprintln(os.Stderr, `usage: jeansh-agent <command>
  version
  start  --ws W --tab T --cwd DIR [--name N] [--model M] [--permission-mode M] [--resume ID] [--idle DUR] [-- claude args]
  attach --ws W --tab T [--from SEQ] [--label L]
  list   [--ws W]
  stop   --ws W --tab T
  sleep  --ws W --tab T | --all-idle
  import list [--cwd P] | adopt --session S --ws W --tab T [--name N] [--stop] [--force]
  search [--ws W] [--limit N] [--] QUERY
  ws list | get ID | put ID [--if-updated TS] | delete ID`)
	return 2
}
