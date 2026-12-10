package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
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
		os.Stdout.Write(bytes.TrimSpace(b))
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
		docs = append(docs, json.RawMessage(bytes.TrimSpace(b)))
	}
	return printJSON(map[string]any{"workspaces": docs})
}

type wsTab struct {
	ID      string  `json:"id"`
	Name    string  `json:"name"`
	Session *string `json:"session"`
	Model   *string `json:"model,omitempty"`
}

type wsDoc struct {
	V       int     `json:"v"`
	ID      string  `json:"id"`
	Name    string  `json:"name"`
	Folder  string  `json:"folder"`
	Tabs    []wsTab `json:"tabs"`
	Updated string  `json:"updated"`
	By      string  `json:"by"`
}

// validateWS checks the v1 schema and returns the document to store.
func validateWS(id string, body []byte) (*wsDoc, error) {
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	var d wsDoc
	if err := dec.Decode(&d); err != nil {
		return nil, fmt.Errorf("not a workspace v1 document: %v", err)
	}
	if dec.More() {
		return nil, fmt.Errorf("trailing data after the document")
	}
	if d.V != 1 {
		return nil, fmt.Errorf("v must be 1")
	}
	if d.ID != id {
		return nil, fmt.Errorf("id in the document (%q) is not %q", d.ID, id)
	}
	if d.Name == "" || len(d.Name) > 200 {
		return nil, fmt.Errorf("name is required (at most 200 bytes)")
	}
	if d.Folder == "" || len(d.Folder) > 4096 {
		return nil, fmt.Errorf("folder is required")
	}
	if d.Tabs == nil {
		d.Tabs = []wsTab{}
	}
	seen := map[string]bool{}
	for _, t := range d.Tabs {
		if !validID(t.ID) {
			return nil, fmt.Errorf("tab id %q must match [a-z0-9-]{1,64}", t.ID)
		}
		if seen[t.ID] {
			return nil, fmt.Errorf("tab id %q twice", t.ID)
		}
		seen[t.ID] = true
		if len(t.Name) > 200 {
			return nil, fmt.Errorf("tab name too long")
		}
	}
	if len(d.By) > 200 {
		return nil, fmt.Errorf("by too long")
	}
	return &d, nil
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
