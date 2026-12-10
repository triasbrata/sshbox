package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
)

// cmdAttach bridges stdin/stdout to a running agent. What it prints are
// envelopes {"seq":n,"ev":...}; what it reads are Claude stream-json input
// lines. Stdin closing ends the attach; the agent itself carries on.
func cmdAttach(args []string) int {
	fs := newFlags("attach")
	ws := fs.String("ws", "", "")
	tab := fs.String("tab", "", "")
	from := fs.Uint64("from", 0, "")
	label := fs.String("label", "", "")
	if err := fs.Parse(args); err != nil {
		return fail(2, "attach: %v", err)
	}
	if !validID(*ws) || !validID(*tab) {
		return fail(2, "attach: --ws and --tab must match [a-z0-9-]{1,64}")
	}
	dir := agentDir(*ws, *tab)
	if !agentRunning(dir) {
		return fail(1, "attach: agent %s/%s is not running", *ws, *tab)
	}
	// The socket is dialled by a relative name: the full path can exceed
	// the 104-byte limit of a unix socket address.
	if err := os.Chdir(dir); err != nil {
		return fail(1, "attach: %v", err)
	}
	conn, err := net.Dial("unix", "sock")
	if err != nil {
		return fail(1, "attach: cannot reach the agent: %v", err)
	}
	defer conn.Close()
	if *label == "" {
		*label = "client-" + strconv.Itoa(os.Getpid())
	}
	h, _ := json.Marshal(hello{Hello: 1, From: *from, Label: *label})
	if _, err := fmt.Fprintf(conn, "%s\n", h); err != nil {
		return fail(1, "attach: %v", err)
	}
	go func() {
		io.Copy(conn, os.Stdin)
		conn.Close()
	}()
	io.Copy(os.Stdout, conn)
	return 0
}
