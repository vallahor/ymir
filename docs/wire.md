# The wire

The wire is the one contract between `ymir-server` and its clients: JSON-RPC 2.0 messages, one per line, over a
local socket. The ymir app, a TUI, an editor plugin and a CI job all use the same lines. This page is for the author
of such a client. It describes what the server in this repository does now.

The method table is `server/src/wire/methods.zig`, the message types are `server/src/wire/protocol.zig`, the error
table is `server/src/wire/errors.zig`, and the machine-readable form of all three is `docs/api/schema-v1.json`.
The model behind the events (sessions, durable events, snapshots) is in
[how-ymir-works.md](how-ymir-works.md#2-sessions-and-events).

## Transport

One host process runs per user. It owns the client socket and starts one runner process per open session:

```
ymir-server --host [--listen unix:DIR] [--project DIR]... [--state DIR]
```

- The socket is `DIR/server.sock`. Without `--listen` it is `STATE/run/host/server.sock`, where STATE is the state
  root: `--state DIR`, else `YMIR_STATE_DIR`, else `~/.ymir` (macOS and Linux) or `%LOCALAPPDATA%\ymir` (Windows).
- A Unix socket path holds at most 103 bytes on macOS and 107 on Linux. A longer socket path stops the host before it
  listens, with the path and its length in the message. There is no fallback path, because clients find the host only
  there: pass a shorter `--state` or `--listen`.
- When the socket listens, the host prints one line on stdout: `ready unix:PATH`, with the absolute socket path. A
  client that starts the host waits for this line, then connects to PATH.
- The owner check is the file mode: the socket folder gets mode 0700 and the socket mode 0600, so only the user who
  started the host can connect. Every client of the socket is a local client of that user.
- `--project DIR` registers a project root at start. A client can also name a root later (the `root` param, below).
  The home folder and the state folder are refused as project roots.
- SIGTERM and SIGINT stop the host cleanly (exit 0). Its runners get the end of their input and end too.
- On Windows the host prints `ready pipe:PATH`. Connect to the named pipe at `PATH`; each
  end checks the other process's user. The pipe rejects remote clients and uses IOCP.
- On Windows, a console Ctrl+C or Ctrl+Break requests a clean stop. The host also stops
  when its test harness process exits. Runner input and output use separate pipes.

The runner is a child of the host and is not a client endpoint. It reads the same wire lines on stdin and writes its
replies and events on stdout (`ymir-server --run --root DIR --session ID`, `server/src/runner/process.zig`). The
block in [A minimal client](#a-minimal-client) uses this to show real lines without a socket.

## Framing

- One message per line. Lines split only on LF; a CR before the LF is dropped; U+2028 and U+2029 are text. Empty
  and blank lines are skipped.
- A message line has at most 4,194,304 bytes (`MESSAGE_BYTES_MAX`), its line end not counted. A longer line gets
  `invalid_request` "message too large" with id null, and the host closes the connection after it sends that reply.
- The host queues at most 8,388,608 bytes (`OUTPUT_BYTES_MAX`) for one client. The environment variable
  `YMIR_HOST_OUT_LIMIT` (bytes) changes the limit for a test. When an event does not fit:
  - a non-durable event (no `seq`) is dropped for that client;
  - a durable event ends the client's subscription with a `resync` event (see
    [Subscribe, replay and reconnect](#subscribe-replay-and-reconnect));
  - a reply that does not fit closes the client: it reads too slowly to keep.
- `jsonrpc` is optional on input; when present it must be `"2.0"`. An id is a string or an integer. A message with
  more than 32 top-level members gets `invalid_request`.

The limits are tested in `server/src/wire/frame.zig` "frame: the 8,388,608-byte output limit".

## Initialize

The first request is `initialize`, then the notification `initialized`. Any other request before both gets
`not_initialized`. A second `initialize` gets `invalid_request`.

```json
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocol_version":1,"client_info":{"name":"my-client","version":"0.1"}}}
{"jsonrpc":"2.0","method":"initialized"}
```

- `protocol_version` must be an integer of at least 1, else `invalid_params`. The reply carries the lower of the
  client's and the server's version (1).
- `level: "view"` in the params makes a client that only reads; without it the client has the drive level.
- `capabilities` (`experimental`, `opt_out_events`, `requests`, `images`) are accepted. The host does not act on
  them yet.

The reply:

| Member | Value |
|---|---|
| `protocol_version` | 1 |
| `server_info` | `name` "ymir-server", `version` (the product version, `YEAR.wWEEK.dDAY.LN-CHANNEL`, or `dev` for a local build; docs/install.md), `backend` "ymir", `build` (the build id), `wire` (the wire id), `pid`, `started` (unix ms), `grammars` (the built-in grammars for an About page: `name`, `version`, `licence`, `repo` as host/owner/name; static for the build, so the handshake carries them) |
| `client` | `id` (`c_N`, never reused), `author` (`{id, name, via: "local"}`, from USER), `level` |
| `capabilities` | `methods` (the methods someone serves), `events` (empty today), `limits.message_bytes` (4194304), `limits.queue` (64), `queue_cancel_images` (true: `queue/cancel` returns the images of the prompt; absent in an older host), `queue_update` (true: the host serves `queue/update` and `before` of `turn/start`; absent in an older host) |
| `host` | `id` (`h_` and 16 hex digits, new per start), `projects` (`{id, name, root}` per known project) |

The host reports `server_info.wire` and `server_info.build` but does not require or compare
client fingerprints. A client can use standard methods after the handshake even if it sends no
fingerprint or sends a different one. A client built for a specific wire can compare
`server_info.wire` with its own id and refuse a mismatch (see
[The schema file and the wire id](#the-schema-file-and-the-wire-id)). `server_info.build` names
the binary.

## Methods

Each method has a level. A view client may call view methods only; a drive client may call every method, the admin
ones too (a local drive client is the session's user). A method under the client's level gets `forbidden` with
`data.need`, the least level the method needs. `settings/write` needs admin unless `scope` is `session`.

"Served" says who answers today. "host": the host. "runner": the session's runner. "unsupported": the method gets
`unsupported` with `data.capability` set to the method. A runner method that the fake agent does not serve
(`command/*`, `context/compact` and the runner's `x-ymir/*` methods) also gets
`unsupported`. A name that is not in the table gets `method_not_found`. Mutating methods take an optional
`client_request_id` and reply with the `seq` of their event. A repeated id gets the first result again, or
`conflict` while the first request has no answer.

Every method that names a session takes `session`. A client may add `root` (an absolute folder) or `project` (a
project id) so that the host finds the session's project; a new `root` is registered on first use and appears in
later `initialize` replies.

| Method | Level | Served | Params | Result |
|---|---|---|---|---|
| `initialize` | view | host | InitializeParams | InitializeResult |
| `initialized` | view | host | none (notification) | none |
| `session/create` | admin | host | `project` or `root`, `backend`, `title`, `settings` | `{session}` |
| `session/read` | view | runner | `session` | `{session, settings, stats}` |
| `session/subscribe` | view | host | `session`, `after_seq`, `snapshot` | `{last_seq, snapshot?}` |
| `session/unsubscribe` | view | host | `session` | `{}` |
| `session/update` | admin | runner | `session`, `title` | `{session, seq}` |
| `session/stats` | view | runner | `session` | SessionStats |
| `session/close` | drive | host | `session`, `force` | `{closed, ended?, held?, held_outside?, lock?}` |
| `session/fork` | admin | host | `session`, `before_item` or `through_turn`, `title`, `side`, `seed` | `{session}` |
| `participants/list` | view | host | `session` | `{presence}` |
| `turn/start` | drive | runner | `session`, `input`, `mode`, `before` | `{item, queued, seq}` |
| `turn/interrupt` | drive | runner | `session`, `then` | `{seq}` |
| `queue/list` | view | runner | `session` | `{queue}` |
| `queue/cancel` | drive | runner | `session`, `id` | `{seq}`, `images` of the cancelled prompt |
| `queue/update` | drive | runner | `session`, `id`, one of `mode` and `move` | `{seq, changed}` |
| `queue/clear` | drive | runner | `session` | `{withdrawn, seq}` |
| `request/respond` | drive | runner | `session`, `request`, `decision` | `{seq}` |
| `settings/read` | view | runner | `session`, `scope`, `keys` | `{settings}` |
| `settings/write` | drive | runner | `session`, `scope`, `values` or `key` and `value` | `{rev, seq}` |
| `command/exec` | drive | runner | `session`, `command`, `exclude` | `{item, seq}` |
| `command/interrupt` | drive | runner | `session`, `item` | `{seq}` |
| `model/list` | view | runner | `session` | `{models}`; the host's answer for a `project` also has `skills` |
| `commands/list` | view | runner | `session` | `{commands, skills}` |
| `files/history` | view | runner | `session`, `limit` | `{on, entries}` |
| `files/undo` | drive | runner | `session`, `redo`, `files`, `force` | `{restored, left, text, seq}` |
| `context/compact` | drive | runner | `session` | `{item, seq}` |
| `x-ymir/continuation` | drive | runner | `session`, `value` | `{value}` |
| `x-ymir/mcp/inspect` | view | runner | `session` | `{value}` |
| `x-ymir/mcp/reload` | drive | runner | `session` | `{value}` |
| `x-ymir/plugin/inspect` | view | runner | `session` | `{value}` |
| `x-ymir/plugin/reload` | drive | runner | `session` | `{value}` |
| `x-ymir/plugin/command` | drive | runner | `session`, `plugin`, `command`, `args` | `{value}` |
| `x-ymir/plugin/set` | admin | host | `session`, `project` or `root`, `action`, `plugin`, `scope` | `{value}` |
| `x-ymir/payload` | view | runner | `session`, `value` | `{value}` |
| `x-ymir/backlog/list` | view | runner | `session`, `state`, `id`, `limit` | `{items}` |
| `x-ymir/backlog/answer` | drive | runner | `session`, `id`, `state`, `answer`, `answer_ref` | `{item}` |
| `x-ymir/backlog/set` | drive | runner | `session`, `op`, `id`, `kind`, `text`, `ref`, `need` | `{item}` |
| `x-ymir/backlog/clear` | drive | runner | `session`, `state`, `id`, `confirm` | `{removed}` |
| `x-ymir/files/find` | view | runner | `session`, `query`, `limit` | `{paths, backend}` |
| `x-ymir/symbols/find` | view | runner | `session`, `path`, `query` | `{symbols, state, bind_path}` |
| `x-ymir/fs/exists` | view | runner | `session`, `paths` | `{paths}` |
| `x-ymir/grammars/status` | view | runner | `session` | `{languages, files, truncated}` |
| `x-ymir/grammars/install` | drive | runner | `session`, `ids` | `{ids}` |
| `x-ymir/providers/list` | view | runner | `session` | `{providers, env_file}` |
| `x-ymir/providers/key` | admin | runner | `session`, `provider`, `key` | `{providers, env_file}` |
| `x-ymir/providers/signin` | admin | runner | `session`, `provider`, `action` | `{url, list}` |
| `x-ymir/providers/models` | view | runner | `session`, `provider` | `{models, message}` |
| `x-ymir/providers/custom` | admin | runner | `session`, `name`, `url`, `key`, `models`, `remove` | `{providers, env_file, message, custom}` |
| `x-ymir/providers/pool` | admin | host | `action`, ... | `{slots, rules, safety_cap, imported, message}` |
| `session/policy_log` | view | runner | `session`, `limit` | `{events}` |
| `session/export` | view (file: drive) | runner | `session`, `target`, `path` (required for file) | `{text, more}` or `{path}` |
| `session/items` | view | runner | `session`, `before`, `limit`, `kinds` | `{items, next}` |
| `session/end` | admin | unsupported | `session` | `{}` |
| `project/sessions` | view | host | `project` or `root`, `limit`, `before` | `{sessions, next}` |
| `skills/set` | admin | runner | `session`, `name`, `on` | `{seq}` |
| `context/fold` | drive | unsupported | `session` | `{item, seq}` |
| `session/revert` | admin | unsupported | `session`, `to_item` | `{seq}` |
| `session/unrevert` | admin | unsupported | `session` | `{seq}` |
| `context/attach` | drive | unsupported | `session`, `ref`, `range`, `summary` | `{item, seq}` |
| `subagents/list` | view | host | `session` | `{workers}` |
| `subagents/start` | admin | host | `session`, `task`, `plan`, `step`, `model` | `{session}` |
| `subagents/resume` | admin | host | `session` | `{}` |
| `subagents/pause` | admin | host | `session` | `{}` |
| `subagents/cancel` | admin | host | `session` | `{}` |
| `subagents/discard` | admin | host | `session` | `{}` |
| `subagents/set_model` | admin | host | `session`, `model`, `thinking` | `{}` |
| `plan/read` | view | host | `project`, `plan` | `{plans}` |
| `inbox/list` | view | host | `session` | `{count, items}`: the mail that waits for the user, oldest first (at most 50 messages, 512 KiB of text); nothing is marked read |
| `inbox/release` | drive | unsupported | `session`, `ids` | `{seq}` |
| `mail/send` | mail | unsupported | `session`, `to`, `text`, `refs` | `{id}` |
| `mail/call` | mail | unsupported | `session`, `to`, `text`, `timeout_ms` | `{reply, timeout}` |
| `mail/reply` | mail | unsupported | `session`, `to`, `text` | `{id}` |
| `share/create` | admin | unsupported | `session`, `level`, `label`, `expires_in` | `{link, url, token}` |
| `share/list` | admin | unsupported | `session` | `{links}` |
| `share/revoke` | admin | unsupported | `session`, `id` | `{}` |
| `settings/schema` | view | runner | `session` | `{settings}` |
| `fs/list` | view | unsupported | `session`, `path`, `glob`, `limit` | `{entries}` |
| `fs/read` | view | runner | `session`, `path`, `worker?`, `range?`, `line_range?` | `{text or base64, size, first_line?, last_line?, total_lines?, truncated?, spans?}` |
| `fs/write` | drive | unsupported | `session`, `path`, `base64` | `{}` |
| `vcs/status` | view | unsupported | `session` | `{kind, branch, changes}` |
| `vcs/diff` | view | runner | `session`, `path?`, `against?`, `worker?` | `{diff, files?, omitted?, truncated?, worktree?, base?, shared?, removed?}` |
| `x-ymir/session/trash` | admin | host | `session`, `project` or `root`, `force` | `{trashed, trash_path, ended, held, held_outside, lock}` |
| `x-ymir/session/untrash` | admin | host | `session`, `project` or `root` | `{restored}` |
| `x-ymir/sessions/find` | view | host | `project` or `root`, `ids` or `query`, `limit`, `before` | `{sessions, next}` |
| `x-ymir/sessions/open` | drive | host | `op` (`get` or `set`), `sessions` | `{sessions}` |
| `x-ymir/host/summary` | view | host | `project` or `root` | `{active_workers, cleanup_workers, dirty_worktrees, caches, reclaimable_bytes}` |
| `x-ymir/host/shutdown` | admin | host | `{close_clients?}` | `{ok}` (stops the host cleanly; when `close_clients` is true, sends `x-ymir/host/closing` to other connected clients first) |
| `x-ymir/subagents/cleanup` | admin | host | `action` (`plan`, `keep`, `retry`, `discard`), `runs`, `project` or `root` | `{ended, failed, plan}` |
| `x-ymir/subagents/limits` | admin | host | `global`, `session`, `missing` | `{}` |
| `workflow/catalog` | view | host | `project` or `root` | `{workflows}` |
| `workflow/get` | view | host | `name`, `tier?`, `project` or `root`; or `run_id` | `{name, tier, format, path, source, graph?, diagnostics, snapshot?}` |
| `workflow/validate` | view | host | `source`, `tier?`, `project` or `root` | `{ok, diagnostics, graph?}` |
| `workflow/save` | admin | host | `name`, `tier`, `source`, `project` or `root` | `{saved, path, diagnostics}` |
| `workflow/start` | admin | host | `session`, `name` (with `tier?`) or `source`, `args?`, `model?`, `effort?`, `context?` | `{run_id}` |
| `workflow/control` | admin | host | `run_id`, `action`, `note?`, `code?`, `format?` | `{run_id, action, held}` |
| `x-ymir/worktree/create` | admin | host | `branch`, `base_ref?`, `project` or `root` | `{path, branch, created_branch}` |
| `x-ymir/worktree/list` | view | host | `project` or `root` | `{worktrees}` |
| `x-ymir/worktree/branches` | view | host | `project` or `root` | `{current, branches}` |
| `x-ymir/worktree/remove` | admin | host | `path`, `force?`, `project` or `root` | `{removed, path}` |
| `x-ymir/worktree/merge` | admin | host | `branch`, `target?`, `path?`, `remove_after?`, `project` or `root` | `{merged, branch, target, removed}` |
| `x-ymir/git/panel` | view | host | `session` | `{repo, branch, detached, upstream, ahead, behind, paused, files, more_files, branches, commits, more_commits, stashes, failure}` |
| `x-ymir/git/action` | admin | host | `session`, `op`, `target?`, `text?`, `remote?`, `untracked?`, `staged_only?`, `keep_index?` | `{ok, message}` |
| `x-ymir/pty/open` | drive | unsupported | `session`, `cols`, `rows`, `command` | `{pty}` |
| `x-ymir/pty/write` | drive | unsupported | `session`, `pty`, `base64` | `{}` |
| `x-ymir/pty/resize` | drive | unsupported | `session`, `pty`, `cols`, `rows` | `{}` |
| `x-ymir/settings/reload` | drive | unsupported | `session` | `{value}` |
| `x-ymir/oracle` | drive | unsupported | `session`, `value` | `{value}` |
| `x-ymir/continue_at` | drive | unsupported | `session`, `value` | `{value}` |
| `x-ymir/usage` | view | unsupported | `session`, `value` | `{value}` |

An image of `input.images` can have a `name`, the file name for a person: at most 255 bytes of
UTF-8 with no control character. Another name is refused with `invalid_params`.

`vcs/diff` reads Git changes in the session's working folder, or in a worker's worktree
when `worker` names a worker run id (the reply adds `worktree`, `base`, `shared` when the
worker shares the main folder, and `removed` when its worktree is gone). Omit `path` for all
files, or name a literal relative path. Omit `against` to compare with the index (or with
the worker's `base` when `worker` is set); pass `HEAD`, a commit ID or a ref name to compare
with that revision. Submodule contents are not included; readable untracked text files up to
256 KiB are appended as added patches. The reply contains one UTF-8 unified patch (`diff`,
empty for no changes) and `files`, each with `path`, optional `old_path`, `status` (`added`,
`modified`, `deleted`, `renamed`), `is_test`, `added` and `deleted`. The patch output cap is
512 KiB (so worst-case 6-byte JSON escapes fit inside the 4 MiB wire frame limit). When a
diff exceeds 512 KiB, the reply keeps the complete whole-file patches that fit, sets
`truncated: true`, and lists the left-out files in `omitted` (`path`, optional `old_path`,
`added`, `removed`, `binary`, `is_test`). The runner refuses untrusted trees, replaces
non-UTF-8 file sections with a binary marker, and returns an `internal` error on timeout
(`"Git diff timed out."`). Recorded tool edits retain their event patches and
`x-ymir/highlight` spans independently of this request.

`fs/read` normally reads a path relative to the session's project root. To read a worker's
file, pass the parent `session` and the worker run id in `worker`. The path is then relative
to its worktree (the session's working folder for a shared worker). An id not recorded in
the session's project returns `not_found`. The session's read policy applies to the selected
file before it opens (`forbidden` when denied). `range` selects a byte slice;
`line_range` (`{start, end, max_line_bytes?}`, 1-based inclusive) returns a bounded UTF-8
excerpt with `first_line`, `last_line`, `total_lines` and `truncated`. `spans` are the code spans of
`text` (see "Code spans") from the grammar of the path's extension; absent when no grammar names it.

The server sends three methods to clients:

| Method | Kind | Params | Answer |
|---|---|---|---|
| `event` | notification | an event (below) | none |
| `request/approval` | request (drive clients) | Request | `{decision}` |
| `request/dialog` | request (drive clients) | Request | `{value}` or `{cancelled: true}` |

Notes on the served methods:

- `session/create` makes a new id (`s_` and 16 hex digits) and starts the session's runner, which makes
  session.db. With one known project, `project` may be left out. `backend` is `ymir` or `claude-code`. A `title`
  that is not empty is applied as `session/update` applies it: the runner writes it to session.db and sends
  `session.updated`, and `project/sessions` lists it at once. The reply is still `{session}`. `settings` is not
  applied.
- `turn/start` takes `input.text` (not empty). Without a running turn it starts one. While a turn runs, the input
  goes in the queue: `mode: "steer"` (the default) goes in at the next message boundary of the running turn,
  `mode: "queue"` starts the next turn. A full queue (64 entries) gets `overloaded` with `retry_after_ms` 1000.
  A text that starts with `/ymir-mode ` writes the session's `mode` setting. A text `/ymir-sandbox on|off` writes
  the session's `sandbox` setting; another word gets `invalid_params`, and an agent's `off` (author `via` `agent`
  or `session:<id>`) gets `forbidden`. The text `/ymir-trust` trusts the session's working tree, when the agent is
  idle (see [workspace trust](security.md#workspace-trust)). The text `/reload_settings`, when the agent is idle,
  reads the settings files and checks.json again as `x-ymir/settings/reload` does; a `status.updated` line with
  `x-ymir/status_key` `settings` gives the outcome, and a refused file also gets `invalid_params`. A text
  `/ymir-undo [force] [redo] [FILE...]` is served as `files/undo` (`force` and `redo` are flags, any other word is
  a path). Another text that starts with `/ymir-` is a client's own command: it is no prompt. All reply with item
  `""`, start no turn and make no user item.
  `before` is the id of a queued message: the input goes in the queue in front of it. When that message is gone,
  the input goes to the end of the queue; when no turn runs, it starts a turn as without `before`. A session whose
  runner is older than the host (`--runner-bin`) answers `before` with `invalid_params` and `queue/update` with
  `method_not_found`.
- When a queued message cannot start its turn, it keeps its place in the queue. A `status.updated` with the level
  `error` says that the queue waits and when the runner tries again: after 1 s, then after two times the last wait,
  at most 64 s. When a turn starts, or a `queue/cancel` or a `queue/clear` removes that message, the wait
  ends: a `status.updated` with the level `info` takes the place of the error, and the next message does not wait.
- `queue/update` changes one queued message. The caller is its author or an admin; another author gets
  `forbidden`. Give one of `mode` and `move`; both or none gets `invalid_params`. `mode` (`steer`, `queue`) keeps the
  message in its place in the queue. A message that becomes a `steer` goes to the running turn; the request itself
  starts no turn. `move` (`up`, `down`) exchanges the message with the nearest one of the same mode; the messages of
  the other mode keep their places. The first or the last message of its mode, or the mode that it has, gives
  `changed: false` and no event. When the agent already read the message (or, for `move`, its neighbor), the answer is
  `conflict` and the queue does not change. An unknown id gets `not_found`. The order and the modes stay after a
  restart. The author rule is for the message that the request names: a `move`, or a `before` of `turn/start`, can
  change the place of another author's message.
- To edit a queued message, send `queue/cancel`, which gives the images back, then `turn/start` with the old `mode`
  and with `before` set to the id that followed it. The message gets a new id. While it is out of the queue, the
  other messages do not wait for it. To cancel the edit, send the same `turn/start` with the old text and images.
  Keep the text until the reply comes: after `overloaded` or a lost link only the client has it. After a lost link,
  send the request again with the same `client_request_id`: the host gives the first result again. The host keeps
  that id only in memory and only after the runner replied. When the host or the runner ended before the reply,
  read `queue/list` and the last items first: the message can be there, and a second request adds it again.
- `queue/cancel` and `queue/clear` change the saved queue and publish it in one transaction. After an error nothing
  is changed, and the client can send the request again.
- `queue/cancel` answers `not_found` for a message that the agent read and for one that is not in the queue.
- `queue.updated` and `queue/list` give the places in the queue. The agent gets every `steer` before every `queue`
  message, each group in that order: the queue [Q1, S1, Q2] arrives as S1, Q1, Q2. A client draws that order
  (`delivery_order` in `ui/client/queue_order.zig`).
- `files/history` lists the session's file snapshot groups, newest first: `limit` 20 by default, at most 100
  (`limit` under 1 gets `invalid_params` with `path: "limit"`). Each entry is `{id, kind, at, files}`: `id` is
  the group's time in ns as a string, `kind` is `turn` or `undo`, `at` is ms, and each file is
  `{path, change, uncertain}` with `change` `A`, `M` or `D`. `uncertain` marks a file that a background job or a
  change outside ymir mixed into. A session that takes no snapshots replies `on: false` and no entries.
- `files/undo` puts the files of the newest turn back to their state before it; its uncertain files stay and are in
  `left`. `files` (at most 1000 paths) names uncertain files that go back too; right after an undo, `files` alone puts
  that undo's uncertain files back. `redo: true` undoes the last undo. `force: true` puts back files that changed
  outside ymir after the agent's last write. Optional `client_request_id` deduplicates retries. `text` is the report;
  it also goes to the log as a completed `notice` item (code `notify`), and `seq` is that event's. An error restores
  nothing: a turn or a `command/exec` line runs: `conflict` with `reason: "busy"`; a file changed outside: `conflict`
  with `reason: "changed_outside"` and `files`; no turn to undo, or `redo` with no undo: `not_found`; a name that is
  not an uncertain file, `redo` with `files`, or more than 1000 `files`: `invalid_params` with `path: "files"`;
  snapshots off: `unsupported` with `capability: "file_undo"`; a store failure: `internal`.
- `settings/schema` returns `{settings}`, one entry per setting key the server knows: `{key, type, scopes, default?,
  choices?}`. `type` is the JSON value type (`string`, `integer`, `number`, `boolean`, `array`, or `object`), `scopes`
  lists the layers that may set it, `default` is the default JSON value (omitted when none), and `choices` is the
  array of allowed string values for closed-set settings (omitted for other settings).
- `turn/interrupt` ends the running turn as `interrupted`; without a running turn it gets `conflict`. With `then`, a
  new turn starts at once with that input; without it, the next queued entry starts.
- `session/close` ends the session's runner so that its writer lock goes. A busy runner (a turn runs or a request
  waits) gets `conflict` unless `force` is true. With `force`, open requests are resolved as `cancel`, waiting calls
  fail, and the subscribers are unsubscribed. A session without a runner replies `{closed: true}`. `session/close`,
  `project/sessions` (`SessionSummary`) and `session/read` (`Session`) report lock probe state with `held`,
  `held_outside` and `lock` (`free`, `held`, `held_outside`).
- `subagents/list`, `subagent.updated` and snapshot `workers` return rich `WorkerInfo` records: `session`, `state`,
  `plan`, `step`, `model`, `usage`, `name`, `task`, `agent`, `role`, `phase`, `reason`, `activity`, `needs_you`,
  `paused`, `held_by`, `held_reason`, `diff_add`, `diff_del`, `diff_files`, `diff_ready`, `parent_id`, `of`, `depth`,
  `started_ms`, `ended_ms`, `worktree`, `base`, `result`, `error` and `plan_summary`.
  Optional `running_tool` carries the current `call` (the first line, at most 120 bytes) and
  `since_ms` (Unix time in milliseconds). No running tool clears the previous call.
  Optional `workflow` appears on runs with `role` / `agent` `"workflow"` and carries the workflow
  progress from its last `workflow_step` row in `project.db`: `name`, `step` (the 1-based step
  number `n`), `verb` (the step verb enum name), `state` (`pending`, `running`, `done`, `failed`),
  and `reason`: the failure error text or cause when `state` is `failed`, otherwise one line about the
  last ended `check` step when it failed or was skipped, else empty. `graph?` is the
  [WorkflowGraphSnapshot](#workflow-graphs) of the run, only in `subagent.updated`.
- Tool call items (`item.started`, `item.completed` and snapshot `items`) include `started_ms`, `ended_ms`,
  `duration_ms` and `tool_verb` when known. Compaction items carry `tokens_before`, `tokens_after` and
  `x-ymir/reduction_kind` (`history_summary` or `tool_results`).
- `subagents/set_model` changes a worker's model (`provider/id`), its thinking value (`adaptive`, `off`, `low`,
  `medium`, `high` or `xhigh`) or both, for the user. A live worker reads the pick before its next model request;
  an ended one keeps it for its next resume. A bad model, a bad thinking value or neither is `invalid_params`; an
  unknown worker is `not_found` (`no worker "ID"`).
- `x-ymir/session/trash` closes the session's runner (honouring `force`) and moves the session's files into the
  project's trash folder (`{trashed, trash_path, ended, held, held_outside, lock}`); `x-ymir/session/untrash` moves
  them back (`{restored}`).
- `x-ymir/sessions/find` gives the rows of `project/sessions` for at most 200 `ids`, or for a `query` that is in the
  title or the id (ASCII case is ignored, at most 256 bytes), newest first in pages. Not both. A session with no
  files gives no row and no error. A client uses it only when the host lists the method in `methods`.
  A request with another `query` ends the older searches of the same client: each of them that still runs gets
  `conflict`. `overloaded` means that all read slots are in use: the client asks again later.
- `x-ymir/sessions/open` reads (`op: "get"`) or saves (`op: "set"`) the user's open session list in the state root
  (`sessions[].{session, project, root, active}`).
- `x-ymir/host/summary` reports active workers, workers awaiting cleanup, dirty worktrees (`run_id`, `path`,
  `branch`, `why`, `needs_you`), cache summaries (`path`, `kind`, `bytes`) and `reclaimable_bytes`.
- `x-ymir/subagents/cleanup` previews (`action: "plan"`) or runs (`keep`, `retry`, `discard`) worktree cleanup for
  selected `runs` (or all matching runs in the project).
- `x-ymir/subagents/limits` sets the runs at once of Settings > Workers (`global`: every tree, `session`: one main
  session's tree; 1 to 64) in every open project and in each project that opens later. With `missing: true` it
  writes only to projects that have no limits yet.
- `workflow/*` reads, checks, saves, starts and controls workflows: see [Workflow graphs](#workflow-graphs).
- `x-ymir/worktree/create` creates a sibling Git worktree for `branch` (optionally starting from
  `base_ref` instead of `HEAD`) in a trusted project (`{path, branch, created_branch}`).
- `x-ymir/worktree/list` returns the repository's Git worktrees with `path`, `branch`, `head`,
  `is_main`, `dirty`, `ahead`, `behind`, and `detached`.
- `x-ymir/worktree/branches` returns bounded local and remote branches (`{current, branches}`) for
  base-branch selection.
- `x-ymir/worktree/remove` removes a non-main worktree (`git worktree remove`), refusing dirty
  worktrees unless `force` is true and refusing to remove the main worktree.
- `x-ymir/worktree/merge` merges a worktree branch into `target` (or the main worktree's branch)
  with dirty-tree guardrails and optional `remove_after` cleanup.
- `x-ymir/git/panel` reads the repository of the session's working folder for the Git panel: at most
  2000 files, 200 branches, 100 commits and 100 stashes. `x-ymir/git/action` runs one operation the
  user asked for (`op`, a closed set: `stage`, `commit`, `push`, `switch_branch`, ...); when git
  refuses, `ok` is false and `message` is what git said.
  that is not empty is applied as for `session/create`; without one the fork keeps its parent's title.
- The `x-ymir/backlog/*` methods serve the project's backlog in planner.db: the user's questions and the work to
  do, with the user's answers, shared by every session of the project. An item is `{id, kind, text, state, answer,
  answer_ref, answer_by, need, done_ref, source, created, updated}`; `kind` is `question` or `task`, `state` is
  `open`, `approved`, `rejected`, `done` or `blocked`, and empty texts are left out. `list` gives the `open` and
  `approved` items, newest first; `state` gives one state or `all`, `id` gives one item (at most 500 items).
  `answer` sets `approved` or `rejected` with the user's answer; only a client sends it, no agent tool sets an
  answer. `set` takes `op` `add` (`kind` `task` by default, `text`), `edit` (`id`, `text`), `done` (`id`, `ref`),
  `blocked` (`id`, `need`) or `open` (`id`; the answer goes). `clear` removes the `done` and `rejected` items, the
  items of one `state`, or one `id`; `state: "all"` needs `confirm: true`. An id is never given again. An unknown id
  gets `not_found` that names the forms; empty text gets `invalid_params`. Each change sends
  `x-ymir/backlog.changed` and one notice line to the running agent. The event is not stored, so the replies have
  no `seq`. Test:
  `server/src/runner/runner_test.zig` "runner: the backlog methods add, answer, set, list and clear; each change sends backlog.changed".
- `x-ymir/files/find` gives a client's file finder the files of the session's project root, best first for `query`
  (at most 256 bytes; empty: the files nearest the root first). `limit` is 50 by default, at most 500. `paths` are
  relative to the root, with `/` separators; a path with a symbolic link at any part is left out, so `paths` can be
  fewer than `limit`. `backend` says who found them: `fff`, `rg` or `builtin` (the server's
  own walk), in the order of the `search` setting. fff ranks its paths; the server ranks the others. A search that
  does not end in 2 s (the first fff scan of a large project) gets `overloaded` with `retry_after_ms` 500; the scan
  goes on. A bad `query` or `limit` gets `invalid_params` with `path`. Test:
  `server/src/runner/runner_test.zig` "runner: x-ymir/files/find ranks the project's files for a query and checks its params".
- `x-ymir/symbols/find` gives a client's `@path:symbol` mention the definitions it can name, best first: an exact
  name, then the better match of `query` (at most 256 bytes). `path` is relative to the project root, without `..`,
  a leading separator or (on Windows) a `:` (else `invalid_params` with `path`). Each file opens part by part from the
  root with no symbolic link followed, at the last part or at a folder on the way: a path through a link is not read
  and makes the answer `partial`. A file path selects one file. A folder selects files that contain the query
  (all files for an empty query) and sets `bind_path`. An empty path selects project files that contain the last
  dotted part of the query. Discovery walks the held handle of the scope folder, depth first, and reads each file once
  from its folder's handle. It skips links, special files, hidden entries, `node_modules`, `zig-out`, `target` and
  `__pycache__`. It applies the project's `.git/info/exclude` if reachable inside the root, then `.gitignore` rules
  from the root down, read on the same descent that opens the scope. No ignore file outside the project is opened. A
  folder whose ignore file is there but does not open or read whole within the limits is not walked. Discovery names
  no path longer than a request may name.
  Each of the at most 8 `symbols` has `path`, `name` (dotted with its enclosing definitions, `Parser.next`),
  `kind`, `signature` (the first line, at most 160 bytes) and `line` (from 1). Only an installed or built-in
  grammar is used: nothing downloads. Discovery budgets 100 ms and 16 MiB of reads. The outline search reads at
  most 48 candidate files of at most 256 KiB, 4 MiB in all. The 300 ms search deadline and cancellation are also
  checked during parsing, outline queries and ranking. `state` is `ready` when every candidate was read, `partial`
  when a limit cut the result, `unavailable` when no grammar reads the file, or `hint` with no path and no query.
  It shares the find threads of `x-ymir/files/find`; a busy server returns `overloaded`. Test:
  `server/src/runner/runner_test.zig`
  "runner: x-ymir/symbols/find gives the definitions of a mention's file and checks its params".
- `x-ymir/fs/exists` tells a client (the GUI's ask ref chips and chat path links) whether paths name files. The
  runner answers it: it holds the session's project root and read policy. `paths` (at most 256, else
  `invalid_params` with `path` `paths`) are each relative to the project root or absolute. Each answer in `paths`
  has `path` (as sent), `exists` and `abs` (the absolute path, only when `exists`). A path exists when it is a
  regular file inside the root, opened part by part with no symbolic link followed, and the read policy allows a
  background read of it (no card, no audit row). A path outside the root, through a link, with `..`, or denied
  answers `exists: false` with no `abs`: the reply tells nothing about it. Test:
  `server/src/runner/runner_test.zig`
  "runner: x-ymir/fs/exists: project files exist; denied, outside and folder paths do not".
- `x-ymir/grammars/status` gives the census of the project's languages: the runner counts the files of the
  project root by extension when the session opens (at most 20000 files, 5 s, 32 languages; `truncated` says a
  limit stopped it). Each language has `name` (the grammar id; for an unknown extension, the extension),
  `status` (`builtin`: compiled into the server; `installed`: in the global grammar store
  `~/.ymir/grammars/<id>/`, a pinned grammar or the user's `local/` one; `missing`: pinned, not installed;
  `unknown`: no grammar), `files`, and for a pinned grammar `version` and `bytes` (the download size). No
  grammar is pinned now: C, Python, JSON, Markdown and bash are built in, so `missing` does not occur. A
  request before the census ends waits for it; more than 8 waiting get `overloaded`. Test:
  `server/src/syntax/syntax_test.zig` "syntax census: the status of each language: built in, a user grammar, unknown".
- `x-ymir/grammars/install` installs pinned grammars (`ids`, each at most once) into the global store, with their
  query files; each file has a pinned sha256. The user asked, so `auto_download` does not apply; the network
  policy, the allowlist and the sandbox of the compiler do. The reply names the ids taken; then
  `x-ymir/grammar.progress` gives each grammar's steps and `x-ymir/grammars.installed` the end. One install runs
  at a time: another gets `overloaded`. An id that is not pinned gets `invalid_params` with `path` `ids`; a
  session with no grammar store gets `unsupported`. No grammar is pinned now, so each id gets
  `invalid_params`. Test: `server/src/wire/methods.zig` "methods: table lookups and the advertised list".
- `x-ymir/plugin/inspect` with `session` "" and `project` or `root`: the host lists the project's
  plugins (`{generation, plugins}`, as a runner). `x-ymir/plugin/set` makes the change of
  `ymir-server plugin ACTION` for the project's working tree: `action` `install` copies the package
  folder `plugin` (an absolute path); `trust`, `enable` and `disable` take the plugin id. A refusal
  is `invalid_params` with the CLI's line (`plugin enable: ...`). The reply is the new list. Test:
  `server/src/host/host_test.zig` "host: pre-session project settings and catalog before create".
  `scope` (`project`, the default, or `global`) is the CLI's `--global`: a global trust, enable or
  disable holds for every working tree, and a project's own row wins over it (docs/plugins.md). Each
  listed plugin has `scope`: `project`, `global`, or null for no consent row. Test:
  `server/src/host/plugin_settings.zig` "plugin settings: x-ymir/plugin/set takes a scope; with none
  it is the project".
- `x-ymir/providers/list` lists the built-in providers: `id`, `name`, `key_env`, `key` (`none`, `shell` or
  `file`: where the key comes from) and `sign_in` (true: it signs in in the browser, with
  `x-ymir/providers/signin`). `env_file` is ymir's env file. Test: `server/src/runner/provider_keys.zig`
  "provider keys: the shell wins; set writes the file's line, remove drops it, other lines stay". `claude` is
  Claude Code's own login from `claude auth status --json` (run without `CLAUDE_CODE_OAUTH_TOKEN`, at most 30 s):
  `known`, `logged_in`, `method` (`authMethod`), `email` and `plan` (`subscriptionType`); with no `claude` on
  PATH it is known and not logged in. Only the list asks it; other replies have `known` false. Test:
  `server/src/runner/provider_check.zig` "provider check: claude auth status gives the login, its method, email
  and plan".
- `x-ymir/providers/key` sets `key` of a built-in provider in ymir's env file (owner-only), or removes it when
  `key` is absent. A key is one line of printable ASCII with no space or quote (`invalid_params` at `key`); a
  provider with no `key_env` gets `invalid_params` at `provider`. A variable exported in the shell wins. The reply
  is the new list; the next turn selects its model again. A provider with a check URL (`verify` true in the
  list) gets one GET with the key first; a code that is not 2xx gets `invalid_params` at `key` with "The provider
  refused it (CODE)" ("000": no answer) and the file does not change. The reply's `message` is "Checked and
  saved", "Saved (this provider has nothing ymir can check it with)" or "Key removed". Test:
  `server/src/runner/provider_check.zig` "provider check: a key is saved only after the provider takes it".
- `x-ymir/providers/custom` saves a custom OpenAI-compatible provider: `YMIR_PROVIDER_<NAME>_URL`, `_KEY` and
  `_MODELS` in ymir's env file, after `<url>/models` answers 2xx with the key as a bearer token (no header for an
  empty key). A value with a control byte, a quote or a backslash gets "The provider refused it (?)". `remove`
  true removes the three names ("Key removed"). The list's `custom` gives each `name` and `url`. Test:
  `server/src/runner/provider_check.zig` "provider check: a custom provider is saved after its /models answers,
  and removed".
- `x-ymir/providers/models` is "Refresh models" of `openai`, `zai` or `zai-api`: one GET of `<base>/models` with
  the key (at most 15 s). `models` keeps chat models, each id once, at most 256. No list gives the published models
  (GLM 5.3 for Z.ai) and `message` "Model discovery unavailable. Check the account/key and retry Refresh models.
  Published Z.ai models remain available as a fallback; access depends on your plan." The client keeps the list. A
  provider with no list or no key gets `invalid_params` at `provider`. Test: `server/src/runner/api_catalog.zig`.
- `x-ymir/providers/signin` runs the ChatGPT sign-in (`provider` `openai-chatgpt`; another provider gets
  `invalid_params` at `provider`). `action` `sign_in` starts it: `url` is the page that the client opens in the
  browser, which answers to `http://127.0.0.1:1455/auth/callback` (OAuth with PKCE, at most 5 minutes). The tokens
  go to ymir's env file (`CHATGPT_ACCESS_TOKEN`, `CHATGPT_REFRESH_TOKEN`, `CHATGPT_CLIENT_ID`,
  `CHATGPT_EXPIRES_AT`) under its lock. `cancel` stops the wait; `sign_out` removes those names. `list` is the new
  list; its `signin` (also in `x-ymir/providers/list`) has `phase` (`none`, `waiting`, `signed_in` or `failed`)
  and `message`. Test: `server/src/runner/chatgpt_signin.zig` "chatgpt signin: the browser's code gives tokens in
  the env file".
- `x-ymir/providers/pool` manages the shared multi-key and multi-subscription credential pool,
  explicit failover rules, and `SafetyCap` safety rails in `<state>/global.db`. `action` is one of
  `list`, `add_slot`, `remove_slot`, `clear_auth`, `add_failover`, `remove_failover`,
  `set_safety_cap`, or `import_env`. Replies return masked slot metadata (`credential_hint` with at
  most the last 4 key characters or `oauth`/`cli`) and never expose raw credentials. Test:
  `server/src/host/pool_settings.zig` "pool_settings: CRUD, safety cap, env import, and secret masking".

The method table is tested in `server/src/wire/methods.zig` "methods: table lookups and the advertised list".

### Workflow graphs

A workflow file is in one of three tiers (`tier`): `project` (`.ymir/workflows/` of the project), `user`
(`~/.ymir/workflows/`) or `bundled`. The first tier that has a name wins, in this order. `format` is `zon` or `lua`.

- `workflow/catalog` gives a row for each workflow: `name`, `tier`, `format`, `path` (relative to the root of its
  tier), `description`, `when`, `tags`, `inputs` (`name`, `description`, `required`, `default`), `stages_summary`
  and `parse_error`. A file that cannot start keeps its row, and `parse_error` says why.
- `workflow/get` gives the source, its graph and its `diagnostics`. Without `tier` it gives the file that wins. With
  `run_id` in the place of `name` it gives the definition of that run and its `snapshot`: the source that the run
  started from or that the last `patch` gave, also when the file changed since. `tier` is null for a run of an inline
  source. A Lua workflow has no `graph`, and a run of one has no `source`.
- `workflow/validate` checks a `.zon` source and starts nothing. `ok` false gives `diagnostics` (`line` and `col`
  from 1, `field`, `message`; `line` 0: no known place). `tier` names the folder of the source's `callbacks` file.
- `workflow/save` checks the source, then writes `NAME.zon` in the `project` or `user` tier. A source with faults
  gives `saved: false` and `diagnostics`, and no file changes. The `bundled` tier, a name that is not safe (`..`,
  `/`) and a folder that a link takes out of its tier are refused.
- `workflow/start` starts a workflow for `session`, which gets its result. `name` or `source` (an inline `.zon`),
  not both. `args` is an object with the inputs; `model` and `effort` are for its agents. Each `context` item has a
  `key`, and the `path` of a text file in the project or a JSON `value`: at most 8 items and 128 KiB. A workflow
  that fails its dry run gives an error and makes no run.
- `workflow/control` acts on a run:

  | `action` | Effect |
  |---|---|
  | `pause` | Pauses the run. `held` true: the pause takes effect at the end of the turn. |
  | `resume` | Continues a paused or ended run. `held` true: a hold keeps it. |
  | `cancel` | Ends the run and its stage runs. |
  | `patch` | Replaces the source by `code` (`format`: `zon` or `lua`) and continues the run. The steps that ran, and the open question, must stay the same. |
  | `cleanup` | Removes the worktrees of the stage runs of an ended run. An error names each tree that stays. |
  | `approve_gate`, `reject_gate` | Answers the open gate with an answer that it accepts, or with its first other option. `note` is the text of the answer; a `note` that does the opposite of the action is refused. When the host does not know which answer approves (see the last paragraph of this section), `note` is necessary and goes to the run as it is. |

  An action that the state of the run does not permit gives `conflict` with the reason.

The graph (`graph`) has `entry`, `max_revisions`, `inputs`, `stages` and `edges`. A stage has `id`, `kind` (`agent`,
`workflow`, `check`, `gate`, `parallel`, `script`, `loop`), and by its kind `role`, `task`, `of`, `workflow`,
`question`, `options` and `branches`. An edge has `from`, `to` (a stage id, `done` or `block`) and `label` (`ok` or
`fail`).

WorkflowGraphSnapshot is the live graph of one run. It is `workflow.graph` in the data of `subagent.updated`, and
`snapshot` in the result of `workflow/get`. The records of `subagents/list` and of a session snapshot do not have it:
a client that connects reads it with `workflow/get` and the `run_id`.

| Field | Meaning |
|---|---|
| `run_id`, `workflow_name` | The run and its workflow. |
| `state` | `queued`, `running`, `sleeping`, `paused`, `done`, `failed`, `cancelled` or `died`. A run that ends at `block` is `done`, and its last stage is `failed`. |
| `active_stage` | The id of the stage that runs or waits; empty before the first stage and after the end. |
| `iteration`, `max_revisions` | How many times the run went back to a stage, and the limit. |
| `cost_usd`, `elapsed_ms` | The cost with the stage runs, and the time from the start. |
| `stages` | `id`, `kind`, `state` (`pending`, `running`, `waiting`, `done`, `failed`, `cancelled`), `role`, `run_id?` (its last run), `elapsed_ms?`. |
| `edges` | `from`, `to`, `label`. |
| `pending_gate?` | The open question: `stage_id`, `question`, `options`. |

The compiled code of a run holds its `.zon` source, so the graph is that of the run, not that of the file now.
`stages` and `edges` are empty, and the host does not know which answer approves a gate, when the code has no source:
a Lua workflow, a run from a version before this one, or a source that together with its code is larger than 64 KiB.
The host also does not know the answer when a `script` or `loop` asks the question, or when two gates that accept
different answers can ask it.

## Events

Every event is the notification `event` with these params, in this order:

| Member | Value |
|---|---|
| `seq` | the session's sequence number; present on durable events only, and first, so a router finds it at the start |
| `session` | the session id |
| `turn` | the turn id, when the event belongs to a turn |
| `item` | the item id, when the event belongs to an item |
| `type` | the event type |
| `author` | `{id, name, via}`, when a person or agent caused it |
| `at` | RFC 3339 UTC with milliseconds: `2026-01-02T03:04:05.006Z` |
| `data` | the type's data |

A durable event has a `seq` and is stored in session.db before its line goes out. A non-durable event has no `seq`
and is not stored: a client that misses it gets the state from the next snapshot.

| Type | Durable | Data |
|---|---|---|
| `session.updated` | yes | SessionUpdatedData (`title`) |
| `turn.started` | yes | Turn (`id`, `started_seq`, `status`, `input_item`, `author`, `started_at`) |
| `turn.completed` | yes | `status` (`completed`, `interrupted`, `failed`), `usage` |
| `item.started` | yes | Item (`id`, `turn`, `kind`, `author`, `status`, `at`, `data`) |
| `item.completed` | yes | Item |
| `queue.updated` | yes | the whole queue: a list of QueueEntry. `handoff: "offered"`: the agent has a copy of the steer and did not read it yet; absent: the message waits |
| `request.opened` | yes | Request |
| `request.resolved` | yes | `request`, `decision` |
| `settings.updated` | yes | SettingsUpdatedData |
| `inbox.updated` | yes | InboxUpdatedData. The session's runner stores it. The host also sends the count live, with no `seq` and no `items`, for each session of a project whose sessions the client listed (`project/sessions`), subscribed or not: mail came for a session with no runner, or another client's turn took it. `held_mail` of the next list holds the same count |
| `subagent.updated` | yes | WorkerUpdatedData. The root session's runner stores it. With no ready runner it goes out live with no `seq`; the snapshot's `workers` holds the change |
| `item.delta` | no | `item`, `field`, `offset`, `text`: append `text` at byte `offset` of the field |
| `item.updated` | no | ItemUpdatedData; with `x-ymir/highlight` it carries new code spans of the item (see "Code spans") |
| `presence.updated` | no | the list of the session's subscribers: `client`, `author`, `level`, `device`, `since` |
| `status.updated` | no | `busy`, `status_line`, and `x-ymir/exit` when a runner ended |
| `stats.updated` | no | StatsUpdatedData |
| `resync` | no | `reason` ("slow"), `last_seq` |
| `x-ymir/pty.output` | no | PtyOutputData |
| `x-ymir/oracle` | no | XOracleData |
| `x-ymir/grammar.notice` | no | XGrammarNoticeData: `id`, `version`, `extensions` of a pinned grammar that is not installed while `auto_download` is off (the Install notice) |
| `x-ymir/backlog.changed` | no | XBacklogChangedData: `change` (`added`, `answered`, `set`, `cleared`), `id` of the item, or `removed` of a clear |
| `x-ymir/grammar.progress` | no | XGrammarProgressData: `id`, `state` (`running`, `installed`, `failed`), `note` (why it failed) of one grammar of an `x-ymir/grammars/install` |
| `x-ymir/grammars.installed` | no | XGrammarsInstalledData: `installed` (ids), `failed` (`id`, `note` each) at the end of an `x-ymir/grammars/install` |

The `workflow/*` methods, the `x-ymir/backlog/*` methods, `x-ymir/files/find`, `x-ymir/fs/exists`,
`x-ymir/backlog.changed`, the `x-ymir/grammars/*` methods, `x-ymir/grammar.progress`,
`x-ymir/grammars.installed`, `x-ymir/session/trash`,
`x-ymir/session/untrash`, `x-ymir/sessions/find`, `x-ymir/sessions/open`, `x-ymir/host/summary`, `x-ymir/host/shutdown`, `x-ymir/subagents/cleanup` and
`x-ymir/worktree/create`, `x-ymir/worktree/list`, `x-ymir/worktree/branches`,
`x-ymir/worktree/remove`, `x-ymir/worktree/merge`, `x-ymir/git/panel` and
`x-ymir/git/action` are not in the schema file. The schema includes `files/history`, `files/undo` and `session/export`.
For `session/export` with `target: "stream"`, concatenate `result.text` from replies with
the request ID in arrival order. The final reply has `more: false`. Use `target: "file"`
for Markdown over 1 MiB or Markdown that is not valid UTF-8. File export resolves relative
paths against the session project, applies the normal write policy, and returns the absolute
path it wrote. Do not send `client_request_id` with this method.

Order rules:

- The durable events of a session reach each client once, in `seq` order, without gaps. `seq` starts at 1 and grows
  by 1 per durable event.
- A durable event is committed before any client sees it, and the reply of a mutating method comes after the events
  it caused, so the reply's `seq` is already known to the client.
- The host forwards the runner's event lines as they came; it reads only the leading `seq`. A replayed event is the
  same bytes as the live one.
- A turn starts with `turn.started` and ends with `turn.completed`. An interrupted turn ends with status
  `interrupted`, and its open items end with status `failed`.

## Errors

An error reply is `{"code":N,"message":S,"data":{"kind":K,...}}`. A client reads `data.kind`; the message is for
people. The codes from -32700 to -32603 are those of JSON-RPC 2.0; the others are the API's own.

| Kind | Code | Meaning | What a client does |
|---|---|---|---|
| `parse` | -32700 | the line is not JSON | fix the client |
| `invalid_request` | -32600 | JSON, but not a JSON-RPC request: no method, a bad id, too many members, a line too large | fix the client |
| `method_not_found` | -32601 | the method is not in the table (`data.method`) | do not call it |
| `invalid_params` | -32602 | a param is missing or has the wrong type (`data.path` may name it) | fix the params |
| `internal` | -32603 | the server failed (for example a runner did not start, or a snapshot exceeds the limits) | show it; retry later |
| `overloaded` | -32001 | a limit was reached (`data.retry_after_ms`) | retry after that time |
| `not_initialized` | -32002 | a request came before `initialize` and `initialized` | initialize first |
| `forbidden` | -32003 | the client's level is too low (`data.need`: the least level of the method) | do not offer the action |
| `unsupported` | -32004 | nobody serves the method (`data.capability`) | hide the feature |
| `cursor_gone` | -32005 | reserved and sent in no phase: the server keeps the whole event log, and a replay too large for one reply ends with `resync`. Its data would be `last_seq`, the oldest seq kept | subscribe without `after_seq` |
| `conflict` | -32006 | the state does not allow it: nothing to interrupt, a busy session to close, an answer after another one (`files/undo` also sets `data.reason` to `busy` or `changed_outside`, and `data.files` for `changed_outside`) | read the state again |
| `setting_scope` | -32007 | the setting may not be written in that scope | write another scope |
| `not_found` | -32008 | no such session or project | refresh the list |
| `unauthorized` | -32009 | the credentials are wrong | ask the user |

A request whose id cannot be read gets its error with id null. Each code maps back to its kind:
`server/src/wire/errors.zig` "errors: every code maps back to its kind".

## Subscribe, replay and reconnect

`session/subscribe {session, after_seq?, snapshot?}` starts the event stream of a session. The host reads
session.db in one read-only transaction off its loop. That read takes `last_seq` (the highest stored `seq`) as its
cutoff, then:

- **Snapshot.** Without `after_seq`, with `snapshot: "full"`, or with an `after_seq` above the cutoff, the reply is
  `{last_seq, snapshot}`. The snapshot holds `snapshot_seq` (the cutoff), `session`, the running `turn`, the last
  `items` (oldest first; at most 200 items and about 1 MiB, or with `full` every item that fits in one message),
  the `queue` of a running turn, `requests`, `settings`, `workers`, `presence`, and for a cut list
  `history_cursor` and `x-ymir/skills`. The live events after `snapshot_seq` follow the reply.
- **Older items.** `session/items {session, before: history_cursor}` gives the items before the cut, oldest first,
  with the same limits (`limit`: 1 to 200, default 200; `kinds` keeps only those item kinds). Its `next` is the
  `before` of the page before it; no `next`: the page starts at the first item. Test:
  `server/src/runner/runner_test.zig` "runner: session/items serves the page before a cursor and refuses a bad
  limit or cursor".
- **Replay.** With `after_seq` at or under the cutoff, the reply is `{last_seq}`, and the stored events after
  `after_seq` follow it, in order, as `event` lines. Then the live events follow.
- A replay stops after the event that crosses the client's output limit, or at 16,384 lines. The client then gets
  `resync` with `last_seq` set to the last event it got. This is the normal end of a long replay, not a failure.

Events that come while the read runs wait in the host and go out after the reply, so no event is lost or sent twice.
When the events that waited do not join the read's cutoff, or the session's runner changed during the read, the
subscribe fails with `overloaded` (`retry_after_ms` 200): subscribe again. A subscribe also gets `overloaded` when
8 reads already run or the client has 64 subscriptions.

`resync {reason, last_seq}` ends the client's subscription. The client keeps what it has and sends
`session/subscribe` with `after_seq: last_seq`. A reconnecting client does the same with the last `seq` it applied.
A client that has no state subscribes without `after_seq` and gets a snapshot.

`session/unsubscribe` ends the subscription and replies `{}`. A subscribe, an unsubscribe, a `resync` and a closed
connection each send `presence.updated` to the other subscribers. `participants/list` replies `{presence}` with
the same list.

When a session's runner ends, its subscribers get `status.updated` with `busy: false` and a `status_line` that says
why. When the runner ended by itself (a crash, or an exit nobody asked for), `data` also has `x-ymir/exit`:
`{code, signal}`, or `{}` when the exit status is not known. The next request for the session starts a new runner.

## Requests to the user

A runner can ask the session's users a question: `request/approval` (may a tool, a command or a file change run?)
or `request/dialog` (`select`, `confirm`, `input` or `editor`). The host sends the request to every drive client
subscribed to the session, under an id of its own, and stores the open request: a client that subscribes later gets
it too.

- An approval answer is `{"decision": D}` with D one of `once`, `session`, `project`, `deny`, `cancel`.
- A dialog answer is `{"value": V}` or `{"cancelled": true}`.
- A client answers with a JSON-RPC reply to the request id, or with `request/respond {session, request, decision}`.
- The first answer wins. A later answer gets `conflict`. Every client then gets `request.resolved`, so the other
  clients close their prompt.
- `session/close` with `force` resolves the open requests with `cancel`.

The fake agent of this build asks nothing, so the approval round trip comes with the agent loop and the policy.

## The x-ymir fields

Names that start with `x-ymir/` are extensions of this server. A client that does not know one ignores it.

| Name | Where | Meaning |
|---|---|---|
| `x-ymir/exit` | `status.updated` data | how a runner that ended by itself exited: `{code, signal}` or `{}` |
| `x-ymir/skills` | snapshot | the skill state before the first item of a cut snapshot: `name`, `off`, `drop`; also absent when more than 256 items or 4 MB of text can hold that state |
| `x-ymir/work_dir` | the session's `setting` table, not in `session/read` | the session's working folder |
| `x-ymir/project_root` | the session's `setting` table, not in `session/read` | the session's project root |
| `x-ymir/usable` | `session/read` `x-ymir/state` model | `false`: the agent cannot run the model that it is set to run (no key, or no such provider). Before the agent runs a model, `session/read` shows the model that it is set to run; a claude-code session with none shows `claude-code/default` |
| `x-ymir/start` | `settings/write` key, scope `session` | the client's start settings `{env?, model?, thinking?, fallback?}`, write only and kept in memory (no file, no event). When the agent cannot run `model` (or, with no `model`, the model that it is set to run) and it can run `fallback`, the session runs `fallback` and gets a warning `notice` item. A session with no `model` setting keeps the model as its own (one `settings.updated`). The runner does not apply `env` and `thinking` yet. Another `x-ymir/` key gets `setting_scope` |
| `x-ymir/error` | agent message item data | why an agent message failed |
| `x-ymir/reduction_kind` | compaction item data | what reduced the context: `history_summary` or `tool_results` |
| `x-ymir/nested` | script tool call item data | the writes and edits of the script: `{calls: [{id, name, status: "ok"\|"error", arguments: {path}, details?: {patch}}], complete, omitted}`. `patch` is a unified line diff; a long one ends with a `\ patch cut` line. The field holds whole records up to 64 KiB; `omitted` counts the others. The details of a write or edit tool call carry `patch_coarse: true` only when the patch is coarse (the diff search stopped at its budget and the patch removes and adds the changed middle whole); `x-ymir/nested` does not copy it |
| `x-ymir/custom` | item kind | an item of an extension |
| `x-ymir/highlight` | item data (`item.started`, `item.completed`, snapshot items), `item.updated` data | the code spans of the item's texts, from the server's tree-sitter grammars (see "Code spans") |
| `x-ymir/pty.output`, `x-ymir/oracle`, `x-ymir/grammar.notice`, `x-ymir/grammar.progress`, `x-ymir/grammars.installed` | event types | terminal output, oracle progress, the grammar Install notice and grammar install progress |
| `x-ymir/...` methods | method table | experimental methods; their shapes are not fixed in version 1. The table marks them for `capabilities.experimental`; the host does not check that flag yet |

### Tool output presentation

`item.completed` and snapshot `tool_call` data carry `x-ymir/presentation`, a string enum.
Running items and older servers can omit it. It describes the result, not the script input:

| Value | What the client displays |
|---|---|
| `source` | Code. Use `output` spans in the original byte coordinates. |
| `source_unknown` | Code without an available grammar; show plain text. |
| `source_cut` | Code with a highlight limit note. Keep spans for the part that fit. |
| `patch` | Render `result.patch` as a diff, even without a grammar. |
| `patch_cut` | Render the diff with the spans that fit and a highlight limit note. |
| `stdout`, `stdout_ansi` | Command output. Apply terminal colors only for `stdout_ansi` (SGR). |
| `failed` | Failed output. Failure emphasis takes precedence over syntax and SGR colors. |

A tool can declare that its `output` bytes are source with `result.source: {"path":"a.zig"}`.
A `read` uses `args.path` and highlights its numbered source lines. The same grammar handles
both. A string `result.patch` declares a patch; `args.path` selects its optional grammar.
No command name, file extension in stdout, or empty span list changes stdout into source.
This metadata does not change the text returned to the model.

The `result` of a `codemode` call has these fields when they apply:

| Field | Meaning |
|---|---|
| `stop_reason` | Why the call ended before its script did. See the values below. |
| `error_line` | The line of the code that ran at which the script failed. |
| `source` | The whole code that ran, only when the server repaired `args.code`. |
| `resumed` | `true`: the call resumed a kept script; `error_line` is a line of that script. |

When a turn ends with an open tool call of any tool, the call fails with the error `interrupted`
and a `stop_reason`. `cancelled` (the user) and `steered` (a message) are stops that a person asked
for. The others are failures: `turn_failed`, `turn_ended`, `backend_ended`, `run_limit`,
`replaced`, `host_closed` and `host_ended`. An older server gave no `stop_reason` with this error:
a client then does not know who ended the call. A client shows a reason that it does not know
as a failure.

### Code spans

The server colours code; a client only draws. `x-ymir/highlight` is a list of entries
`{field, index?, spans}`. `field` names the text the spans index:

| `field` | The text | When |
|---|---|---|
| `args.code` | a codemode call's script | the language of the script (Lua) |
| `result.source` | the whole code of a codemode call that the server repaired; replaces `args.code` | the language of the script (Lua) |
| `output` | numbered `read` lines or declared source output | the grammar of the source path |
| `result.patch` | a tool's typed patch | the path's grammar, on `+`, `-` and context lines |
| `x-ymir/nested` | record `index` of a script's `x-ymir/nested` calls (`index` absent: 0) | the grammar of the record's path; offsets in the record's `details.patch` |
| `text` | an agent message's text | each fenced block whose language a grammar names |

`spans` is a list of `[start, len, role]`: a byte offset and a byte length in the field's text, sorted by
start, with no overlap. `role` is the index of one of these roles, in this order: `plain` 0, `keyword` 1,
`keyword_control` 2, `keyword_import` 3, `type` 4, `function` 5, `constant` 6, `constant_builtin` 7, `string` 8,
`string_escape` 9, `number` 10, `boolean` 11, `comment` 12, `punctuation` 13, `punct_bracket` 14,
`variable_builtin` 15, `property` 16, `attribute` 17, `operator` 18, `keyword_operator` 19,
`keyword_directive` 20, `punct_delimiter` 21, `punct_special` 22, `string_special` 23, `function_macro` 24,
`namespace` 25, `module` 26, `label` 27, `macro` 28, `todo` 29, `debug` 30, `lifetime` 31, `text_literal` 32,
`text_uri` 33, `parameter` 34, `parameter_reference` 35, `tag` 36, `tag_delimiter` 37, `tag_attribute` 38,
`tag_tsx` 39. A client maps each role to a colour of its theme; it skips a span with an unknown role, a span
before the end of the span before it, and the part of a span past the end of its text.

- Spans come only from a tree-sitter grammar and its `highlights.scm`. A text with no grammar, or a grammar with
  no highlight query, has no spans and shows plain. Built-in grammars embed their query; installed grammars read
  `~/.ymir/grammars/<id>/<version>/queries/highlights.scm` (or `<id>/local/queries/`), never a file of the
  project.
- Caps: the server highlights at most 256 KiB of text per item (a text past it gets no spans) and sends at most
  16384 spans per item; after the last span the text shows plain. A client keeps at most 16384 spans per text.
- A streaming agent message gets `item.updated` spans at most every 100 ms; the text after the last update
  shows plain. `item.completed` carries the spans of the whole text. A tool call's spans come with its
  `item.started` and `item.completed`.
- An `item.updated` replaces the spans of the fields it names; the other fields keep theirs. An `item.delta`
  drops the spans that end after its `offset`.
- A client of a server without highlights shows plain text.

## A minimal client

The block below uses `proc.run` and drives the runner directly. For a client of the host socket, see `proc.spawn`
and `sock.connect` in [scripts.md](scripts.md). The block shows the real lines in two runs of the binary under test
(`arg[1]`):

1. it starts a host with a private state root, reads its `ready` line, and checks that the socket exists;
2. it drives one runner directly over stdin and stdout, the way the host does: `session/read`, `turn/start`, an
   unknown method, and a method nobody serves. The end of stdin ends the runner, so the turn ends `interrupted`.

```lua run
local bin = assert(arg[1], "the binary under test")
local dir = path.join(".zig-cache", "wire_md")
fs.remove_tree(dir)

-- 1. The host prints `ready unix:PATH` when the socket listens; the timeout stops it.
-- A Unix socket path has about 100 bytes at most. Use a short private fixture path.
local fixture = assert(safe_root.new())
local sockets = path.join(fixture, "s")
local host = proc.run({ bin, "--host", "--listen", "unix:" .. sockets,
  "--state", path.join(dir, "state") }, { timeout = 2 })
local socket = host.stdout:match("^ready unix:(%S+)\n")
local exists = socket and fs.exists(socket)
assert(fs.remove_tree(fixture))
assert(exists, host.stdout .. host.stderr)

-- 2. The same JSON lines, sent to one runner.
local root = path.join(fs.cwd(), dir, "project")
assert(fs.mkdir(path.join(root, ".git")))
local requests = {
  { id = 1, method = "session/read", params = { session = "s_doc" } },
  { id = 2, method = "turn/start", params = { session = "s_doc", input = { text = "hello" } } },
  { id = 3, method = "nope/never", params = {} },
  { id = 4, method = "session/end", params = { session = "s_doc" } },
}
local input = {}
for _, r in ipairs(requests) do
  r.jsonrpc = "2.0"
  input[#input + 1] = json.encode(r)
end
local run = proc.run({ bin, "--run", "--root", root, "--session", "s_doc",
  "--state", path.join(dir, "state") }, { stdin = table.concat(input, "\n") .. "\n", timeout = 20 })
assert(run.ok, run.stderr)

local replies, events, last_seq = {}, {}, 0
for line in run.stdout:gmatch("[^\n]+") do
  local m = json.decode(line)
  if m.method == "event" then
    local e = m.params
    if e.seq then
      assert(e.seq == last_seq + 1, "durable events come in seq order")
      last_seq = e.seq
    end
    events[#events + 1] = e.type
  elseif m.id then
    replies[m.id] = m
  else
    assert(m.method == "runner/ready")
  end
end
assert(replies[1].result.session.id == "s_doc")
assert(replies[2].result.queued == false and replies[2].result.seq >= 1)
assert(replies[3].error.code == -32601 and replies[3].error.data.kind == "method_not_found")
assert(replies[4].error.data.kind == "unsupported" and replies[4].error.data.capability == "session/end")
local started, completed
for i, t in ipairs(events) do
  if t == "turn.started" and not started then started = i end
  if t == "turn.completed" then completed = i end
end
assert(started and completed and started < completed, table.concat(events, " "))
assert(fs.remove_tree(dir))
```

A client of the host sends the same lines over the socket, after `initialize` and `initialized`, and gets the same
replies and events. The host side is tested in `server/src/host/host_test.zig`
"host: handshake, forwarding, an ask and raw fan-out through the socket".

## The schema file and the wire id

`docs/api/schema-v1.json` is the machine-readable wire: the message types under `$defs`, and the tables
`x-methods`, `x-events` (with `durable`), `x-errors` (kind to code) and `x-item-kinds`. The doc check fails when
the schema has a method, an event or an error kind that this page does not list.

The wire id is the 64-bit FNV-1a hash of the schema file's bytes, written as 16 lowercase hex digits
(`server/src/host/host.zig:wire_id`). The build embeds the file, so `server_info.wire` changes with any byte of the
schema. A client computes the same hash from the schema it was built with and compares.
