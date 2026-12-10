package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func relayIs(kind string) func(env) bool { return isType("relay:" + kind) }

func (a *attached) count(pred func(env) bool) int {
	n := 0
	for _, e := range a.snapshot() {
		if pred(e) {
			n++
		}
	}
	return n
}

func (r *rig) agentState(ws, tab string) string {
	out, _ := r.run(nil, "list")
	var l struct {
		Agents []struct{ Ws, Tab, State string }
	}
	json.Unmarshal([]byte(out), &l)
	for _, a := range l.Agents {
		if a.Ws == ws && a.Tab == tab {
			return a.State
		}
	}
	return ""
}

func (r *rig) claudePid(ws, tab string) int {
	m, err := readMetaFor(r, ws, tab)
	if err != nil {
		return 0
	}
	return m.ClaudePid
}

func (r *rig) memory(sid string) string {
	b, _ := os.ReadFile(filepath.Join(r.state, sid+".txt"))
	return string(b)
}

func TestSleepWhenIdleThenWakeDeliversOnce(t *testing.T) {
	r := newRig(t)
	sid := r.start("w", "t", "--idle", "600ms")
	a := r.attach("A")
	a.user("hello there")
	a.mustWait("first answer", resultText("echo: hello there"))
	cpid := r.claudePid("w", "t")
	if cpid == 0 {
		t.Fatal("no claude pid")
	}
	a.mustWait("sleeping", relayIs("sleeping"))
	waitFor(t, "claude process gone", 5*time.Second, func() bool { return syscall.Kill(cpid, 0) != nil })
	if st := r.agentState("w", "t"); st != "sleeping" {
		t.Errorf("list state %q, want sleeping", st)
	}
	if !r.alive("w", "t") {
		t.Fatal("relay left with claude")
	}
	m, _ := readMetaFor(r, "w", "t")
	if m.State != "sleeping" || m.Idle != "600ms" || m.Exited {
		t.Errorf("meta %+v", m)
	}
	if a.count(relayIs("exited")) != 0 {
		t.Error("sleep was announced as an exit")
	}

	a.user("after the nap")
	a.mustWait("waking", relayIs("waking"))
	a.mustWait("answer after wake", resultText("echo: after the nap"))
	time.Sleep(300 * time.Millisecond)
	if n := a.count(resultText("echo: after the nap")); n != 1 {
		t.Errorf("answered %d times, want exactly once", n)
	}
	resumed := false
	for _, e := range a.snapshot() {
		if e.typ() == "relay:started" && e.Ev["resumed"] == true {
			resumed = true
		}
	}
	if !resumed {
		t.Error("no resumed start")
	}
	if n := strings.Count(r.memory(sid), "after the nap"); n != 1 {
		t.Errorf("claude saw the message %d times", n)
	}
	a.user("RECALL")
	res := a.mustWait("recall", resultText("memory:"))
	if !strings.Contains(res.Ev["result"].(string), "hello there") {
		t.Errorf("memory lost over the nap: %v", res.Ev["result"])
	}
	a.mustWait("second sleep", func(e env) bool { return e.typ() == "relay:sleeping" && e.Seq > res.Seq })
}

func TestPendingAskPreventsSleep(t *testing.T) {
	r := newRig(t)
	r.start("w", "t", "--idle", "400ms")
	a := r.attach("A")
	a.user("ASK please")
	ask := a.mustWait("ask", func(e env) bool { return e.typ() == "control_request" })
	time.Sleep(1500 * time.Millisecond)
	if a.count(relayIs("sleeping")) != 0 || r.agentState("w", "t") != "running" {
		t.Fatal("slept with an ask pending")
	}
	if out, code := r.run(nil, "sleep", "--ws", "w", "--tab", "t"); code != 3 || !strings.Contains(out, "permission ask is pending") {
		t.Errorf("manual sleep with an ask: %d %s", code, out)
	}
	a.send(allowMsg(ask.Ev["request_id"].(string)))
	a.mustWait("result", resultText("allowed"))
	a.mustWait("sleeps once the ask is answered", relayIs("sleeping"))
}

func TestTurnInProgressPreventsSleep(t *testing.T) {
	r := newRig(t)
	r.start("w", "t", "--idle", "300ms")
	a := r.attach("A")
	a.user("SLOW one")
	// the answer takes 1.5 s, longer than the idle time: no sleep meanwhile
	a.mustWait("slow answer", resultText("slow done"))
	if a.count(relayIs("sleeping")) != 0 {
		t.Fatal("slept in the middle of a turn")
	}
	a.mustWait("sleeps after the turn", relayIs("sleeping"))
}

func TestClientsKeepReplayAcrossSleep(t *testing.T) {
	r := newRig(t)
	r.start("w", "t", "--idle", "0")
	a := r.attach("A")
	a.user("one")
	a.mustWait("answer", resultText("echo: one"))
	if out, code := r.run(nil, "sleep", "--ws", "w", "--tab", "t"); code != 0 || !strings.Contains(out, `"ok":true`) {
		t.Fatalf("sleep: %d %s", code, out)
	}
	a.mustWait("sleeping", relayIs("sleeping"))
	b := r.attach("B", "--from", "0")
	b.mustWait("live", relayIs("live"))
	for _, want := range []func(env) bool{resultText("echo: one"), relayIs("sleeping"), relayIs("user")} {
		if _, ok := b.wait(want, time.Second); !ok {
			t.Error("replay during sleep lacks an event")
		}
	}
	b.user("two")
	b.mustWait("answer on B", resultText("echo: two"))
	a.mustWait("answer on A", resultText("echo: two"))
}

func TestManualSleepAndAllIdle(t *testing.T) {
	r := newRig(t)
	r.start("w", "idle1", "--idle", "0")
	r.start("w", "idle2", "--idle", "0")
	r.start("x", "busy", "--idle", "0")
	busy := r.attachArgs([]string{"attach", "--ws", "x", "--tab", "busy", "--label", "B"})
	busy.user("ASK now")
	busy.mustWait("ask", func(e env) bool { return e.typ() == "control_request" })

	out, code := r.run(nil, "sleep", "--all-idle")
	if code != 0 {
		t.Fatalf("sleep --all-idle: %d %s", code, out)
	}
	var res struct {
		Results []struct {
			Ws, Tab string
			Ok      bool
			Error   string
		}
	}
	json.Unmarshal([]byte(out), &res)
	got := map[string]bool{}
	for _, x := range res.Results {
		got[x.Ws+"/"+x.Tab] = x.Ok
		if x.Tab == "busy" && !strings.Contains(x.Error, "ask is pending") {
			t.Errorf("busy agent refusal %q", x.Error)
		}
	}
	if len(got) != 3 || !got["w/idle1"] || !got["w/idle2"] || got["x/busy"] {
		t.Fatalf("results %v", got)
	}
	waitFor(t, "idle ones sleeping", 5*time.Second, func() bool {
		return r.agentState("w", "idle1") == "sleeping" && r.agentState("w", "idle2") == "sleeping"
	})
	if r.agentState("x", "busy") != "running" {
		t.Error("the busy agent was put to sleep")
	}
	if out, code := r.run(nil, "sleep", "--ws", "w", "--tab", "idle1"); code != 0 || !strings.Contains(out, "already") {
		t.Errorf("second sleep: %d %s", code, out)
	}
	if _, code := r.run(nil, "sleep", "--ws", "w", "--tab", "nope"); code != 1 {
		t.Errorf("sleep of a missing agent: %d", code)
	}
}

// A message right after a sleep request is delivered exactly once whichever
// side of the child's exit it lands on.
func TestMessageRacingSleepIsNeverLostOrDoubled(t *testing.T) {
	r := newRig(t)
	sid := r.start("w", "t", "--idle", "0")
	a := r.attach("A")
	const n = 6
	for i := 0; i < n; i++ {
		a.user(fmt.Sprintf("warm %d", i))
		a.mustWait("warm answer", resultText(fmt.Sprintf("echo: warm %d", i)))
		go r.run(nil, "sleep", "--ws", "w", "--tab", "t")
		time.Sleep(time.Duration(i*4) * time.Millisecond)
		a.user(fmt.Sprintf("racer %d", i))
		a.mustWait("racer answer", resultText(fmt.Sprintf("echo: racer %d", i)))
	}
	time.Sleep(300 * time.Millisecond)
	mem := r.memory(sid)
	for i := 0; i < n; i++ {
		if c := a.count(resultText(fmt.Sprintf("echo: racer %d", i))); c != 1 {
			t.Errorf("racer %d answered %d times", i, c)
		}
		if c := strings.Count(mem, fmt.Sprintf("racer %d\n", i)); c != 1 {
			t.Errorf("claude saw racer %d %d times", i, c)
		}
	}
}

func TestControlResponseDoesNotWake(t *testing.T) {
	r := newRig(t)
	r.start("w", "t", "--idle", "0")
	a := r.attach("A")
	a.user("hi")
	a.mustWait("answer", resultText("echo: hi"))
	r.run(nil, "sleep", "--ws", "w", "--tab", "t")
	a.mustWait("sleeping", relayIs("sleeping"))
	a.send(allowMsg("req-9"))
	a.mustWait("dropped", relayIs("dropped_answer"))
	time.Sleep(300 * time.Millisecond)
	if a.count(relayIs("waking")) != 0 || r.agentState("w", "t") != "sleeping" {
		t.Fatal("a control_response woke the agent")
	}
}

func TestSleepingRelayLeavesAndStartBringsItBack(t *testing.T) {
	r := newRig(t, "JEANSH_AGENT_SLEEP_LINGER=400ms")
	sid := r.start("w", "t", "--idle", "300ms")
	a := r.attach("A")
	a.user("remember kiwi")
	a.mustWait("answer", resultText("echo: remember kiwi"))
	a.mustWait("sleeping", relayIs("sleeping"))
	a.close()
	waitFor(t, "relay to leave after the long empty sleep", 6*time.Second, func() bool { return !r.alive("w", "t") })
	if st := r.agentState("w", "t"); st != "sleeping" {
		t.Errorf("state of a gone relay whose agent slept: %q", st)
	}
	if got := r.start("w", "t", "--idle", "0"); got != sid {
		t.Fatalf("start gave session %s, want %s from meta", got, sid)
	}
	b := r.attach("B")
	b.user("RECALL")
	res := b.mustWait("memory", resultText("memory:"))
	if !strings.Contains(res.Ev["result"].(string), "kiwi") {
		t.Errorf("memory lost: %v", res.Ev["result"])
	}
}

func TestStopWhileSleepingIsExited(t *testing.T) {
	r := newRig(t)
	r.start("w", "t", "--idle", "0")
	a := r.attach("A")
	a.user("hi")
	a.mustWait("answer", resultText("echo: hi"))
	r.run(nil, "sleep", "--ws", "w", "--tab", "t")
	a.mustWait("sleeping", relayIs("sleeping"))
	if out, code := r.run(nil, "stop", "--ws", "w", "--tab", "t"); code != 0 {
		t.Fatalf("stop: %d %s", code, out)
	}
	if st := r.agentState("w", "t"); st != "exited" {
		t.Errorf("state after stop: %q", st)
	}
}

func TestBadIdleRejected(t *testing.T) {
	r := newRig(t)
	cwd := filepath.Join(r.home, "proj")
	os.MkdirAll(cwd, 0o755)
	if out, code := r.run(nil, "start", "--ws", "w", "--tab", "t", "--cwd", cwd, "--idle", "soon"); code != 2 {
		t.Errorf("bad idle accepted: %d %s", code, out)
	}
}

func TestIdleFromEnvironment(t *testing.T) {
	r := newRig(t, "JEANSH_AGENT_IDLE=400ms")
	r.start("w", "t")
	m, _ := readMetaFor(r, "w", "t")
	if m.Idle != "400ms" {
		t.Errorf("meta idle %q", m.Idle)
	}
	a := r.attach("A")
	a.user("x")
	a.mustWait("sleeps by the env default", relayIs("sleeping"))
}

// ---- import ------------------------------------------------------------------

const (
	sStopped = "11111111-1111-4111-8111-111111111111"
	sDone    = "22222222-2222-4222-8222-222222222222"
	sIdle    = "33333333-3333-4333-8333-333333333333"
	sBlocked = "44444444-4444-4444-8444-444444444444"
	sWorking = "55555555-5555-4555-8555-555555555555"
	sTerm    = "66666666-6666-4666-8666-666666666666"
)

func (r *rig) agentsFile() string { return filepath.Join(r.home, "agents.json") }

func (r *rig) setupImport() (dirA, dirB string) {
	dirA, dirB = filepath.Join(r.home, "projA"), filepath.Join(r.home, "projB")
	os.MkdirAll(dirA, 0o755)
	os.MkdirAll(dirB, 0o755)
	rows := []map[string]any{
		{"id": "i1", "sessionId": sStopped, "cwd": dirA, "kind": "background", "startedAt": 1000, "name": "old stopped", "state": "stopped"},
		{"id": "i2", "sessionId": sDone, "cwd": dirA, "kind": "background", "startedAt": 2000, "name": "finished", "state": "done"},
		{"id": "i3", "sessionId": sIdle, "cwd": dirB, "kind": "background", "startedAt": 3000, "name": "waiting at prompt", "state": "done", "status": "idle"},
		{"id": "i4", "sessionId": sBlocked, "cwd": dirB, "kind": "background", "startedAt": 4000, "name": "asks", "state": "blocked"},
		{"id": "i5", "sessionId": sWorking, "cwd": dirB, "kind": "background", "startedAt": 5000, "name": "busy", "state": "working", "status": "busy"},
		{"sessionId": sTerm, "cwd": dirB, "kind": "interactive", "startedAt": 6000, "name": "in a terminal", "status": "idle", "state": "done"},
	}
	b, _ := json.Marshal(rows)
	os.WriteFile(r.agentsFile(), b, 0o600)
	r.env = append(r.env, "FAKE_CLAUDE_AGENTS="+r.agentsFile())
	return
}

func (r *rig) stops() string {
	b, _ := os.ReadFile(filepath.Join(r.state, "stops.log"))
	return strings.TrimSpace(string(b))
}

func TestImportListGroupsAndMarksLive(t *testing.T) {
	r := newRig(t)
	dirA, dirB := r.setupImport()
	out, code := r.run(nil, "import", "list")
	if code != 0 {
		t.Fatalf("import list: %d %s", code, out)
	}
	var l struct {
		Groups []struct {
			Cwd      string
			Sessions []struct {
				ID, SessionID, State, Status string
				Live, Busy                   bool
			}
		}
	}
	if err := json.Unmarshal([]byte(out), &l); err != nil || len(l.Groups) != 2 {
		t.Fatalf("groups: %s", out)
	}
	if l.Groups[0].Cwd != dirA || l.Groups[1].Cwd != dirB {
		t.Errorf("group order %s %s", l.Groups[0].Cwd, l.Groups[1].Cwd)
	}
	live := map[string]bool{}
	busy := map[string]bool{}
	for _, g := range l.Groups {
		for _, s := range g.Sessions {
			live[s.SessionID], busy[s.SessionID] = s.Live, s.Busy
		}
	}
	want := map[string]bool{sStopped: false, sDone: false, sIdle: true, sBlocked: true, sWorking: true, sTerm: true}
	for k, v := range want {
		if live[k] != v {
			t.Errorf("live[%s]=%v, want %v", k[:2], live[k], v)
		}
	}
	if !busy[sWorking] || busy[sIdle] || busy[sBlocked] {
		t.Errorf("busy flags %v", busy)
	}
	if l.Groups[0].Sessions[0].SessionID != sDone {
		t.Errorf("not newest first: %+v", l.Groups[0].Sessions)
	}
	out, _ = r.run(nil, "import", "list", "--cwd", dirA)
	if strings.Contains(out, dirB) {
		t.Errorf("--cwd did not narrow: %s", out)
	}
}

func TestImportAdoptFinishedResumesInItsCwd(t *testing.T) {
	r := newRig(t)
	dirA, _ := r.setupImport()
	for _, s := range []string{sStopped, sDone} {
		tab := "t" + s[:1]
		out, code := r.run(nil, "import", "adopt", "--session", s, "--ws", "w", "--tab", tab, "--name", "Imported")
		if code != 0 || !strings.Contains(out, s) {
			t.Fatalf("adopt %s: %d %s", s[:1], code, out)
		}
		m, _ := readMetaFor(r, "w", tab)
		if m.SessionID != s || m.Cwd != dirA || m.Name != "Imported" {
			t.Errorf("meta %+v", m)
		}
	}
	if r.stops() != "" {
		t.Errorf("something was stopped: %s", r.stops())
	}
	a := r.attachArgs([]string{"attach", "--ws", "w", "--tab", "t2", "--label", "A"})
	a.mustWait("resumed start", func(e env) bool { return e.typ() == "relay:started" && e.Ev["resumed"] == true })
}

func TestImportAdoptRefusesLiveSessionsWithoutFlags(t *testing.T) {
	r := newRig(t)
	r.setupImport()
	cases := []struct {
		session, wantState, needs string
		lostAsk                   bool
	}{
		{sIdle, "done", `["--stop"]`, false},
		{sBlocked, "blocked", `["--stop"]`, true},
		{sWorking, "working", `["--stop","--force"]`, false},
	}
	for _, c := range cases {
		tab := "x" + c.session[:1]
		out, code := r.run(nil, "import", "adopt", "--session", c.session, "--ws", "w", "--tab", tab)
		if code != 4 {
			t.Errorf("%s: exit %d, want 4: %s", c.wantState, code, out)
		}
		var j map[string]any
		json.Unmarshal([]byte(out), &j)
		needs, _ := json.Marshal(j["needs"])
		if j["state"] != c.wantState || string(needs) != c.needs || j["pending_ask_lost"] != c.lostAsk || j["live"] != true {
			t.Errorf("%s refusal: %s", c.wantState, out)
		}
		if r.alive("w", tab) {
			t.Errorf("%s: an agent was started", c.wantState)
		}
	}
	if r.stops() != "" {
		t.Errorf("a refused adopt stopped something: %s", r.stops())
	}
	out, code := r.run(nil, "import", "adopt", "--session", sWorking, "--ws", "w", "--tab", "xw", "--stop")
	if code != 4 || r.stops() != "" {
		t.Errorf("--stop alone on a working session: %d %s stops=%q", code, out, r.stops())
	}
	out, code = r.run(nil, "import", "adopt", "--session", sTerm, "--ws", "w", "--tab", "xt", "--stop", "--force")
	if code != 4 || !strings.Contains(out, "terminal") || r.stops() != "" {
		t.Errorf("terminal session: %d %s stops=%q", code, out, r.stops())
	}
}

func TestImportAdoptStopsThenResumes(t *testing.T) {
	r := newRig(t)
	_, dirB := r.setupImport()
	out, code := r.run(nil, "import", "adopt", "--session", sBlocked, "--ws", "w", "--tab", "tb", "--stop")
	if code != 0 || !strings.Contains(out, sBlocked) {
		t.Fatalf("adopt blocked with --stop: %d %s", code, out)
	}
	if r.stops() != "i4" {
		t.Errorf("stops %q, want i4 only", r.stops())
	}
	if m, _ := readMetaFor(r, "w", "tb"); m.Cwd != dirB || m.SessionID != sBlocked {
		t.Errorf("meta %+v", m)
	}
	if !r.alive("w", "tb") {
		t.Error("not resumed")
	}
	out, code = r.run(nil, "import", "adopt", "--session", sWorking, "--ws", "w", "--tab", "tw", "--stop", "--force")
	if code != 0 || !strings.Contains(r.stops(), "i5") {
		t.Fatalf("adopt working with --stop --force: %d %s stops=%q", code, out, r.stops())
	}
	if strings.Contains(r.stops(), "i3") {
		t.Error("an unrelated session was stopped")
	}
	if _, code := r.run(nil, "import", "adopt", "--session", "99999999-9999-4999-8999-999999999999", "--ws", "w", "--tab", "zz"); code != 2 {
		t.Errorf("unknown session: %d", code)
	}
}
