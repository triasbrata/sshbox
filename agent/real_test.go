package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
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
