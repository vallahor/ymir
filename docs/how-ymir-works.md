# How ymir works

This page explains the model of `ymir-server` for contributors and for authors of clients and plugins. Each
algorithm is told in words, then in short pseudo-code, with the source file that implements it. The wire itself
(methods, events, errors) is in [wire.md](wire.md).

This version has the chapters on the architecture, on sessions and events, and on storage. The chapters on the turn
loop, codemode and search, the payload and the prompt cache, policy and sandbox, and workers and the planner come
with the code they describe.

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
`queue.updated`, `request.*`, `settings.updated`, `inbox.updated`, `worker.updated`) gets the next `seq` and is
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
`request.resolved` with the answer and its author, and the turn goes on. A later answer gets `conflict`. A worker
cannot ask yet, so its ask is a deny with the rule's reason.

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
