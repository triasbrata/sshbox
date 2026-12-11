package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"unicode"
	"unicode/utf16"
)

const (
	searchDefaultLimit = 50
	searchSnippetRunes = 160
	searchMaxLine      = 64 << 20 // a transcript line longer than this is skipped
	searchMaxMatches   = 24
)

// searchTab is one agent tab with a session, with the names a hit carries.
type searchTab struct {
	ws, wsName     string
	project, pName string
	pPath          string
	tab, tabName   string
	session, model string
	updated        string
}

type searchHit struct {
	Ws          string   `json:"ws"`
	WsName      string   `json:"ws_name"`
	Project     string   `json:"project"`
	ProjectName string   `json:"project_name"`
	Tab         string   `json:"tab"`
	TabName     string   `json:"tab_name"`
	Session     string   `json:"session"`
	Model       string   `json:"model"`
	Path        string   `json:"path"`
	UUID        string   `json:"uuid"`
	Role        string   `json:"role"`
	Time        string   `json:"time"`
	Snippet     string   `json:"snippet"`
	Match       [][2]int `json:"match"`
}

// cmdSearch: search [--ws W] [--limit N] [--] <query>. Prints one JSON line per
// hit, newest first, then {"done":true,"scanned":n,"truncated":bool}. It only
// ever reads: workspace files and Claude's transcripts.
func cmdSearch(args []string) int {
	fs := newFlags("search")
	wsFilter := fs.String("ws", "", "")
	limit := fs.Int("limit", searchDefaultLimit, "")
	if err := fs.Parse(args); err != nil {
		return fail(exitUsage, "search: %v", err)
	}
	if *wsFilter != "" && !validID(*wsFilter) {
		return fail(exitUsage, "search: --ws must match [a-z0-9-]{1,64}")
	}
	if *limit < 1 || *limit > 1000 {
		return fail(exitUsage, "search: --limit must be 1..1000")
	}
	words := strings.Fields(strings.Join(fs.Args(), " "))
	if len(words) == 0 {
		return fail(exitUsage, "search: a query is required")
	}
	for i := range words {
		words[i] = foldString(words[i])
	}

	tabs := searchTabs(*wsFilter)
	col := &collector{limit: *limit}
	var scanned int
	var smu sync.Mutex

	// metadata hits first: they need no transcript
	for _, t := range tabs {
		if h, ok := metaHit(t, words); ok {
			col.add(h)
		}
	}
	jobs := make(chan searchTab)
	var wg sync.WaitGroup
	for i := 0; i < runtime.NumCPU() && i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for t := range jobs {
				p := findTranscript(t)
				if p == "" {
					continue
				}
				if scanTranscript(p, t, words, col) {
					smu.Lock()
					scanned++
					smu.Unlock()
				}
			}
		}()
	}
	for _, t := range tabs {
		jobs <- t
	}
	close(jobs)
	wg.Wait()

	hits, truncated := col.result()
	w := bufio.NewWriter(os.Stdout)
	enc := json.NewEncoder(w)
	for _, h := range hits {
		enc.Encode(h)
	}
	enc.Encode(map[string]any{"done": true, "scanned": scanned, "truncated": truncated})
	w.Flush()
	return 0
}

// searchTabs lists every tab with a session in the workspace files.
func searchTabs(only string) []searchTab {
	var out []searchTab
	entries, _ := os.ReadDir(wsRoot())
	for _, e := range entries {
		n := e.Name()
		if e.IsDir() || filepath.Ext(n) != ".json" || !validID(n[:len(n)-5]) {
			continue
		}
		if only != "" && n[:len(n)-5] != only {
			continue
		}
		b, err := os.ReadFile(filepath.Join(wsRoot(), n))
		if err != nil {
			continue
		}
		up, ok := upgradeStored(b)
		if !ok {
			continue
		}
		var d wsDoc
		if json.Unmarshal(up, &d) != nil {
			continue
		}
		for _, p := range d.Projects {
			for _, t := range p.Tabs {
				if t.Session == nil || !validSession(*t.Session) {
					continue
				}
				model := ""
				if t.Model != nil {
					model = *t.Model
				}
				out = append(out, searchTab{ws: d.ID, wsName: d.Name, project: p.ID, pName: p.Name,
					pPath: p.Path, tab: t.ID, tabName: t.Name, session: *t.Session, model: model, updated: d.Updated})
			}
		}
	}
	return out
}

func claudeConfigDir() string {
	if d := os.Getenv("CLAUDE_CONFIG_DIR"); d != "" {
		return d
	}
	return filepath.Join(home(), ".claude")
}

// findTranscript locates <session>.jsonl: first under the folder Claude Code
// names after the project's path, then by looking for the id in every folder.
func findTranscript(t searchTab) string {
	root := filepath.Join(claudeConfigDir(), "projects")
	cwd := t.pPath
	if cwd == "~" {
		cwd = home()
	} else if strings.HasPrefix(cwd, "~/") {
		cwd = filepath.Join(home(), cwd[2:])
	}
	enc := strings.Map(func(r rune) rune {
		if r < 128 && (unicode.IsLetter(r) || unicode.IsDigit(r)) {
			return r
		}
		return '-'
	}, cwd)
	for _, c := range []string{enc, strings.TrimRight(enc, "-")} {
		p := filepath.Join(root, c, t.session+".jsonl")
		if st, err := os.Stat(p); err == nil && st.Mode().IsRegular() {
			return p
		}
	}
	m, _ := filepath.Glob(filepath.Join(root, "*", t.session+".jsonl"))
	for _, p := range m {
		if st, err := os.Stat(p); err == nil && st.Mode().IsRegular() {
			return p
		}
	}
	return ""
}

// ---- matching ---------------------------------------------------------------

func foldRune(r rune) rune { return unicode.ToLower(r) }

func foldString(s string) string { return strings.Map(foldRune, s) }

func foldRunes(rs []rune) []rune {
	f := make([]rune, len(rs))
	for i, r := range rs {
		f[i] = foldRune(r)
	}
	return f
}

// metaHit: every word occurs in the names, model or folder of the tab.
func metaHit(t searchTab, words []string) (searchHit, bool) {
	hay := foldString(strings.Join([]string{t.wsName, t.pName, t.tabName, t.model, t.pPath}, "\n"))
	for _, w := range words {
		if !strings.Contains(hay, w) {
			return searchHit{}, false
		}
	}
	snippet := t.wsName + " › " + t.pName + " › " + t.tabName
	rs := collapse([]rune(snippet))
	h := t.base()
	h.Role, h.UUID, h.Time = "meta", "", t.updated
	h.Snippet = string(rs)
	h.Match = matchRanges(rs, foldRunes(rs), words, 0, len(rs))
	if h.Match == nil {
		h.Match = [][2]int{}
	}
	return h, true
}

func (t searchTab) base() searchHit {
	return searchHit{Ws: t.ws, WsName: t.wsName, Project: t.project, ProjectName: t.pName,
		Tab: t.tab, TabName: t.tabName, Session: t.session, Model: t.model, Path: t.pPath}
}

// collapse turns every run of whitespace into one space and trims the ends.
func collapse(rs []rune) []rune {
	out := make([]rune, 0, len(rs))
	space := true
	for _, r := range rs {
		if unicode.IsSpace(r) {
			if !space {
				out = append(out, ' ')
			}
			space = true
			continue
		}
		out = append(out, r)
		space = false
	}
	if n := len(out); n > 0 && out[n-1] == ' ' {
		out = out[:n-1]
	}
	return out
}

// runeIndex finds needle (already folded) in the folded hay, from 'from'.
func runeIndex(hay, needle []rune, from int) int {
	if len(needle) == 0 {
		return -1
	}
	for i := from; i+len(needle) <= len(hay); i++ {
		if hay[i] != needle[0] {
			continue
		}
		j := 1
		for j < len(needle) && hay[i+j] == needle[j] {
			j++
		}
		if j == len(needle) {
			return i
		}
	}
	return -1
}

// matchRanges returns every occurrence of every word inside rs[lo:hi], as
// [start,end) offsets in UTF-16 code units relative to lo.
func matchRanges(rs, folded []rune, words []string, lo, hi int) [][2]int {
	// prefix[i] = UTF-16 units before rune i (relative to lo)
	units := func(i int) int {
		n := 0
		for _, r := range rs[lo:i] {
			n += len(utf16.Encode([]rune{r}))
		}
		return n
	}
	var out [][2]int
	for _, w := range words {
		wr := []rune(w)
		for from := lo; len(out) < searchMaxMatches; {
			i := runeIndex(folded[:hi], wr, from)
			if i < 0 {
				break
			}
			out = append(out, [2]int{units(i), units(i + len(wr))})
			from = i + len(wr)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i][0] < out[j][0] })
	return out
}

// ---- transcript scan ----------------------------------------------------------

type tline struct {
	Type             string `json:"type"`
	UUID             string `json:"uuid"`
	Timestamp        string `json:"timestamp"`
	IsMeta           bool   `json:"isMeta"`
	IsSidechain      bool   `json:"isSidechain"`
	IsCompactSummary bool   `json:"isCompactSummary"`
	Message          struct {
		Role    string          `json:"role"`
		Content json.RawMessage `json:"content"`
	} `json:"message"`
}

// injected prefixes of "user" text that the user did not type
var injected = []string{"<command-name>", "<command-message>", "<command-args>", "<local-command-",
	"<system-reminder>", "<user-prompt-submit-hook>", "Caveat: The messages below were generated by the user while running local commands"}

func isInjected(s string) bool {
	s = strings.TrimLeft(s, " \t\r\n")
	for _, p := range injected {
		if strings.HasPrefix(s, p) {
			return true
		}
	}
	return false
}

// messageText is the conversation text of a line: a user's own words or an
// assistant's text blocks, never tool results, tool calls or thinking.
func messageText(l *tline) (string, bool) {
	if l.IsMeta || l.IsSidechain || l.IsCompactSummary {
		return "", false
	}
	if l.Type != "user" && l.Type != "assistant" {
		return "", false
	}
	c := bytes.TrimSpace(l.Message.Content)
	if len(c) == 0 {
		return "", false
	}
	if c[0] == '"' {
		var s string
		if json.Unmarshal(c, &s) != nil || (l.Type == "user" && isInjected(s)) {
			return "", false
		}
		return s, s != ""
	}
	var blocks []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(c, &blocks) != nil {
		return "", false
	}
	var parts []string
	for _, b := range blocks {
		if b.Type != "text" || b.Text == "" {
			continue
		}
		if l.Type == "user" && isInjected(b.Text) {
			continue
		}
		parts = append(parts, b.Text)
	}
	if len(parts) == 0 {
		return "", false
	}
	return strings.Join(parts, "\n"), true
}

// prefilter is a cheap test on the raw line: can it hold the first word?
// ASCII-only words are searched case-insensitively without allocating; words
// that JSON might escape, or non-ASCII ones, skip the filter.
func makePrefilter(words []string) func([]byte) bool {
	pick := ""
	for _, w := range words {
		ok := w != ""
		for i := 0; i < len(w); i++ {
			c := w[i]
			if c >= 0x80 || c == '"' || c == '\\' || c < 0x20 {
				ok = false
				break
			}
		}
		if ok && len(w) > len(pick) {
			pick = w
		}
	}
	if pick == "" {
		return func(line []byte) bool { return true }
	}
	lo := []byte(pick)
	up := bytes.ToUpper(lo)
	return func(line []byte) bool {
		for i := 0; i+len(lo) <= len(line); {
			j := indexByte2(line[i:], lo[0], up[0])
			if j < 0 {
				return false
			}
			i += j
			if i+len(lo) > len(line) {
				return false
			}
			k := 1
			for k < len(lo) && (line[i+k] == lo[k] || line[i+k] == up[k]) {
				k++
			}
			if k == len(lo) {
				return true
			}
			i++
		}
		return false
	}
}

func indexByte2(b []byte, c1, c2 byte) int {
	if c1 == c2 {
		return bytes.IndexByte(b, c1)
	}
	i := bytes.IndexByte(b, c1)
	if i < 0 {
		return bytes.IndexByte(b, c2)
	}
	if j := bytes.IndexByte(b[:i], c2); j >= 0 {
		return j
	}
	return i
}

var (
	typeUser      = []byte(`"type":"user"`)
	typeAssistant = []byte(`"type":"assistant"`)
)

// scanTranscript streams one transcript and adds its hits; false if unreadable.
func scanTranscript(path string, t searchTab, words []string, col *collector) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	pre := makePrefilter(words)
	br := bufio.NewReaderSize(f, 1<<20)
	var acc []byte
	for {
		part, err := br.ReadSlice('\n')
		line := part
		if err == bufio.ErrBufferFull {
			acc = append(acc[:0], part...)
			for err == bufio.ErrBufferFull {
				part, err = br.ReadSlice('\n')
				if len(acc) < searchMaxLine {
					acc = append(acc, part...)
				}
			}
			line = acc
			if len(line) >= searchMaxLine {
				line = nil
			}
		}
		if len(line) > 0 && pre(line) &&
			(bytes.Contains(line, typeUser) || bytes.Contains(line, typeAssistant)) {
			searchLine(line, t, words, col)
		}
		if err != nil {
			if err != io.EOF {
				return true
			}
			return true
		}
	}
}

func searchLine(line []byte, t searchTab, words []string, col *collector) {
	var l tline
	if json.Unmarshal(line, &l) != nil {
		return
	}
	text, ok := messageText(&l)
	if !ok {
		return
	}
	rs := collapse([]rune(text))
	folded := foldRunes(rs)
	first := -1
	for i, w := range words {
		p := runeIndex(folded, []rune(w), 0)
		if p < 0 {
			return
		}
		if i == 0 {
			first = p
		}
	}
	lo := first - 50
	if lo < 0 {
		lo = 0
	}
	hi := lo + searchSnippetRunes
	if hi > len(rs) {
		hi = len(rs)
		if lo = hi - searchSnippetRunes; lo < 0 {
			lo = 0
		}
	}
	h := t.base()
	h.UUID, h.Role, h.Time = l.UUID, l.Type, l.Timestamp
	h.Snippet = string(rs[lo:hi])
	h.Match = matchRanges(rs, folded, words, lo, hi)
	if h.Match == nil {
		h.Match = [][2]int{}
	}
	col.add(h)
}

// collector keeps the newest hits, up to the limit, and knows if it dropped any.
type collector struct {
	mu        sync.Mutex
	limit     int
	hits      []searchHit
	truncated bool
}

func (c *collector) add(h searchHit) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.hits = append(c.hits, h)
	if len(c.hits) >= 4*c.limit+16 {
		c.trimLocked()
	}
}

func (c *collector) trimLocked() {
	sort.SliceStable(c.hits, func(i, j int) bool { return c.hits[i].Time > c.hits[j].Time })
	if len(c.hits) > c.limit {
		c.hits = c.hits[:c.limit]
		c.truncated = true
	}
}

func (c *collector) result() ([]searchHit, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.trimLocked()
	return c.hits, c.truncated
}
