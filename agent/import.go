package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os/exec"
	"sort"
	"time"
)

// Exit code of `import adopt` when the session is alive and the caller did not
// say it may be stopped (the app asks the user, then passes --stop [--force]).
const exitLive = 4

// claudeAgent is one row of `claude agents --json --all`.
type claudeAgent struct {
	ID        string `json:"id"`
	SessionID string `json:"sessionId"`
	Cwd       string `json:"cwd"`
	Name      string `json:"name"`
	Kind      string `json:"kind"`
	StartedAt int64  `json:"startedAt"`
	State     string `json:"state"`
	Status    string `json:"status"`
}

// live: the session's process is still there (a pending ask would be lost by
// stopping it); busy: it is mid-turn.
func (a claudeAgent) live() bool {
	return a.Status == "idle" || a.Status == "busy" || a.State == "blocked" || a.State == "working"
}
func (a claudeAgent) busy() bool { return a.Status == "busy" || a.State == "working" }

func listClaudeAgents(cwd string) ([]claudeAgent, error) {
	claude, err := findClaude()
	if err != nil {
		return nil, err
	}
	args := []string{"agents", "--json", "--all"}
	if cwd != "" {
		args = append(args, "--cwd", cwd)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, claude, args...)
	var out, errb bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errb
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("claude agents failed: %v %s", err, bytes.TrimSpace(errb.Bytes()))
	}
	var rows []claudeAgent
	if err := json.Unmarshal(out.Bytes(), &rows); err != nil {
		return nil, fmt.Errorf("claude agents printed something unreadable: %v", err)
	}
	return rows, nil
}

func cmdImport(args []string) int {
	if len(args) == 0 {
		return fail(2, "import: list | adopt")
	}
	switch args[0] {
	case "list":
		return importList(args[1:])
	case "adopt":
		return importAdopt(args[1:])
	}
	return fail(2, "import: unknown subcommand %q", args[0])
}

func importList(args []string) int {
	fs := newFlags("import list")
	cwd := fs.String("cwd", "", "")
	if err := fs.Parse(args); err != nil {
		return fail(2, "import list: %v", err)
	}
	rows, err := listClaudeAgents(expandHome(*cwd))
	if err != nil {
		return fail(1, "import list: %v", err)
	}
	type session struct {
		ID        string `json:"id"`
		SessionID string `json:"sessionId"`
		Name      string `json:"name"`
		Kind      string `json:"kind,omitempty"`
		StartedAt int64  `json:"startedAt"`
		State     string `json:"state"`
		Status    string `json:"status,omitempty"`
		Live      bool   `json:"live"`
		Busy      bool   `json:"busy"`
	}
	type group struct {
		Cwd      string    `json:"cwd"`
		Sessions []session `json:"sessions"`
	}
	by := map[string]*group{}
	for _, r := range rows {
		if r.SessionID == "" {
			continue
		}
		g := by[r.Cwd]
		if g == nil {
			g = &group{Cwd: r.Cwd, Sessions: []session{}}
			by[r.Cwd] = g
		}
		g.Sessions = append(g.Sessions, session{r.ID, r.SessionID, r.Name, r.Kind, r.StartedAt,
			r.State, r.Status, r.live(), r.busy()})
	}
	groups := make([]*group, 0, len(by))
	for _, g := range by {
		sort.Slice(g.Sessions, func(i, j int) bool { return g.Sessions[i].StartedAt > g.Sessions[j].StartedAt })
		groups = append(groups, g)
	}
	sort.Slice(groups, func(i, j int) bool { return groups[i].Cwd < groups[j].Cwd })
	return printJSON(map[string]any{"groups": groups})
}

// importAdopt resumes a Claude Code session as a jeansh-agent tab. A session
// whose process is alive is never touched without --stop (and --force when it
// is mid-turn): stopping loses a pending ask, which the app has told the user.
func importAdopt(args []string) int {
	fs := newFlags("import adopt")
	session := fs.String("session", "", "")
	ws := fs.String("ws", "", "")
	tab := fs.String("tab", "", "")
	name := fs.String("name", "", "")
	stop := fs.Bool("stop", false, "")
	force := fs.Bool("force", false, "")
	if err := fs.Parse(args); err != nil {
		return fail(2, "import adopt: %v", err)
	}
	if !validSession(*session) || !validID(*ws) || !validID(*tab) {
		return fail(2, "import adopt: --session (a uuid), --ws and --tab are required")
	}
	rows, err := listClaudeAgents("")
	if err != nil {
		return fail(1, "import adopt: %v", err)
	}
	var a *claudeAgent
	for i := range rows {
		if rows[i].SessionID == *session {
			a = &rows[i]
			break
		}
	}
	if a == nil {
		return fail(2, "import adopt: no session %s in claude agents", *session)
	}

	if a.live() {
		refuse := func(needs []string, why string) int {
			printJSON(map[string]any{"error": why, "state": a.State, "status": a.Status, "live": true,
				"busy": a.busy(), "needs": needs, "pending_ask_lost": a.State == "blocked"})
			return exitLive
		}
		switch {
		case a.ID == "":
			return refuse(nil, "this session runs in a terminal, not as a background session; close it there first")
		case a.busy() && !(*stop && *force):
			return refuse([]string{"--stop", "--force"},
				fmt.Sprintf("session is working (state %s, status %s): stopping it now cuts the turn short", a.State, a.Status))
		case !a.busy() && !*stop:
			return refuse([]string{"--stop"},
				fmt.Sprintf("session is alive (state %s, status %s): stopping it loses a pending ask", a.State, a.Status))
		}
		if err := stopClaudeSession(a.ID, *session); err != nil {
			return fail(1, "import adopt: %v", err)
		}
	}

	n := *name
	if n == "" {
		n = a.Name
	}
	sargs := []string{"--ws", *ws, "--tab", *tab, "--cwd", a.Cwd, "--resume", *session}
	if n != "" {
		sargs = append(sargs, "--name", n)
	}
	return cmdStart(sargs)
}

// stopClaudeSession runs `claude stop <id>` and waits until the session's
// process is gone.
func stopClaudeSession(id, session string) error {
	claude, err := findClaude()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if out, err := exec.CommandContext(ctx, claude, "stop", id).CombinedOutput(); err != nil {
		return fmt.Errorf("claude stop %s failed: %v %s", id, err, bytes.TrimSpace(out))
	}
	for end := time.Now().Add(20 * time.Second); time.Now().Before(end); time.Sleep(250 * time.Millisecond) {
		rows, err := listClaudeAgents("")
		if err != nil {
			return err
		}
		gone := true
		for _, r := range rows {
			if r.SessionID == session && r.live() {
				gone = false
			}
		}
		if gone {
			return nil
		}
	}
	return fmt.Errorf("session %s is still alive 20 s after claude stop", session)
}
