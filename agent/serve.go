package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	defaultLogMax  = 16 << 20 // per segment; the replay window is one to two segments
	maxInputLine   = 32 << 20 // one line a client may send
	queueLines     = 16384    // per-client queue, lines (a burst of small events must fit)
	queueBytes     = 16 << 20 // per-client queue, bytes
	userEchoLimit  = 256 << 10
	rawLineLimit   = 64 << 10
	helloTimeout   = 10 * time.Second
	stdinGrace     = 5 * time.Second
	termGrace      = 3 * time.Second
	flushOnExit    = 2 * time.Second
	stderrKeepSize = 1 << 20
)

type client struct {
	label   string
	conn    net.Conn
	q       chan []byte // nil entry = flush and close
	bytes   atomic.Int64
	dropped atomic.Bool
	done    chan struct{} // closed when the client is gone
	once    sync.Once
}

func (c *client) finish() { c.once.Do(func() { close(c.done) }) }

type server struct {
	dir       string
	meta      *meta
	maxLog    int64
	mu        sync.Mutex
	seq       uint64
	logF      *os.File
	logSize   int64
	logFirst  uint64 // first seq in log, 0 when empty
	prevFirst uint64 // first seq in log.1, 0 when none
	clients   map[*client]struct{}
	pending   map[string]struct{}

	claude string   // path of the claude binary
	extra  []string // extra claude args from `start -- ...`
	errf   *os.File // claude's stderr

	stdinMu     sync.Mutex
	stdin       io.WriteCloser
	stdinClosed bool

	childMu   sync.Mutex
	child     *exec.Cmd
	childDone chan struct{} // closed when the current child has been reaped
	stopping  atomic.Bool

	// Sleep state, all under mu. state is running, sleeping (child going
	// down or gone), waking (child coming back) or exited.
	state      string
	childAlive bool
	turnActive bool      // a user message went in and no result has come yet
	lastActive time.Time // last input or output
	sleepReq   bool      // the child is being closed to sleep, not to exit
	queue      [][]byte  // user messages held while the child sleeps or wakes
	idle       time.Duration

	// Settings a device asked Claude to change live, by request_id: applied to
	// meta (so a restart or a wake keeps them) once Claude says success.
	reqs       map[string]settingReq
	restartReq bool // the child is being closed to come back with new flags
	restartBy  string
}

// settingReq is a control request a device sent to change Claude's mode,
// model or effort: only these are forwarded.
type settingReq struct {
	kind  string // permission_mode, model or effort
	value string
	by    string
}

var (
	permModes = map[string]bool{"default": true, "acceptEdits": true, "plan": true, "auto": true, "bypassPermissions": true}
	// aliases and ids; no shell ever sees it, but a value that reaches a flag
	// stays plain
	modelRe  = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._\[\]-]{0,63}$`)
	effortOK = map[string]bool{"low": true, "medium": true, "high": true, "xhigh": true, "max": true}
)

// sleepGrace is how long a sleeping relay with nobody attached stays before
// the daemon itself exits (JEANSH_AGENT_SLEEP_LINGER, default 24 h); `start`
// brings it back from meta.
func sleepGrace() time.Duration {
	if d, err := time.ParseDuration(os.Getenv("JEANSH_AGENT_SLEEP_LINGER")); err == nil {
		return d
	}
	return 24 * time.Hour
}

// idleAfter is how long an agent may sit idle before it sleeps: the flag,
// else JEANSH_AGENT_IDLE, else 15 minutes; 0 never sleeps.
func idleAfter(flagVal string) (time.Duration, error) {
	for _, v := range []string{flagVal, os.Getenv("JEANSH_AGENT_IDLE")} {
		if v == "" {
			continue
		}
		if v == "0" {
			return 0, nil
		}
		d, err := time.ParseDuration(v)
		if err != nil || d < 0 {
			return 0, fmt.Errorf("bad idle duration %q", v)
		}
		return d, nil
	}
	return 15 * time.Minute, nil
}

// lingerGrace is how long the relay keeps serving after its claude exited
// when nobody is attached (JEANSH_AGENT_LINGER overrides, e.g. "500ms").
func lingerGrace() time.Duration {
	if d, err := time.ParseDuration(os.Getenv("JEANSH_AGENT_LINGER")); err == nil {
		return d
	}
	return 30 * time.Second
}

func cmdServe(args []string) int {
	args, extra := splitDashDash(args)
	fs := newFlags("_serve")
	ws := fs.String("ws", "", "")
	tab := fs.String("tab", "", "")
	cwd := fs.String("cwd", "", "")
	name := fs.String("name", "", "")
	model := fs.String("model", "", "")
	perm := fs.String("permission-mode", "", "")
	session := fs.String("session", "", "")
	resume := fs.Bool("resume", false, "")
	idleFlag := fs.String("idle", "", "")
	if err := fs.Parse(args); err != nil || !validID(*ws) || !validID(*tab) || *session == "" {
		return 2
	}
	dir := agentDir(*ws, *tab)
	startupFail := func(msg string) int {
		os.WriteFile(filepath.Join(dir, "startup.err"), []byte(msg+"\n"), 0o600)
		return 1
	}
	if err := os.Chdir(dir); err != nil {
		return 1
	}
	lk, ok, err := lockFile(filepath.Join(dir, "lock"), true)
	if err != nil || !ok {
		return 0 // another daemon owns this agent
	}
	defer lk.Close()
	signal.Ignore(syscall.SIGHUP, syscall.SIGPIPE)

	claude, err := findClaude()
	if err != nil {
		return startupFail(err.Error())
	}
	os.Remove(filepath.Join(dir, "sock"))
	os.Remove(filepath.Join(dir, "ready"))

	s := &server{dir: dir, clients: map[*client]struct{}{}, pending: map[string]struct{}{},
		maxLog: defaultLogMax, claude: claude, extra: extra}
	if v, err := strconv.ParseInt(os.Getenv("JEANSH_AGENT_LOG_MAX"), 10, 64); err == nil && v > 0 {
		s.maxLog = v
	}
	if err := s.openLog(); err != nil {
		return startupFail("cannot open the event log: " + err.Error())
	}
	stderrPath := filepath.Join(dir, "claude.err")
	if st, err := os.Stat(stderrPath); err == nil && st.Size() > stderrKeepSize {
		os.Remove(stderrPath)
	}
	if s.errf, err = os.OpenFile(stderrPath, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o600); err != nil {
		return startupFail(err.Error())
	}
	defer s.errf.Close()

	idle, err := idleAfter(*idleFlag)
	if err != nil {
		return startupFail(err.Error())
	}
	s.idle = idle
	s.meta = &meta{Ws: *ws, Tab: *tab, SessionID: *session, Cwd: *cwd, Name: *name, Model: *model,
		PermMode: *perm, Started: now(), ClaudeVersion: claudeVersion(claude), Pid: os.Getpid(),
		Idle: idle.String()}
	if err := s.startChild(*resume); err != nil {
		return startupFail("cannot start Claude Code: " + err.Error())
	}
	s.mu.Lock()
	s.setStateLocked("running")
	s.mu.Unlock()

	ln, err := net.Listen("unix", "sock") // relative: socket paths are short-limited
	if err != nil {
		s.killChild(syscall.SIGKILL)
		<-s.currentDone()
		return startupFail("cannot listen: " + err.Error())
	}
	os.Chmod("sock", 0o600)
	writeFileAtomic(filepath.Join(dir, "ready"), []byte("1\n"))

	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go s.handleConn(c)
		}
	}()

	// stop on TERM/INT: close stdin, then TERM, then KILL the process group.
	quit := make(chan struct{})
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		<-sigs
		s.stopping.Store(true)
		s.mu.Lock()
		s.emitRelayLocked(map[string]any{"relay": "stopping"})
		if !s.childAlive {
			s.meta.Exited = true
			s.setStateLocked("exited")
		}
		s.mu.Unlock()
		s.closeStdin()
		time.AfterFunc(stdinGrace, func() { s.killChild(syscall.SIGTERM) })
		time.AfterFunc(stdinGrace+termGrace, func() { s.killChild(syscall.SIGKILL) })
		close(quit)
	}()

	// The relay outlives its child. Claude exits: `exited` is logged and
	// attached clients keep their connection and the replay; with nobody
	// attached for lingerGrace the daemon goes too. Claude idle: it is closed
	// to sleep (`sleeping`) and the next user message wakes it. A sleeping
	// relay with nobody attached for sleepGrace goes as well.
	var lastState string
	emptySince := time.Now()
	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
loop:
	for {
		select {
		case <-quit:
			break loop
		case <-tick.C:
		}
		s.mu.Lock()
		st, n := s.state, len(s.clients)
		if n > 0 || st != lastState {
			emptySince = time.Now()
		}
		lastState = st
		switch {
		case st == "running" && s.idleLocked():
			s.beginSleepLocked()
		case st == "sleeping" && !s.childAlive && n == 0 && time.Since(emptySince) >= sleepGrace(),
			st == "exited" && n == 0 && time.Since(emptySince) >= lingerGrace():
			s.mu.Unlock()
			break loop
		}
		s.mu.Unlock()
	}
	if s.stopping.Load() {
		<-s.currentDone()
	}

	ln.Close()
	os.Remove("sock")
	os.Remove("ready")
	os.Remove("pid")
	s.closeClients()
	return 0
}

func (s *server) currentDone() chan struct{} {
	s.childMu.Lock()
	defer s.childMu.Unlock()
	return s.childDone
}

func (s *server) killChild(sig syscall.Signal) {
	s.childMu.Lock()
	c := s.child
	s.childMu.Unlock()
	if c != nil && c.Process != nil {
		syscall.Kill(-c.Process.Pid, sig)
	}
}

// startChild (re)starts claude for s.meta's session in s.meta.Cwd: a new
// session with --session-id the first time, --resume afterwards.
func (s *server) startChild(resume bool) error {
	m := s.meta
	cargs := []string{"-p", "--input-format", "stream-json", "--output-format", "stream-json",
		"--verbose", "--permission-prompt-tool", "stdio"}
	if resume {
		cargs = append(cargs, "--resume", m.SessionID)
	} else {
		cargs = append(cargs, "--session-id", m.SessionID)
		if m.Name != "" {
			cargs = append(cargs, "--name", m.Name)
		}
	}
	if m.Model != "" {
		cargs = append(cargs, "--model", m.Model)
	}
	if m.PermMode != "" {
		cargs = append(cargs, "--permission-mode", m.PermMode)
	}
	if m.Effort != "" {
		cargs = append(cargs, "--effort", m.Effort)
	}
	cargs = append(cargs, s.extra...)

	cmd := exec.Command(s.claude, cargs...)
	cmd.Dir = m.Cwd
	cmd.Stderr = s.errf
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	done := make(chan struct{})
	s.stdinMu.Lock()
	s.stdin, s.stdinClosed = stdin, false
	s.stdinMu.Unlock()
	s.childMu.Lock()
	s.child, s.childDone = cmd, done
	s.childMu.Unlock()

	s.mu.Lock()
	s.pending = map[string]struct{}{}
	s.reqs = map[string]settingReq{}
	s.childAlive, s.turnActive, s.lastActive = true, false, time.Now()
	m.Exited, m.ExitCode, m.ClaudePid = false, nil, cmd.Process.Pid
	writeMeta(s.dir, m)
	writeFileAtomic(filepath.Join(s.dir, "pid"), []byte(strconv.Itoa(os.Getpid())+" "+strconv.Itoa(cmd.Process.Pid)+"\n"))
	s.emitRelayLocked(map[string]any{"relay": "started", "pid": cmd.Process.Pid, "session_id": m.SessionID,
		"resumed": resume, "claude_version": m.ClaudeVersion, "cwd": m.Cwd})
	s.mu.Unlock()

	go func() {
		s.pump(stdout)
		waitErr := cmd.Wait()
		code := 0
		ev := map[string]any{"relay": "exited"}
		var ee *exec.ExitError
		if errors.As(waitErr, &ee) {
			code = ee.ExitCode()
			if ws, ok := ee.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
				ev["signal"] = ws.Signal().String()
			}
		}
		ev["code"] = code
		s.mu.Lock()
		s.pending = map[string]struct{}{}
		s.childAlive = false
		if s.sleepReq && !s.stopping.Load() {
			// closed on purpose: the relay keeps the agent's place
			s.sleepReq = false
			m.ClaudePid = 0
			s.setStateLocked("sleeping")
			s.emitRelayLocked(map[string]any{"relay": "sleeping"})
			if len(s.queue) > 0 || s.restartReq { // a message came, or new flags are due
				s.setStateLocked("waking")
				s.emitRelayLocked(map[string]any{"relay": "waking"})
				if s.restartReq {
					s.restartReq = false
					s.emitRelayLocked(map[string]any{"relay": "restarted", "by": s.restartBy,
						"permission_mode": m.PermMode})
				}
				go s.wake()
			}
		} else {
			s.emitRelayLocked(ev)
			m.Exited, m.ExitCode, m.ClaudePid = true, &code, 0
			s.setStateLocked("exited")
		}
		s.mu.Unlock()
		close(done)
	}()
	return nil
}

// pump reads Claude's stdout until it closes, logging and broadcasting every
// line, and tracks init and control requests on the way.
func (s *server) pump(r io.Reader) {
	br := bufio.NewReaderSize(r, 1<<20)
	for {
		line, err := br.ReadBytes('\n')
		line = bytes.TrimRight(line, "\r\n")
		if len(line) > 0 {
			s.onClaudeLine(line)
		}
		if err != nil {
			return
		}
	}
}

type evProbe struct {
	Type      string `json:"type"`
	Subtype   string `json:"subtype"`
	SessionID string `json:"session_id"`
	RequestID string `json:"request_id"`
	Request   struct {
		Subtype string `json:"subtype"`
	} `json:"request"`
	Response struct {
		Subtype   string `json:"subtype"`
		RequestID string `json:"request_id"`
	} `json:"response"`
}

func (s *server) onClaudeLine(line []byte) {
	var p evProbe
	if !json.Valid(line) || json.Unmarshal(line, &p) != nil {
		cut := line
		if len(cut) > rawLineLimit {
			cut = cut[:rawLineLimit]
		}
		s.emitRelay(map[string]any{"relay": "raw", "line": string(cut)})
		return
	}
	s.mu.Lock()
	s.lastActive = time.Now()
	if p.Type == "result" {
		s.turnActive = false
	}
	switch p.Type {
	case "control_response":
		// Claude's answer to a change a device asked for: on success the
		// relay keeps it, so a wake or a restart starts the same, and says so
		// to every device.
		if req, ok := s.reqs[p.Response.RequestID]; ok {
			delete(s.reqs, p.Response.RequestID)
			if p.Response.Subtype == "success" {
				ev := map[string]any{"relay": "settings_changed", "by": req.by}
				switch req.kind {
				case "permission_mode":
					// MUTATION: the mode is not kept
					ev["permission_mode"] = req.value
				case "model":
					s.meta.Model = req.value
					ev["model"] = req.value
				case "effort":
					s.meta.Effort = req.value
					ev["effort"] = req.value
				}
				writeMeta(s.dir, s.meta)
				s.emitLocked(line)
				s.emitRelayLocked(ev)
				s.mu.Unlock()
				return
			}
		}
	case "control_request":
		if p.RequestID != "" {
			s.pending[p.RequestID] = struct{}{}
		}
	case "control_cancel_request":
		_, was := s.pending[p.RequestID]
		delete(s.pending, p.RequestID)
		s.emitLocked(line)
		if was {
			s.emitRelayLocked(map[string]any{"relay": "answered", "request_id": p.RequestID, "by": "claude", "cancelled": true})
		}
		s.mu.Unlock()
		return
	}
	s.emitLocked(line)
	mismatch := p.Type == "system" && p.Subtype == "init" && p.SessionID != "" && p.SessionID != s.meta.SessionID
	if mismatch {
		old := s.meta.SessionID
		s.meta.SessionID = p.SessionID
		writeMeta(s.dir, s.meta)
		s.emitRelayLocked(map[string]any{"relay": "session_changed", "expected": old, "actual": p.SessionID})
	}
	s.mu.Unlock()
}

// ---- event log -------------------------------------------------------------

func (s *server) logPath(n int) string {
	if n == 1 {
		return filepath.Join(s.dir, "log.1")
	}
	return filepath.Join(s.dir, "log")
}

// openLog opens the current segment and recovers seq and the window's edges
// from what an earlier run left.
func (s *server) openLog() error {
	var last uint64
	for i, n := range []int{1, 0} {
		first, l := scanSeq(s.logPath(n))
		if i == 0 {
			s.prevFirst = first
		} else {
			s.logFirst = first
		}
		if l > last {
			last = l
		}
	}
	s.seq = last
	f, err := os.OpenFile(s.logPath(0), os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	st, err := f.Stat()
	if err != nil {
		return err
	}
	s.logF, s.logSize = f, st.Size()
	return nil
}

// scanSeq returns the first and last seq stored in a segment (0,0 if empty).
func scanSeq(path string) (first, last uint64) {
	f, err := os.Open(path)
	if err != nil {
		return 0, 0
	}
	defer f.Close()
	br := bufio.NewReaderSize(f, 1<<20)
	for {
		line, err := br.ReadBytes('\n')
		if n := lineSeq(line); n > 0 {
			if first == 0 {
				first = n
			}
			last = n
		}
		if err != nil {
			return
		}
	}
}

var seqPrefix = []byte(`{"seq":`)

func lineSeq(line []byte) uint64 {
	if !bytes.HasPrefix(line, seqPrefix) {
		return 0
	}
	var n uint64
	for _, c := range line[len(seqPrefix):] {
		if c < '0' || c > '9' {
			break
		}
		n = n*10 + uint64(c-'0')
	}
	return n
}

// firstAvailable is the oldest seq a replay can still serve (mu held).
func (s *server) firstAvailable() uint64 {
	if s.prevFirst > 0 {
		return s.prevFirst
	}
	return s.logFirst
}

func (s *server) emitRelay(ev map[string]any) {
	s.mu.Lock()
	s.emitRelayLocked(ev)
	s.mu.Unlock()
}

func (s *server) emitRelayLocked(ev map[string]any) {
	ev["ts"] = now()
	b, _ := json.Marshal(ev)
	s.emitLocked(b)
}

// emitLocked numbers raw (one JSON object), appends it to the log and hands
// it to every client without ever blocking on one.
func (s *server) emitLocked(raw []byte) {
	s.seq++
	line := make([]byte, 0, len(raw)+40)
	line = append(line, seqPrefix...)
	line = strconv.AppendUint(line, s.seq, 10)
	line = append(line, `,"ev":`...)
	line = append(line, raw...)
	line = append(line, '}', '\n')

	if s.logSize > 0 && s.logSize+int64(len(line)) > s.maxLog {
		s.rotateLocked()
	}
	if s.logFirst == 0 {
		s.logFirst = s.seq
	}
	if n, err := s.logF.Write(line); err == nil {
		s.logSize += int64(n)
	}
	for c := range s.clients {
		s.enqueueLocked(c, line)
	}
}

// rotateLocked moves the full segment to log.1, dropping the one before it.
func (s *server) rotateLocked() {
	s.logF.Close()
	os.Rename(s.logPath(0), s.logPath(1))
	s.prevFirst, s.logFirst = s.logFirst, 0
	f, err := os.OpenFile(s.logPath(0), os.O_WRONLY|os.O_CREATE|os.O_TRUNC|os.O_APPEND, 0o600)
	if err != nil {
		f, _ = os.OpenFile(os.DevNull, os.O_WRONLY, 0)
	}
	s.logF, s.logSize = f, 0
}

// ---- clients ---------------------------------------------------------------

func (s *server) enqueueLocked(c *client, line []byte) {
	if c.dropped.Load() {
		return
	}
	// A single line is always accepted, however big; the byte budget bounds
	// what piles up behind it.
	if c.bytes.Add(int64(len(line))) > queueBytes && c.bytes.Load() > int64(len(line)) {
		s.dropLocked(c)
		return
	}
	select {
	case c.q <- line:
	default:
		s.dropLocked(c)
	}
}

// dropLocked disconnects a client that cannot keep up; it reattaches with
// --from. Closing the conn also frees its writer if that is stuck in a write.
func (s *server) dropLocked(c *client) {
	if c.dropped.Swap(true) {
		return
	}
	delete(s.clients, c)
	c.finish()
	go func() {
		c.conn.SetWriteDeadline(time.Now().Add(200 * time.Millisecond))
		c.conn.Write([]byte(`{"seq":0,"ev":{"relay":"dropped","reason":"too slow; reattach with --from"}}` + "\n"))
		c.conn.Close()
	}()
}

func (s *server) removeClient(c *client) {
	s.mu.Lock()
	delete(s.clients, c)
	s.mu.Unlock()
	c.dropped.Store(true)
	c.finish()
	c.conn.Close()
}

func (s *server) closeClients() {
	s.mu.Lock()
	cs := make([]*client, 0, len(s.clients))
	for c := range s.clients {
		cs = append(cs, c)
		select {
		case c.q <- nil:
		default:
			c.conn.Close()
		}
	}
	s.mu.Unlock()
	deadline := time.Now().Add(flushOnExit)
	for _, c := range cs {
		for time.Now().Before(deadline) && !c.dropped.Load() {
			time.Sleep(10 * time.Millisecond)
		}
		c.conn.Close()
	}
}

// sendTo queues a seq-0 relay event for one client only.
func (s *server) sendTo(c *client, ev map[string]any) {
	s.mu.Lock()
	s.sendToLocked(c, ev)
	s.mu.Unlock()
}

func (s *server) sendToLocked(c *client, ev map[string]any) {
	ev["ts"] = now()
	b, _ := json.Marshal(ev)
	line := append([]byte(`{"seq":0,"ev":`), b...)
	line = append(line, '}', '\n')
	s.enqueueLocked(c, line)
}

type hello struct {
	Hello int    `json:"hello"`
	From  uint64 `json:"from"`
	Label string `json:"label"`
	Cmd   string `json:"cmd"`
}

func (s *server) handleConn(conn net.Conn) {
	br := bufio.NewReaderSize(conn, 64<<10)
	conn.SetReadDeadline(time.Now().Add(helloTimeout))
	first, err := readLine(br, 4096)
	if err != nil {
		conn.Close()
		return
	}
	conn.SetReadDeadline(time.Time{})
	var h hello
	if json.Unmarshal(first, &h) != nil || h.Hello == 0 {
		conn.Close()
		return
	}
	if h.Cmd == "sleep" {
		b, _ := json.Marshal(s.trySleep())
		conn.Write(append(b, '\n'))
		conn.Close()
		return
	}
	label := h.Label
	if label == "" {
		label = "client"
	}
	if len(label) > 64 {
		label = label[:64]
	}
	c := &client{label: label, conn: conn, q: make(chan []byte, queueLines), done: make(chan struct{})}

	// Register and snapshot atomically: everything up to snap is replayed
	// from the files opened here, everything after arrives through the queue.
	s.mu.Lock()
	snap := s.seq
	first1 := s.firstAvailable()
	var files []*os.File
	for _, n := range []int{1, 0} {
		if f, err := os.Open(s.logPath(n)); err == nil {
			files = append(files, f)
		}
	}
	s.clients[c] = struct{}{}
	sid := s.meta.SessionID
	s.mu.Unlock()

	go s.writer(c, files, h.From, snap, first1, sid)

	for {
		line, err := readLine(br, maxInputLine)
		if err != nil {
			break
		}
		s.handleInput(c, line)
	}
	s.removeClient(c)
}

// writer sends the attach banner, the replay and then the live queue.
func (s *server) writer(c *client, files []*os.File, from, snap, first uint64, sid string) {
	defer func() {
		for _, f := range files {
			f.Close()
		}
		c.conn.Close()
		c.dropped.Store(true)
		c.finish()
	}()
	w := bufio.NewWriterSize(c.conn, 64<<10)
	banner := func(ev map[string]any) bool {
		ev["ts"] = now()
		b, _ := json.Marshal(ev)
		w.WriteString(`{"seq":0,"ev":`)
		w.Write(b)
		w.WriteString("}\n")
		return true
	}
	banner(map[string]any{"relay": "attached", "protocol": Protocol, "session_id": sid,
		"label": c.label, "first_seq": first, "last_seq": snap})
	// A replay that cannot start where the client asked says so.
	if first > 1 && from < first {
		banner(map[string]any{"relay": "gap", "requested": from, "first_seq": first})
	}
	for _, f := range files {
		br := bufio.NewReaderSize(f, 1<<20)
		for {
			line, err := br.ReadBytes('\n')
			if n := lineSeq(line); n > 0 {
				if n > snap {
					break
				}
				if n >= from {
					if _, werr := w.Write(line); werr != nil {
						return
					}
				}
			}
			if err != nil {
				break
			}
		}
	}
	banner(map[string]any{"relay": "live", "upto": snap})
	if w.Flush() != nil {
		return
	}
	for {
		select {
		case <-c.done:
			return
		case line := <-c.q:
			if line == nil {
				w.Flush()
				return
			}
			c.bytes.Add(-int64(len(line)))
			if _, err := w.Write(line); err != nil {
				return
			}
			// Flush whenever nothing else is waiting.
			if len(c.q) == 0 && w.Flush() != nil {
				return
			}
		}
	}
}

// readLine reads one newline-terminated line, failing past max bytes.
func readLine(br *bufio.Reader, max int) ([]byte, error) {
	var buf []byte
	for {
		part, err := br.ReadSlice('\n')
		buf = append(buf, part...)
		if len(buf) > max {
			return nil, errors.New("line too long")
		}
		if err == nil {
			return bytes.TrimRight(buf, "\r\n"), nil
		}
		if err != bufio.ErrBufferFull {
			return nil, err
		}
	}
}

func (s *server) handleInput(c *client, line []byte) {
	line = bytes.TrimSpace(line)
	if len(line) == 0 {
		return
	}
	if line[0] != '{' || !json.Valid(line) {
		s.sendTo(c, map[string]any{"relay": "rejected", "reason": "input must be one JSON object per line"})
		return
	}
	var p struct {
		Type           string `json:"type"`
		PermissionMode string `json:"permission_mode"`
		RequestID      string `json:"request_id"`
		Request        struct {
			Subtype  string         `json:"subtype"`
			Mode     string         `json:"mode"`
			Model    string         `json:"model"`
			Settings map[string]any `json:"settings"`
		} `json:"request"`
		Response struct {
			RequestID string `json:"request_id"`
		} `json:"response"`
	}
	if json.Unmarshal(line, &p) != nil {
		s.sendTo(c, map[string]any{"relay": "rejected", "reason": "input must be one JSON object per line"})
		return
	}
	switch p.Type {
	case "control_response":
		rid := p.Response.RequestID
		s.mu.Lock()
		_, ok := s.pending[rid]
		if ok {
			delete(s.pending, rid)
			s.emitRelayLocked(map[string]any{"relay": "answered", "request_id": rid, "by": c.label})
		}
		s.mu.Unlock()
		if !ok {
			s.sendTo(c, map[string]any{"relay": "dropped_answer", "request_id": rid})
			return
		}
	case "user":
		s.userInput(c, line)
		return
	case "control_request":
		s.settingInput(c, line, p.RequestID, p.Request.Subtype, p.Request.Mode, p.Request.Model, p.Request.Settings)
		return
	case "jeansh_restart":
		s.restartWith(c, p.PermissionMode)
		return
	}
	s.mu.Lock()
	running := s.state == "running"
	s.mu.Unlock()
	if running {
		s.writeClaude(line)
	}
}

// settingInput forwards the control requests a device may send: change the
// permission mode, the model or the effort, or read the settings. Anything
// else, and anything with a value that is not plain, is refused. The change
// is kept in meta when Claude answers success (see onClaudeLine).
func (s *server) settingInput(c *client, line []byte, rid, sub, mode, model string, settings map[string]any) {
	reject := func(why string) {
		s.sendTo(c, map[string]any{"relay": "rejected", "request_id": rid, "reason": why})
	}
	req := settingReq{by: c.label}
	switch sub {
	case "set_permission_mode":
		if !permModes[mode] {
			reject("unknown permission mode")
			return
		}
		req.kind, req.value = "permission_mode", mode
	case "set_model":
		if !modelRe.MatchString(model) {
			reject("unknown model")
			return
		}
		req.kind, req.value = "model", model
	case "apply_flag_settings":
		if len(settings) != 1 {
			reject("only effortLevel can be changed")
			return
		}
		v, has := settings["effortLevel"]
		if !has {
			reject("only effortLevel can be changed")
			return
		}
		lv, isStr := v.(string)
		if v != nil && (!isStr || !effortOK[lv]) {
			reject("unknown effort level")
			return
		}
		req.kind, req.value = "effort", lv
	case "get_settings":
	default:
		reject("this control request is not forwarded")
		return
	}
	if rid == "" {
		reject("a control request needs a request_id")
		return
	}
	s.mu.Lock()
	if s.state != "running" {
		st := s.state
		s.mu.Unlock()
		reject("claude is " + st + ": change it once it is running")
		return
	}
	if req.kind != "" {
		s.reqs[rid] = req
	}
	s.mu.Unlock()
	s.writeClaude(line)
}

// restartWith switches Claude to permission mode perm by starting it again
// with --resume: what Bypass needs, since Claude only takes it live in a
// process started with it. Refused while a turn runs or an ask is pending,
// like a sleep. A sleeping agent just takes the mode for its next start.
func (s *server) restartWith(c *client, perm string) {
	if !permModes[perm] {
		s.sendTo(c, map[string]any{"relay": "rejected", "reason": "unknown permission mode"})
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	switch s.state {
	case "sleeping", "waking":
		s.meta.PermMode = perm
		writeMeta(s.dir, s.meta)
		s.emitRelayLocked(map[string]any{"relay": "settings_changed", "by": c.label, "permission_mode": perm})
		return
	case "running":
	default:
		s.sendToLocked(c, map[string]any{"relay": "rejected", "reason": "claude is " + s.state})
		return
	}
	if why := s.sleepable(); why != "" {
		s.sendToLocked(c, map[string]any{"relay": "rejected", "reason": why})
		return
	}
	s.meta.PermMode = perm
	writeMeta(s.dir, s.meta)
	s.restartReq, s.restartBy = true, c.label
	s.emitRelayLocked(map[string]any{"relay": "settings_changed", "by": c.label, "permission_mode": perm})
	s.beginSleepLocked()
}

// userInput logs a user message for every device and gets it to claude
// exactly once: straight away, or queued while the child sleeps or wakes.
func (s *server) userInput(c *client, line []byte) {
	ev := map[string]any{"relay": "user", "by": c.label}
	if len(line) <= userEchoLimit {
		ev["message"] = json.RawMessage(line)
	} else {
		ev["truncated"] = true
	}
	s.mu.Lock()
	if s.stopping.Load() || s.state == "exited" {
		s.mu.Unlock()
		s.sendTo(c, map[string]any{"relay": "rejected", "reason": "claude is not running; start --resume brings it back"})
		return
	}
	s.emitRelayLocked(ev)
	s.lastActive = time.Now()
	switch s.state {
	case "running":
		s.turnActive = true
		s.mu.Unlock()
		s.writeClaude(line)
	case "sleeping":
		s.queue = append(s.queue, append([]byte(nil), line...))
		if !s.childAlive { // fully asleep: wake it
			s.setStateLocked("waking")
			s.emitRelayLocked(map[string]any{"relay": "waking"})
			go s.wake()
		}
		s.mu.Unlock()
	default: // waking
		s.queue = append(s.queue, append([]byte(nil), line...))
		s.mu.Unlock()
	}
}

// ---- sleep and wake ----------------------------------------------------------

func (s *server) setStateLocked(st string) {
	s.state = st
	s.meta.State = st
	writeMeta(s.dir, s.meta)
}

// idleLocked: the turn is finished, nothing waits for an answer, and nothing
// has happened for the idle time (never when idle is 0).
func (s *server) idleLocked() bool {
	return s.idle > 0 && s.sleepable() == "" && time.Since(s.lastActive) >= s.idle
}

// sleepable says why the agent cannot sleep now, "" when it can.
func (s *server) sleepable() string {
	switch {
	case s.state != "running" || !s.childAlive:
		return "not running"
	case len(s.pending) > 0:
		return "a permission ask is pending"
	case s.turnActive:
		return "a turn is in progress"
	}
	return ""
}

// beginSleepLocked closes claude's stdin (TERM, then KILL if it lingers).
// Relay, socket, log and clients stay; `sleeping` is announced once the child
// is gone, so a client that sees it knows the memory is free.
func (s *server) beginSleepLocked() {
	s.sleepReq = true
	s.setStateLocked("sleeping")
	s.childMu.Lock()
	cmd, done := s.child, s.childDone
	s.childMu.Unlock()
	s.closeStdin()
	for _, st := range []struct {
		after time.Duration
		sig   syscall.Signal
	}{{stdinGrace, syscall.SIGTERM}, {stdinGrace + termGrace, syscall.SIGKILL}} {
		st := st
		time.AfterFunc(st.after, func() {
			select {
			case <-done: // already gone; a later child must not be touched
			default:
				syscall.Kill(-cmd.Process.Pid, st.sig)
			}
		})
	}
}

// trySleep serves `jeansh-agent sleep`: sleep now if the agent is idle.
func (s *server) trySleep() map[string]any {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.state == "sleeping" {
		return map[string]any{"ok": true, "state": "sleeping", "already": true}
	}
	if why := s.sleepable(); why != "" {
		return map[string]any{"ok": false, "state": s.state, "error": why}
	}
	s.beginSleepLocked()
	return map[string]any{"ok": true, "state": "sleeping"}
}

// wake brings the child back with --resume and hands it the queued messages,
// each once and in order.
func (s *server) wake() {
	if err := s.startChild(true); err != nil {
		s.mu.Lock()
		n := len(s.queue)
		s.queue = nil
		s.setStateLocked("exited")
		s.emitRelayLocked(map[string]any{"relay": "wake_failed", "error": err.Error(), "lost_messages": n})
		s.mu.Unlock()
		return
	}
	for {
		s.mu.Lock()
		if len(s.queue) == 0 {
			s.setStateLocked("running")
			s.mu.Unlock()
			return
		}
		q := s.queue
		s.queue = nil
		s.turnActive, s.lastActive = true, time.Now()
		s.mu.Unlock()
		for _, l := range q {
			s.writeClaude(l)
		}
	}
}

func (s *server) writeClaude(line []byte) {
	s.stdinMu.Lock()
	defer s.stdinMu.Unlock()
	if s.stdinClosed {
		return
	}
	buf := make([]byte, 0, len(line)+1)
	buf = append(append(buf, line...), '\n')
	s.stdin.Write(buf)
}

func (s *server) closeStdin() {
	s.stdinMu.Lock()
	defer s.stdinMu.Unlock()
	if !s.stdinClosed {
		s.stdinClosed = true
		s.stdin.Close()
	}
}

// ---- finding claude --------------------------------------------------------

// findClaude mirrors the app's finder (claude_chat.dart _findClaude): PATH,
// the usual install folders, then the login shell's PATH. An SSH exec channel
// has a bare PATH, which is why the folders are tried by hand.
func findClaude() (string, error) {
	if p, err := exec.LookPath("claude"); err == nil && filepath.IsAbs(p) {
		return p, nil
	}
	h := home()
	for _, p := range []string{
		filepath.Join(h, ".local", "bin", "claude"),
		filepath.Join(h, ".claude", "local", "claude"),
		"/opt/homebrew/bin/claude", "/usr/local/bin/claude",
		filepath.Join(h, ".bun", "bin", "claude"),
	} {
		if isExec(p) {
			return p, nil
		}
	}
	if sh := os.Getenv("SHELL"); sh != "" {
		cmd := exec.Command(sh, "-lc", "command -v claude")
		cmd.Stdin = nil
		done := make(chan []byte, 1)
		go func() { b, _ := cmd.Output(); done <- b }()
		select {
		case b := <-done:
			lines := strings.Split(strings.TrimSpace(string(b)), "\n")
			if p := strings.TrimSpace(lines[len(lines)-1]); filepath.IsAbs(p) && isExec(p) {
				return p, nil
			}
		case <-time.After(10 * time.Second):
			cmd.Process.Kill()
		}
	}
	return "", errors.New("Claude Code is not installed on this host (looked on PATH, in ~/.local/bin, ~/.claude/local and the usual package managers)")
}

func isExec(p string) bool {
	st, err := os.Stat(p)
	return err == nil && !st.IsDir() && st.Mode()&0o111 != 0
}

func claudeVersion(claude string) string {
	cmd := exec.Command(claude, "--version")
	done := make(chan []byte, 1)
	go func() { b, _ := cmd.Output(); done <- b }()
	select {
	case b := <-done:
		return strings.TrimSpace(string(b))
	case <-time.After(5 * time.Second):
		cmd.Process.Kill()
		return ""
	}
}
