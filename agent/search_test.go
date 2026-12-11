package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	sidA = "11111111-1111-4111-8111-111111111111"
	sidB = "22222222-2222-4222-8222-222222222222"
	sidC = "33333333-3333-4333-8333-333333333333"
)

func tl(kind, uuid, ts string, content any, extra string) string {
	c, _ := json.Marshal(content)
	return fmt.Sprintf(`{"type":%q,"uuid":%q,"timestamp":%q,%s"message":{"role":%q,"content":%s}}`, kind, uuid, ts, extra, kind, c)
}

func blocks(bs ...map[string]any) []map[string]any { return bs }
func text(s string) map[string]any                 { return map[string]any{"type": "text", "text": s} }

func (r *rig) transcript(dir, sid string, lines ...string) {
	r.t.Helper()
	d := filepath.Join(r.home, ".claude", "projects", dir)
	os.MkdirAll(d, 0o755)
	if err := os.WriteFile(filepath.Join(d, sid+".jsonl"), []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
		r.t.Fatal(err)
	}
}

type sHit struct {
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
	Done        bool     `json:"done"`
	Scanned     int      `json:"scanned"`
	Truncated   bool     `json:"truncated"`
}

func (r *rig) search(args ...string) ([]sHit, sHit) {
	r.t.Helper()
	out, code := r.run(nil, append([]string{"search"}, args...)...)
	if code != 0 {
		r.t.Fatalf("search %v: %d %s", args, code, out)
	}
	var hits []sHit
	var done sHit
	for _, l := range strings.Split(strings.TrimSpace(out), "\n") {
		var h sHit
		if err := json.Unmarshal([]byte(l), &h); err != nil {
			r.t.Fatalf("bad line %q: %v", l, err)
		}
		if h.Done {
			done = h
		} else {
			hits = append(hits, h)
		}
	}
	if !done.Done {
		r.t.Fatalf("no done line: %s", out)
	}
	return hits, done
}

func searchRig(t *testing.T) *rig {
	r := newRig(t)
	put := func(id, body string) {
		if _, code := r.run([]byte(body), "ws", "put", id); code != 0 {
			t.Fatalf("put %s", id)
		}
	}
	tab := func(id, name, sid, model string) string {
		return fmt.Sprintf(`{"id":%q,"name":%q,"session":%q,"model":%q}`, id, name, sid, model)
	}
	put("alpha", wsV2JSON("alpha",
		fmt.Sprintf(`{"id":"api","name":"Billing API","path":"/srv/billing","tabs":[%s,%s]}`,
			tab("t1", "refactor agent", sidA, "opus"), tab("t2", "no transcript", sidC, "haiku"))))
	// a v1 workspace on disk
	v1 := strings.Replace(wsDocJSON("legacy", "x1"), `"session":null,"model":"opus"`, `"session":"`+sidB+`","model":"sonnet"`, 1)
	wsd := filepath.Join(r.home, ".local/share/jeansh/workspaces")
	os.WriteFile(filepath.Join(wsd, "legacy.json"), []byte(v1), 0o600)

	r.transcript("-srv-billing", sidA,
		`{"type":"permission-mode","permissionMode":"default","sessionId":"x"}`,
		tl("user", "u-1", "2026-12-01T10:00:00.000Z", "Please Refactor the Invoice module", ""),
		tl("assistant", "a-0", "2026-12-01T10:00:01.000Z", blocks(map[string]any{"type": "thinking", "thinking": "secretthought about invoice"}), ""),
		tl("assistant", "a-1", "2026-12-01T10:00:02.000Z", blocks(map[string]any{"type": "tool_use", "name": "Bash", "input": map[string]any{"command": "grep toolonlyword"}}), ""),
		tl("user", "u-2", "2026-12-01T10:00:03.000Z", blocks(map[string]any{"type": "tool_result", "content": "toolresultword invoice"}), ""),
		tl("assistant", "a-2", "2026-12-01T10:00:04.000Z", blocks(text("I split the invoice code\nand  moved it\tinto a new package.")), ""),
		tl("user", "u-3", "2026-12-01T10:00:05.000Z", "<command-name>/model</command-name> invoice", ""),
		tl("user", "u-4", "2026-12-01T10:00:06.000Z", "injected invoice meta", `"isMeta":true,`),
		tl("user", "u-5", "2026-12-02T09:00:00.000Z", "Café déjà vu invoice naïve", ""),
	)
	// the v1 workspace's folder is ~/dev/blurface-app: the transcript sits elsewhere, found by id
	r.transcript("-some-other-folder", sidB,
		tl("user", "b-1", "2026-12-03T08:00:00.000Z", "invoice question in the legacy workspace", ""),
	)
	return r
}

func TestSearchConversationOnly(t *testing.T) {
	r := searchRig(t)
	hits, done := r.search("invoice")
	got := map[string]sHit{}
	for _, h := range hits {
		got[h.UUID] = h
	}
	for _, want := range []string{"u-1", "a-2", "u-5", "b-1"} {
		if _, ok := got[want]; !ok {
			t.Errorf("missing hit %s in %v", want, hits)
		}
	}
	for _, no := range []string{"a-0", "a-1", "u-2", "u-3", "u-4"} {
		if _, ok := got[no]; ok {
			t.Errorf("%s (thinking/tool/injected/meta) must not match", no)
		}
	}
	if done.Scanned != 2 || done.Truncated {
		t.Errorf("done %+v: two transcripts scanned (one tab has none)", done)
	}
	// newest first
	for i := 1; i < len(hits); i++ {
		if hits[i-1].Time < hits[i].Time {
			t.Errorf("not newest first: %s then %s", hits[i-1].Time, hits[i].Time)
		}
	}
	h := got["a-2"]
	if h.Ws != "alpha" || h.Project != "api" || h.Tab != "t1" || h.Session != sidA || h.Model != "opus" ||
		h.Role != "assistant" || h.Path != "/srv/billing" || h.WsName != "work" || h.ProjectName != "Billing API" || h.TabName != "refactor agent" {
		t.Errorf("fields: %+v", h)
	}
	if h.Snippet != "I split the invoice code and moved it into a new package." {
		t.Errorf("snippet not collapsed: %q", h.Snippet)
	}
	if len(h.Match) != 1 || h.Snippet[h.Match[0][0]:h.Match[0][1]] != "invoice" {
		t.Errorf("match %v", h.Match)
	}
	// the v1 workspace is searched through its single project
	if b := got["b-1"]; b.Ws != "legacy" || b.Role != "user" || b.Model != "sonnet" || b.Session != sidB {
		t.Errorf("v1 hit: %+v", b)
	}
	// nothing was written to a transcript
	if b, _ := os.ReadFile(filepath.Join(r.home, ".claude/projects/-srv-billing", sidA+".jsonl")); strings.Contains(string(b), "toolonlyword") == false {
		t.Error("transcript changed")
	}
}

func TestSearchWordsAndCase(t *testing.T) {
	r := searchRig(t)
	// all words, any case, same message
	hits, _ := r.search("REFACTOR", "invoice")
	if len(hits) != 1 || hits[0].UUID != "u-1" {
		t.Errorf("two words: %+v", hits)
	}
	if hits, _ := r.search("invoice", "package"); len(hits) != 1 || hits[0].UUID != "a-2" {
		t.Errorf("words in one message: %+v", hits)
	}
	// words that appear only in different messages do not combine
	if hits, _ := r.search("refactor", "package"); len(hits) != 0 {
		t.Errorf("words from two messages matched: %+v", hits)
	}
	// non-ASCII, case-folded; offsets are UTF-16 units of the snippet
	hits, _ = r.search("CAFÉ", "NAÏVE")
	if len(hits) != 1 || hits[0].UUID != "u-5" || len(hits[0].Match) != 2 {
		t.Fatalf("non-ascii: %+v", hits)
	}
	rs := []rune(hits[0].Snippet)
	if m := hits[0].Match[0]; string(rs[m[0]:m[1]]) != "Café" {
		t.Errorf("match %v in %q", hits[0].Match, hits[0].Snippet)
	}
	// tool-only and thinking-only words never match
	for _, w := range []string{"toolonlyword", "toolresultword", "secretthought"} {
		if hits, _ := r.search(w); len(hits) != 0 {
			t.Errorf("%s matched: %+v", w, hits)
		}
	}
	// a query after -- may look like a flag
	if _, done := r.search("--", "-x"); !done.Done {
		t.Error("-- query")
	}
	if _, code := r.run(nil, "search"); code != 2 {
		t.Errorf("empty query: %d", code)
	}
}

func TestSearchMetadataAndScope(t *testing.T) {
	r := searchRig(t)
	// workspace, project, agent name, model, folder each hit with role meta
	for q, tab := range map[string]string{"billing": "t1", "refactor": "t1", "haiku": "t2", "/srv/billing": "t1", "work": "t1"} {
		found := false
		hits, _ := r.search(q)
		for _, h := range hits {
			if h.Role == "meta" && h.Tab == tab {
				found = true
				if h.UUID != "" || !strings.Contains(h.Snippet, " › ") {
					t.Errorf("meta hit %+v", h)
				}
			}
		}
		if !found {
			t.Errorf("no meta hit for %q on %s: %+v", q, tab, hits)
		}
	}
	// the tab without a transcript is still found by metadata and is not fatal
	hits, done := r.search("haiku")
	if len(hits) != 1 || hits[0].Role != "meta" || done.Scanned != 2 {
		t.Errorf("haiku: %+v %+v", hits, done)
	}
	// --ws narrows both kinds
	hits, _ = r.search("--ws", "legacy", "invoice")
	for _, h := range hits {
		if h.Ws != "legacy" {
			t.Errorf("--ws leaked %+v", h)
		}
	}
	if len(hits) != 1 {
		t.Errorf("legacy: %+v", hits)
	}
	// a v1 workspace's metadata: folder basename names the project
	if hits, _ := r.search("blurface-app"); len(hits) == 0 || hits[0].Role != "meta" || hits[0].ProjectName != "blurface-app" {
		t.Errorf("v1 meta: %+v", hits)
	}
}

func TestSearchLimitTruncated(t *testing.T) {
	r := searchRig(t)
	var lines []string
	for i := 0; i < 30; i++ {
		lines = append(lines, tl("user", fmt.Sprintf("m-%02d", i), fmt.Sprintf("2026-12-05T10:00:%02d.000Z", i), "needle number "+fmt.Sprint(i), ""))
	}
	r.transcript("-srv-billing", sidA, lines...)
	hits, done := r.search("--limit", "5", "needle")
	if len(hits) != 5 || !done.Truncated {
		t.Fatalf("limit: %d hits, %+v", len(hits), done)
	}
	if hits[0].UUID != "m-29" || hits[4].UUID != "m-25" {
		t.Errorf("not the newest five: %s … %s", hits[0].UUID, hits[4].UUID)
	}
	if hits, done := r.search("--limit", "100", "needle"); len(hits) != 30 || done.Truncated {
		t.Errorf("all: %d %+v", len(hits), done)
	}
}

func TestSearchSnippetWindow(t *testing.T) {
	r := searchRig(t)
	long := strings.Repeat("filler words ", 60) + "NEEDLE" + strings.Repeat(" more filler", 60)
	r.transcript("-srv-billing", sidA, tl("assistant", "L", "2026-12-06T00:00:00.000Z", blocks(text(long)), ""))
	hits, _ := r.search("needle")
	var h sHit
	for _, x := range hits {
		if x.UUID == "L" {
			h = x
		}
	}
	if n := len([]rune(h.Snippet)); n == 0 || n > 160 {
		t.Fatalf("snippet %d runes", n)
	}
	if len(h.Match) != 1 || h.Snippet[h.Match[0][0]:h.Match[0][1]] != "NEEDLE" {
		t.Errorf("match %v in %q", h.Match, h.Snippet)
	}
}

// Not run by default: JEANSH_AGENT_BENCH=<MB> writes that many MB of
// transcript-shaped lines and times a search over them.
func TestSearchBenchmark(t *testing.T) {
	mb := os.Getenv("JEANSH_AGENT_BENCH")
	if mb == "" {
		t.Skip("set JEANSH_AGENT_BENCH=<MB> to run")
	}
	var n int
	fmt.Sscan(mb, &n)
	r := searchRig(t)
	pad := strings.Repeat("lorem ipsum dolor sit amet ", 40)
	toolOut := strings.Repeat("tool output line with some code {} [] \\n ", 120)
	d := filepath.Join(r.home, ".claude", "projects", "-srv-billing")
	f, _ := os.Create(filepath.Join(d, sidA+".jsonl"))
	written, i := 0, 0
	for written < n<<20 {
		var l string
		switch i % 4 {
		case 0:
			l = tl("user", fmt.Sprintf("u%d", i), "2026-12-01T10:00:00.000Z", "question "+pad, "")
		case 1:
			l = tl("assistant", fmt.Sprintf("a%d", i), "2026-12-01T10:00:01.000Z", blocks(map[string]any{"type": "tool_use", "name": "Bash", "input": map[string]any{"command": toolOut}}), "")
		case 2:
			l = tl("user", fmt.Sprintf("r%d", i), "2026-12-01T10:00:02.000Z", blocks(map[string]any{"type": "tool_result", "content": toolOut + toolOut}), "")
		default:
			l = tl("assistant", fmt.Sprintf("x%d", i), "2026-12-01T10:00:03.000Z", blocks(text("answer "+pad)), "")
		}
		if i == 777 {
			l = tl("assistant", "found", "2026-12-09T10:00:03.000Z", blocks(text("the unique zebra marker")), "")
		}
		f.WriteString(l + "\n")
		written += len(l) + 1
		i++
	}
	f.Close()
	for _, q := range []string{"zebra", "lorem ipsum"} {
		start := time.Now()
		hits, done := r.search("--limit", "20", q)
		t.Logf("%d MB, query %q: %d hits, scanned %d, %v", written>>20, q, len(hits), done.Scanned, time.Since(start))
	}
}
