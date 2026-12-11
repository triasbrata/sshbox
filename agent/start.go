package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
)

// splitDashDash returns args before and after a bare "--".
func splitDashDash(args []string) (before, after []string) {
	for i, a := range args {
		if a == "--" {
			return args[:i], args[i+1:]
		}
	}
	return args, nil
}

func cmdStart(args []string) int {
	args, extra := splitDashDash(args)
	fs := newFlags("start")
	ws := fs.String("ws", "", "")
	tab := fs.String("tab", "", "")
	cwd := fs.String("cwd", "", "")
	name := fs.String("name", "", "")
	model := fs.String("model", "", "")
	perm := fs.String("permission-mode", "", "")
	resume := fs.String("resume", "", "")
	idle := fs.String("idle", "", "")
	if err := fs.Parse(args); err != nil {
		return fail(2, "start: %v", err)
	}
	if !validID(*ws) || !validID(*tab) {
		return fail(2, "start: --ws and --tab must match [a-z0-9-]{1,64}")
	}
	if *resume != "" && !validSession(*resume) {
		return fail(2, "start: --resume is not a session id")
	}
	if *cwd == "" {
		return fail(2, "start: --cwd is required")
	}
	abs, err := filepath.Abs(expandHome(*cwd))
	if err != nil {
		return fail(2, "start: bad --cwd: %v", err)
	}
	if st, err := os.Stat(abs); err != nil || !st.IsDir() {
		return fail(2, "start: --cwd %q is not a folder", *cwd)
	}
	dir := agentDir(*ws, *tab)
	if err := mkPrivDirs(agentsRoot(), dir); err != nil {
		return fail(1, "start: %v", err)
	}
	agent := *ws + "/" + *tab
	if agentRunning(dir) {
		m, err := readMeta(dir)
		if err != nil || !m.Exited {
			return printRunning(dir, agent)
		}
		// Claude exited but the relay lingers for attached clients: end it so
		// this start brings the agent back.
		if _, err := stopDaemon(dir); err != nil {
			return fail(1, "start: %v", err)
		}
	}

	sid := *resume
	if sid == "" {
		// A relay that left while its agent slept comes back from meta.
		if m, err := readMeta(dir); err == nil && m.State == "sleeping" && m.SessionID != "" {
			sid, *resume = m.SessionID, m.SessionID
		} else {
			sid = uuidV4()
		}
	}
	os.Remove(filepath.Join(dir, "ready"))
	os.Remove(filepath.Join(dir, "startup.err"))
	self, err := os.Executable()
	if err != nil {
		return fail(1, "start: %v", err)
	}
	sargs := []string{"_serve", "--ws", *ws, "--tab", *tab, "--cwd", abs, "--session", sid}
	if *resume != "" {
		sargs = append(sargs, "--resume")
	}
	if *name != "" {
		sargs = append(sargs, "--name", *name)
	}
	if *model != "" {
		sargs = append(sargs, "--model", *model)
	}
	if *perm != "" {
		sargs = append(sargs, "--permission-mode", *perm)
	}
	if *idle != "" {
		if _, err := idleAfter(*idle); err != nil {
			return fail(2, "start: %v", err)
		}
		sargs = append(sargs, "--idle", *idle)
	}
	if len(extra) > 0 {
		sargs = append(sargs, "--")
		sargs = append(sargs, extra...)
	}
	errf, err := os.OpenFile(filepath.Join(dir, "agent.err"), os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o600)
	if err != nil {
		return fail(1, "start: %v", err)
	}
	defer errf.Close()
	cmd := exec.Command(self, sargs...)
	cmd.Dir = dir
	cmd.Stdout, cmd.Stderr = errf, errf
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return fail(1, "start: %v", err)
	}
	exited := make(chan struct{})
	go func() { cmd.Wait(); close(exited) }()

	deadline := time.After(20 * time.Second)
	tick := time.NewTicker(25 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-tick.C:
			if _, err := os.Stat(filepath.Join(dir, "ready")); err == nil {
				cmd.Process.Release()
				return printJSON(map[string]any{"session_id": sid, "agent": agent})
			}
		case <-exited:
			if b, err := os.ReadFile(filepath.Join(dir, "startup.err")); err == nil && len(b) > 0 {
				return fail(1, "%s", strings.TrimSpace(string(b)))
			}
			if agentRunning(dir) { // lost a race with another start
				return printRunning(dir, agent)
			}
			return fail(1, "start: the agent exited while starting (see %s)", filepath.Join(dir, "agent.err"))
		case <-deadline:
			return fail(1, "start: the agent did not become ready in 20 s")
		}
	}
}

// metaWait is how long a start waits for the meta of an agent that holds its
// lock but is still setting up (JEANSH_AGENT_META_WAIT overrides, for tests).
func metaWait() time.Duration {
	if d, err := time.ParseDuration(os.Getenv("JEANSH_AGENT_META_WAIT")); err == nil && d > 0 {
		return d
	}
	return 5 * time.Second
}

func printRunning(dir, agent string) int {
	deadline := time.Now().Add(metaWait())
	for {
		m, err := readMeta(dir)
		if err == nil && m.SessionID != "" {
			return printJSON(map[string]any{"session_id": m.SessionID, "agent": agent})
		}
		if !agentRunning(dir) {
			return fail(1, "start: the agent stopped before it wrote its meta")
		}
		if time.Now().After(deadline) {
			if err == nil {
				err = fmt.Errorf("no session id yet")
			}
			return fail(1, "start: agent is running but has no meta after %v: %v", metaWait(), err)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// validSession accepts what Claude Code uses for session ids: a UUID.
func validSession(s string) bool {
	if len(s) != 36 {
		return false
	}
	for i, c := range s {
		switch {
		case i == 8 || i == 13 || i == 18 || i == 23:
			if c != '-' {
				return false
			}
		case (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'):
		default:
			return false
		}
	}
	return true
}

func cmdList(args []string) int {
	fs := newFlags("list")
	only := fs.String("ws", "", "")
	if err := fs.Parse(args); err != nil {
		return fail(2, "list: %v", err)
	}
	type row struct {
		Ws        string `json:"ws"`
		Tab       string `json:"tab"`
		Session   string `json:"session"`
		Pid       int    `json:"pid"`
		ClaudePid int    `json:"claude_pid"`
		Alive     bool   `json:"alive"`
		State     string `json:"state"`
		Cwd       string `json:"cwd"`
		Name      string `json:"name,omitempty"`
		Started   string `json:"started"`
		Exited    bool   `json:"exited"`
		ExitCode  *int   `json:"exit_code,omitempty"`
	}
	rows := []row{}
	wss, _ := os.ReadDir(agentsRoot())
	for _, w := range wss {
		if !w.IsDir() || !validID(w.Name()) || (*only != "" && *only != w.Name()) {
			continue
		}
		tabs, _ := os.ReadDir(filepath.Join(agentsRoot(), w.Name()))
		for _, t := range tabs {
			if !t.IsDir() || !validID(t.Name()) {
				continue
			}
			dir := agentDir(w.Name(), t.Name())
			m, err := readMeta(dir)
			if err != nil {
				continue
			}
			alive := agentRunning(dir)
			r := row{Ws: w.Name(), Tab: t.Name(), Session: m.SessionID, Alive: alive,
				Cwd: m.Cwd, Name: m.Name, Started: m.Started, Exited: m.Exited, ExitCode: m.ExitCode}
			r.State = m.State
			if alive {
				r.Pid, r.ClaudePid = m.Pid, m.ClaudePid
			} else if m.State != "sleeping" {
				r.State = "exited" // the relay is gone, so claude is
			}
			if r.State == "" {
				r.State = "running"
			}
			rows = append(rows, r)
		}
	}
	sort.Slice(rows, func(i, j int) bool {
		if rows[i].Ws != rows[j].Ws {
			return rows[i].Ws < rows[j].Ws
		}
		return rows[i].Tab < rows[j].Tab
	})
	return printJSON(map[string]any{"agents": rows})
}

func cmdStop(args []string) int {
	fs := newFlags("stop")
	ws := fs.String("ws", "", "")
	tab := fs.String("tab", "", "")
	if err := fs.Parse(args); err != nil {
		return fail(2, "stop: %v", err)
	}
	if !validID(*ws) || !validID(*tab) {
		return fail(2, "stop: --ws and --tab must match [a-z0-9-]{1,64}")
	}
	dir := agentDir(*ws, *tab)
	if !agentRunning(dir) {
		return printJSON(map[string]any{"stopped": true, "was_alive": false})
	}
	killed, err := stopDaemon(dir)
	if err != nil {
		return fail(1, "stop: %v", err)
	}
	r := map[string]any{"stopped": true, "was_alive": true}
	if killed {
		r["killed"] = true
	}
	return printJSON(r)
}

// stopDaemon asks the daemon to stop (it closes claude's stdin, then TERMs,
// then KILLs it: about 8 s) and kills it if it is still there after 12 s.
func stopDaemon(dir string) (killed bool, err error) {
	m, err := readMeta(dir)
	if err != nil || m.Pid <= 0 {
		return false, fmt.Errorf("agent is running but its meta is unreadable")
	}
	syscall.Kill(m.Pid, syscall.SIGTERM)
	for i := 0; i < 240; i++ {
		if !agentRunning(dir) {
			return false, nil
		}
		time.Sleep(50 * time.Millisecond)
	}
	if m.ClaudePid > 0 {
		syscall.Kill(-m.ClaudePid, syscall.SIGKILL)
	}
	syscall.Kill(m.Pid, syscall.SIGKILL)
	for i := 0; i < 100 && agentRunning(dir); i++ {
		time.Sleep(50 * time.Millisecond)
	}
	if agentRunning(dir) {
		return true, fmt.Errorf("the agent did not stop")
	}
	return true, nil
}
