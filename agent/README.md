# jeansh-agent

A small static Go program (stdlib only) that the app uploads to a host
(`~/.local/share/jeansh/jeansh-agent`) and drives over SSH exec channels. It keeps
each agent's `claude -p --input-format stream-json --output-format stream-json
--verbose --permission-prompt-tool stdio` process alive independent of the app,
lets several devices attach, replays what they missed, and stores workspaces.

Build: `tools/build_agent.sh` (linux and darwin, amd64 and arm64, `CGO_ENABLED=0`).
Test: `cd agent && go test ./...` (a fake claude is built from `internal/fakeclaude`);
`JEANSH_AGENT_REAL=1 go test -run TestRealClaude .` runs once against the real claude.

Every command prints JSON on stdout; errors are `{"error":"…"}` with a non-zero exit.

| command | |
|---|---|
| `version` | `{"version","protocol"}` (`version` is the release's X.Y.Z stamped by build_agent.sh, `dev` when unstamped); the app uploads a newer build when this differs |
| `start --ws W --tab T --cwd DIR [--name N] [--model M] [--permission-mode M] [--resume ID] [--idle DUR] [-- claude args]` | detaches a daemon, prints `{"session_id","agent"}`, exits 0. Already running: same output, nothing started (if that agent is still setting up, `start` waits up to 5 s for its meta before failing). New tab: `--session-id <uuid v4> --name N`; resume: `--resume ID` |
| `attach --ws W --tab T [--from SEQ] [--label L]` | bridges stdin/stdout to the agent (what the app's exec channel runs); stdin closing ends the attach, the agent carries on |
| `list [--ws W]` | `{"agents":[{ws,tab,session,pid,claude_pid,alive,state,cwd,name,started,exited,exit_code}]}`; `state` is `running`, `sleeping` or `exited` |
| `stop --ws W --tab T` | closes claude's stdin, then TERM after 5 s, KILL after 8 s |
| `sleep --ws W --tab T` / `sleep --all-idle` | sleep now: `{"ok":true,"state":"sleeping"}`, or exit 3 with `{"ok":false,"error":"a permission ask is pending"\|"a turn is in progress"}`; `--all-idle` prints `{"results":[{ws,tab,ok,error}]}` for every running agent |
| `import list [--cwd P]` | `claude agents --json --all` grouped by cwd: `{"groups":[{"cwd","sessions":[{id,sessionId,name,startedAt,state,status,live,busy}]}]}`, newest first; `live` = status idle/busy or state blocked/working |
| `import adopt --session S --ws W --tab T [--name N] [--stop] [--force]` | finished/stopped session: `start --resume` in its cwd. Alive: refused with exit 4 and `{"error","state","status","needs":["--stop"[,"--force"]],"pending_ask_lost"}`; `--stop` runs `claude stop <id>`, waits until it is gone, then resumes; a working session also needs `--force`. A session running in a terminal (no id) is always refused. Nothing is ever stopped without the flags |
| `ws list` / `ws get ID` / `ws put ID [--if-updated TS\|new]` / `ws delete ID` | workspaces; exit 3 = conflict, 4 = not found, 2 = bad input |

Ids (`ws`, `tab`, workspace id) match `[a-z0-9-]{1,64}`.

## Files

State is under `~/.local/state/jeansh/agents/<ws>/<tab>/` (0700): `sock` (unix,
0600), `log` and `log.1` (event log), `pid` (`daemon claude`), `meta.json`,
`lock` (the daemon's flock: held = running), `claude.err`, `agent.err`.
Workspaces: `~/.local/share/jeansh/workspaces/<id>.json` (0600, dir 0700), written
atomically (tmp + rename) under a lock. Schema v2: `{v:2,id,name,projects:[{id,name,path,tabs:[{id,name,session,model,permission?}]}],updated,by}`.
A project `path` is any absolute or `~`-relative folder (no shared parent needed); project ids
are `[a-z0-9-]{1,64}` and unique, tab ids are unique across the whole workspace. `permission` (optional) is one of `default`, `acceptEdits`, `plan`, `bypassPermissions`,
the tab's `--permission-mode`; anything else is refused. Agent state
stays at `<ws>/<tab>`. `ws put` accepts v2 and the older v1 (`folder` + `tabs`); `ws get` and
`ws list` always return v2, turning a v1 file into one project whose id and name come from
the folder's basename (id lowercased, other characters become `-`, `project` if nothing is
left). Reading never rewrites a v1 file; the next `put` stores v2.
The host stamps `updated` on every `put`; `--if-updated TS` refuses (exit 3,
`{"error":"conflict","updated":<stored>}`) unless the stored `updated` equals TS
(`new` = must not exist yet), so the app reloads.

## Search

`search [--ws W] [--limit N=50] [--] QUERY...` searches the conversations of every
tab that has a `session` in the workspace files on this host (any schema, sleeping
and stopped agents included). Output is JSON lines, newest first, then a last line
`{"done":true,"scanned":N,"truncated":bool}` (`scanned` = transcripts read;
`truncated` = more hits existed than `--limit`).

Hit: `{ws, ws_name, project, project_name, tab, tab_name, session, model, path,
uuid, role, time, snippet, match}`. `role` is `user`, `assistant` or `meta`; `uuid`
is the transcript message uuid (empty for `meta`); `time` is the message's
timestamp; `path` is the project folder. `snippet` is about 160 characters around
the first word, whitespace collapsed; `match` is `[[start,end],...]` (end exclusive)
for every query word inside the snippet, in UTF-16 code units, which is what Dart
strings index by.

Rules: case-insensitive, every word must occur in the same message. Only what was
said counts: a user's own text and an assistant's `text` blocks. Tool calls and results,
thinking, meta lines, sub-agent (sidechain) lines, compact summaries and injected
`<command-...>` / `<system-reminder>` text are skipped. A `meta` hit means every
word occurs in the workspace, project or agent name, the model or the folder; its
snippet is `workspace › project › agent`. A tab whose transcript is missing is
skipped (it still gets its `meta` hit). Transcripts are found in
`${CLAUDE_CONFIG_DIR:-~/.claude}/projects/<folder encoded>/<session>.jsonl`, else by
session id in any project folder; they are only ever read.

Speed: files are streamed, lines that cannot hold the longest ASCII word are skipped
before JSON decoding, and files are read in parallel. On a 200 MB transcript
(warm cache, 8 cores) a rare word takes about 35 ms and a phrase that matches a large
share of all messages about 1.1 s. `JEANSH_AGENT_BENCH=<MB> go test -run TestSearchBenchmark -v`
measures it.

## Attach protocol

Output lines are envelopes `{"seq":n,"ev":…}`. `ev` is either an event Claude
printed, or a relay event `{"relay":"<kind>",…,"ts"}`. `seq` is the agent's own
counter, kept across daemon restarts; relay events for one client only (banner,
gap, live, rejected, dropped_answer, dropped) carry `seq` 0.

1. `attached` (protocol, session_id, label, first_seq, last_seq), then
2. `gap` (requested, first_seq) if history from `--from` no longer exists, then
3. the replay (seq ≥ `--from`, default 0 = everything kept), then
4. `live` (upto), then live events.

Relay events in the log: `started` (pid, session_id, resumed — clients clear
pending asks), `user` (by, message: what a device sent, so the others see it),
`answered` (request_id, by; `cancelled:true` when Claude cancelled it),
`session_changed` (expected, actual: init reported another session id; meta is
updated), `stopping`, `exited` (code, signal), `raw` (a non-JSON line of stdout).

Input lines are Claude stream-json input, each checked to be one JSON object.
Permissions: every control request from Claude goes to all clients; the first
`control_response` for a `request_id` goes to Claude and is announced with
`answered`; later ones are dropped (that client gets `dropped_answer`). Nothing is
ever auto-allowed.

Changing Claude live. A device may send these control requests, and only these
(anything else, or a value that is not plain, gets `rejected`): `set_permission_mode`
(`mode` is `default`, `acceptEdits`, `plan`, `auto` or `bypassPermissions`), `set_model`
(`model`, an alias or id), `apply_flag_settings` with exactly `{"effortLevel": …}`
(`low` … `max`, or null). `get_settings` is not forwarded: its answer carries the host's whole Claude settings (env, hooks, permissions). They go to Claude as written, its
`control_response` and the `system`/`status` event it prints reach every device, and
when it answers `success` the relay keeps the value in meta (the next start or wake
passes `--permission-mode`, `--model`, `--effort`) and logs `{"relay":"settings_changed",
"by":label,"permission_mode"|"model"|"effort":value}`. Claude takes `bypassPermissions`
live only in a process started with it, so for that (or any mode) a device sends the
relay's own line `{"type":"jeansh_restart","permission_mode":M}`: the relay stores the mode,
logs `settings_changed`, closes Claude as a sleep does and starts it again with
`--resume` (`restarted`, then `started` with `resumed:true`). It is refused, with
`rejected` and the reason, while a turn runs or an ask is pending. A sleeping agent just
takes the mode for its next start; a control request to a sleeping agent is rejected.

Every client has a bounded queue (16384 lines / 16 MiB; a lone bigger line is still accepted). One that does not read is
sent `dropped` and disconnected — it never delays Claude or the others — and
reattaches with `--from <last seq + 1>`.

## Log window

The log is two segments of at most 16 MiB (`JEANSH_AGENT_LOG_MAX` bytes
overrides): when `log` is full it becomes `log.1` and the older `log.1` is deleted,
so a replay reaches back 16–32 MiB. Past that a client gets `gap` with the
first seq still held and must re-read the Claude transcript
(`~/.claude/projects/…/<session>.jsonl`) for what came before.

## Lifetime

The relay outlives its claude: when claude exits, `exited` is logged and attached
clients keep their connection and the replay; with nobody attached for 30 s
(`JEANSH_AGENT_LINGER`) the daemon exits. `start --resume ID` brings the agent
back (a lingering relay is replaced); the internal `startChild` is the one place
that (re)starts the child with `--resume <session>` in meta's cwd. A daemon killed
hard makes claude exit on EOF; the next `start --resume` recovers.

## Sleep and wake

An agent is idle when its last turn finished (a `result` was seen), no ask is
pending and nothing was sent or printed for `--idle` (default `JEANSH_AGENT_IDLE`,
else 15 minutes; `0` never sleeps; kept in meta as `idle`). Then claude's stdin is
closed (TERM after 5 s, KILL after 8 s) and, once the process is gone, the relay
logs `{"relay":"sleeping"}`. The relay, socket, log and clients stay; `list` says
`sleeping`. Only a *user* message wakes it (a `control_response` does not): the
relay logs `waking`, runs the same `startChild` with `--resume <session>` in meta's
cwd (`started` with `resumed:true`) and hands over the queued messages once and
in order, also when the message arrived while claude was still going down. A
failed wake logs `wake_failed` (with `lost_messages`) and the state becomes
`exited`. A sleeping relay with no client for 24 h (`JEANSH_AGENT_SLEEP_LINGER`)
exits; `start` without `--resume` then resumes the session from meta.
