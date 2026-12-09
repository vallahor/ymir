# How ymir works

This page explains the model of `ymir-server` for contributors and for authors of clients and plugins. Each
algorithm is told in words, then in short pseudo-code, with the source file that implements it. The wire itself
(methods, events, errors) is in [wire.md](wire.md).

This version has the chapters on the architecture, on sessions and events, on the turn loop, on codemode and search,
on the payload and the prompt cache, on policy, and on storage. The chapters on the sandbox, and on workers and the
planner come with the code they describe.

## 1. Architecture

ymir has three kinds of processes:

- **The host**, one per user (`ymir-server --host`). It listens on a local socket, answers `initialize`, starts and
  ends the runners, and routes requests, replies and events between clients and runners. One loop thread does all
  of this; long reads run on a small thread pool (`server/src/host/host.zig`).
- **The runners**, one per open session (`ymir-server --run --root DIR --session ID`). A runner is the one writer of
  its session: it runs the turns, stores the durable events and sends them out (`server/src/runner/runner.zig`).
- **The clients**: the ymir app, a TUI, an editor plugin, a script. Any program that speaks the wire is a client.

```text
 client ─┐                        ┌─ runner (session A) ── session.db A
 client ─┼─ socket ── host ───────┼─ runner (session B) ── session.db B
 client ─┘   JSON lines           └─ ... one per open session
                       socket pairs, JSON lines
```

The wire is JSON-RPC 2.0, one message per line, over a Unix socket with mode 0600 in a folder with mode 0700. The
host and each runner speak the same lines over a socket pair: the runner's stdin and stdout are its end. On Darwin
the host sets SO_NOSIGPIPE on its end. A runner writes its log to `runner-SESSION.log` in the socket folder.

Why the host and the runners are separate processes:

- **Crash isolation.** A runner that crashes takes only its session down. The host sees the end of the socket, fails
  the requests that wait for that runner, and tells the subscribers with `status.updated` and `x-ymir/exit`. The
  next request starts a new runner, which ends the interrupted turn and goes on.
- **Idle exit.** A runner that had no request for 10 minutes is ended, so its memory and file handles go back. The
  environment variable `YMIR_HOST_RUNNER_IDLE_S` changes the limit for tests.
- **Per-session memory.** Each session's state lives in its own process; one large session does not grow the host.

The life of a runner, as the host sees it (`server/src/host/runners.zig`):

1. **started**: the host makes a socket pair and starts the child. Client requests for the session wait in a
   backlog (at most 1,024 messages and 16 MiB; past it a request gets `overloaded`).
2. **ready**: the runner opened its session and sent `runner/ready`. The host sends the backlog. A runner that is
   not ready after 60 seconds is killed. A runner that cannot open the session (another process holds its writer
   lock) sends `runner/failed` with the reason, and ends.
3. **gone**: the socket ended. Waiting requests fail, subscribers get `status.updated`, and the host reaps the
   process. A child that has not exited 5 seconds later is killed with its process group.

The host forwards each client request to the runner under an id of its own, and maps the reply back to the
client's id. When a runner asks something (`request/approval`, `request/dialog`), the host sends the ask to the
drive clients of the session; the first answer wins, a later one gets `conflict`.

The host keeps one record file per child in `procs/` under the socket folder, named with the host's pid first. A
clean stop deletes the records of this host; a record that stays names a child of a host that did not stop
cleanly (`server/src/host/records.zig`).

## 2. Sessions and events

A session is one conversation in one project. Its history is a list of events in its own SQLite file,
`ROOT/.ymir/local/sessions/ID/session.db`.

**Life cycle.** `session/create` makes an id and starts the session's runner. The runner opens the session
(`server/src/runner/runner.zig:open`):

1. it takes the session's writer lock (it waits up to 15 seconds for a runner that is ending);
2. it opens project.db and session.db read-write, and reads the last stored `seq`;
3. it records the working folder and the project root;
4. when the last turn event is a `turn.started` without its `turn.completed`, no runner runs that turn any more: the
   runner ends it as `interrupted`.

The session is then idle or running. `turn/start` starts a turn, or queues the input while a turn runs (at most 64
entries). A queued steer goes in at the next message boundary of the running turn; after `turn.completed` the next
queued entry starts a turn. When the runner ends (`session/close`, idle exit, the host stops), a running turn ends
as `interrupted` and the writer lock is released. The next request for the session starts a runner again.

**Durable events and deltas.** A durable event (`session.updated`, `turn.*`, `item.started`, `item.completed`,
`queue.updated`, `request.*`, `settings.updated`, `inbox.updated`, `subagent.updated`) gets the next `seq` and is
stored with its item in one `BEGIN IMMEDIATE` transaction before its line goes out. The stored row's `data` is the
params object of the `event` line, so a replay sends the same bytes as the live line. Deltas (`item.delta`,
`item.updated`), presence, status, stats and `resync` have no `seq` and are not stored: they help a client draw the
present, and the next snapshot or `item.completed` holds their result.

The host does not parse event lines. It reads the leading `seq` (durable events put it first) and forwards the line
to each subscriber whose cursor is below it (`server/src/host/host.zig:fan_out`).

**Snapshot, subscribe, replay and resync.** A subscriber holds a cursor: the last `seq` it got. On subscribe the host
runs one read on its pool, in one read-only transaction of session.db (`server/src/session/session.zig:read_subscribe`):
the cutoff is the highest stored `seq`; then either a snapshot at the cutoff, or the stored events after the cursor.
The read works while the runner writes, because the file uses WAL.

While the read runs, the session's new events wait in the job (the live bridge; at most 8 MiB and 4,096 lines for
all jobs). After the reply the host sends the waiting events that are past the cutoff. When they do not join the
cutoff without a gap, or the runner changed, the subscribe fails with `overloaded` and the client subscribes again
(`server/src/host/work.zig`).

A replay stops after about 8 MiB of lines or 16,384 lines. The host then sends `resync` with the last `seq` it sent,
and the client subscribes again from there. The same happens when a client reads too slowly: a durable event that
does not fit in the client's output queue ends the subscription with `resync`, so a slow client never makes the
host grow without a bound or skip an event.

```text
subscribe(session, after_seq):
  begin read-only transaction
  cutoff = max(seq)
  if after_seq is none or full or after_seq > cutoff:
    reply {last_seq: cutoff, snapshot: snapshot_at(cutoff)}
  else:
    reply {last_seq: cutoff}
    for event in events where after_seq < seq <= cutoff:
      if output limit or line limit crossed: send resync(last sent seq); stop
      send event line
  end transaction
  send the live events that waited, with seq > cutoff, in order
  then forward live events while seq > cursor
```

## 3. The turn loop

A runner drives its session's turns through the `Agent` interface (`server/src/runner/agent.zig:Agent`): `prompt`
starts a turn, `next` gives the agent's next output, `steer` adds text for the next request, `abort` ends the turn,
`answer` resolves an approval and `stats` gives the token and cost totals. The runner turns each output into wire
events: a message start, deltas and its end, a tool call's item (`tool_start`, `tool_end`), an approval request, a
failure, and the end of the turn.

The native agent (`server/src/agent/agent.zig:Native`) runs a turn on its own thread, so the runner's loop never
waits on the network. The outputs go into a queue under a mutex (at most 65,536 items; deltas that follow each other
join). When the queue is empty, `next` returns `pending`, and the runner waits on its loop. The agent's thread wakes
the loop when it adds an output; the loop also looks again every 100 ms while a turn runs.

**One turn.** A turn is a list of steps. Each step is one provider request and, when the answer has tool calls, one
tool batch. The turn ends when an answer has no tool call, or after 256 steps.

```text
turn(prompt):
  history.append(user: prompt)
  repeat at most 256 times:
    fold if due
    request = prefix (pinned) + messages + steers and notices
    answer = stream(request)            # text goes out as deltas
    history.append(answer)
    if answer has no tool call: break
    run the tool batch; history.append(results)
  hooks.turn_end()
  done
```

**Requests and recovery.** The request goes through the provider library's transport
(`server/src/providers/transport.zig:call`) with the shared HTTP client. The transport classifies a failure before
it sends the request again (`server/src/providers/recover.zig:classify`). A passing failure (a 429 with a short
wait, a 5xx, a reset connection) is sent again up to 4 times, after 2, 4, 8 and 16 s with 20 % jitter or the
server's retry-after (`server/src/providers/recover.zig:RETRY_MAX`). A usage limit or a wrong request sends one
request. After the last retry the turn fails with the provider's error and its class.

**Tool batches.** Each call has a lane (`server/src/agent/tools.zig:Lane`): bash, write or read.
`server/src/agent/tools.zig:waits_for` gives the dependencies on earlier calls:

- writes and edits have no dependencies, but their lane runs them one at a time;
- native reads wait for earlier writes and edits, not for bash;
- bash, codemode and plugins wait for all earlier calls except native reads.

Hooks bracket mutations that can overlap and run once more at the end of the turn
(`server/src/agent/tools.zig:Hooks`). File undo and secret masking attach to these hooks, so the loop does not change
for them. File undo (`server/src/agent/file_undo.zig:Undo`) takes a snapshot of the main session's work tree before
and after each batch of a turn that may write, into the store under `<root>/.ymir/local/snapshots`
(`server/src/agent/snapshot_store.zig:Store`). A worker and an oracle take none, and `YMIR_SNAPSHOTS=0` turns it off.
A failed snapshot does not stop the turn: the first failure is logged. A file that changed between two batches, or in
a batch while a background job ran, is uncertain: `files/undo` puts the turn's other files back and leaves it, unless
the request names it (`docs/wire.md`).

Each call meets the policy gate before it runs. A denied call does not run: its result is the reason. An ask sends
an approval request to the runner and waits for the answer. The results go back to the model in call order, whatever
order the lanes ran them in.

**Cancel.** `abort` sets the stop flag, ends the provider call that runs, and waits for the turn's thread. A tool
that runs gets the stop flag and ends with the result "interrupted". A call of the batch that did not start gets
"cancelled before it started" (`server/src/agent/history.zig:NOT_STARTED`). The runner ends the turn as `interrupted`:
the items of the turn that are still open end `failed`, and an open tool call ends `failed` with the error
"interrupted".

**Folds.** Before each request the agent compares the context tokens of the last answer with the fold trigger
(`server/src/agent/fold.zig:trigger`): 85 % of the model's window, at most 180,000 tokens
(`server/src/agent/fold.zig:AT_DEFAULT_MAX`). The `at` field of the `context` setting replaces it, up to 85 % of the
window (in a main session the environment variable `CTX_AT` replaces both). Past it, one side request summarizes the
history before the newest step. For each text part of a tool result, the summary input keeps at most 2,000 bytes
(`server/src/agent/fold.zig:SUMMARY_RESULT_MAX`). If the text is longer, it keeps up to 1,000 bytes from each end
without splitting a UTF-8 character. The fold id is the 64-bit FNV-1a hash of the rendered span. The
history then starts with one note, which begins with `[ymir summary] The conversation before this point was
compacted;`, and keeps the newest step.

**Guide hints.** After a tool batch the agent may add one line, which starts with `[ymir guide] `, to the last
result (`server/src/agent/guide.zig:Guide`). A hint names a cheaper form of what the batch did: read definitions by
name after a grep (Body), wait_for instead of a sleep (Wait), one status call for several workers (Workers), the
path tool instead of a shell grep in a library folder (Root), one scout call instead of a grep and reads (Search), a
clone of the session's scout evidence (Clone), the worker starts of a new plan (Delegate), the sibling test file of a
source file (Tests), and one edit_files call for one change in several files (Edits). A hint costs no payload when
its case does not happen. Each kind fires at most 2 times in a session (`server/src/agent/guide.zig:GUIDE_HINT_MAX`);
Search, Clone and Tests fire once. The tests are in `server/src/agent/guide.zig`.

**Thinking.** Thinking is adaptive only: there is no level to pick, store, send or show. The fold summary request
sends thinking off.

**Settings and stats.** The agent gives the runner its model and totals. `session/read` returns the settings `model`
(`provider/model`) and `x-ymir/state` (the model, the window, the thinking level `adaptive`, whether a turn
streams and the workspace trust). `session/stats` returns `context_window` and `cost_accounting`
(`server/src/runner/runner.zig:Runner`).

The turn tests run the agent against the fake provider: `server/src/agent/agent_test.zig`
"agent core: the tool loop runs the call, sends its result and ends with the text".

## 4. Codemode and search

**Codemode.** The model sends one Lua 5.4 script in one tool call, `codemode` (`server/src/codemode/agent_tool.zig:AgentTool`).
The script calls the native tools as `tools.NAME{...}` and returns one result. The script runs on the server's own Lua
evaluator (`server/src/lua/engine.zig`). Codemode reaches tools only through a tool catalog passed in
(`server/src/codemode/catalog.zig:Catalog`): `list` gives the tools, `start` starts one call and `wait` gives its
result. The harness gives the real catalog; the tests give a fake one.

**One parse tree.** A run (`server/src/codemode/codemode.zig:run`) parses the source once. The same tree serves four
steps:

1. The source limit: a source over 1 MiB (`server/src/codemode/codemode.zig:SOURCE_MAX`) runs nothing.
2. The syntax gate: a syntax error runs nothing. The result starts with `[syntax error: no code ran]`.
3. The static check (`server/src/codemode/static_check.zig:check`): a helper call with a literal field that the
   helper does not take runs nothing (`server/src/codemode/static_check.zig:helper_problem`), and so does a call of
   a strict tool with an unknown, missing or wrongly typed literal field
   (`server/src/codemode/static_check.zig:tool_problems`). A call to a tool that the catalog does not have runs
   nothing: the name check after the setup finds it (`server/src/codemode/name_check.zig:check`). `tools.NAME` of
   a helper name is that helper. At most 8 problems are shown (`server/src/codemode/static_check.zig:PROBLEMS_SHOWN`).
4. The pre-run check of the policy (`server/src/policy/prerun.zig`): a call with literal arguments that the policy
   refuses stops the script before its first call.

Then the evaluator runs that same tree. Each call also meets the policy gate when it runs; a refused call is a failed
call.

```text
run(source):
  if source.len > SOURCE_MAX: refuse
  tree = parse(source)                  # one tree for every step
  if syntax error: refuse "no code ran"
  if static problem: refuse
  if pre-run check refuses a call: refuse
  evaluate(tree)                        # each tools.X call: gate, catalog.start, catalog.wait
  return prints + returned value + "already ran" list
```

**Outcomes.** Each call takes `expect="ok"` (the default), `"fail"` or `"any"`
(`server/src/codemode/codemode.zig:Expect`). Codemode takes `expect` and `always` out of the arguments; the tool never gets them.

- A plain call that fails under `"ok"` raises its text as a Lua error. `pcall` catches it.
- A structured call (`tools.X(args, {structured=true})`) returns a table with `ok=false`. When the script does not
  read an outcome field of that table (`ok`, `exit`, `failures` and the others of
  `server/src/codemode/codemode.zig:OUTCOME_FIELDS`) before its next call with an effect, the run stops before that
  call. Reads still run.
- With `"fail"` or `"any"`, a failed call gives its text or its table as its value.

A failed run quotes the line its error names (`>    N | code`). A streamed run reports a run error as if it had
no code (`server/src/codemode/codemode.zig:Runner.streamed`): no quoted line unless the error's own note holds it (a
type error on a nil value, with a caret), no hint that reads the code and no "did not run" line. A syntax error and
a name that the check before the run finds keep the quoted line.

A failed run ends with the calls that already ran, so the model does not repeat their effects. Past 8 calls the list
counts the calls per tool and shows the last 8 (`server/src/codemode/codemode.zig:RAN_MAX`).

**Streaming.** The provider sends the arguments of a call in deltas. The agent gives each delta to the tools
(`server/src/agent/tools.zig:Tools`, `stream`) before the call runs. Codemode decodes the `code` string of the
arguments as it arrives (`server/src/codemode/stream.zig:Decoder`). At each new line it parses the text so far, and
starts the read calls whose arguments are literals, through the policy gate (`server/src/codemode/stream.zig:Stream`).
Calls with an effect wait: the script runs once, at the end of the arguments, under the pre-run check. When the run
reaches a read that started early with the same arguments, it takes that result. This holds only while no call with an
effect has run; a read after a write runs again. Limits: 32 early reads
(`server/src/codemode/stream.zig:PREFETCH_MAX`), 64 parses and 64 KiB of source. A script that does not parse at its
end names the reads that ran early. The client sees the call once: the agent sends no event for the deltas, and the
call's item starts when the call runs.

**File helpers.** Two helpers edit many files in one call (`server/src/codemode/file_helpers.zig`):

- `replace_all` replaces a literal or a regex in the files of a glob or a list. `kinds` keeps only the matches in
  code, comments or strings (`server/src/codemode/file_helpers.zig:Kind`), so a rename can skip strings and comments.
  `expect` names the count of matches; `dry=true` writes nothing.
- `edit_files` applies ordered steps to the files of a glob. A step is one of `find` (with `with`), `insert` (with
  `after` or `before`, `last`, `unless`) or `delete`.

Both read and write through the catalog, so the policy applies to each file. `read_all(path)` gives the bytes of a
file.

**Helpers.** The helpers are native Zig built-ins in the global table (`server/src/codemode/helpers.zig:setup`); no Lua
code runs before a script. `tools.NAME` of a helper is the same helper, unless a catalog tool has that name. The closed
set of names is `server/src/codemode/helpers.zig:Helper`; the fields, the usage line and the return text of each helper
are comptime tables (`server/src/codemode/helpers.zig:SPECS`). `signature(name)` gives the usage line, `contract(name)`
the same as a table. An error of a helper called from the script names the line of that call
(`[string "codemode"]:N:`); a coordination helper (all but `transcript`) gives its error with no position
(`server/src/codemode/helpers.zig:at_caller`). When `read_lines` cannot read its file, or the grep of `around`
fails, the run fails as that `read` or `grep` call would, with the tool's own text. A named field one edit from a field
that is not given is taken as that field (`pth` as `path`); another unknown field is an error that lists the fields. A
text result of a helper prints as its `text`, and its methods are the string functions (`r:match(p)`).

- Data: `pick`, `lines`, `read_lines`, `around`, `region`, `outline`, `refs`, `where`, `read_all`, `read_json`,
  `jsonl`, `fmt`, `signature`, `contract`, `replace_all`, `edit_files`. `lines`, `read_lines`, `read_json` and `jsonl`
  read the exact bytes of a file (a raw read). `region`, `outline`, `refs` and `where` call the definition forms
  of `read` (`region`, `outline`) and `grep` (`expand="definition"`) and return `{text, items}`.
- Processes and checks: `check`, `tests`, `gate`, `steps`, `tail`, `wait_for`, `procs`, `headless`. `steps`, `tail`,
  `wait_for` and `procs` run `tools.bash`. `wait_for` waits for a match in a log (`path`) or in the output of a command
  (`command`), or for a process to end (`pid`); `job` (an owned background job) raises "not available in this server
  yet". `check`, `tests`, `gate` and `headless` call the tool of the same name and
  raise "not available in this server yet" when the catalog has no such tool.
- Flow: `outcome`. The calls of a script run in order. `outcome()` gives the details of the last call.
- Coordination: `wait`, `start`, `plan`, `close`, `review`, `msg`, `query`, `me`, `parent`, `children`, `siblings`,
  `db`, `transcript`, `claim`, `worker`, `done`, `decide`, `decisions`, `ask_user`. They bind through an interface
  passed in (`server/src/codemode/helpers.zig:Coordination`). Without it each raises "NAME: not available in this
  server yet". A runner binds it for main, a worker and an oracle (`server/src/runner/coordination.zig`), and each
  helper refuses what the caller's role may not do. `db` and `transcript` are not built there yet. `ask_user` opens the
  user's question card (section 6) and waits for the answer; a worker has no card, so its call fails and names msg{}.

A list of a helper result encodes as `[]` also when it is empty; `json.encode({})` gives `{}`. In the arguments of a
tool call an empty table is an empty list (`accept={}` is sent as `"accept":[]`).

**Scout.** `tools.scout` reads the project once and runs 1 to 8 queries over at most 4 roots
(`server/src/scout/query.zig:QUERIES_MAX`, `server/src/scout/query.zig:ROOTS_MAX`). The ops are orient, files, symbols,
body, occurrences, references and definition (`server/src/scout/packet.zig:Op`). A query can take the hits of an
earlier query with `from`. The result packet holds at most 24 KiB (`server/src/scout/query.zig:PACKET_BYTES_MAX`);
the hits past their share page with a continuation call that the model can run.

The definitions and references come from a finder interface (`server/src/scout/finder.zig:Finder`). The finder today
is a line-based scanner per language (`server/src/scout/line_finder.zig`). A finder that reads a syntax tree can take
its place behind the same interface.

The text result has one line per query (`id (op): status`), then its rows: tables of hits under their path, tables of
definitions, and bodies as numbered source (`server/src/scout/render.zig`). The first line is the evidence line, with
the recall id. The store keeps the 16 newest results of a session for 2 hours (`server/src/scout/store.zig:RESULTS_MAX`,
`server/src/scout/store.zig:TTL_MS`). The id carries a tag of its session, so another session cannot recall it.
`tools.scout{recall=id}` prints the stored text again, with its age and whether its files changed since.
`server/src/scout/tool.zig:ScoutCatalog` adds the scout tool to a catalog, so a script calls it like any other tool.

**Tooling notice.** The system prompt can list the code tooling that covers the project's file types
(`server/src/codemode/tooling.zig:section`). A probe passed in says which tool covers a language. The block goes after
the pin, as the policy block does. When it changes mid-session, the agent keeps the sent prefix and adds one user
message, `[ymir tooling] The code tooling changed; this list replaces the one in the system prompt.`, which the runner
stores as a session item (`server/src/agent/agent.zig:Native`, `set_tooling_block`). The server has no tree-sitter
grammar and no language server yet, so the block is empty today.

**Search backends.** grep and find ask a backend for the files to read, then match the lines themselves
(`server/src/harness/files.zig:grep`, `server/src/harness/files.zig:find`). So each backend gives the same answer
text. The order is fff, then ripgrep (rg), then the server's own walk; the `search` setting starts it at `rg` or uses
the walk alone (`server/src/search/backends.zig:Order`).

- fff is a dynamic library with a C ABI that loads at the first search (`server/src/search/fff.zig:load_first`). It
  is looked for only at `YMIR_FFF_LIB` when it is set; else at the installed version (`<state>/fff/<version>/`,
  named by `<state>/fff/current`), then beside the server binary. A library that does not load, or whose index does
  not open, is skipped for the session. fff takes a grep of a plain word with case, under a folder with a plain
  name; another grep goes to the next backend. An answer from fff (grep or find) counts only when fff's index under
  the folder, outside the walk's skipped folders, holds the files the walk keeps and no other, and each one fff calls
  binary is one grep skips too; else the search goes to the next backend (`server/src/harness/files.zig:fff_covers`).
  The check costs a walk, so the verdict is kept per folder until the next rescan or for 10 s
  (`server/src/search/backends.zig:COVER_MS_MAX`). After write, edit or bash, the index rescans before its next
  search.
- rg runs from PATH as `rg --files` or `rg --files-with-matches`, with hidden files but no hidden folders, and with
  `.rgignore`, `.ignore`, `.gitignore` and `.git/info/exclude` also outside a git repository (no global file). For a
  folder under the root, the root's exclude and `.gitignore` go in as `--ignore-file`; an ignore file of any kind
  between the root and that folder, or a `.rgignore` or `.ignore` in the root, sends the search to the walk. A missing
  rg, or an exit code over 1, goes to the next backend.
- The walk reads every folder except the hidden ones and `node_modules`, `zig-out`, `target` and `__pycache__`.

All three skip the ignored files: the `.rgignore`, `.ignore` and `.gitignore` files from the project root down (never
above it) and the root's `.git/info/exclude` (through a worktree's `.git` file to its common folder). As in rg, the
first kind with a matching rule decides: `.rgignore`, then `.ignore`, then `.gitignore` with the exclude under it; in
one kind the deepest file decides. The walk reads them with a
bounded parser (`server/src/search/ignore.zig`): `!`, a leading and a trailing `/`, `*`, `?`, `[...]`, `**` and `\`;
at most 1000 ignore files per walk, 1 MiB and 10000 lines per file, patterns of up to 1024 bytes. It does not read
`core.excludesFile`, the global git config, or the exclude of a nested repository. read and edit still take an
ignored file by path. The files of fff and rg get the walk's folder rules and order. A
cancel and the deadline (120 s, `server/src/harness/files.zig:SEARCH_MS_MAX`) stop each backend: fff searches in pages
of 100 ms, an rg process is killed, the walk checks at each folder (`server/src/search/stop.zig:Stop`).

**File finder.** Clients get the file finder (`@`) from the server with `x-ymir/files/find`
(`server/src/harness/files.zig:ranked_files`). The backends go in the same order. fff ranks its own paths; for rg and
the walk the server ranks the list (`server/src/search/rank.zig:best`): the query's characters in order, ASCII case
aside, a match in the file name, at a word start or next to the last match first.

The tests: `server/src/codemode/codemode_test.zig` "codemode: an unread structured failure stops the next call with an effect; reads still run",
`server/src/codemode/codemode_test.zig` "codemode stream prefetch: a write stops later reads from starting early",
`server/src/codemode/file_helpers_test.zig` "file helpers: replace_all kinds keep code, comment or string matches",
`server/src/codemode/helpers_test.zig` "codemode helpers: the coordination helpers bind through the interface passed in",
`server/src/scout/scout_test.zig` "scout tool: a result starts with its recall id; recall checks the session and the files",
`server/src/agent/agent_test.zig` "agent core: a tooling change sends one notice and keeps the prefix",
`server/src/harness/files_test.zig` "harness files: grep and find give the walk's answer from fff and from rg",
`server/src/harness/files_test.zig` "harness files: grep and find skip .gitignore'd files; read and edit still open them",
`server/src/search/ignore.zig` "ignore: each pattern form matches its paths and no other",
`server/src/harness/files.zig` "harness files: fff covers a search only when it indexes the walked files and no other, and grep skips its binary ones",
`server/src/search/backends.zig` "search backends: a coverage verdict holds per folder until a rescan or its time ends",
`server/src/search/backends.zig` "search backends: a cancel and the deadline end an rg that hangs, and its process ends" and
`server/src/runner/runner_test.zig` "runner: x-ymir/files/find ranks the project's files for a query and checks its params".

## 5. Payload and prompt cache

A provider caches the start of a request: the next request that starts with the same bytes reads them from the
cache, which costs about a tenth of new input and starts faster. So the agent keeps the start of each request
byte-equal from turn to turn.

**The request.** A request has these parts, in this order (`server/src/agent/prompt.zig`):

1. the tool set: the name, description and schema of each tool;
2. the system head: fixed text of the code (`server/src/agent/prompt.zig:HEAD_MAIN`), with no session text in it;
3. the system tail: the working folder, the date and the instruction files (`AGENTS.md`, `CLAUDE.md`) of the
   launch folder (`server/src/agent/prompt.zig:write_tail`);
4. the policy block, when the session has a policy; without a policy it has 0 bytes;
5. the messages;
6. the steers and notices of this request.

Parts 1 to 3 are the cached prefix. Text that changes during a session (a context plugin's text, the policy block,
a notice of a changed setting) goes after it, never into the head: one dynamic line in the head makes every request
write the whole cache again.

**The prefix pin.** The pin holds the prefix that the session sends (`server/src/agent/prompt.zig:Pin`): the tool
set, the system text and a digest of the instruction files. It is stored in project.db under
`prefix_pin:SESSION`, so a new runner of the session sends the same prefix. Before each request the agent builds a
fresh prefix and compares (`server/src/agent/prompt.zig:decide`). The pin adopts the fresh prefix only when:

- the session has no pin yet;
- the tool set, the instruction files or the model changed;
- the history was rewritten (a fold or a rewind);
- the cache is cold: more than 90 % of the cache life (5 minutes) passed since the last request.

Otherwise the request sends the pinned prefix, also when the code's text or the date changed since. A change in the
middle of a session reaches the model as a notice after the prefix.

```text
prefix():
  fresh = tools + head + tail(cwd, date, instructions)
  why = decide(pin, fresh, rewritten, since last request)
  if why: pin = fresh; store pin
  return pin
```

The test `server/src/agent/agent_test.zig` "agent core: N turns keep the cached prefix byte-equal; the policy goes
after the pin" sends 4 turns while the date and the head text change, and compares the prefix bytes of each request.

**Keepwarm.** On Anthropic, where the descriptor's `keepwarm` flag is set, the runner's loop has a timer
(`server/src/agent/keepwarm.zig:Keepwarm`). Before the cache life ends (at 90 % of it, at least 10 seconds before
the end), the agent sends a ping: the same prefix and messages with an output of 1 token, so the provider reads the
cache and keeps it. The timer runs only while the session is idle and the context is worth it (the cache write it
saves is at least 0.05 USD), stops while an approval waits, and stops 60 minutes after the last turn. Set
`YMIR_KEEPWARM=0` to turn it off.

**Payload ceilings.** The tool set is part of every request, so its size has a ceiling. The estimate of a tool is
its name, description and schema in bytes, divided by 4 (`server/src/agent/agent.zig:tool_payload`). The ceilings
are 3,748 estimated tokens for the main session and 3,942 with the default outcome pieces
(`server/src/agent/agent.zig:TOOL_PAYLOAD_CEILING`). The test `server/src/agent/agent_test.zig`
"agent core: the tool payload stays under its ceilings" fails above them.

## 6. Policy

Every tool call meets one check before it runs (`server/src/policy/check.zig:check`). The check never matches tool
names: a call becomes one or more actions first, and the policy decides on the actions. So `write`, `edit`, a
`tools.write` inside a script and `echo x > f` in bash all meet the same `file.write` rule. A tool that has no
actions is denied.

| Kind | Target | Made by |
|---|---|---|
| `exec` | the program and its words | bash, after the parse |
| `file.read`, `file.write` | the real path | read and write tools, bash redirects, readers and writers |
| `git` | the sub-command and its risky flag (`push.force`) | git in bash |
| `net`, `secret`, `signal`, `spawn`, `msg`, `plan`, `mcp` | words | the tools of that kind |

**Layers.** A decision reads the layers in a fixed order (`server/src/policy/layers.zig:decide`):

1. The floor. Nothing overrides it, also not the `full` mode: ymir's own state is written only by ymir, credentials
   are not read, nothing runs as another user, `dd` and `mkfs` do not run.
2. The user-owned layers decide: session, then project local, then global. The first layer with a matching rule
   wins; inside a layer the strongest decision wins, then the longest pattern.
3. The narrow layers only add a deny or an ask: the shared project file (it comes with the repository) and the
   worker chain. A layer whose policy does not parse denies everything.
4. The role: a worker writes only in its worktree and its temp folder and asks before a push.
5. The mode when no rule matched: `auto` and `full` allow, `ask` asks (reads inside the workspace pass),
   `read-only` allows only programs that read.

Only the user widens a policy: a narrow layer can never turn a deny or an ask into an allow.

**Asks.** In the main session an ask opens the user's card: the runner writes `request.opened` and sends
`request/approval` to the host, which sends it to every drive client. The first answer wins; the runner writes
`request.resolved` with the answer and its author, and the turn goes on. A later answer gets `conflict`.

**Worker asks.** A worker's ask goes up its chain as one row of the `approval` table in `project.db`
(`server/src/policy/approval.zig:begin`). The row's holder is the worker's parent: a worker run, or the top session
as `sup:<session>`. A wake mail wakes the holder; no model mail read gets it. The holder's code takes the row once
and decides by its own policy and grants (`server/src/policy/approval.zig:serve`): an allow is an allow for this
call, a deny is a deny with the rule's reason, and an ask goes on to the holder's parent. At the top an ask opens the
user's card, which names the worker, the action, the rule and the chain. Only `once` allows a worker's call; the
other answers are a deny, and an interrupt gives the row back. The asker waits on its own database connection
(`server/src/policy/approval.zig:settle`) and accepts only an answer to its own row and nonce. Every timeout is a
deny, and so is a holder that ended or a top with no user. The audit row of the ask gets the answer and who gave it.

**Escalation.** The policy key `escalate` lists the actions that a holder must not allow by itself. For an action
that the holder's policy allows and an entry matches, the row goes to the user of the top session (`to: user`) or
to the holder's own model (`to: parent_model`). The model gets one mail, `[ymir approval item] #id`, and answers
with the `approval` tool (`server/src/policy/approval.zig:answer_held`). A deny stays a deny, and a user entry wins
over a model entry.

**Scripts.** Before a codemode script runs, every call with a literal table argument is checked, in loops and
functions too (`server/src/policy/prerun.zig:prerun`). One deny refuses the whole script before any statement runs,
so nothing is half done, and the refusal names every refused call at once. A call with a computed argument is
checked when it runs.

**The audit log.** Each deny and each ask writes one `policy_event` row in the session database, with the action,
the rule and its layer; an ask's row gets the answer and who gave it (`server/src/policy/audit.zig:write`). Secrets
in commands are masked first.

**The model sees the policy.** When a layer has a deny or ask rule, the system text ends with a
`<security_policy>` block: the effective rules that the session's role can meet, at most 1024 bytes of rule lines
(`server/src/policy/section.zig:write`). A change during the session reaches the model as one notice. The rules,
the floor and the user's choices are in [security.md](security.md#policy).

**Checkpoint and rewind.** Before an exploration whose details will not matter later, the model calls `checkpoint`;
when it is done, it calls `rewind` with a short report (`server/src/agent/rewind.zig:State`). The agent runs both
calls itself, after the batch (`server/src/agent/agent.zig:rewind_after`): the messages since the checkpoint leave
the context, one `[ymir rewind]` note with the report takes their place, the next request adopts a fresh prefix and
the client gets the notice "Rewound N messages (~K tokens) into a report". The session log keeps every row, so a
session read again has the exploration and the report. A fold after the checkpoint keeps the messages and adds the
report only. The policy classes both tools as free: they make no action and meet no rule. A rewind with
`files: true` puts back the files that ymir changed since the checkpoint, from the file undo snapshots
(`server/src/agent/file_undo.zig:rewind_files`); a file changed outside ymir stops it unless `force: true`. The
limits are in [security.md](security.md#file-undo-and-rewind). Tests: `server/src/agent/agent_test.zig` "agent core:
rewind: the messages since the checkpoint leave the context and the report takes their place" and
`server/src/agent/agent_test.zig` "agent core: rewind with files puts back the files the exploration changed and says
so in the note".

### The question card

`ask_user{questions}` asks the user without ending the turn (`server/src/runner/ask_card.zig:ask_user`). The
questions go on one card: the runner writes `request.opened` and sends `request/dialog` of kind `select` to the
drive clients; the title is `ymir.ask_user ` and the questions as JSON, the form the app reads. The call waits for
the answer `{"answers":[{"picked":[...],"text":"...","remember":bool}]}` and returns it as text ("Q: ... A: ...").
One card is open at a time; a second call gets "another question card is open". A dismissal, the 24 h limit or a
stop ends the wait, and a stop resolves the card `cancelled`. Each answer goes to the `ask_log` of ymir.db; an
answer the user asked to keep answers the same question key in the same folder for 90 days, with no card. A worker
has no card: its ask_user{} is refused and it asks its parent with `msg{call=true}`. The answer is data for the
model, not a grant: the policy check never reads it. Tests:
`server/src/runner/runner_test.zig` "runner: ask_user's card is a request/dialog select; its answer goes to the waiting call, a stop closes it" and
`server/src/runner/ask_card.zig` "ask card: the call waits for the answer, logs it, and a kept answer answers the next call without a card".

### The backlog

The backlog stores the user's questions and answers in the `backlog` table in planner.db
(`server/src/subagent/backlog.zig`). Each session of a project sees the same items. A fold does not change the
stored items or add a backlog block to the fold note. An item is a `question` or a `task`; its state is `open`,
`approved`, `rejected`, `done` or `blocked`. An id is never given again.

- Only the user answers, approves, rejects, opens or removes an item: the `x-ymir/backlog/*` wire methods
  ([wire.md](wire.md#methods)). Each change sends `x-ymir/backlog.changed` and one `[ymir backlog]` notice line to
  the running agent.
- The agent has `backlog{add=TEXT, kind?}`, `backlog{id=N, done=REF}` and `backlog{id=N, blocked=NEED}`. A call
  with `state` or `answer` is refused (`server/src/runner/coordination.zig:backlog_call`).
- ask_user{} on a question that names an approved or rejected item (`#N`) returns the user's answer with
  "already answered (#N)" and opens no card.

The backlog grants nothing: the policy check never reads it. Tests:
`server/src/runner/runner_test.zig` "runner: a new session can read the project backlog answer",
`server/src/runner/ask_card.zig` "ask card: a question that names an answered backlog item gets its answer and no card" and
`server/src/runner/coordination.zig` "runner coordination: backlog{} adds, marks done or blocked; an answer or a state is the user's and is refused".

### The risk review

With the setting `review_risky` on, a worker's risky change gets an independent review before its parent hears of
the end (`server/src/subagent/risk_review.zig`).

- At `done{}`, the worker's runner reads the diff of its checkout since the fork point: the merge base of its HEAD
  and the HEAD of the main checkout, plus the uncommitted changes of tracked files. A path that names security
  (lock, policy, sandbox, secret, auth, credential, permission and the like), a schema or migration, the settings,
  a deleted test, a gate or CI file, or a diff over 400 lines or 20 files is a reason. With no reason there is no
  review. The reasons, the `--stat`, the fork and the head go with the report request, and the run's review is
  pending.
- The scheduler's `NoticeHook` holds the end notice of a done run whose review is pending or running. The host's
  loop then starts the reviewer: a read-only, temporary `reviewer` child of the worker in its checkout, on
  `review_model`. Unset, the reviewer takes the model of the Workers' reviewer route (`YMIR_WORKERS`) when it is
  not a Claude model, else the worker's own model. Its brief names the reasons and the reviewed range
  `git diff FORK HEAD`, with the HEAD of `done{}`. Its usage counts in the worker's subtree; its own end mail is
  marked read.
- The host reads the checkout's HEAD on its pool when the review ends, never on its loop: at most 4 reads run at
  once per project (`HEAD_READS_MAX`). A review whose read runs, or waits for a free read, stays held; the read's
  end moves it on at once. A slow git delays only its own review, never a reply.
- The reviewer's answer, trimmed and cut at 6000 bytes on a character, is the verdict. A reviewer that ends with no
  answer gives `review failed: the reviewer ended (...)`; one that runs past `review_timeout` minutes (default 15)
  is cancelled and gives `review failed: timed out after N min`. In each case the held notice goes, with
  "Risk review (reasons) by model:" and the verdict after the "Result:" line, before the answer. The cleanup ask
  names the reviewed head.
- One review covers the head of `done{}`. When the head of the checkout moved after it, the notice adds
  "Risk review covers OLD; the branch moved to NEW after it: review again before merging" (8 hex digits each), and
  the notice is urgent.
- While the review runs, the parent's `wait{}` on the worker says "Its work is done; its risk review is running."
  A `wait{}` with ids ends only when the held notice goes, and returns the verdict with the end notice. A resume
  of the worker clears the review: its next `done{}` classifies again. A cancel of the worker while its notice is
  held stops the reviewer, and the notice goes at once with `review failed: cancelled`.
- The held notice survives a host restart: the run row keeps the review and `told`. At `recover()`, a done run
  whose review notice was not told is held again, and the review goes on. The notice's mail rows and the `told`
  mark of the run row go in one transaction (`server/src/subagent/scheduler.zig:Scheduler.tell`): a crash between
  them leaves neither, so the restart sends the notice exactly once.

A reviewer never stops the end: every outcome releases the notice. Tests:
`server/src/subagent/risk_review.zig` "risk review: a safe diff gives no reasons; each risky path gives its kind",
`server/src/subagent/risk_review.zig` "risk review: classify reads a worktree's diff since the main checkout's HEAD; off or safe gives none",
`server/src/subagent/risk_review.zig` "risk review: the host holds the end notice, runs a read-only reviewer and sends the verdict with it",
`server/src/subagent/risk_review.zig` "risk review: a reviewer that dies or times out gives review failed, and the end still goes",
`server/src/subagent/risk_review.zig` "risk review: a cancel of a held subagent stops its reviewer and sends the notice at once",
`server/src/subagent/risk_review.zig` "risk review: a held notice survives a host restart; the review goes on and releases it",
`server/src/subagent/risk_review.zig` "risk review: a crash between the held notice and its told mark sends the notice once after a restart",
`server/src/subagent/risk_review.zig` "risk review: the reviewer's model is the reviewer route's model unless it is a Claude model, else the subagent's own",
`server/src/subagent/risk_review.zig` "risk review: a head that moves during the review: the notice says review again and is urgent",
`server/src/subagent/risk_review.zig` "risk review: a slow head read holds only its review; the step does not wait, and at most 4 reads run",
`server/src/runner/coordination.zig` "risk review: wait{} on a held subagent ends only at the release and gives the verdict" and
`server/src/runner/coordination.zig` "risk review: wait{} on a done subagent says its review runs; a finished review follows its answer".

### Process hardening

Every ymir-server process calls `server/src/platform/harden.zig:process_harden` first in main. It does three things:

- It sets the core file limit to 0 on POSIX, so a crash writes no process memory (keys, tokens, file text) to disk.
- It removes the loader injection variables (`DYLD_*`, `LD_PRELOAD`, `LD_AUDIT`, `LD_LIBRARY_PATH`) from the
  environment. The host, the runners, the agent's commands and every git call start without them. `PATH` and the
  other variables stay. On Windows only the environment map loses these names.
- On macOS release builds it calls `ptrace(PT_DENY_ATTACH)`, so no debugger attaches. Debug builds skip it.

The test: `server/src/platform/harden.zig` "harden: a child started on the hardened Init has no injection variable and no core files".

### The sandbox switch

The mode and the sandbox are two settings. `mode` decides what the policy allows when no rule matches. `sandbox`
(`"on"` by default) decides if the agent's shells run in the OS sandbox. Only the value `"off"` turns the sandbox
off (`server/src/sandbox/guard.zig:sandbox_on`).

The bash tool asks the switch at each command. When a settings file changed since the last command, the runner
reads the files again; a file that does not parse keeps the switch in force. With the switch off, a command starts
with no sandbox profile. The Claude Code child and the MCP servers get their profile when they start.

A `turn/start` text `/ymir-sandbox on` or `/ymir-sandbox off` writes the session's `sandbox` setting and starts no
turn. Only the user turns the sandbox off: a text that an agent wrote (author `via` `agent` or `session:<id>`) gets
`forbidden`. Another word gets `invalid_params`. After `/ymir-sandbox` and `/ymir-mode`, the session header shows
the two switches, for example `auto · sandbox` or `auto · no sandbox`
(`server/src/sandbox/guard.zig:switch_header`). The tests:

- `server/src/runner/runner_test.zig` "runner: /ymir-sandbox writes the session switch, starts no turn, refuses an agent's off and shows the header";
- `server/src/runner/process_test.zig` "runner process: the sandbox switch reads the settings files again after each change";
- `server/src/harness/procs_test.zig` "harness procs: the sandbox switch is asked at each command; off starts the command with no profile".

### Secret masking

Each tool result is masked before it reaches the provider, the session and the event log
(`server/src/agent/secret_mask.zig:mask`): key shapes and known values become `[secret: KIND]`. The known values
come from four sources (`server/src/runner/process.zig:SecretSources`):

- the process environment: each variable whose name holds `TOKEN`, `SECRET`, `KEY` or `PASSWORD`;
- ymir's env file, `env` in the state root (`~/.ymir/env` on macOS and Linux): its `NAME=value` lines with the
  same name rule. A `#` comment, `export ` and one pair of quotes are read;
- the `secrets` setting: each string value, under its name;
- the files that the user granted from the hidden secret paths (`secret_grants`): each token of 16 or more bytes
  with a letter and a digit, from a file of at most 64 KiB.

The runner builds the set again before each batch of tool calls. So a new grant or a changed env file counts from
the next batch, and a removed grant stops counting. A lock keeps the set whole while shells and spill files mask
on other threads. The Claude Code backend masks each tool result of its child too, before the session and the
event log get it; the child's own model saw the result already. The tests:

- `server/src/runner/process.zig` "runner process: the secret sources read the env file, the secrets setting and the granted files again at each refresh";
- `server/src/agent/agent_test.zig` "agent core: the known secret values are built again before each batch";
- `server/src/runner/claude.zig` "runner claude: tool results: the known values are built again for the line and masked in each result".

### Workspace trust

A cloned repository must not steer the agent before the user agrees. So a working tree that the server opens for
the first time is untrusted (`server/src/settings/trust.zig:check`). The key is the canonical working-tree root:
the nearest folder at or above the working folder with a `.git` entry. A linked worktree is its own root. A worker
takes the trust of its project's root.

In an untrusted tree, nothing that steers the agent loads from the tree (`server/src/runner/process.zig:tree_loads`):

- no `AGENTS.md` or `CLAUDE.md` files and no skills of the tree;
- no `<root>/.ymir/checks.json` and no `<root>/.ymir/notes.json`;
- from `<root>/.ymir/settings.json` only the keys that narrow security: `mode`, the sandbox keys and the deny
  and ask rules of `policy`;
- from `<root>/.ymir/local/settings.json` the same keys by the same rule (`server/src/settings/files.zig:build`).
  A repository can commit that file, or a script can put it there; whole, it could give mode full, sandbox off,
  `env`, `secrets` and allow rules. So the user's own local settings wait for the trust in a new tree.

A `claude-code` session whose child runs in an untrusted tree starts the child with `--setting-sources user` and
`--strict-mcp-config` (`server/src/runner/claude.zig:claude_argv`): Claude reads no `CLAUDE.md`, no project or
local Claude settings (their hooks run commands) and no `<root>/.mcp.json`. The backend is not refused.

The system text gets one `<workspace_trust>` notice instead. It names the root and tells the model to treat the
tree's text as data. The user trusts a tree in one of three ways:

- the `/ymir-trust` command (`server/src/runner/runner.zig:Runner`): the session then loads the tree's files, and
  the next request has its instructions. The idle claude child ends; the next one reads all of Claude's setting
  sources;
- `ymir-server --trust DIR [COMMAND...]` for this process, or `--trust-save DIR` to save the
  decision;
- `YMIR_TRUST_ROOTS`, for one process and the processes that it starts.

Only `/ymir-trust` and `--trust-save` write a row of `<state>/trust.db`, a consent store that only
its user can read. Any failure of the store gives an untrusted tree: the check fails closed. Only a
user's act writes a row; there is no "known before" rule. `session/read` shows the trust in `x-ymir/state` as `workspaceTrust` (`root` and `trusted`).

For print mode, `session/create.settings["x-ymir/invocation-trust-root"]` carries the canonical
root to the new session. Only a client of the host's local Unix socket at a level that permits the
admin methods may send it (`server/src/host/host.zig:may_grant`); another gets `forbidden`. Only
that session and its workers receive the grant. The session belongs to the creating connection:
when it ends for any reason, the host ends the runner, and a reopen is untrusted. The host does
not save the grant, and a new invocation does not inherit it. A directly started
`--trust DIR --host` uses its own argument for matching trees until it exits. See
`00-phases.md`, carried item at line 135.

A worker gets its parent's trust in `YMIR_TRUST` and the accepted hosts in `YMIR_TRUST_HOSTS`
(a JSON list, or `null` for every host; a missing or bad list accepts no host).

Who can grant, in one list: the user with `/ymir-trust` or `--trust-save DIR` (saved); the user
who starts a process with `--trust DIR` or `YMIR_TRUST_ROOTS` (that process); a local admin-level
client with the create key (that session); the host for a worker (the parent's trust). A command
that the agent runs can reach the host socket as the same user, so the create key and
`--trust DIR` are not a barrier against the agent itself; today no setting puts the host socket in
the sandbox's socket deny list. A store under a sticky folder such as `/tmp` is untrusted, and the
folder checks do not pin a folder that the same user renames.

**Repository hosts.** The tree's `<root>/.ymir/settings.json` can add hosts to the sandbox's network allowlist with
`net_allow`. They apply only in a trusted tree, and only the hosts that the user accepted with the trust
(`server/src/settings/layers.zig:shared_narrow`). A trust records the hosts that the file has at that time. A host
that the repository adds later waits: `workspaceTrust` names it in `x-ymir/hosts_pending`, and `/ymir-trust`
accepts it. The sandbox reads the list when the session starts.

# 7. Workers and the planner

A worker is a run of the agent that another agent started. Each project has one scheduler in the host
(`server/src/subagent/scheduler.zig:Scheduler`); its bell is served on the host loop and its git work runs on the
host pool (`server/src/host/subagents.zig:Project`). The decisions are in a pure actor (`server/src/subagent/actor.zig:Actor`):
it takes one message (`admit`, `start_failed`, `prepared`, `turn_ended`, `exited`, `cancel`, `resume`, `mail`, `told`, `tick`) and
returns effects (`persist`, `prepare`, `spawn`, `kill`, `end_notice`). The scheduler only runs the effects, so the
actor tests need no process, no store and no clock.

**SQLite is the message channel.** Requests, replies and mail are rows of `project.db`
(`server/src/subagent/db.zig:mail_send`). A row is the message; a bell ring on a local UDP socket only says "look
again" (`server/src/subagent/bell.zig:Bell`). Every reader waits the same way: it reads, waits for the bell or a short
slice, and reads again (`server/src/subagent/bell.zig:await_row`). Rows survive a restart of any process. A mail row
that was read is delivered, not answered: a call ends only with its reply row.

**Runs.** A start request writes the run `queued` before the reply goes. A queued run takes a slot when the limits
allow it. When its turn ends in a wait (`message`, `reply`, `worker`, `children`, `timer`), its process ends and the
run sleeps. When the wait ends, the scheduler starts a new runner from the run's own session, so a waiting worker
holds no process. After a host restart, a run that was running is queued again with the cause `host_restart`
(`server/src/subagent/scheduler.zig:Scheduler`); a sleeping run stays asleep without a process.

**A run row and the scheduler agree.** A run change whose row write does not reach `project.db` stays in memory,
marked unsaved, with one log line; each tick writes the row again. A live row (`queued`, `running`, `sleeping`) that
no scheduler entry holds is adopted at the tree check interval (`ADOPT_CHECK_MS`, 30 s), and before a cancel or a
resume would answer "no such run" (`server/src/subagent/scheduler.zig:Scheduler`). A running one has no process: it
dies with the cause `crash` and the error "no scheduler held it (its record was lost); its agent is gone", and its
parent gets the end notice. A queued or sleeping one goes on. Each adoption writes an `adopted` event.

A runner is `<binary> --run --worker --session ID --cwd DIR --session-db <root>/.ymir/local/runs/ID/session.db`,
started in the run's folder (its worktree, if it has one). Its first prompt is the task. A woken run's prompt says
why it woke (`[ymir wake] ...`: a message, an answer, a timer, a worker or the children ended), then its unread mail,
at most 32 rows (`server/src/runner/process.zig:subagent_prompt`).

| Cause | What the host does |
|---|---|
| `connection`, `overload`, `host_restart` | starts the run again, at most twice per cause |
| `quota` (a provider 429) | ends the run; the error text goes to the parent and to clients |
| any other | ends the run |

A provider 429 is the provider's own refusal: the run ends with the cause `quota` and the provider's message
(`server/src/subagent/run.zig:cause_of_failure`). Usage, spend and quota windows are data only: no quota percentage
stops, holds or asks to confirm a start.

**End notice.** When a run ends, its parent gets one mail row from `ymir`:
``[ymir_worker completed|cancelled|FAILED] **agent** (runId `id`, exit N)``, a usage line, then the run's full last
answer, which the scheduler keeps on the run row (`server/src/subagent/scheduler.zig:end_text`). Before the answer
come the open steps of the run's plan step and of the newest plan the run made, one line each
(`P3.1 Build: blocked (no key); acceptance 1 unchecked, 0 failed`), and a line that the snapshot is status only
(`server/src/subagent/progress.zig:terminal_text`). A session's own
workers report to `sup:<session>`. A run that monitors it gets `[ymir down] <id> (<agent>) ended: <state> — <error>`.
The scheduler has one hold point for this notice (`NoticeHook`): a hook can hold it, and the parent hears nothing
until the scheduler releases it.

**Git facts.** At `done{}`, a worker's runner reads the git facts of its checkout (its worktree, else its cwd):
the HEAD commit, the branch, the base (the branch of the main checkout), the commits ahead of and behind the
base, and the count of uncommitted files (`server/src/subagent/git_facts.zig:read`). Each fact is one git command
with a 10 s timeout and a 1 MiB output limit; a fact that git does not give stays unknown, and `done{}` goes on.
The result line gets the short commit and `uncommitted` (`pass · 3f2a1b0c · 1 check ok · uncommitted`), the
`done{}` details get `git`, and the run row keeps them (`report_git`). A checkout with no commit
since the base and no uncommitted file has no changes: a pass needs no checks, the line says
`no changes; no checks needed`, and no risk review runs. Tests:
`server/src/subagent/git_facts.zig` "git facts: a worktree with 2 commits and one uncommitted file; the main checkout; no repository",
`server/src/runner/coordination.zig` "runner coordination: done{} gives git facts and red-green evidence to the model".

**Worktrees.** A run that asks for a worktree gets `<root>/.ymir/local/worktrees/<id>` on the branch `ymir/<id>`.
`git worktree add` runs on a pool thread (`server/src/subagent/prep.zig:Prep`): the run stays queued and holds no
slot, and the start reply does not wait for git. The start's `copy` list names files that git does not track (a
local config, for example); the preparation copies them into the new tree from the project. A path outside the project or a
missing file goes in a notice that the run's first prompt shows, and the run starts anyway.

**Cleanup.** The cleanup state is apart from the run state: `waiting`, `asked`, `approved`, `done` or `deleted`
(`server/src/subagent/run.zig:Cleanup`). When a run with a tree ends, its cleanup waits. A cleaner on the host pool
checks the tree (`server/src/subagent/cleanup.zig:Cleaner`). A tree whose branch is merged into the base goes. If
not, its `cleanup_why` says that it waits for approval (no mail goes to the parent), and the parent decides with a
`cleanup` request (`approve`, `keep` or `retry`). A retry spends the asks; then a person decides. An approved tree
with files in it waits for a person. Git never forces, and the removal is verified before the run is saved
(`server/src/subagent/cleanup.zig:remove`). A resume sets the asks back to 0.

**The pinned binary.** A worker runs the host's own build: `<workers dir>/bin/<build id>/<binary>`, a hard link of
the host's binary, or a copy on another volume (`server/src/subagent/pin.zig:pin`). A rebuild that replaces the binary
does not change the workers of a running host.

**Limits.** Three scopes set how many runs go at once (`server/src/subagent/limits.zig:trees_step`): `global` and
`session` come from the settings, and a tree limit replaces both for one session's tree until the tree or its plan
ends. These are slot counts only; the core has no cost, token or time budget.

**Claims.** A run claims paths, folders or globs before it writes there (`claim{paths}` in codemode). The claims
are one JSON text in the project's kv row `bus` (`server/src/subagent/db.zig:claim_take`). A claim that overlaps
the claim of another run waits in line: the call raises `busy: P held by X`, the holder gets mail, and the next in
line gets an urgent mail when the path is its own. A run's end lets its claims go
(`server/src/subagent/bus.zig:Bus.release`).

**Status.** Clients see a phase (`queued`, `running`, `idle`, `blocked`, `done`, `failed`) and a reason in it,
computed from the run row and the host's facts (`server/src/subagent/status.zig:status_of`). A worker's agent
sends each focus level it crosses as a `drift` line (`server/src/agent/focus.zig`): the run shows
`running: drifting (signal)` until a round with no signal past its level; at the second level the parent gets an
urgent `[ymir focus]` mail.

**Plans and acceptance.** Plans live in `STATE/planner.db` (`server/src/subagent/planner.zig:set_step`). A plan has
up to 8 steps; each step has acceptance criteria. The store enforces the rules, not the model:

| Change | Refused when |
|---|---|
| a step becomes active | a step it needs is not done (`needs_first`) |
| a step is closed | a criterion has no check (`unchecked`) or a check failed (`failed`) |
| a step is closed by its own worker | the checker is not the plan's owner (`checker_not_allowed`) |

When a step ends, the next one becomes active; when every step ended, the plan's rows go.

**Coordination tools.** `start`, `worker_start`, `plan`, `close`, `review`, `msg`, `wait`, `consult` and `query`
are codemode tools (`server/src/subagent/tools.zig:CoordCatalog`). A runner puts them on top of its own catalog with
`Coordination.catalog` (`server/src/runner/coordination.zig`); the session's catalog takes it as an input
(`server/src/runner/session_catalog.zig:Inputs`). A worker runner always has them; a session runner has them when its
project has project.db. The `codemode` call itself has no policy action: each nested call meets the policy. `start{}` without a step needs a `name`. `start{}`,
`worker_start{}` and each `plan{}` step take the same `policy` field: it becomes the run's worker-chain layer, joined
with its parent's chain, so a child is never wider than its parent (see [6. Policy](#6-policy)).

**Consultants and oracles.** `consult{question, handoff, model}` starts a consultant run: agent `consultant`,
security `read-only`, restart `temporary`. The call waits on the caller's bell until the run ends and returns the
answer with a usage footer; its end notice is read mail. A consultant only reads: its role denies writes and every
spawn, and it cannot consult or start workers. An oracle answers the workers' calls for a busy main session and
starts no workers; each reply sends main an `[ymir oracle]` notice with the question and the answer.

**The oracle cycle.** Main is busy while a turn runs; the server has no continuation states. While main is busy, its runner checks about once a second (`server/src/runner/runner.zig:oracle_check`); the
decision is pure and reads the time through the clock (`server/src/subagent/oracle.zig:check`):

1. A call to `sup:<main>` that waited 30 s (`ORACLE_AFTER_MS`) while main is busy starts a cycle, at most one at a
   time and not sooner than 60 s (`ORACLE_AGAIN_MS`) after the last ask. Main publishes `x-ymir/oracle`
   `{end: false, session, seed, generation, asking, calls}`; `generation` counts the cycles. No server serves a
   method `x-ymir/oracle`. The seed is the path of a seed file of the capture of main's last provider request: the
   agent keeps the newest history row that the request sent in memory
   (`server/src/agent/agent.zig:Native.request`). The file `<state root>/oracle/.oracle-<uuid>/context.jsonl` (folder
   0700, file 0600) has a `session` line with the capture id (a UUID), one `message` line per message of the capture
   and an `oracleSeedEnd` line with the count and an FNV-1a 64 checksum
   (`server/src/runner/oracle_seed.zig:write_seed_file`). Before the event, main's runner sends the host the note
   `runner/oracle {seed, generation, row}`; the host keeps the capture in memory and never reads the file. The app
   starts an oracle only from a seed file that exists, and removes the file and its folder after the oracle's import.
   Main's runner removes its newest seed file and folder at the next ask, at the end of the cycle and at its close:
   no fork can take that capture then (`server/src/runner/runner.zig:Runner.drop_seed_file`). A host restart loses
   the capture: a fork of an older seed gets `invalid_params`, and the next ask makes a new one.
2. The app calls `session/fork {session: <main>, side: "oracle", seed}`. The host takes only main's current
   seed; another seed, a repeated, lower or ended generation, or a second fork of one seed gets
   `invalid_params` (`server/src/host/runners.zig:oracle_capture`). In one transaction the fork writes the
   capture's messages as the `agent_message` rows of session `o_...` and the setting row `x-ymir/oracle`
   `{seed, source, generation}` (`server/src/host/work.zig:fork_write`); then the host starts its runner. The
   oracle reads its own rows, never the seed. Before its first turn it becomes the handler of main's calls: a `kv`
   row of `project.db` (`server/src/subagent/db.zig:oracle_set`), so the route survives a restart.
3. The oracle takes only calls, only while it is their handler (`server/src/subagent/db.zig:oracle_take`), and
   answers them in one turn. It acts as `sup:<main>` with the oracle role: its reply answers the call, and main
   gets the `[ymir oracle]` notice.
4. When main is idle again, or every routed call has its reply, main publishes `{end: true}`. The unanswered
   calls go back to main, unread, and the handler row goes. Then the host stops the oracle's runner.

## 8. Storage

All state is in SQLite files. Each kind has one schema at one version; there is no upgrade path. A file at another
version is refused before any write, with a message that names the path and both versions
(`server/src/store/store.zig`, `server/src/store/schema.zig`).

| File | Holds | Version |
|---|---|---|
| `ROOT/.ymir/local/project.db` | the project: sessions list, settings, shares, plans and steps, runs, mail, search index, task context | 6 |
| `ROOT/.ymir/local/sessions/ID/session.db` | one session: meta, events, items, queue, inbox, settings, peers, policy events | 4 |
| `ROOT/.ymir/local/runs/ID/session.db` | one worker run's conversation | none |
| `STATE/planner.db` | the planner's plans, steps, criteria and entries | 3 |
| `STATE/host.db` | made with its schema; no code reads or writes it yet | 1 |
| `STATE/trust.db`, `STATE/mcp.db`, `STATE/plugins.db` | consent rows | none |

A file without a version gets each missing table when it is opened. Tables made on first use can therefore appear
in a session.db that another binary opened.

**The single writer.** One runner writes a session.db. Before it opens the file, reads `MAX(seq)` or writes, it
takes the writer lock: the file `session.db.writer-lock` next to it, locked with `flock` on macOS and Linux and
`LockFileEx` on Windows, without waiting. A lock file that is a link, has another owner or has open mode bits counts
as busy. The lock file holds the holder's pid; it is never deleted (`server/src/session/lock.zig`). So a second
runner never takes a `seq` that another one owns. Readers (the host's subscribe reads) need no lock.

**WAL.** Read-write connections use WAL and `synchronous = NORMAL`, and wait up to 3 seconds for another writer's
lock. A reader opens the file read-only and query-only, and creates nothing; it sees the last committed state while
the writer goes on.

**The state root.** Global files live in the state root: `~/.ymir` on macOS and Linux, `%LOCALAPPDATA%\ymir` on
Windows, or the folder of `--state DIR` or `YMIR_STATE_DIR` (`server/src/platform/paths.zig:state_layout`). The
host's socket folder is `STATE/run/host` unless `--listen` names another one. Project state lives in the project:
`ROOT/.ymir/local/`, where ROOT is the first folder at or above the working folder that has a `.git` entry.

**Retention.** The server deletes no session history. A long session stays whole on disk; snapshots and the replay
limits keep what one client reads at a time bounded.

### Per-run created paths

The `created_path` table in `ROOT/.ymir/local/project.db` (`shared/schema.zig`,
`server/src/subagent/created_paths.zig`) records each filesystem path and git branch that the engine creates
for a worker run. The table is created on first use (`created_path` and its index `created_path_run`).

Columns: `run` (worker run id), `kind` (closed enum), `path` (path or ref name), `created_at` (creation
time in Unix milliseconds), and `removed_at` (Unix milliseconds when the engine removed it, or `NULL` while
open). Rows are unique on `(run, kind, path)`. A path that already existed before the run, or whose creation
failed, is not recorded.

| Kind | Meaning |
|---|---|
| `worktree` | Git worktree checkout created for the run (`ROOT/.ymir/local/worktrees/<id>`). |
| `branch` | Git branch created for the run (`ymir/<id>`). |
| `run_folder` | Durable run folder (`ROOT/.ymir/local/runs/<id>` or a worktree run folder removed on evidence move). |
| `run_out` | Writable worker run output folder (`ROOT/.ymir/local/runs/<id>/out`). |
| `scratch` | Per-run scratch folder exported as `YMIR_SCRATCH` (`ROOT/.ymir/local/tmp/<id>`). |
| `bundle` | Git bundle written before branch deletion (`ROOT/.ymir/local/runs/<id>/branch.bundle`). |

**Path form.** Filesystem kinds (`worktree`, `run_folder`, `run_out`, `scratch`, `bundle`) store an absolute
path rooted at the project root as opened (`ROOT`), without resolving symlinks on `ROOT` or on any child
component. All filesystem kinds share the same `ROOT` prefix (runner sites that resolve `ROOT` for sandbox
grants rebase the recorded path back to `ROOT`), so cleanup can relate `run_folder`, `run_out`, `scratch`,
`worktree`, and `bundle` even when `ROOT` is a symlink. The `branch` kind stores the git branch name without
the `refs/heads/` prefix (for example `ymir/<id>`).

**Scratch removal.** The engine has no scratch-removal site yet: `scratch` folders stay on disk and their
rows remain open (`removed_at IS NULL`) until the cleanup lane consumes `created_path` and removes them.

**Read routes.** Supervisors and tools read the table through `query{from="created"}`
(`server/src/subagent/query.zig`), scoped to the caller's session tree like `runs`, with filters on `run`,
`kind`, `removed` (boolean), and `removed_at`. Cleanup code reads open rows in Zig through
`created_paths.list_open`.

**Stability.** This format is append-only: new `kind` values may be added and new columns may be added,
while existing kinds, columns, and path forms keep their meaning.
