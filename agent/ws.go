package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

const maxWorkspaceBytes = 1 << 20

// Exit codes of `ws`: 2 bad input, 3 conflict, 4 not found.
const (
	exitUsage    = 2
	exitConflict = 3
	exitNotFound = 4
)

func cmdWS(args []string) int {
	if len(args) == 0 {
		return fail(exitUsage, "ws: list | get ID | put ID | delete ID")
	}
	sub, rest := args[0], args[1:]
	if sub == "list" {
		return wsList()
	}
	fs := newFlags("ws " + sub)
	ifUpdated := fs.String("if-updated", "", "")
	// the id comes first, flags after
	if len(rest) == 0 {
		return fail(exitUsage, "ws %s: missing id", sub)
	}
	id := rest[0]
	if err := fs.Parse(rest[1:]); err != nil {
		return fail(exitUsage, "ws %s: %v", sub, err)
	}
	if !validID(id) {
		return fail(exitUsage, "ws %s: id must match [a-z0-9-]{1,64}", sub)
	}
	ifSet := false
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "if-updated" {
			ifSet = true
		}
	})
	switch sub {
	case "get":
		b, err := os.ReadFile(wsPath(id))
		if err != nil {
			return fail(exitNotFound, "workspace %s not found", id)
		}
		out, ok := upgradeStored(b)
		if !ok {
			return fail(1, "workspace %s is unreadable", id)
		}
		os.Stdout.Write(out)
		fmt.Println()
		return 0
	case "put":
		return wsPut(id, *ifUpdated, ifSet)
	case "delete":
		return wsDelete(id)
	}
	return fail(exitUsage, "ws: unknown subcommand %q", sub)
}

func wsPath(id string) string { return filepath.Join(wsRoot(), id+".json") }

func wsList() int {
	entries, _ := os.ReadDir(wsRoot())
	docs := []json.RawMessage{}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	for _, e := range entries {
		n := e.Name()
		if e.IsDir() || filepath.Ext(n) != ".json" || !validID(n[:len(n)-5]) {
			continue
		}
		b, err := os.ReadFile(filepath.Join(wsRoot(), n))
		if err != nil || !json.Valid(b) {
			continue
		}
		out, ok := upgradeStored(b)
		if !ok {
			continue
		}
		docs = append(docs, json.RawMessage(out))
	}
	return printJSON(map[string]any{"workspaces": docs})
}

type wsTab struct {
	ID      string  `json:"id"`
	Name    string  `json:"name"`
	Session *string `json:"session"`
	Model   *string `json:"model,omitempty"`
	// Permission is Claude's --permission-mode for this tab, kept so a resumed
	// agent starts the same way. Absent means the default.
	Permission *string `json:"permission,omitempty"`
}

var permissionModes = map[string]bool{"default": true, "acceptEdits": true, "plan": true, "bypassPermissions": true}

// wsProject is a folder with its tabs; a workspace holds any number of them,
// from anywhere on the host.
type wsProject struct {
	ID   string  `json:"id"`
	Name string  `json:"name"`
	Path string  `json:"path"`
	Tabs []wsTab `json:"tabs"`
}

// wsDoc is schema v2, the only shape ws get / list / put ever return.
type wsDoc struct {
	V        int         `json:"v"`
	ID       string      `json:"id"`
	Name     string      `json:"name"`
	Projects []wsProject `json:"projects"`
	Updated  string      `json:"updated"`
	By       string      `json:"by"`
}

// wsDocV1 is the older one-folder shape, still accepted on put and read.
type wsDocV1 struct {
	V       int     `json:"v"`
	ID      string  `json:"id"`
	Name    string  `json:"name"`
	Folder  string  `json:"folder"`
	Tabs    []wsTab `json:"tabs"`
	Updated string  `json:"updated"`
	By      string  `json:"by"`
}

var nonIDChars = regexp.MustCompile(`[^a-z0-9]+`)

// projectFromFolder names the single project a v1 workspace becomes.
func projectFromFolder(folder string, tabs []wsTab) wsProject {
	base := filepath.Base(strings.TrimRight(folder, "/"))
	if base == "." || base == "/" || base == "" {
		base = folder
	}
	id := strings.Trim(nonIDChars.ReplaceAllString(strings.ToLower(base), "-"), "-")
	if len(id) > 64 {
		id = strings.Trim(id[:64], "-")
	}
	if id == "" {
		id = "project"
	}
	name := base
	if len(name) > 200 {
		name = name[:200]
	}
	if tabs == nil {
		tabs = []wsTab{}
	}
	return wsProject{ID: id, Name: name, Path: folder, Tabs: tabs}
}

func (d1 *wsDocV1) upgrade() *wsDoc {
	return &wsDoc{V: 2, ID: d1.ID, Name: d1.Name, Updated: d1.Updated, By: d1.By,
		Projects: []wsProject{projectFromFolder(d1.Folder, d1.Tabs)}}
}

// upgradeStored returns a stored file as v2 JSON, converting a v1 file.
func upgradeStored(b []byte) ([]byte, bool) {
	var probe struct {
		V int `json:"v"`
	}
	if json.Unmarshal(b, &probe) != nil {
		return nil, false
	}
	if probe.V != 1 {
		return bytes.TrimSpace(b), true
	}
	var d1 wsDocV1
	if json.Unmarshal(b, &d1) != nil {
		return nil, false
	}
	out, _ := json.Marshal(d1.upgrade())
	return out, true
}

// validPath: an absolute folder or one relative to the login home (~, ~/x).
func validPath(p string) bool {
	if p == "" || len(p) > 4096 || strings.ContainsRune(p, 0) {
		return false
	}
	return p == "~" || strings.HasPrefix(p, "~/") || strings.HasPrefix(p, "/")
}

func decodeStrict(body []byte, v any) error {
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		return err
	}
	if dec.More() {
		return fmt.Errorf("trailing data after the document")
	}
	return nil
}

// validateWS accepts schema v1 or v2 and returns the v2 document to store.
func validateWS(id string, body []byte) (*wsDoc, error) {
	var probe struct {
		V int `json:"v"`
	}
	if err := json.Unmarshal(body, &probe); err != nil {
		return nil, fmt.Errorf("not a workspace document: %v", err)
	}
	var d *wsDoc
	switch probe.V {
	case 1:
		var d1 wsDocV1
		if err := decodeStrict(body, &d1); err != nil {
			return nil, fmt.Errorf("not a workspace v1 document: %v", err)
		}
		if !validPath(d1.Folder) {
			return nil, fmt.Errorf("folder must be an absolute or ~-relative path")
		}
		d = d1.upgrade()
	case 2:
		d = &wsDoc{}
		if err := decodeStrict(body, d); err != nil {
			return nil, fmt.Errorf("not a workspace v2 document: %v", err)
		}
	default:
		return nil, fmt.Errorf("v must be 1 or 2")
	}
	if d.ID != id {
		return nil, fmt.Errorf("id in the document (%q) is not %q", d.ID, id)
	}
	if d.Name == "" || len(d.Name) > 200 {
		return nil, fmt.Errorf("name is required (at most 200 bytes)")
	}
	if len(d.By) > 200 {
		return nil, fmt.Errorf("by too long")
	}
	if d.Projects == nil {
		d.Projects = []wsProject{}
	}
	projects, tabIDs := map[string]bool{}, map[string]bool{}
	for i := range d.Projects {
		p := &d.Projects[i]
		if !validID(p.ID) {
			return nil, fmt.Errorf("project id %q must match [a-z0-9-]{1,64}", p.ID)
		}
		if projects[p.ID] {
			return nil, fmt.Errorf("project id %q twice", p.ID)
		}
		projects[p.ID] = true
		if p.Name == "" || len(p.Name) > 200 {
			return nil, fmt.Errorf("project %q: name is required (at most 200 bytes)", p.ID)
		}
		if !validPath(p.Path) {
			return nil, fmt.Errorf("project %q: path must be an absolute or ~-relative folder", p.ID)
		}
		if p.Tabs == nil {
			p.Tabs = []wsTab{}
		}
		for _, t := range p.Tabs {
			if !validID(t.ID) {
				return nil, fmt.Errorf("tab id %q must match [a-z0-9-]{1,64}", t.ID)
			}
			if tabIDs[t.ID] {
				return nil, fmt.Errorf("tab id %q twice in the workspace", t.ID)
			}
			tabIDs[t.ID] = true
			if len(t.Name) > 200 {
				return nil, fmt.Errorf("tab name too long")
			}
			if t.Permission != nil && !permissionModes[*t.Permission] {
				return nil, fmt.Errorf("tab %q: permission must be default, acceptEdits, plan or bypassPermissions", t.ID)
			}
		}
	}
	d.V = 2
	return d, nil
}

func wsPut(id, ifUpdated string, ifSet bool) int {
	body, err := io.ReadAll(io.LimitReader(os.Stdin, maxWorkspaceBytes+1))
	if err != nil || len(body) > maxWorkspaceBytes {
		return fail(exitUsage, "ws put: body unreadable or over 1 MiB")
	}
	d, err := validateWS(id, body)
	if err != nil {
		return fail(exitUsage, "ws put: %v", err)
	}
	if err := mkPrivDirs(filepath.Join(home(), ".local", "share", "jeansh"), wsRoot()); err != nil {
		return fail(1, "ws put: %v", err)
	}
	// One writer at a time, so check and write cannot interleave.
	lk, _, err := lockFile(filepath.Join(wsRoot(), ".lock"), false)
	if err != nil {
		return fail(1, "ws put: %v", err)
	}
	defer lk.Close()

	if ifSet {
		cur, err := os.ReadFile(wsPath(id))
		var stored struct {
			Updated string `json:"updated"`
		}
		exists := err == nil && json.Unmarshal(cur, &stored) == nil
		switch {
		case ifUpdated == "new" && exists:
			return conflict(stored.Updated)
		case ifUpdated != "new" && (!exists || stored.Updated != ifUpdated):
			return conflict(stored.Updated)
		}
	}
	// The host stamps the time, so a later put always differs from an earlier one.
	d.Updated = time.Now().UTC().Format("2006-01-02T15:04:05.000000000Z")
	b, _ := json.Marshal(d)
	if err := writeFileAtomic(wsPath(id), append(b, '\n')); err != nil {
		return fail(1, "ws put: %v", err)
	}
	os.Stdout.Write(b)
	fmt.Println()
	return 0
}

func conflict(stored string) int {
	printJSON(map[string]any{"error": "conflict", "updated": stored})
	return exitConflict
}

func wsDelete(id string) int {
	lk, _, err := lockFile(filepath.Join(wsRoot(), ".lock"), false)
	if err != nil {
		// no folder yet: nothing to delete
		return printJSON(map[string]any{"deleted": false})
	}
	defer lk.Close()
	err = os.Remove(wsPath(id))
	if err != nil && !os.IsNotExist(err) {
		return fail(1, "ws delete: %v", err)
	}
	return printJSON(map[string]any{"deleted": err == nil})
}
