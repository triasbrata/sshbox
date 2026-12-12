package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

// TestRealClaude drives the genuine Claude Code (haiku) in a temp folder:
// new agent, a Write that needs permission, allow, result; then stop, resume
// and a question only the earlier turn can answer. Opt in with
// JEANSH_AGENT_REAL=1; it uses the real HOME (for Claude's login) with agent
// ids of its own, and removes the transcript folder it caused.
func TestRealClaude(t *testing.T) {
	if os.Getenv("JEANSH_AGENT_REAL") != "1" {
		t.Skip("set JEANSH_AGENT_REAL=1 to run against the real claude")
	}
	realHome, _ := os.UserHomeDir()
	cwd, err := os.MkdirTemp("", "jar")
	if err != nil {
		t.Fatal(err)
	}
	cwd, _ = filepath.EvalSymlinks(cwd)
	t.Cleanup(func() {
		os.RemoveAll(cwd)
		mangled := strings.NewReplacer("/", "-", ".", "-", "_", "-").Replace(cwd)
		os.RemoveAll(filepath.Join(realHome, ".claude", "projects", mangled))
	})
	r := &rig{t: t, home: realHome, env: append(os.Environ(), "JEANSH_AGENT_LINGER=300ms")}
	ws, tab := "real-test-"+strings.ToLower(uuidV4()[:8]), "t1"
	t.Cleanup(func() {
		r.run(nil, "stop", "--ws", ws, "--tab", tab)
		os.RemoveAll(filepath.Join(agentsRootFor(realHome), ws))
	})

	out, code := r.run(nil, "start", "--ws", ws, "--tab", tab, "--cwd", cwd, "--name", "jeansh agent test",
		"--model", "haiku", "--permission-mode", "default")
	if code != 0 {
		t.Fatalf("start: %s", out)
	}
	var st struct{ Session_id string }
	json.Unmarshal([]byte(out), &st)
	t.Logf("started session %s", st.Session_id)

	a := r.attachArgs([]string{"attach", "--ws", ws, "--tab", tab, "--label", "A"})
	a.user("Use the Write tool to create a file named hello.txt containing exactly: hi. Then reply with only the word DONE.")
	ask := a.mustWait("permission ask", func(e env) bool {
		return e.typ() == "control_request" && e.Ev["request"].(map[string]any)["subtype"] == "can_use_tool"
	})
	req := ask.Ev["request"].(map[string]any)
	t.Logf("ask: tool=%v", req["tool_name"])
	rid := ask.Ev["request_id"].(string)
	a.send(map[string]any{"type": "control_response", "response": map[string]any{
		"subtype": "success", "request_id": rid,
		"response": map[string]any{"behavior": "allow", "updatedInput": req["input"]}}})
	res := a.mustWait("result", func(e env) bool { return e.typ() == "result" })
	t.Logf("result: %v", res.Ev["result"])
	if b, err := os.ReadFile(filepath.Join(cwd, "hello.txt")); err != nil || !strings.Contains(string(b), "hi") {
		t.Errorf("hello.txt not written: %v %q", err, b)
	}
	a.user("Remember the word PINEAPPLE-42 for later. Reply with only OK.")
	a.mustWait("second result", func(e env) bool { return e.typ() == "result" && e.Seq > res.Seq })
	a.close()

	if out, _ := r.run(nil, "stop", "--ws", ws, "--tab", tab); !strings.Contains(out, `"stopped":true`) {
		t.Fatalf("stop: %s", out)
	}
	out, code = r.run(nil, "start", "--ws", ws, "--tab", tab, "--cwd", cwd, "--model", "haiku", "--resume", st.Session_id)
	if code != 0 {
		t.Fatalf("resume: %s", out)
	}
	b := r.attachArgs([]string{"attach", "--ws", ws, "--tab", tab, "--label", "B"})
	b.user("What word did I ask you to remember? Reply with only that word.")
	ans := b.mustWait("resumed answer", func(e env) bool {
		return e.typ() == "result" && e.Seq > 0 && strings.Contains(e.raw(), "PINEAPPLE") || e.typ() == "result" && e.Ev["is_error"] == true
	})
	t.Logf("after resume: %v (session %v)", ans.Ev["result"], ans.Ev["session_id"])
	if !strings.Contains(strings.ToUpper(ans.Ev["result"].(string)), "PINEAPPLE") {
		t.Errorf("resume forgot: %v", ans.Ev["result"])
	}
	if ans.Ev["session_id"] != st.Session_id {
		t.Errorf("session id changed: %v", ans.Ev["session_id"])
	}
}

func (e env) raw() string { b, _ := json.Marshal(e.Ev); return string(b) }

func agentsRootFor(h string) string { return filepath.Join(h, ".local", "state", "jeansh", "agents") }

// TestRealClaudeSleep: an idle agent sleeps (claude's process goes), the next
// message wakes it with --resume and it still remembers.
func TestRealClaudeSleep(t *testing.T) {
	if os.Getenv("JEANSH_AGENT_REAL") != "1" {
		t.Skip("set JEANSH_AGENT_REAL=1 to run against the real claude")
	}
	realHome, _ := os.UserHomeDir()
	cwd, err := os.MkdirTemp("", "jar")
	if err != nil {
		t.Fatal(err)
	}
	cwd, _ = filepath.EvalSymlinks(cwd)
	t.Cleanup(func() {
		os.RemoveAll(cwd)
		mangled := strings.NewReplacer("/", "-", ".", "-", "_", "-").Replace(cwd)
		os.RemoveAll(filepath.Join(realHome, ".claude", "projects", mangled))
	})
	r := &rig{t: t, home: realHome, env: append(os.Environ(), "JEANSH_AGENT_LINGER=300ms")}
	ws, tab := "real-test-"+strings.ToLower(uuidV4()[:8]), "t1"
	t.Cleanup(func() {
		r.run(nil, "stop", "--ws", ws, "--tab", tab)
		os.RemoveAll(filepath.Join(agentsRootFor(realHome), ws))
	})
	if out, code := r.run(nil, "start", "--ws", ws, "--tab", tab, "--cwd", cwd, "--model", "haiku", "--idle", "3s"); code != 0 {
		t.Fatalf("start: %s", out)
	}
	a := r.attachArgs([]string{"attach", "--ws", ws, "--tab", tab, "--label", "A"})
	a.user("Remember the word MANGO-77 for later. Reply with only OK.")
	first := a.mustWait("first result", func(e env) bool { return e.typ() == "result" })
	m, _ := readMeta(filepath.Join(agentsRootFor(realHome), ws, tab))
	cpid := m.ClaudePid
	a.mustWait("sleeping", func(e env) bool { return e.typ() == "relay:sleeping" })
	waitFor(t, "claude process gone", 20*time.Second, func() bool { return syscall.Kill(cpid, 0) != nil })
	t.Logf("claude pid %d gone, relay state: %s", cpid, r.agentState(ws, tab))
	a.user("What word did I ask you to remember? Reply with only that word.")
	a.mustWait("waking", func(e env) bool { return e.typ() == "relay:waking" })
	ans := a.mustWait("answer after wake", func(e env) bool {
		return e.typ() == "result" && e.Seq > first.Seq && strings.Contains(e.raw(), "MANGO")
	})
	t.Logf("after wake: %v", ans.Ev["result"])
}

// TestRealClaudeSettings: against the genuine Claude Code (haiku), a device
// changes the permission mode (plan), the model and the effort live, and then
// Bypass through the relay's restart with --resume, which keeps the memory.
// Opt in with JEANSH_AGENT_REAL=1.
func TestRealClaudeSettings(t *testing.T) {
	if os.Getenv("JEANSH_AGENT_REAL") != "1" {
		t.Skip("set JEANSH_AGENT_REAL=1 to run against the real claude")
	}
	realHome, _ := os.UserHomeDir()
	cwd, err := os.MkdirTemp("", "jar")
	if err != nil {
		t.Fatal(err)
	}
	cwd, _ = filepath.EvalSymlinks(cwd)
	t.Cleanup(func() {
		os.RemoveAll(cwd)
		mangled := strings.NewReplacer("/", "-", ".", "-", "_", "-").Replace(cwd)
		os.RemoveAll(filepath.Join(realHome, ".claude", "projects", mangled))
	})
	r := &rig{t: t, home: realHome, env: append(os.Environ(), "JEANSH_AGENT_LINGER=300ms")}
	ws, tab := "real-test-"+strings.ToLower(uuidV4()[:8]), "t1"
	t.Cleanup(func() {
		r.run(nil, "stop", "--ws", ws, "--tab", tab)
		os.RemoveAll(filepath.Join(agentsRootFor(realHome), ws))
	})
	out, code := r.run(nil, "start", "--ws", ws, "--tab", tab, "--cwd", cwd, "--model", "haiku", "--permission-mode", "default")
	if code != 0 {
		t.Fatalf("start: %s", out)
	}
	var st struct{ Session_id string }
	json.Unmarshal([]byte(out), &st)
	a := r.attachArgs([]string{"attach", "--ws", ws, "--tab", tab, "--label", "A"})
	b := r.attachArgs([]string{"attach", "--ws", ws, "--tab", tab, "--label", "B"})
	a.user("Remember the word PINEAPPLE-42 for later. Reply with only OK.")
	first := a.mustWait("first result", func(e env) bool { return e.typ() == "result" })

	meta := func() *meta {
		m, err := readMeta(filepath.Join(agentsRootFor(realHome), ws, tab))
		if err != nil {
			t.Fatal(err)
		}
		return m
	}
	answered := func(rid string) func(env) bool {
		return func(e env) bool {
			resp, _ := e.Ev["response"].(map[string]any)
			return e.typ() == "control_response" && resp["request_id"] == rid
		}
	}
	reply := func(dev *attached, rid string) map[string]any {
		resp, _ := dev.mustWait("answer to "+rid, answered(rid)).Ev["response"].(map[string]any)
		t.Logf("%s -> %v %v", rid, resp["subtype"], resp["response"])
		return resp
	}

	a.send(ctl("r-mode", "set_permission_mode", map[string]any{"mode": "plan"}))
	if resp := reply(a, "r-mode"); resp["subtype"] != "success" {
		t.Fatalf("set_permission_mode plan: %v", resp)
	}
	reply(b, "r-mode") // the other device hears it too
	st1 := a.mustWait("status plan", func(e env) bool {
		return e.typ() == "system" && e.Ev["subtype"] == "status" && e.Ev["permissionMode"] == "plan"
	})
	t.Logf("status event: %v", st1.Ev)
	a.mustWait("mode kept", settingsChanged("permission_mode", "plan"))
	b.mustWait("mode kept on B", settingsChanged("permission_mode", "plan"))

	a.send(ctl("r-model", "set_model", map[string]any{"model": "sonnet"}))
	if resp := reply(a, "r-model"); resp["subtype"] != "success" {
		t.Fatalf("set_model: %v", resp)
	}
	a.send(ctl("r-effort", "apply_flag_settings", map[string]any{"settings": map[string]any{"effortLevel": "high"}}))
	if resp := reply(a, "r-effort"); resp["subtype"] != "success" {
		t.Fatalf("apply_flag_settings: %v", resp)
	}
	a.mustWait("model kept", settingsChanged("model", "sonnet"))
	a.mustWait("effort kept", settingsChanged("effort", "high"))
	// A get_settings is refused: its answer holds the host's whole settings.
	a.send(ctl("r-get", "get_settings", nil))
	a.mustWait("get_settings refused", isType("relay:rejected"))
	if m := meta(); m.PermMode != "plan" || m.Model != "sonnet" || m.Effort != "high" {
		t.Fatalf("meta %+v", m)
	}

	// Bypass: not live, but a restart with --resume.
	a.send(map[string]any{"type": "jeansh_restart", "permission_mode": "bypassPermissions"})
	a.mustWait("bypass kept", settingsChanged("permission_mode", "bypassPermissions"))
	b.mustWait("restarted", isType("relay:restarted"))
	b.mustWait("started again", func(e env) bool { return e.typ() == "relay:started" && e.Seq > first.Seq && e.Ev["resumed"] == true })
	a.user("What word did I ask you to remember? Reply with only that word.")
	ans := a.mustWait("answer after the restart", func(e env) bool {
		return e.typ() == "result" && e.Seq > first.Seq && strings.Contains(strings.ToUpper(e.raw()), "PINEAPPLE")
	})
	t.Logf("after the Bypass restart: %v (session %v)", ans.Ev["result"], ans.Ev["session_id"])
	if ans.Ev["session_id"] != st.Session_id {
		t.Errorf("session id changed: %v", ans.Ev["session_id"])
	}
	init := a.mustWait("init after restart", func(e env) bool {
		return e.typ() == "system" && e.Ev["subtype"] == "init" && e.Seq > first.Seq && e.Ev["permissionMode"] == "bypassPermissions"
	})
	t.Logf("init after restart: model=%v permissionMode=%v", init.Ev["model"], init.Ev["permissionMode"])
}
