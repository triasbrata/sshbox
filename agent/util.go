package main

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

var idRe = regexp.MustCompile(`^[a-z0-9-]{1,64}$`)

func validID(s string) bool { return idRe.MatchString(s) }

func home() string {
	if h := os.Getenv("HOME"); h != "" {
		return h
	}
	h, _ := os.UserHomeDir()
	return h
}

func stateRoot() string  { return filepath.Join(home(), ".local", "state", "jeansh") }
func agentsRoot() string { return filepath.Join(stateRoot(), "agents") }
func agentDir(ws, tab string) string {
	return filepath.Join(agentsRoot(), ws, tab)
}
func wsRoot() string { return filepath.Join(home(), ".local", "share", "jeansh", "workspaces") }

func printJSON(v any) int {
	b, _ := json.Marshal(v)
	fmt.Fprintln(os.Stdout, string(b))
	return 0
}

// fail prints {"error":msg} on stdout (the app reads stdout) and returns code.
func fail(code int, format string, a ...any) int {
	msg := fmt.Sprintf(format, a...)
	printJSON(map[string]any{"error": msg})
	fmt.Fprintln(os.Stderr, "jeansh-agent:", msg)
	return code
}

func newFlags(name string) *flag.FlagSet {
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	return fs
}

func uuidV4() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err)
	}
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:])
}

func now() string { return time.Now().UTC().Format("2006-01-02T15:04:05.000Z") }

// mkPrivDirs creates dir and every missing level below base as 0700.
func mkPrivDirs(base, dir string) error {
	rel, err := filepath.Rel(base, dir)
	if err != nil || strings.HasPrefix(rel, "..") {
		return errors.New("bad dir")
	}
	cur := base
	if err := os.MkdirAll(base, 0o700); err != nil {
		return err
	}
	if err := os.Chmod(base, 0o700); err != nil {
		return err
	}
	if rel == "." {
		return nil
	}
	for _, p := range strings.Split(rel, string(filepath.Separator)) {
		cur = filepath.Join(cur, p)
		if err := os.Mkdir(cur, 0o700); err != nil && !os.IsExist(err) {
			return err
		}
		if err := os.Chmod(cur, 0o700); err != nil {
			return err
		}
	}
	return nil
}

// writeFileAtomic writes data to path via a 0600 temp file and a rename.
func writeFileAtomic(path string, data []byte) error {
	tmp := fmt.Sprintf("%s.tmp-%d-%x", path, os.Getpid(), time.Now().UnixNano())
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		f.Close()
		os.Remove(tmp)
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
		os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		os.Remove(tmp)
		return err
	}
	return nil
}

// lockFile takes an exclusive flock on path (created 0600). With nonblock it
// reports ok=false instead of waiting when somebody else holds it.
func lockFile(path string, nonblock bool) (f *os.File, ok bool, err error) {
	f, err = os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return nil, false, err
	}
	how := syscall.LOCK_EX
	if nonblock {
		how |= syscall.LOCK_NB
	}
	if err := syscall.Flock(int(f.Fd()), how); err != nil {
		f.Close()
		if err == syscall.EWOULDBLOCK {
			return nil, false, nil
		}
		return nil, false, err
	}
	return f, true, nil
}

// agentRunning reports whether a daemon holds the agent's lock.
func agentRunning(dir string) bool {
	if _, err := os.Stat(filepath.Join(dir, "lock")); err != nil {
		return false
	}
	f, ok, err := lockFile(filepath.Join(dir, "lock"), true)
	if err != nil {
		return false
	}
	if ok {
		f.Close()
		return false
	}
	return true
}

// expandHome turns a leading ~ into $HOME.
func expandHome(p string) string {
	if p == "~" {
		return home()
	}
	if strings.HasPrefix(p, "~/") {
		return filepath.Join(home(), p[2:])
	}
	return p
}

type meta struct {
	Ws            string `json:"ws"`
	Tab           string `json:"tab"`
	SessionID     string `json:"session_id"`
	Cwd           string `json:"cwd"`
	Name          string `json:"name,omitempty"`
	Model         string `json:"model,omitempty"`
	PermMode      string `json:"permission_mode,omitempty"`
	Effort        string `json:"effort,omitempty"`
	Started       string `json:"started"`
	ClaudeVersion string `json:"claude_version,omitempty"`
	Pid           int    `json:"pid,omitempty"`
	ClaudePid     int    `json:"claude_pid,omitempty"`
	State         string `json:"state,omitempty"` // running | sleeping | waking | exited
	Idle          string `json:"idle,omitempty"`  // sleep after this long idle ("0s" = never)
	Exited        bool   `json:"exited,omitempty"`
	ExitCode      *int   `json:"exit_code,omitempty"`
}

func readMeta(dir string) (*meta, error) {
	b, err := os.ReadFile(filepath.Join(dir, "meta.json"))
	if err != nil {
		return nil, err
	}
	var m meta
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, err
	}
	return &m, nil
}

func writeMeta(dir string, m *meta) error {
	b, _ := json.MarshalIndent(m, "", " ")
	return writeFileAtomic(filepath.Join(dir, "meta.json"), append(b, '\n'))
}
