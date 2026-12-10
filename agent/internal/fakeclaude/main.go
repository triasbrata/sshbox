// fakeclaude is a stand-in for `claude -p --input-format stream-json ...` used
// by jeansh-agent's tests. Triggers in a user message:
//
//	ASK     ask can_use_tool (Write) and act on the answer
//	CANCEL  ask can_use_tool, then cancel it
//	MANY    print 5000 small lines
//	BIG     print 40 lines of ~256 KB each
//	RECALL  answer with every message remembered so far (kept across --resume)
//	EXIT3   exit with code 3
//
// FAKE_CLAUDE_STATE (a folder) holds <session>.txt (memory) and
// responses.log (every control_response received, one JSON per line).
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"
)

var (
	outMu sync.Mutex
	sid   string
)

func emit(v any) {
	b, _ := json.Marshal(v)
	outMu.Lock()
	os.Stdout.Write(append(b, '\n'))
	outMu.Unlock()
}

func main() {
	args := os.Args[1:]
	if len(args) > 0 && (args[0] == "agents" || args[0] == "stop") {
		subcommand(args)
		return
	}
	for _, a := range args {
		if a == "--version" {
			fmt.Println("9.9.9 (fake)")
			return
		}
	}
	state := os.Getenv("FAKE_CLAUDE_STATE")
	if args0 := os.Getenv("FAKE_CLAUDE_ARGS"); args0 != "" {
		os.WriteFile(args0, []byte(strings.Join(args, "\n")+"\ncwd="+mustWd()+"\n"), 0o600)
	}
	for i, a := range args {
		if (a == "--session-id" || a == "--resume") && i+1 < len(args) {
			sid = args[i+1]
		}
	}
	initSID := sid
	if o := os.Getenv("FAKE_CLAUDE_INIT_SID"); o != "" {
		initSID = o
	}
	var memory []string
	memFile := ""
	if state != "" {
		memFile = state + "/" + sid + ".txt"
		if b, err := os.ReadFile(memFile); err == nil {
			memory = strings.Split(strings.TrimRight(string(b), "\n"), "\n")
		}
	}
	remember := func(t string) {
		memory = append(memory, t)
		if memFile != "" {
			os.WriteFile(memFile, []byte(strings.Join(memory, "\n")+"\n"), 0o600)
		}
	}

	responses := make(map[string]chan string)
	var rmu sync.Mutex
	nreq := 0
	ask := func() (string, chan string) {
		rmu.Lock()
		nreq++
		id := fmt.Sprintf("req-%d", nreq)
		ch := make(chan string, 4)
		responses[id] = ch
		rmu.Unlock()
		emit(map[string]any{"type": "control_request", "request_id": id, "request": map[string]any{
			"subtype": "can_use_tool", "tool_name": "Write", "input": map[string]any{"file_path": "x.txt", "content": "hi"}}})
		return id, ch
	}
	result := func(text string) {
		emit(map[string]any{"type": "assistant", "session_id": sid, "message": map[string]any{
			"role": "assistant", "content": []any{map[string]any{"type": "text", "text": text}}}})
		emit(map[string]any{"type": "result", "subtype": "success", "session_id": sid, "result": text})
	}

	r := bufio.NewReaderSize(os.Stdin, 1<<20)
	started := false
	for {
		line, err := r.ReadBytes('\n')
		if len(line) > 0 {
			var m struct {
				Type     string                `json:"type"`
				Message  struct{ Content any } `json:"message"`
				Response struct {
					RequestID string         `json:"request_id"`
					Response  map[string]any `json:"response"`
				} `json:"response"`
			}
			if json.Unmarshal(line, &m) == nil {
				switch m.Type {
				case "control_response":
					if state != "" {
						f, _ := os.OpenFile(state+"/responses.log", os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
						f.Write(line)
						f.Close()
					}
					rmu.Lock()
					ch := responses[m.Response.RequestID]
					rmu.Unlock()
					if ch != nil {
						b, _ := m.Response.Response["behavior"].(string)
						ch <- b
					}
				case "user":
					text, _ := m.Message.Content.(string)
					if !started {
						started = true
						emit(map[string]any{"type": "system", "subtype": "init", "session_id": initSID, "model": "fake"})
					}
					remember(text)
					go handle(text, memory, ask, result)
				}
			}
		}
		if err != nil {
			return
		}
	}
}

func handle(text string, memory []string, ask func() (string, chan string), result func(string)) {
	switch {
	case strings.Contains(text, "EXIT3"):
		os.Exit(3)
	case strings.Contains(text, "SLOW"):
		time.Sleep(1500 * time.Millisecond)
		result("slow done")
	case strings.Contains(text, "MANY"):
		for i := 0; i < 5000; i++ {
			emit(map[string]any{"type": "assistant", "n": i})
		}
		result("many done")
	case strings.Contains(text, "BIG"):
		blob := strings.Repeat("x", 256<<10)
		for i := 0; i < 40; i++ {
			emit(map[string]any{"type": "assistant", "n": i, "blob": blob})
		}
		result("big done")
	case strings.Contains(text, "RECALL"):
		result("memory: " + strings.Join(memory, " | "))
	case strings.Contains(text, "CANCEL"):
		id, _ := ask()
		time.Sleep(50 * time.Millisecond)
		emit(map[string]any{"type": "control_cancel_request", "request_id": id})
		result("cancelled")
	case strings.Contains(text, "ASK"):
		id, ch := ask()
		_ = id
		select {
		case b := <-ch:
			if b == "allow" {
				result("allowed")
			} else {
				result("denied")
			}
		case <-time.After(60 * time.Second):
			result("timeout")
		}
	default:
		result("echo: " + text)
	}
}

func mustWd() string { d, _ := os.Getwd(); return d }

// subcommand fakes `claude agents --json --all [--cwd P]` and `claude stop ID`
// over the JSON array in $FAKE_CLAUDE_AGENTS. A stop turns the entry into a
// stopped one (no status) and is recorded in $FAKE_CLAUDE_STATE/stops.log.
func subcommand(args []string) {
	file := os.Getenv("FAKE_CLAUDE_AGENTS")
	b, err := os.ReadFile(file)
	if err != nil {
		fmt.Fprintln(os.Stderr, "no agents file")
		os.Exit(1)
	}
	var rows []map[string]any
	json.Unmarshal(b, &rows)
	if args[0] == "agents" {
		cwd := ""
		for i, a := range args {
			if a == "--cwd" && i+1 < len(args) {
				cwd = args[i+1]
			}
		}
		out := []map[string]any{}
		for _, r := range rows {
			if c, _ := r["cwd"].(string); cwd == "" || strings.HasPrefix(c, cwd) {
				out = append(out, r)
			}
		}
		b, _ := json.Marshal(out)
		fmt.Println(string(b))
		return
	}
	if len(args) < 2 {
		os.Exit(2)
	}
	for _, r := range rows {
		if r["id"] == args[1] {
			delete(r, "status")
			r["state"] = "stopped"
		}
	}
	b, _ = json.Marshal(rows)
	os.WriteFile(file, b, 0o600)
	if st := os.Getenv("FAKE_CLAUDE_STATE"); st != "" {
		f, _ := os.OpenFile(st+"/stops.log", os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		fmt.Fprintln(f, args[1])
		f.Close()
	}
}
