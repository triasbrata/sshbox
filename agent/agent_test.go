package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

var (
	agentBin string
	fakeDir  string // folder holding the fake `claude`
)

func TestMain(m *testing.M) {
	tmp, err := os.MkdirTemp("", "jeansh-agent-test")
	if err != nil {
		panic(err)
	}
	agentBin = filepath.Join(tmp, "jeansh-agent")
	fakeDir = filepath.Join(tmp, "fakebin")
	os.MkdirAll(fakeDir, 0o755)
	builds := [][]string{{"build", "-o", filepath.Join(fakeDir, "claude"), "./internal/fakeclaude"}}
	if bin := os.Getenv("JEANSH_AGENT_BIN"); bin != "" { // test an already built binary (CI)
		agentBin = bin
	} else {
		builds = append(builds, []string{"build", "-o", agentBin, "."})
	}
	for _, b := range builds {
		if out, err := exec.Command("go", b...).CombinedOutput(); err != nil {
			fmt.Println(string(out))
			os.Exit(1)
		}
	}
	code := m.Run()
	os.RemoveAll(tmp)
	os.Exit(code)
}

// rig is one throwaway HOME with a fake claude on PATH.
type rig struct {
	t     *testing.T
	home  string
	state string // FAKE_CLAUDE_STATE
	env   []string
}

func newRig(t *testing.T, extra ...string) *rig {
	t.Helper()
	h, err := os.MkdirTemp("", "ja")
	if err != nil {
		t.Fatal(err)
	}
	r := &rig{t: t, home: h, state: filepath.Join(h, "fakestate")}
	os.MkdirAll(r.state, 0o700)
	r.env = append([]string{
		"HOME=" + h,
		"PATH=" + fakeDir + ":/usr/bin:/bin",
		"SHELL=/nonexistent",
		"FAKE_CLAUDE_STATE=" + r.state,
		"JEANSH_AGENT_LINGER=300ms",
	}, extra...)
	t.Cleanup(func() {
		var l struct {
			Agents []struct{ Ws, Tab string }
		}
		out, _ := r.run(nil, "list")
		json.Unmarshal([]byte(out), &l)
		for _, a := range l.Agents {
			r.run(nil, "stop", "--ws", a.Ws, "--tab", a.Tab)
		}
		os.RemoveAll(h)
	})
	return r
}

func (r *rig) cmd(args ...string) *exec.Cmd {
	c := exec.Command(agentBin, args...)
	c.Env = r.env
	return c
}

func (r *rig) run(stdin []byte, args ...string) (string, int) {
	c := r.cmd(args...)
	if stdin != nil {
		c.Stdin = bytes.NewReader(stdin)
	}
	var out bytes.Buffer
	c.Stdout = &out
	err := c.Run()
	code := 0
	if ee, ok := err.(*exec.ExitError); ok {
		code = ee.ExitCode()
	} else if err != nil {
		r.t.Fatal(err)
	}
	return strings.TrimSpace(out.String()), code
}

func (r *rig) start(ws, tab string, more ...string) (sid string) {
	r.t.Helper()
	cwd := filepath.Join(r.home, "proj")
	os.MkdirAll(cwd, 0o755)
	args := append([]string{"start", "--ws", ws, "--tab", tab, "--cwd", cwd}, more...)
	out, code := r.run(nil, args...)
	if code != 0 {
		r.t.Fatalf("start failed (%d): %s", code, out)
	}
	var j struct{ Session_id, Agent string }
	if err := json.Unmarshal([]byte(out), &j); err != nil || j.Session_id == "" || j.Agent != ws+"/"+tab {
		r.t.Fatalf("bad start output %q", out)
	}
	return j.Session_id
}

type env struct {
	Seq uint64
	Ev  map[string]any
}

var headRe = regexp.MustCompile(`^\{"seq":(\d+),"ev":\{"type":"([a-z_]+)"`)

// bigHead builds an env from the start of an oversized line.
func bigHead(line []byte) env {
	n := len(line)
	if n > 200 {
		n = 200
	}
	m := headRe.FindSubmatch(line[:n])
	if m == nil {
		return env{}
	}
	seq, _ := strconv.ParseUint(string(m[1]), 10, 64)
	return env{Seq: seq, Ev: map[string]any{"type": string(m[2])}}
}

func (e env) typ() string {
	if s, ok := e.Ev["type"].(string); ok {
		return s
	}
	if s, ok := e.Ev["relay"].(string); ok {
		return "relay:" + s
	}
	return ""
}

type attached struct {
	t    *testing.T
	cmd  *exec.Cmd
	in   io.WriteCloser
	mu   sync.Mutex
	seen []env
	done chan struct{}
}

func (r *rig) attach(label string, more ...string) *attached {
	r.t.Helper()
	args := append([]string{"attach", "--ws", "w", "--tab", "t", "--label", label}, more...)
	return r.attachArgs(args)
}

func (r *rig) attachArgs(args []string) *attached {
	c := r.cmd(args...)
	in, _ := c.StdinPipe()
	out, _ := c.StdoutPipe()
	if err := c.Start(); err != nil {
		r.t.Fatal(err)
	}
	a := &attached{t: r.t, cmd: c, in: in, done: make(chan struct{})}
	go func() {
		br := bufio.NewReaderSize(out, 1<<20)
		for {
			line, err := br.ReadBytes('\n')
			if len(line) > 0 {
				var e env
				if len(line) > 64<<10 {
					// Huge payload lines: reading just the head keeps this
					// helper from becoming the bottleneck (the race detector
					// makes a full parse of 30 MB very slow).
					e = bigHead(line)
				} else if json.Unmarshal(line, &e) != nil {
					e = env{}
				}
				if e.Ev != nil {
					a.mu.Lock()
					a.seen = append(a.seen, e)
					a.mu.Unlock()
				}
			}
			if err != nil {
				close(a.done)
				return
			}
		}
	}()
	r.t.Cleanup(a.close)
	return a
}

func (a *attached) close() {
	a.in.Close()
	select {
	case <-a.done:
	case <-time.After(2 * time.Second):
		a.cmd.Process.Kill()
	}
	a.cmd.Wait()
}

func (a *attached) send(v any) {
	b, _ := json.Marshal(v)
	a.sendRaw(string(b))
}

func (a *attached) sendRaw(s string) {
	if _, err := io.WriteString(a.in, s+"\n"); err != nil {
		a.t.Fatalf("send: %v", err)
	}
}

func (a *attached) user(text string) {
	a.send(map[string]any{"type": "user", "message": map[string]any{"role": "user", "content": text}})
}

func (a *attached) snapshot() []env {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]env(nil), a.seen...)
}

// wait returns the first envelope after index from matching pred.
func (a *attached) wait(pred func(env) bool, timeout time.Duration) (env, bool) {
	end := time.Now().Add(timeout)
	for time.Now().Before(end) {
		for _, e := range a.snapshot() {
			if pred(e) {
				return e, true
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	return env{}, false
}

func (a *attached) mustWait(what string, pred func(env) bool) env {
	a.t.Helper()
	e, ok := a.wait(pred, 30*time.Second)
	if !ok {
		a.t.Fatalf("timed out waiting for %s; saw %d events: %v", what, len(a.snapshot()), types(a.snapshot()))
	}
	return e
}

func types(es []env) []string {
	var o []string
	if len(es) > 12 {
		es = es[len(es)-12:]
	}
	for _, e := range es {
		o = append(o, e.typ())
	}
	return o
}

func isType(t string) func(env) bool { return func(e env) bool { return e.typ() == t } }
func resultText(want string) func(env) bool {
	return func(e env) bool {
		s, _ := e.Ev["result"].(string)
		return e.typ() == "result" && strings.Contains(s, want)
	}
}
func answered(rid string) func(env) bool {
	return func(e env) bool { return e.typ() == "relay:answered" && e.Ev["request_id"] == rid }
}

func allowMsg(rid string) map[string]any {
	return map[string]any{"type": "control_response", "response": map[string]any{
		"subtype": "success", "request_id": rid, "response": map[string]any{"behavior": "allow"}}}
}
func denyMsg(rid string) map[string]any {
	return map[string]any{"type": "control_response", "response": map[string]any{
		"subtype": "success", "request_id": rid, "response": map[string]any{"behavior": "deny"}}}
}

func (r *rig) responseCount() int {
	b, _ := os.ReadFile(filepath.Join(r.state, "responses.log"))
	return len(bytes.Split(bytes.TrimSpace(b), []byte("\n"))) - btoi(len(bytes.TrimSpace(b)) == 0)
}

func btoi(b bool) int {
	if b {
		return 1
	}
	return 0
}

func (r *rig) alive(ws, tab string) bool {
	out, _ := r.run(nil, "list")
	var l struct {
		Agents []struct {
			Ws, Tab string
			Alive   bool
		}
	}
	json.Unmarshal([]byte(out), &l)
	for _, a := range l.Agents {
		if a.Ws == ws && a.Tab == tab {
			return a.Alive
		}
	}
	return false
}

func waitFor(t *testing.T, what string, d time.Duration, f func() bool) {
	t.Helper()
	end := time.Now().Add(d)
	for time.Now().Before(end) {
		if f() {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

// ---- tests -----------------------------------------------------------------

// The version the app compares with comes from the release: build_agent.sh
// stamps it with -X, and a build with no stamp says "dev".
func TestVersionStamp(t *testing.T) {
	root, _ := filepath.Abs("..")
	build := func(ldflags string) string {
		bin := filepath.Join(t.TempDir(), "ja")
		args := []string{"build", "-o", bin}
		if ldflags != "" {
			args = append(args, "-ldflags", ldflags)
		}
		c := exec.Command("go", append(args, ".")...)
		c.Env = append(os.Environ(), "CGO_ENABLED=0")
		if out, err := c.CombinedOutput(); err != nil {
			t.Fatalf("build: %v\n%s", err, out)
		}
		out, err := exec.Command(bin, "version").Output()
		if err != nil {
			t.Fatal(err)
		}
		var v struct{ Version string }
		json.Unmarshal(out, &v)
		return v.Version
	}
	if got := build("-X main.Version=1.2.3"); got != "1.2.3" {
		t.Errorf("stamped build says %q", got)
	}
	if got := build(""); got != "dev" {
		t.Errorf("unstamped build says %q", got)
	}
	// the script the release runs passes the stamp through
	sh, _ := os.ReadFile(filepath.Join(root, "tools", "build_agent.sh"))
	if !strings.Contains(string(sh), "-X main.Version=$JEANSH_AGENT_VERSION") {
		t.Error("tools/build_agent.sh no longer stamps the version")
	}
}

func TestVersion(t *testing.T) {
	r := newRig(t)
	out, code := r.run(nil, "version")
	var v struct {
		Version  string
		Protocol int
	}
	if code != 0 || json.Unmarshal([]byte(out), &v) != nil || v.Version == "" || v.Protocol != Protocol {
		t.Fatalf("version: %d %q", code, out)
	}
}

func TestStartAttachBasicsAndPermissions(t *testing.T) {
	r := newRig(t, "FAKE_CLAUDE_ARGS="+filepath.Join(os.TempDir(), "ja-args-"+strconv.Itoa(os.Getpid())))
	defer os.Remove(filepath.Join(os.TempDir(), "ja-args-"+strconv.Itoa(os.Getpid())))
	sid := r.start("w", "t", "--name", "My Agent", "--model", "haiku", "--permission-mode", "default")
	if len(sid) != 36 || sid[14] != '4' {
		t.Fatalf("session id is not a uuid v4: %s", sid)
	}
	// the same start again is a no-op that prints the same
	if sid2 := r.start("w", "t"); sid2 != sid {
		t.Fatalf("second start gave %s, want %s", sid2, sid)
	}
	dir := filepath.Join(r.home, ".local/state/jeansh/agents/w/t")
	for p, want := range map[string]os.FileMode{dir: 0o700, filepath.Join(dir, "sock"): 0o600,
		filepath.Join(dir, "meta.json"): 0o600, filepath.Join(dir, "log"): 0o600,
		filepath.Join(dir, "pid"): 0o600, filepath.Dir(dir): 0o700,
		filepath.Join(r.home, ".local/state/jeansh/agents"): 0o700} {
		st, err := os.Stat(p)
		if err != nil {
			t.Fatalf("%s: %v", p, err)
		}
		if st.Mode().Perm() != want {
			t.Errorf("%s mode %o, want %o", p, st.Mode().Perm(), want)
		}
	}
	args, _ := os.ReadFile(os.Getenv("FAKE_CLAUDE_ARGS"))
	_ = args
	a := r.attach("A")
	a.mustWait("attached banner", isType("relay:attached"))
	a.mustWait("live marker", isType("relay:live"))
	a.user("hello")
	a.mustWait("echo result", resultText("echo: hello"))
	init := a.mustWait("init", func(e env) bool { return e.typ() == "system" })
	if init.Ev["session_id"] != sid {
		t.Errorf("init session %v, want %s", init.Ev["session_id"], sid)
	}
	// the sender's message is visible to every device
	u := a.mustWait("user relay", isType("relay:user"))
	if u.Ev["by"] != "A" {
		t.Errorf("user relay by %v", u.Ev["by"])
	}
	// meta
	m, err := readMetaFor(r, "w", "t")
	if err != nil || m.SessionID != sid || m.Name != "My Agent" || m.ClaudeVersion != "9.9.9 (fake)" || m.Pid == 0 {
		t.Fatalf("meta %+v %v", m, err)
	}
	if !r.alive("w", "t") {
		t.Error("list says not alive")
	}
	// invalid input is rejected, not forwarded
	a.sendRaw("this is not json")
	a.sendRaw(`{"a":1}{"b":2}`)
	rej := a.mustWait("rejected", isType("relay:rejected"))
	_ = rej
	a.user("still fine")
	a.mustWait("still alive", resultText("echo: still fine"))
}

func readMetaFor(r *rig, ws, tab string) (*meta, error) {
	return readMeta(filepath.Join(r.home, ".local/state/jeansh/agents", ws, tab))
}

func TestClaudeArgsAndCwd(t *testing.T) {
	argsFile := filepath.Join(os.TempDir(), "ja-args2-"+strconv.Itoa(os.Getpid()))
	defer os.Remove(argsFile)
	r := newRig(t, "FAKE_CLAUDE_ARGS="+argsFile)
	sid := r.start("w", "t", "--name", "My Agent", "--model", "haiku", "--permission-mode", "plan")
	waitFor(t, "args file", 5*time.Second, func() bool { _, err := os.Stat(argsFile); return err == nil })
	b, _ := os.ReadFile(argsFile)
	got := string(b)
	for _, want := range []string{"-p", "stream-json", "--verbose", "--permission-prompt-tool\nstdio",
		"--session-id\n" + sid, "--name\nMy Agent", "--model\nhaiku", "--permission-mode\nplan"} {
		if !strings.Contains(got, want) {
			t.Errorf("claude args lack %q:\n%s", want, got)
		}
	}
	if !strings.Contains(got, "cwd=") || !strings.HasSuffix(strings.TrimSpace(got), "proj") {
		t.Errorf("claude did not run in --cwd:\n%s", got)
	}
}

func TestPendingPermissionSurvivesDisconnect(t *testing.T) {
	r := newRig(t)
	r.start("w", "t")
	a := r.attach("A")
	a.user("please ASK")
	ask := a.mustWait("ask", func(e env) bool { return e.typ() == "control_request" })
	rid, _ := ask.Ev["request_id"].(string)
	a.close() // the device goes away with the ask pending

	if !r.alive("w", "t") {
		t.Fatal("agent died with its client")
	}
	b := r.attach("B", "--from", "0")
	got := b.mustWait("replayed ask", func(e env) bool { return e.typ() == "control_request" && e.Ev["request_id"] == rid })
	b.mustWait("replay end", isType("relay:live"))
	for _, e := range b.snapshot() {
		if e.typ() == "relay:answered" {
			t.Fatal("ask looks answered in the replay")
		}
	}
	_ = got
	b.send(allowMsg(rid))
	b.mustWait("allowed result", resultText("allowed"))
	b.mustWait("answered", answered(rid))
}

func TestFirstAnswerWinsLateOneDropped(t *testing.T) {
	r := newRig(t)
	r.start("w", "t")
	a, b := r.attach("A"), r.attach("B")
	a.mustWait("live", isType("relay:live"))
	b.mustWait("live", isType("relay:live"))
	a.user("please ASK")
	ea := a.mustWait("ask on A", func(e env) bool { return e.typ() == "control_request" })
	eb := b.mustWait("ask on B", func(e env) bool { return e.typ() == "control_request" })
	rid := ea.Ev["request_id"].(string)
	if eb.Ev["request_id"] != rid {
		t.Fatal("devices saw different request ids")
	}
	a.send(denyMsg(rid))
	b.mustWait("answered by A", func(e env) bool {
		return e.typ() == "relay:answered" && e.Ev["request_id"] == rid && e.Ev["by"] == "A"
	})
	b.send(allowMsg(rid)) // late
	b.mustWait("late answer dropped", isType("relay:dropped_answer"))
	a.mustWait("result", resultText("denied"))
	b.mustWait("result", resultText("denied"))
	time.Sleep(200 * time.Millisecond)
	if n := r.responseCount(); n != 1 {
		t.Errorf("claude received %d control_responses, want 1", n)
	}
	n := 0
	for _, e := range a.snapshot() {
		if e.typ() == "relay:answered" {
			n++
		}
	}
	if n != 1 {
		t.Errorf("A saw %d answered events, want 1", n)
	}
}

func TestCancelEmitsAnswered(t *testing.T) {
	r := newRig(t)
	r.start("w", "t")
	a := r.attach("A")
	a.user("CANCEL this")
	ask := a.mustWait("ask", func(e env) bool { return e.typ() == "control_request" })
	rid := ask.Ev["request_id"].(string)
	e := a.mustWait("answered by cancel", answered(rid))
	if e.Ev["cancelled"] != true {
		t.Errorf("answered event %v lacks cancelled", e.Ev)
	}
	a.send(allowMsg(rid))
	a.mustWait("late answer after cancel dropped", isType("relay:dropped_answer"))
	if r.responseCount() != 0 {
		t.Error("claude got an answer to a cancelled request")
	}
}

func TestSlowClientDoesNotStallOthers(t *testing.T) {
	r := newRig(t)
	r.start("w", "t")
	good := r.attach("good")
	good.mustWait("live", isType("relay:live"))

	// A client that never reads: its stdout pipe is never drained.
	slow := r.cmd("attach", "--ws", "w", "--tab", "t", "--label", "slow")
	sin, _ := slow.StdinPipe()
	_, _ = slow.StdoutPipe()
	if err := slow.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { sin.Close(); slow.Process.Kill(); slow.Wait() })
	time.Sleep(300 * time.Millisecond)

	start := time.Now()
	for i := 0; i < 3; i++ { // ~30 MB of output, more than a client queue holds
		good.user(fmt.Sprintf("BIG %d", i))
	}
	defer func() {
		if t.Failed() {
			t.Logf("good client saw %d events: %v", len(good.snapshot()), types(good.snapshot()))
		}
	}()
	waitFor(t, "three big results on the good client", 60*time.Second, func() bool {
		n := 0
		for _, e := range good.snapshot() {
			if e.typ() == "relay:dropped" {
				t.Fatalf("the reading client was dropped: %v", e.Ev)
			}
			if resultText("big done")(e) {
				n++
			}
		}
		return n == 3
	})
	t.Logf("good client got 30 MB in %v while another did not read", time.Since(start))
	good.user("MANY")
	good.mustWait("many lines through", resultText("many done"))
	// the agent still serves new clients and claude still answers
	good.user("after the flood")
	good.mustWait("answer after flood", resultText("echo: after the flood"))
}

func TestKillEverythingThenResume(t *testing.T) {
	r := newRig(t)
	sid := r.start("w", "t")
	a := r.attach("A")
	a.user("remember pineapple")
	a.mustWait("first answer", resultText("echo: remember pineapple"))
	last := a.snapshot()
	lastSeq := last[len(last)-1].Seq
	a.close()

	// kill the daemon the hard way; claude then sees EOF on its stdin
	pidb, _ := os.ReadFile(filepath.Join(r.home, ".local/state/jeansh/agents/w/t/pid"))
	f := strings.Fields(string(pidb))
	dpid, _ := strconv.Atoi(f[0])
	cpid, _ := strconv.Atoi(f[1])
	syscall.Kill(dpid, syscall.SIGKILL)
	waitFor(t, "agent to read as dead", 5*time.Second, func() bool { return !r.alive("w", "t") })
	waitFor(t, "claude to exit on EOF", 5*time.Second, func() bool { return syscall.Kill(cpid, 0) != nil })

	sid2 := r.start("w", "t", "--resume", sid)
	if sid2 != sid {
		t.Fatalf("resume gave session %s, want %s", sid2, sid)
	}
	b := r.attach("B", "--from", strconv.FormatUint(lastSeq, 10))
	b.mustWait("restart marker", func(e env) bool { return e.typ() == "relay:started" && e.Ev["resumed"] == true })
	b.user("RECALL")
	res := b.mustWait("memory", resultText("memory:"))
	if !strings.Contains(res.Ev["result"].(string), "pineapple") {
		t.Errorf("memory lost: %v", res.Ev["result"])
	}
	if res.Ev["session_id"] != sid {
		t.Errorf("session id changed to %v", res.Ev["session_id"])
	}
	// seq kept counting across the restart, no number reused
	seen := map[uint64]bool{}
	for _, e := range b.snapshot() {
		if e.Seq > 0 {
			if seen[e.Seq] {
				t.Errorf("seq %d twice", e.Seq)
			}
			seen[e.Seq] = true
			if e.Seq < lastSeq {
				t.Errorf("replay from %d gave older seq %d", lastSeq, e.Seq)
			}
		}
	}
}

func TestGracefulStopThenResume(t *testing.T) {
	r := newRig(t)
	sid := r.start("w", "t")
	a := r.attach("A")
	a.user("remember mango")
	a.mustWait("answer", resultText("echo: remember mango"))
	out, code := r.run(nil, "stop", "--ws", "w", "--tab", "t")
	if code != 0 || !strings.Contains(out, `"was_alive":true`) {
		t.Fatalf("stop: %d %s", code, out)
	}
	a.mustWait("stopping event", isType("relay:stopping"))
	a.mustWait("exit event", isType("relay:exited"))
	if r.alive("w", "t") {
		t.Fatal("still alive after stop")
	}
	if out, _ := r.run(nil, "stop", "--ws", "w", "--tab", "t"); !strings.Contains(out, `"was_alive":false`) {
		t.Errorf("second stop: %s", out)
	}
	r.start("w", "t", "--resume", sid)
	b := r.attach("B")
	b.user("RECALL")
	res := b.mustWait("memory", resultText("memory:"))
	if !strings.Contains(res.Ev["result"].(string), "mango") {
		t.Errorf("memory lost: %v", res.Ev["result"])
	}
}

func TestClaudeExitRecordedRelayLingersThenStops(t *testing.T) {
	r := newRig(t)
	sid := r.start("w", "t")
	a := r.attach("A")
	a.user("EXIT3")
	ex := a.mustWait("exit event", isType("relay:exited"))
	if ex.Ev["code"] != float64(3) {
		t.Errorf("exit event %v", ex.Ev)
	}
	// with a client attached the relay keeps serving (and replaying)
	time.Sleep(700 * time.Millisecond)
	if !r.alive("w", "t") {
		t.Fatal("relay left while a client was attached")
	}
	m, _ := readMetaFor(r, "w", "t")
	if !m.Exited || m.ExitCode == nil || *m.ExitCode != 3 {
		t.Errorf("meta after exit: %+v", m)
	}
	// a start now wakes it: same session, resumed
	if r.start("w", "t", "--resume", sid) != sid {
		t.Fatal("wake changed the session")
	}
	b := r.attach("B")
	b.user("RECALL")
	b.mustWait("answer after wake", resultText("memory:"))
	b.user("EXIT3")
	b.mustWait("exit again", func(e env) bool { return e.typ() == "relay:exited" && e.Seq > ex.Seq })
	a.close()
	b.close()
	waitFor(t, "relay to leave after the grace", 5*time.Second, func() bool { return !r.alive("w", "t") })
	if _, err := os.Stat(filepath.Join(r.home, ".local/state/jeansh/agents/w/t/sock")); err == nil {
		t.Error("socket left behind")
	}
}

func TestSessionMismatchUpdatesMeta(t *testing.T) {
	r := newRig(t, "FAKE_CLAUDE_INIT_SID=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
	sid := r.start("w", "t")
	a := r.attach("A")
	a.user("hi")
	e := a.mustWait("session_changed", isType("relay:session_changed"))
	if e.Ev["expected"] != sid || e.Ev["actual"] != "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee" {
		t.Errorf("event %v", e.Ev)
	}
	m, _ := readMetaFor(r, "w", "t")
	if m.SessionID != "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee" {
		t.Errorf("meta session %s", m.SessionID)
	}
	out, _ := r.run(nil, "list")
	if !strings.Contains(out, "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee") {
		t.Errorf("list: %s", out)
	}
}

func TestLogRotationWindowAndGap(t *testing.T) {
	r := newRig(t, "JEANSH_AGENT_LOG_MAX=1000000")
	r.start("w", "t")
	a := r.attach("A")
	a.user("BIG once")
	a.mustWait("big result", resultText("big done"))
	a.user("marker one")
	a.mustWait("marker", resultText("echo: marker one"))
	dir := filepath.Join(r.home, ".local/state/jeansh/agents/w/t")
	var total int64
	for _, n := range []string{"log", "log.1"} {
		if st, err := os.Stat(filepath.Join(dir, n)); err == nil {
			total += st.Size()
			if st.Size() > 1_000_000+300_000 {
				t.Errorf("%s is %d bytes, over the segment limit", n, st.Size())
			}
		}
	}
	if total > 2_600_000 {
		t.Errorf("log window is %d bytes for 10 MB of output", total)
	}
	// a client asking for everything is told where history now starts
	b := r.attach("B", "--from", "1")
	gap := b.mustWait("gap", isType("relay:gap"))
	first := uint64(gap.Ev["first_seq"].(float64))
	if first <= 1 {
		t.Fatalf("gap %v", gap.Ev)
	}
	b.mustWait("live", isType("relay:live"))
	var prev uint64
	for _, e := range b.snapshot() {
		if e.Seq == 0 {
			continue
		}
		if e.Seq < first {
			t.Errorf("replayed seq %d before first %d", e.Seq, first)
		}
		if prev != 0 && e.Seq != prev+1 {
			t.Errorf("hole in replay: %d after %d", e.Seq, prev)
		}
		prev = e.Seq
	}
	// a client that is within the window gets no gap
	snap := b.snapshot()
	near := snap[len(snap)-2].Seq
	c := r.attach("C", "--from", strconv.FormatUint(near, 10))
	c.mustWait("live", isType("relay:live"))
	for _, e := range c.snapshot() {
		if e.typ() == "relay:gap" {
			t.Error("gap reported inside the window")
		}
	}
	// the numbering survives a restart of the relay
	last := b.snapshot()
	lastSeq := last[len(last)-1].Seq
	a.close()
	b.close()
	c.close()
	r.run(nil, "stop", "--ws", "w", "--tab", "t")
	sid, _ := readMetaFor(r, "w", "t")
	r.start("w", "t", "--resume", sid.SessionID)
	d := r.attach("D", "--from", strconv.FormatUint(lastSeq, 10))
	st := d.mustWait("restart marker", isType("relay:started"))
	if st.Seq <= lastSeq {
		t.Errorf("seq restarted: %d <= %d", st.Seq, lastSeq)
	}
}

func TestAttachToMissingAgentFails(t *testing.T) {
	r := newRig(t)
	out, code := r.run(nil, "attach", "--ws", "w", "--tab", "nope")
	if code == 0 || !strings.Contains(out, "error") {
		t.Errorf("attach to nothing: %d %s", code, out)
	}
	out, code = r.run(nil, "start", "--ws", "../x", "--tab", "t", "--cwd", "/tmp")
	if code != 2 {
		t.Errorf("bad ws accepted: %d %s", code, out)
	}
	out, code = r.run(nil, "start", "--ws", "w", "--tab", "t", "--cwd", "/definitely/not/here")
	if code != 2 {
		t.Errorf("bad cwd accepted: %d %s", code, out)
	}
	out, code = r.run(nil, "start", "--ws", "w", "--tab", "t", "--cwd", "/tmp", "--resume", "not-a-uuid")
	if code != 2 {
		t.Errorf("bad resume accepted: %d %s", code, out)
	}
}

func TestClaudeNotInstalled(t *testing.T) {
	for _, p := range []string{"/usr/local/bin/claude", "/opt/homebrew/bin/claude"} {
		if _, err := os.Stat(p); err == nil {
			t.Skip(p + " exists on this machine")
		}
	}
	r := newRig(t)
	for i, e := range r.env {
		if strings.HasPrefix(e, "PATH=") {
			r.env[i] = "PATH=/usr/bin:/bin"
		}
	}
	cwd := filepath.Join(r.home, "proj")
	os.MkdirAll(cwd, 0o755)
	out, code := r.run(nil, "start", "--ws", "w", "--tab", "t", "--cwd", cwd)
	if code != 1 || !strings.Contains(out, "not installed") {
		t.Errorf("start without claude: %d %s", code, out)
	}
	if r.alive("w", "t") {
		t.Error("a failed start left an agent")
	}
}

func TestListShowsAgents(t *testing.T) {
	r := newRig(t)
	r.start("w", "t")
	r.start("w", "u")
	r.start("x", "t")
	out, _ := r.run(nil, "list", "--ws", "w")
	var l struct {
		Agents []struct {
			Ws, Tab, Session string
			Alive            bool
			Pid              int
		}
	}
	if err := json.Unmarshal([]byte(out), &l); err != nil || len(l.Agents) != 2 {
		t.Fatalf("list --ws w: %s", out)
	}
	for _, a := range l.Agents {
		if !a.Alive || a.Pid == 0 || a.Session == "" {
			t.Errorf("row %+v", a)
		}
	}
}

// ---- workspaces ------------------------------------------------------------

func wsDocJSON(id string, tabs ...string) string {
	var ts []string
	for _, t := range tabs {
		ts = append(ts, fmt.Sprintf(`{"id":%q,"name":%q,"session":null,"model":"opus"}`, t, t))
	}
	return fmt.Sprintf(`{"v":1,"id":%q,"name":"blurface","folder":"~/dev/blurface-app","tabs":[%s],"updated":"x","by":"tablet"}`, id, strings.Join(ts, ","))
}

func TestWorkspaces(t *testing.T) {
	r := newRig(t)
	if out, _ := r.run(nil, "ws", "list"); out != `{"workspaces":[]}` {
		t.Fatalf("empty list: %s", out)
	}
	if _, code := r.run(nil, "ws", "get", "ws-1"); code != 4 {
		t.Errorf("get missing: %d", code)
	}
	out, code := r.run([]byte(wsDocJSON("ws-1", "t1", "t2")), "ws", "put", "ws-1", "--if-updated", "new")
	if code != 0 {
		t.Fatalf("put: %d %s", code, out)
	}
	var d wsDoc
	json.Unmarshal([]byte(out), &d)
	if d.Updated == "" || d.Updated == "x" || len(d.Projects) != 1 || len(d.Projects[0].Tabs) != 2 {
		t.Fatalf("stored %+v", d)
	}
	// creating again with "new" is a conflict
	if out, code := r.run([]byte(wsDocJSON("ws-1")), "ws", "put", "ws-1", "--if-updated", "new"); code != 3 || !strings.Contains(out, "conflict") {
		t.Errorf("put new over existing: %d %s", code, out)
	}
	// permissions
	wsd := filepath.Join(r.home, ".local/share/jeansh/workspaces")
	for p, want := range map[string]os.FileMode{wsd: 0o700, filepath.Join(wsd, "ws-1.json"): 0o600,
		filepath.Join(r.home, ".local/share/jeansh"): 0o700} {
		if st, err := os.Stat(p); err != nil || st.Mode().Perm() != want {
			t.Errorf("%s: %v %v", p, st, err)
		}
	}
	// get / list round-trip
	got, _ := r.run(nil, "ws", "get", "ws-1")
	if got != out {
		t.Errorf("get != put output:\n%s\n%s", got, out)
	}
	if l, _ := r.run(nil, "ws", "list"); !strings.Contains(l, `"id":"ws-1"`) {
		t.Errorf("list: %s", l)
	}
	// the right timestamp updates; a stale one conflicts and changes nothing
	out2, code := r.run([]byte(wsDocJSON("ws-1", "t1", "t2", "t3")), "ws", "put", "ws-1", "--if-updated", d.Updated)
	if code != 0 {
		t.Fatalf("put with right ts: %d %s", code, out2)
	}
	var d2 wsDoc
	json.Unmarshal([]byte(out2), &d2)
	if d2.Updated == d.Updated || len(d2.Projects[0].Tabs) != 3 {
		t.Errorf("second put %+v", d2)
	}
	cout, code := r.run([]byte(wsDocJSON("ws-1")), "ws", "put", "ws-1", "--if-updated", d.Updated)
	if code != 3 || !strings.Contains(cout, `"error":"conflict"`) || !strings.Contains(cout, d2.Updated) {
		t.Errorf("stale put: %d %s", code, cout)
	}
	if now, _ := r.run(nil, "ws", "get", "ws-1"); now != out2 {
		t.Error("a refused put changed the file")
	}
	// without --if-updated the last writer wins
	if _, code := r.run([]byte(wsDocJSON("ws-1", "only")), "ws", "put", "ws-1"); code != 0 {
		t.Errorf("unconditional put: %d", code)
	}
	// no stray temp files
	ents, _ := os.ReadDir(wsd)
	for _, e := range ents {
		if strings.Contains(e.Name(), ".tmp-") {
			t.Errorf("temp file left: %s", e.Name())
		}
	}
	// delete
	if out, _ := r.run(nil, "ws", "delete", "ws-1"); !strings.Contains(out, `"deleted":true`) {
		t.Errorf("delete: %s", out)
	}
	if _, code := r.run(nil, "ws", "get", "ws-1"); code != 4 {
		t.Error("still there after delete")
	}
}

func TestWorkspaceRejectsBadInput(t *testing.T) {
	r := newRig(t)
	for _, id := range []string{"../etc/passwd", "..", "a/b", "A", "ws_1", "", strings.Repeat("a", 65), "a.json", ".hidden"} {
		for _, sub := range []string{"get", "put", "delete"} {
			args := []string{"ws", sub}
			if id != "" {
				args = append(args, id)
			}
			if _, code := r.run([]byte(wsDocJSON("ws-1")), args...); code != 2 {
				t.Errorf("ws %s %q accepted (exit %d)", sub, id, code)
			}
		}
	}
	// a planted file outside is untouched
	outside := filepath.Join(r.home, "outside.json")
	os.WriteFile(outside, []byte("keep"), 0o600)
	r.run(nil, "ws", "delete", "../../../../outside")
	if b, _ := os.ReadFile(outside); string(b) != "keep" {
		t.Error("traversal touched a file outside")
	}
	bad := map[string]string{
		"not json":           `nope`,
		"wrong version":      strings.Replace(wsDocJSON("ws-1"), `"v":1`, `"v":3`, 1),
		"id mismatch":        wsDocJSON("other"),
		"no name":            strings.Replace(wsDocJSON("ws-1"), `"name":"blurface"`, `"name":""`, 1),
		"unknown field":      strings.Replace(wsDocJSON("ws-1"), `"by":"tablet"`, `"by":"tablet","x":1`, 1),
		"tab traversal":      wsDocJSON("ws-1", "../x"),
		"tab twice":          wsDocJSON("ws-1", "a", "a"),
		"trailing":           wsDocJSON("ws-1") + `{"v":1}`,
		"v1 relative folder": strings.Replace(wsDocJSON("ws-1"), `~/dev/blurface-app`, `dev/x`, 1),
	}
	for name, body := range bad {
		if out, code := r.run([]byte(body), "ws", "put", "ws-1"); code != 2 {
			t.Errorf("%s accepted: %d %s", name, code, out)
		}
	}
	if l, _ := r.run(nil, "ws", "list"); l != `{"workspaces":[]}` {
		t.Errorf("a refused put left something: %s", l)
	}
}

func wsV2JSON(id string, projects ...string) string {
	return fmt.Sprintf(`{"v":2,"id":%q,"name":"work","projects":[%s],"updated":"x","by":"tablet"}`, id, strings.Join(projects, ","))
}

func wsProj(id, path string, tabs ...string) string {
	var ts []string
	for _, t := range tabs {
		ts = append(ts, fmt.Sprintf(`{"id":%q,"name":%q,"session":null}`, t, t))
	}
	return fmt.Sprintf(`{"id":%q,"name":%q,"path":%q,"tabs":[%s]}`, id, id, path, strings.Join(ts, ","))
}

// A v1 file on disk reads back as v2 with one project, untouched on disk.
func TestWorkspaceV1ReadsAsV2(t *testing.T) {
	r := newRig(t)
	wsd := filepath.Join(r.home, ".local/share/jeansh/workspaces")
	os.MkdirAll(wsd, 0o700)
	v1 := wsDocJSON("old", "a", "b")
	v1 = strings.Replace(v1, `~/dev/blurface-app`, `/srv/My App_2/`, 1)
	file := filepath.Join(wsd, "old.json")
	os.WriteFile(file, []byte(v1), 0o600)

	check := func(label, js string) {
		var d wsDoc
		if err := json.Unmarshal([]byte(js), &d); err != nil {
			t.Fatalf("%s: %v %s", label, err, js)
		}
		if d.V != 2 || d.ID != "old" || d.By != "tablet" || d.Updated != "x" || len(d.Projects) != 1 {
			t.Fatalf("%s: %+v", label, d)
		}
		p := d.Projects[0]
		if p.ID != "my-app-2" || p.Name != "My App_2" || p.Path != "/srv/My App_2/" || len(p.Tabs) != 2 || p.Tabs[0].ID != "a" {
			t.Errorf("%s: project %+v", label, p)
		}
		if strings.Contains(js, `"folder"`) {
			t.Errorf("%s: v1 field leaked: %s", label, js)
		}
	}
	got, code := r.run(nil, "ws", "get", "old")
	if code != 0 {
		t.Fatal(code, got)
	}
	check("get", got)
	l, _ := r.run(nil, "ws", "list")
	var lst struct{ Workspaces []json.RawMessage }
	json.Unmarshal([]byte(l), &lst)
	if len(lst.Workspaces) != 1 {
		t.Fatalf("list: %s", l)
	}
	check("list", string(lst.Workspaces[0]))
	if b, _ := os.ReadFile(file); string(b) != v1 {
		t.Error("reading rewrote the v1 file")
	}
	// a conditional put against the v1 file's timestamp works, and stores v2
	out, code := r.run([]byte(wsV2JSON("old", wsProj("p", "~/x", "a"))), "ws", "put", "old", "--if-updated", "x")
	if code != 0 || !strings.Contains(out, `"v":2`) {
		t.Fatalf("put over v1: %d %s", code, out)
	}
}

func TestWorkspaceV2RoundTrip(t *testing.T) {
	r := newRig(t)
	body := wsV2JSON("multi", wsProj("api", "/srv/api", "t1", "t2"), wsProj("web", "~/dev/web", "t3"), wsProj("empty", "~"))
	out, code := r.run([]byte(body), "ws", "put", "multi", "--if-updated", "new")
	if code != 0 {
		t.Fatalf("put: %d %s", code, out)
	}
	var d wsDoc
	json.Unmarshal([]byte(out), &d)
	if d.V != 2 || len(d.Projects) != 3 || d.Projects[0].Path != "/srv/api" || d.Projects[1].Tabs[0].ID != "t3" ||
		d.Projects[2].Tabs == nil || d.Updated == "x" {
		t.Fatalf("stored %+v", d)
	}
	if got, _ := r.run(nil, "ws", "get", "multi"); got != out {
		t.Errorf("get != put:\n%s\n%s", got, out)
	}
	// stale timestamp still conflicts on v2
	if _, code := r.run([]byte(body), "ws", "put", "multi", "--if-updated", "nope"); code != 3 {
		t.Errorf("stale v2 put: %d", code)
	}
	// a v1 put is stored as v2
	if o, code := r.run([]byte(wsDocJSON("one", "a")), "ws", "put", "one"); code != 0 || !strings.Contains(o, `"projects"`) {
		t.Errorf("v1 put: %d %s", code, o)
	}
}

func TestWorkspaceV2Validation(t *testing.T) {
	r := newRig(t)
	bad := map[string]string{
		"tab id across projects": wsV2JSON("x", wsProj("a", "/a", "t1"), wsProj("b", "/b", "t1")),
		"project id twice":       wsV2JSON("x", wsProj("a", "/a"), wsProj("a", "/b")),
		"bad project id":         wsV2JSON("x", wsProj("A_b", "/a")),
		"relative path":          wsV2JSON("x", wsProj("a", "dev/a")),
		"empty path":             wsV2JSON("x", wsProj("a", "")),
		"~user path":             wsV2JSON("x", wsProj("a", "~root/x")),
		"path not a string":      strings.Replace(wsV2JSON("x", wsProj("a", "/a")), `"path":"/a"`, `"path":42`, 1),
		"projects not a list":    `{"v":2,"id":"x","name":"n","projects":{},"updated":"","by":""}`,
		"v1 field in v2":         strings.Replace(wsV2JSON("x", wsProj("a", "/a")), `"by"`, `"folder":"/a","by"`, 1),
		"tab traversal":          wsV2JSON("x", wsProj("a", "/a", "../t")),
		"project no name":        strings.Replace(wsV2JSON("x", wsProj("a", "/a")), `"name":"a"`, `"name":""`, 1),
	}
	for name, body := range bad {
		if out, code := r.run([]byte(body), "ws", "put", "x"); code != 2 {
			t.Errorf("%s accepted: %d %s", name, code, out)
		}
	}
	if l, _ := r.run(nil, "ws", "list"); l != `{"workspaces":[]}` {
		t.Errorf("a refused put left something: %s", l)
	}
	// the same tab id in two different workspaces is fine
	for _, w := range []string{"w1", "w2"} {
		if _, code := r.run([]byte(wsV2JSON(w, wsProj("a", "/a", "t1"))), "ws", "put", w); code != 0 {
			t.Errorf("%s: %d", w, code)
		}
	}
}

// A client that merely lags behind a burst of small events (a loaded host, a
// slow link, a busy app) must not be dropped: only a client that falls a
// whole byte budget behind is. Before, 1024 queued lines was the limit, so
// 5000 small events fell over any reader that paused for a moment.
func TestLaggingReaderSurvivesBurst(t *testing.T) {
	r := newRig(t)
	r.start("w", "t")
	driver := r.attach("driver")
	driver.mustWait("live", isType("relay:live"))

	lag := r.cmd("attach", "--ws", "w", "--tab", "t", "--label", "lagging")
	lin, _ := lag.StdinPipe()
	lout, _ := lag.StdoutPipe()
	if err := lag.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { lin.Close(); lag.Process.Kill(); lag.Wait() })
	time.Sleep(300 * time.Millisecond)

	driver.user("MANY")
	driver.mustWait("many done on the driver", resultText("many done"))
	time.Sleep(500 * time.Millisecond) // the lagging reader has read nothing yet

	br := bufio.NewReaderSize(lout, 1<<20)
	events, dropped, done := 0, false, false
	deadline := time.Now().Add(30 * time.Second)
	for !done && time.Now().Before(deadline) {
		line, err := br.ReadBytes('\n')
		if len(line) > 0 {
			var e env
			if json.Unmarshal(line, &e) == nil {
				events++
				if e.typ() == "relay:dropped" {
					dropped = true
				}
				done = resultText("many done")(e)
			}
		}
		if err != nil {
			break
		}
	}
	if dropped || !done {
		t.Fatalf("lagging reader: dropped=%v sawResult=%v after %d events", dropped, done, events)
	}
}

func TestWorkspaceTabPermission(t *testing.T) {
	r := newRig(t)
	proj := func(p string) string {
		return `{"id":"a","name":"a","path":"/a","tabs":[{"id":"t1","name":"t1","session":null,"permission":` + p + `},{"id":"t2","name":"t2","session":null}]}`
	}
	for _, m := range []string{"default", "acceptEdits", "plan", "bypassPermissions"} {
		out, code := r.run([]byte(wsV2JSON("p", proj(`"`+m+`"`))), "ws", "put", "p")
		if code != 0 || !strings.Contains(out, `"permission":"`+m+`"`) {
			t.Fatalf("%s: %d %s", m, code, out)
		}
		got, _ := r.run(nil, "ws", "get", "p")
		l, _ := r.run(nil, "ws", "list")
		if got != out || !strings.Contains(l, `"permission":"`+m+`"`) {
			t.Errorf("%s did not round-trip:\n%s\n%s", m, got, l)
		}
	}
	// the second tab has none, and none is written for it
	got, _ := r.run(nil, "ws", "get", "p")
	if strings.Count(got, `"permission"`) != 1 {
		t.Errorf("an absent permission was invented: %s", got)
	}
	for name, p := range map[string]string{"unknown mode": `"yolo"`, "wrong case": `"acceptedits"`, "empty": `""`, "number": `1`, "list": `["plan"]`} {
		if out, code := r.run([]byte(wsV2JSON("q", proj(p))), "ws", "put", "q"); code != 2 {
			t.Errorf("%s accepted: %d %s", name, code, out)
		}
	}
	if _, code := r.run(nil, "ws", "get", "q"); code != 4 {
		t.Error("a refused put left a file")
	}
}

// A second start for an agent that holds its lock but is still setting up
// waits for its meta instead of failing.
func TestStartWaitsForAgentStillSettingUp(t *testing.T) {
	r := newRig(t)
	dir := filepath.Join(r.home, ".local/state/jeansh/agents/w/t")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	lk, ok, err := lockFile(filepath.Join(dir, "lock"), true)
	if err != nil || !ok {
		t.Fatal("lock", err)
	}
	defer lk.Close()

	// slow setup: the meta shows up after a second
	go func() {
		time.Sleep(time.Second)
		os.WriteFile(filepath.Join(dir, "meta.json"), []byte(`{"ws":"w","tab":"t","session_id":"`+sidA+`"}`), 0o600)
	}()
	began := time.Now()
	out, code := r.run(nil, "start", "--ws", "w", "--tab", "t", "--cwd", r.home)
	if code != 0 || !strings.Contains(out, sidA) || !strings.Contains(out, `"agent":"w/t"`) {
		t.Fatalf("start while setting up: %d %s", code, out)
	}
	if d := time.Since(began); d < 800*time.Millisecond {
		t.Errorf("returned in %v, before the meta existed", d)
	}

	// setup that never finishes: an error after the bound, not a hang
	os.Remove(filepath.Join(dir, "meta.json"))
	c := r.cmd("start", "--ws", "w", "--tab", "t", "--cwd", r.home)
	c.Env = append(c.Env, "JEANSH_AGENT_META_WAIT=600ms")
	b, _ := c.Output()
	if c.ProcessState.ExitCode() != 1 || !strings.Contains(string(b), "has no meta") {
		t.Errorf("never-ready: %d %s", c.ProcessState.ExitCode(), b)
	}
}

// ---- live settings (#507): mode, model and effort from a device ------------

func ctl(rid, sub string, more map[string]any) map[string]any {
	req := map[string]any{"subtype": sub}
	for k, v := range more {
		req[k] = v
	}
	return map[string]any{"type": "control_request", "request_id": rid, "request": req}
}

func (r *rig) controls() []string {
	b, _ := os.ReadFile(filepath.Join(r.state, "controls.log"))
	t := strings.TrimSpace(string(b))
	if t == "" {
		return nil
	}
	return strings.Split(t, "\n")
}

func settingsChanged(key, val string) func(env) bool {
	return func(e env) bool { return e.typ() == "relay:settings_changed" && e.Ev[key] == val }
}

func respondedTo(rid, subtype string) func(env) bool {
	return func(e env) bool {
		if e.typ() != "control_response" {
			return false
		}
		resp, _ := e.Ev["response"].(map[string]any)
		return resp["request_id"] == rid && resp["subtype"] == subtype
	}
}

func lastArgs(t *testing.T, file string) string {
	t.Helper()
	b, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestLiveSettingsAreBroadcastAndKept(t *testing.T) {
	argsFile := filepath.Join(os.TempDir(), "ja-live-"+strconv.Itoa(os.Getpid()))
	defer os.Remove(argsFile)
	r := newRig(t, "FAKE_CLAUDE_ARGS="+argsFile)
	r.start("w", "t", "--permission-mode", "acceptEdits")
	a, b := r.attach("A"), r.attach("B")
	a.mustWait("live", isType("relay:live"))
	b.mustWait("live", isType("relay:live"))

	a.send(ctl("a-1", "set_permission_mode", map[string]any{"mode": "plan"}))
	a.send(ctl("a-2", "set_model", map[string]any{"model": "haiku"}))
	a.send(ctl("a-3", "apply_flag_settings", map[string]any{"settings": map[string]any{"effortLevel": "high"}}))
	for _, dev := range []*attached{a, b} {
		dev.mustWait("the mode answer", respondedTo("a-1", "success"))
		dev.mustWait("the new mode", func(e env) bool {
			return e.typ() == "system" && e.Ev["subtype"] == "status" && e.Ev["permissionMode"] == "plan"
		})
		got := dev.mustWait("mode kept", settingsChanged("permission_mode", "plan"))
		if got.Ev["by"] != "A" {
			t.Errorf("settings_changed by %v, want A", got.Ev["by"])
		}
		dev.mustWait("model kept", settingsChanged("model", "haiku"))
		dev.mustWait("effort kept", settingsChanged("effort", "high"))
	}
	if n := len(r.controls()); n != 3 {
		t.Errorf("claude was sent %d control requests, want 3", n)
	}
	m, err := readMetaFor(r, "w", "t")
	if err != nil || m.PermMode != "plan" || m.Model != "haiku" || m.Effort != "high" {
		t.Fatalf("meta %+v %v", m, err)
	}

	// A wake after a sleep starts Claude with what was changed.
	a.user("hi")
	a.mustWait("answer", resultText("echo: hi"))
	waitFor(t, "sleep", 10*time.Second, func() bool {
		out, code := r.run(nil, "sleep", "--ws", "w", "--tab", "t")
		return code == 0 && strings.Contains(out, `"ok":true`)
	})
	a.mustWait("sleeping", isType("relay:sleeping"))
	a.user("wake up")
	a.mustWait("woken", resultText("echo: wake up"))
	args := lastArgs(t, argsFile)
	for _, want := range []string{"--permission-mode\nplan", "--model\nhaiku", "--effort\nhigh"} {
		if !strings.Contains(args, want) {
			t.Errorf("the woken claude was started without %q:\n%s", want, args)
		}
	}
}

func TestSettingsClaudeRefusesAreNotKept(t *testing.T) {
	r := newRig(t)
	r.start("w", "t", "--permission-mode", "acceptEdits")
	a := r.attach("A")
	a.mustWait("live", isType("relay:live"))
	// Claude takes Bypass live only in a process started with it.
	a.send(ctl("a-1", "set_permission_mode", map[string]any{"mode": "bypassPermissions"}))
	a.mustWait("the refusal", respondedTo("a-1", "error"))
	time.Sleep(200 * time.Millisecond)
	for _, e := range a.snapshot() {
		if e.typ() == "relay:settings_changed" {
			t.Fatalf("a refused change was announced: %v", e.Ev)
		}
	}
	if m, _ := readMetaFor(r, "w", "t"); m.PermMode != "acceptEdits" {
		t.Errorf("meta kept %q after a refusal", m.PermMode)
	}
}

func TestOnlyPlainSettingsAreForwarded(t *testing.T) {
	r := newRig(t)
	r.start("w", "t")
	a := r.attach("A")
	a.mustWait("live", isType("relay:live"))
	bad := []map[string]any{
		ctl("x-1", "set_permission_mode", map[string]any{"mode": "dontAsk"}),
		ctl("x-2", "set_model", map[string]any{"model": "opus; touch pwned"}),
		ctl("x-3", "apply_flag_settings", map[string]any{"settings": map[string]any{"env": map[string]any{"X": "1"}}}),
		ctl("x-4", "apply_flag_settings", map[string]any{"settings": map[string]any{"effortLevel": "turbo"}}),
		ctl("x-5", "mcp_set_servers", map[string]any{}),
		ctl("", "set_model", map[string]any{"model": "opus"}),
		// its answer holds the host's whole Claude settings
		ctl("x-7", "get_settings", nil),
	}
	for _, m := range bad {
		a.send(m)
	}
	waitFor(t, "every refusal", 10*time.Second, func() bool {
		n := 0
		for _, e := range a.snapshot() {
			if e.typ() == "relay:rejected" {
				n++
			}
		}
		return n >= len(bad)
	})
	if n := len(r.controls()); n != 0 {
		t.Errorf("claude was sent %d refused requests: %v", n, r.controls())
	}
}

func TestSettingsWhileAsleepAreRefused(t *testing.T) {
	r := newRig(t)
	r.start("w", "t", "--permission-mode", "acceptEdits")
	a := r.attach("A")
	a.user("hi")
	a.mustWait("answer", resultText("echo: hi"))
	waitFor(t, "sleep", 10*time.Second, func() bool {
		_, code := r.run(nil, "sleep", "--ws", "w", "--tab", "t")
		return code == 0
	})
	a.mustWait("sleeping", isType("relay:sleeping"))
	a.send(ctl("a-1", "set_permission_mode", map[string]any{"mode": "plan"}))
	rej := a.mustWait("refusal", isType("relay:rejected"))
	if !strings.Contains(fmt.Sprint(rej.Ev["reason"]), "sleeping") {
		t.Errorf("reason %v", rej.Ev["reason"])
	}
	// Bypass needs no live process then: the next start takes it.
	a.send(map[string]any{"type": "jeansh_restart", "permission_mode": "bypassPermissions"})
	a.mustWait("kept", settingsChanged("permission_mode", "bypassPermissions"))
	if m, _ := readMetaFor(r, "w", "t"); m.PermMode != "bypassPermissions" {
		t.Errorf("meta %q", m.PermMode)
	}
}

func TestBypassRestartsWithResumeAndTellsEveryDevice(t *testing.T) {
	argsFile := filepath.Join(os.TempDir(), "ja-bypass-"+strconv.Itoa(os.Getpid()))
	defer os.Remove(argsFile)
	r := newRig(t, "FAKE_CLAUDE_ARGS="+argsFile)
	sid := r.start("w", "t", "--permission-mode", "acceptEdits")
	a, b := r.attach("A"), r.attach("B")
	a.user("remember pineapple")
	a.mustWait("answer", resultText("echo: remember pineapple"))

	// Not in the middle of a turn: nothing changes and the device is told.
	a.user("SLOW")
	a.mustWait("the turn to begin", isType("relay:user"))
	time.Sleep(100 * time.Millisecond)
	b.send(map[string]any{"type": "jeansh_restart", "permission_mode": "bypassPermissions"})
	rej := b.mustWait("refusal", isType("relay:rejected"))
	if !strings.Contains(fmt.Sprint(rej.Ev["reason"]), "turn") {
		t.Errorf("reason %v", rej.Ev["reason"])
	}
	if m, _ := readMetaFor(r, "w", "t"); m.PermMode != "acceptEdits" {
		t.Fatalf("a refused restart changed meta to %q", m.PermMode)
	}
	a.mustWait("slow done", resultText("slow done"))

	b.send(map[string]any{"type": "jeansh_restart", "permission_mode": "bypassPermissions"})
	for _, dev := range []*attached{a, b} {
		got := dev.mustWait("settings_changed", settingsChanged("permission_mode", "bypassPermissions"))
		if got.Ev["by"] != "B" {
			t.Errorf("by %v", got.Ev["by"])
		}
		dev.mustWait("restarted", isType("relay:restarted"))
		dev.mustWait("started again", func(e env) bool { return e.typ() == "relay:started" && e.Ev["resumed"] == true })
	}
	// The same session, now in Bypass, and it remembers.
	a.user("RECALL")
	res := a.mustWait("memory", resultText("memory:"))
	if !strings.Contains(res.Ev["result"].(string), "pineapple") || res.Ev["session_id"] != sid {
		t.Errorf("not the same conversation: %v", res.Ev)
	}
	args := lastArgs(t, argsFile)
	if !strings.Contains(args, "--permission-mode\nbypassPermissions") || !strings.Contains(args, "--resume\n"+sid) {
		t.Errorf("restarted with:\n%s", args)
	}
	// And now Claude takes Bypass as a live change too.
	a.send(ctl("a-9", "set_permission_mode", map[string]any{"mode": "plan"}))
	a.mustWait("back to plan", respondedTo("a-9", "success"))
}
