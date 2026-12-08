# Security

This page describes what ymir lets an agent do and how a user changes it. How the check works inside is chapter 6
of [how-ymir-works.md](how-ymir-works.md#6-policy).

## Policy

The policy decides on every tool call before it runs: allow, ask or deny. It decides on actions, never on tool
names, so the same rule holds for a direct call, a codemode script, a helper, bash and an MCP tool. A tool that
ymir does not know is denied.

## Rules

A policy is the settings key `policy`, in any settings file:

```json
{
  "policy": {
    "rules": [
      { "deny": "exec git push *", "why": "the parent merges" },
      { "ask": "file.write docs/**" },
      { "allow": "exec zig build *" }
    ],
    "ask_timeout_s": 600
  }
}
```

A rule is a decision and a pattern: `<kind> <target>`. The kinds are `exec`, `file.read`, `file.write`, `net`,
`git`, `signal`, `secret`, `spawn`, `msg`, `plan` and `mcp`.

- `exec` patterns are words in order. `*` as the last word matches the rest; `a|b` matches either word; a word with
  `*` inside matches like a file name.
- File patterns are paths. `*` matches inside one folder, `**` matches any depth, and `/` and `\` are the same
  separator. A relative pattern starts at the workspace, and `~/` at the home folder. `@project`, `@workspace`
  (also `@worktree`) and `@tmp` are named path sets; the floor uses `@ymir_state` and `@secrets`.
- `git` patterns are the sub-command and its risky flag: `push.force`, `reset.hard`, `worktree.remove`.
- `why` is shown to the model with the refusal.

Inside one layer the strongest decision wins (deny over ask over allow), then the longest pattern.

## Layers and the floor

The settings files of the layers are in [configuration.md](configuration.md#layers).

| Layer | From | It may |
|---|---|---|
| floor | built in | deny; nobody removes it |
| global | the global settings file | decide |
| project shared | the project file in the repository | only add a deny or an ask |
| project local | the project's local file | decide |
| session | the session's settings | decide |
| worker chain | the parents of a worker | only add a deny or an ask |
| role | built in | a worker writes only in its worktree and temp folder, and asks before a push |

The most local user layer with a matching rule decides: session, then project local, then global. A shared file
comes with a repository that someone else wrote, so it can only narrow: it never allows what a user layer denies or
asks. A policy that does not parse closes its layer: the layer denies everything until it is fixed, and the error
names the file.

The floor holds in every mode, also in `full`:

- ymir's own state (databases, settings, policy files) is written only by ymir;
- credentials (`~/.ssh`, `~/.aws`, `.env` files and similar) are neither read nor written;
- no command runs as another user (`sudo`, `doas`);
- `dd` and `mkfs` do not run, and the keychain is not read.

## Modes

The settings key `mode` (or `YMIR_SECURITY`) gives the decision when no rule matches:

| Mode | When no rule matches |
|---|---|
| `read-only` | only programs that read run; nothing is written |
| `ask` | asks; reads inside the workspace pass |
| `auto` (default) | allows |
| `full` | allows |

`YMIR_SECURITY` holds from the start. An unknown value stops the session runner with an error that names it. A settings write of `mode` (also `/ymir-mode`) replaces it: the next
decision uses the merged `mode` setting, together with the policy rules of the same write. The mode does not
turn the OS sandbox on or off: that is the second switch, `sandbox` (also `/ymir-sandbox`; see
[The sandbox switch](#the-sandbox-switch)).

## Asks

In the main session an ask shows a card to every client that drives the session. The first answer wins: `once`
allows this call, `deny` refuses it. Any later answer gets `conflict`. An interrupt cancels an open card. A
worker's ask goes up its chain (see [Worker asks and escalation](#worker-asks-and-escalation)).

One call can hold more than one action (a bash command line with `&&` or `;`). The card names every asked action
of the call at once. A refusal names every deny rule of the call once, then each asked action. An asked action
that the user allowed for the session or the project (the `policy_grants` list) is allowed and left out of both
texts; a grant never turns a deny into allow. The audit row names the action that the deciding rule covers, for
example `exec git commit -m y` of `git add x && git commit -m y` under `ask exec git commit *`.

## The question card

ask_user{} shows the user a question card in the main session only; a worker has none and asks its parent. The
answer is data for the model: it never allows a tool call, and the policy check does not read it. Each answer is
logged in ymir.db (`ask_log`: the time, the folder, the question key, the question and the answer). A kept answer
("remember") answers the same key in the same folder for 90 days, and only when the user chose to keep it; it is
marked "remembered" in the text the model gets.

## The backlog

The project's backlog (planner.db) holds the user's answers so that a fold does not lose them. Only a client of the
user writes an answer, an approval, a rejection, a reopen or a removal (the `x-ymir/backlog/*` methods); the agent's
`backlog{}` only adds items and marks them done or blocked, and a call that tries to set a state or an answer is
refused. An approved item never grants a tool permission: the policy check does not read the backlog. `clear` with
`state: "all"` removes every item of the project and needs `confirm: true`.

## Worker asks and escalation

A worker shows no card. Its ask goes to its parent, the holder, which answers in code by its own policy and grants:

- an allow allows this call only;
- a deny refuses it with the rule's reason;
- an ask goes on to the holder's parent. At the top session the ask shows the card to the user, with the worker,
  the action, the rule and the chain. Only `once` allows a worker's call; `session`, `project` and `deny` refuse it.

Only the holder of an ask answers it, once, and the worker accepts only the answer to its own ask. A message is
never an answer: `msg` refuses a text that starts with `[ymir approval` (any case, after white space: a wake
or an item mail) and a reply to such a mail. An ask with no answer after `ask_timeout_s` (seconds, a fraction
too) is a deny. A holder that ended, or a top session that no user watches, is a deny at once. With the policy key
`"unattended": "wait"` an ask to a top session that no user watches waits up to `ask_timeout_s` instead; it is
still a deny when nobody answers. The most local layer that sets either key decides. Each ask uses the key of
the session that sends it on: the worker's own for its ask, the holder's for an ask it passes up. The refusal
tells the worker who denied the call and why, so it can report the block.

A holder can send an action that its policy allows on to someone else, with the policy key `escalate`:

```json
{
  "policy": {
    "rules": [{ "allow": "exec make *" }],
    "escalate": [
      { "match": "exec make deploy*", "to": "user", "why": "production" },
      { "match": "exec make release*", "to": "parent_model" }
    ]
  }
}
```

- `match` is a rule pattern; `why` is shown with the ask.
- `user` sends the ask to the card of the top session's user. A deny of the top session still holds.
- `parent_model` hands the ask to the holder's model: it gets a mail `[ymir approval item] #id` and answers with the
  tool `approval{id, answer="allow"|"deny", note?}`. Only the holder's model can answer, and only that row.
- When both kinds match the actions of one call, `user` wins. `escalate` never turns a deny into an allow.
- An entry without `match`, or with another `to`, closes its layer like a policy that does not parse.

## The risk review

A worker's change that touches security code, a schema or migration, the settings, the tests (a deleted test), a
gate or CI file, or more than 400 lines or 20 files gets a second look when `review_risky` is on. The reviewer is a
read-only, temporary run in the worker's checkout: it cannot edit, write, commit or start workers. Its verdict goes
to the parent with the worker's end notice, so a parent hears of a risky change and its review together. The review
never blocks the end: a failed or timed-out review still sends the notice, with `review failed: <why>` as its
verdict. The review only informs the parent: it grants and refuses nothing, and a merge stays the parent's choice.

## Scripts

Before a codemode script runs, each call whose argument is a table of literals is checked. If one is denied, no
statement of the script runs, and the refusal names every refused call (five, then a count) and each rule once,
also each deny rule of a bash command line, so one rewrite fixes them all. A call with a computed argument is checked when it runs.

## User shell lines

`command/exec` runs the user's shell line itself, in the session's working folder; it does not go to the agent's
bash tool. A `!cmd` line takes the route of the agent's bash: the hard locks and the policy check of the parsed
command line, then a shell of the session's main sandbox profile whose network goes through the allowlist proxy. A
deny ends the `command` item failed with the rule and its layer; an ask opens a card first, and a deny on the card
ends the item failed. The output streams as `item.delta` and the item keeps the text of the bash tool, within its
cap. While a turn runs, `command/exec` and `command/interrupt` get `conflict`; a prompt that comes while a line runs
waits in the queue.

A `!!cmd` line (`x-ymir/bypass` true) runs as a plain child of the server with the environment of the session's
shells: no hard locks, no policy check, no sandbox and no proxy, as in the user's own terminal. Only a local client
(author `via` `local`) may send it; another client gets `forbidden`, because a share must not give an unsandboxed
shell on the host. Its item data has `x-ymir/bypass: true`. Each one writes a row in the session's `user_bypass`
table before the process starts: the time, the item, the author, the client (the author's `via`), the folder and the
command (masked as in the audit log). No row, no run: when the insert fails, the line is refused with the reason
(`internal`). The end sets the exit code (null when the command did not exit by itself) and the end time; a server
that stops first leaves them empty. The table is made at the session's first `!!` line; a session file without it is
valid. There is no setting that turns `!!` off.

In either client, press F6 in a shell draft or click **Exclude from model context** above the input.
Tab from the input to the control and press Space or Enter to toggle it. The control starts off. It applies
only to this submission, not to a replacement draft or another session. It does not hide the command or
output from the timeline, change the policy decision, or remove an audit record.

Both kinds: the next turn's prompt starts with each ended line, its command and its text, in the user message; the
user item keeps the user's own text. A line with `exclude` stays out. The lines wait in the runner's memory (at most
four times the bash tool's cap) and go to one turn only.

## The audit log

Every deny and every ask writes one row in the session's `policy_event` table: the time, the tool, the action, the
rule and its layer, and for an ask the answer and who gave it. `session/policy_log {session, limit?}` reads these
rows and the `user_bypass` rows, merged by time, newest first (100 by default, at most 1000). A `!!` row has the
decision `user_bypass` (a word of the reply only, never stored), the item in `call_id`, the command in `action` and
`{"author", "exit"}` JSON in `note`. Tokens and keys in commands are masked before the
row is written. Allowed calls write no row.

## The policy block

When a layer has a deny or ask rule, the model gets the rules in its system text, at most 1024 bytes of rule lines;
the rest is counted. A rule that a more local user layer covers is left out. A change during a session reaches the
model as one notice. `YMIR_POLICY_SECTION=0` turns the block off; it exists only for benchmark control runs.

## File undo and rewind

The main session keeps snapshots of its work tree in a git store of its own, under
`<root>/.ymir/local/snapshots`, where the root is the git root above the working folder (the working folder itself without one). Workers, oracles, a working
folder that is `/` or `$HOME`, and `YMIR_SNAPSHOTS=0` take none. The store never touches the user's HEAD, index,
refs or stash. Each snapshot is a ref `refs/ymir/<session>/<time ns>/<kind>`: a turn keeps `before`, `after` and
`files`, an undo keeps its own states, and a `checkpoint` call keeps `cp`.

A `rewind` with `files: true` puts back each path that differs from the checkpoint's state to ymir's last known
state (after its last writing batch, checkpoint or rewind), and removes the files made since. Ignored files and
files left out by size are in no snapshot, so they stay. When one of these paths changed outside ymir since its last
known state, nothing is restored and the note names the paths; `force: true` restores them anyway. The model can set
`force`: the policy classes `checkpoint` and `rewind` as free, so it asks no one. The files that a rewind can write
are only files of the work tree, and only back to a state ymir saved. The note of the rewind lists what it restored
or why it restored nothing; with snapshots off it says so.

## OS sandbox

Every agent process starts through one API: `server/src/sandbox/guard.zig:spawn` (on the caller's loop) or
`server/src/sandbox/guard.zig:run` (to its end on a private loop). This covers the warm shells, the cold bash,
check commands, plugin processes and the provider CLI child. The policy check runs before the start and is the
same on every system. The OS sandbox is a second boundary below it.

The sandbox is on by default in every mode. The `sandbox` setting turns it off (see
[The sandbox switch](#the-sandbox-switch)); the shared project file may only turn it on. A profile (`server/src/sandbox/profile.zig:Profile`) holds:

- The write roots: the workspace, the session's temp folder, `/tmp`, the system temp folder and the tool
  caches below the home folder (`.cache`, `Library/Caches`, `.npm`, `.cargo`, `go/pkg`).
- Read-only trees inside the roots: in the git folder, the hooks folder, the files `config` and
  `config.worktree`, and the `config.worktree` of each linked worktree. Git runs these later, outside the sandbox, and a diff does not
  show them.
- The deny rules of the policy that name a tree (`deny file.write <tree>/**`, or one file). A glob that is
  wider (`**/.env`) stays with the policy check: a tree rule would deny more than the rule says.
- The hidden paths: the floor sets `@ymir_state` and `@secrets`. A process can neither read nor write them.
- The guarded folders: each folder and link on the way to a hidden, denied or read-only path. A process
  cannot rename or remove them, so a path cannot move away from its rule.
- The network mode (`sandbox_net`), the process limits and the environment keys.

Every path in a profile is a real path, because the kernel matches real paths. On macOS, `/var/folders/...`
is `/private/var/folders/...`.

The backends (`server/src/sandbox/guard.zig:Kind`):

| System | Backend | Confines |
|---|---|---|
| macOS | Seatbelt (`/usr/bin/sandbox-exec -p <profile>`) | writes, reads of hidden paths, the network, limits |
| Linux | bwrap (`/usr/bin/bwrap`) | writes, reads of hidden paths, the network (with the relay), limits |
| Windows | pass-through: the command runs as it is, in a job object | limits and the process tree only |

A backend that lacks a capability says so: `server/src/sandbox/guard.zig:Guard` gives a `Status` with the
backend, its capabilities, the missing ones and the reason. The session header shows `sandbox`,
`sandbox (writes only)` or `no sandbox`. A start whose profile needs a missing capability fails with
`CapabilityMissing`, unless the caller passes that the user accepted it. On Windows this is the safe
default: an `exec` card asks first (`sandbox_windows_exec_ask`). A card that the sandbox would make
unnecessary is skipped only when the backend confines writes, so a missing boundary never skips a card.

Two cases do not confine:

- macOS inside a sandbox: Seatbelt refuses a second profile. The outer sandbox holds, and the status says
  `already inside a sandbox (its rules apply)`.
- Linux without bwrap: the status names the missing program.

bwrap unshares the network for every mode but `on`: the namespace has only its own loopback. For
`allowlist`, bwrap binds the proxy's Unix socket at the same path and runs the shell under
`ymir-server net-relay --socket <path> --listen <http port>,<socks port> -- <command>`
(`server/src/sandbox/relay.zig`). The relay brings up the namespace loopback, opens both ports on 127.0.0.1
and forwards each connection to the proxy through the socket. The proxy reads the first byte to choose
SOCKS5 or HTTP. The relay exits with the command's exit code. The proxy keys of the environment point at the
relay's ports.

Without the relay (the binary is missing, or its ports do not open) or without the socket, an `allowlist`
on Linux gets a closed network with only the namespace loopback. This is stricter than the allowlist, so it
needs no card. The session gets a warning that names the cause (`server/src/sandbox/guard.zig:net_warning`),
on the same path as a proxy that did not start. `sandbox_net: on` stays open.

The process limits come from the process layer (`server/src/process/child.zig:Limits`): `setrlimit` on POSIX
(file size, CPU seconds, processes, address space) and the job object on Windows (CPU time, active
processes, job memory).

When a sandboxed command fails and its output shows a refusal, the command's result gets the sandbox lines of
`server/src/sandbox/guard.zig`:

- `hint`: what the sandbox allows, and to work inside the project or ask the user to turn the sandbox off.
- `refused_line`: the path that the output names and what refused it: a deny rule of the policy, a read-only
  tree, or the writable trees. It gives no line for a hidden path, so the refusal line never names one.
- `secret_line`: for a hidden path that the output names, the answer of the grant card (`SecretGrant`), which
  asks the user to allow that path. Without a named hidden path, a run that has `ask_user{}` gets `ASK_PATH`:
  ask the user for the exact file. A run without a grant or without `ask_user{}` gets no line.
- `change_line`: when the sandbox state changed since the last bash command, the new state and the count of
  commands and background jobs that still run under the old profile.

The tests are in `server/src/sandbox/guard.zig` and `server/src/sandbox/macos_test.zig`. The macOS tests run
the real `sandbox-exec` in a private temp folder with a private HOME, for example
"sandbox macos: python, nested bash and a link do not leave the root". Seatbelt adds about 5.5 ms to a
process start in a Debug build (7.5 ms against 2 ms).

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

### Sandbox levels

`sandbox_level` (`"standard"` by default) is one slider, from the least strict
(`server/src/sandbox/level.zig`):

| Level | Floor locks | Shell writes | Shell network |
|---|---|---|---|
| `off` | none | anywhere (no OS sandbox) | open |
| `floor_state` | ymir state | anywhere but the floor | open |
| `floor_secrets` | + secrets | anywhere but the floor | open |
| `floor_startup` | + startup files | anywhere but the floor | open |
| `open` | + commands (the whole floor) | anywhere but the floor | open |
| `standard` | the whole floor | project, git folders, scratch, temp, tool caches | `sandbox_net` |
| `guarded` | the whole floor | project, git folders, scratch, temp | `sandbox_net`, at most `allowlist` |
| `locked` | the whole floor | scratch and temp only | off |

The floor locks are the floor rules of the policy, in groups: ymir state (`file.write @ymir_state`, `signal ymir`),
secrets (`@secrets`, `secret *`, the keychain command, the ssh agent socket), startup files (`file.write @startup`:
the home's shell login files, `~/.gitconfig`, `~/.config/git`, `~/.config/fish`, `~/Library/LaunchAgents`,
`~/.config/systemd/user`, `~/.config/autostart`), and commands (`sudo`, `doas`, `dd`, `mkfs`). `guarded` and
`locked` also give the shells a short environment (`PATH`, `HOME`, `LANG`, `TERM`, `TMPDIR`, `USER`, `SHELL`, and the
proxy keys). At `off` the hard lock refusals of a command text do not hold either. `sandbox: "off"` turns off the
OS sandbox only, as before levels: the floor locks stay with `sandbox_level`. The shared project file may only
make the level stricter. The OS profile takes the level at the session start; a change to or from `off` holds
from the next command.

`/ymir-sandbox level LEVEL` writes the session's `sandbox_level` (and `sandbox: "on"` for a level that is not `off`).
An agent's text that lowers the level gets `forbidden`: `only the user lowers the sandbox level`. An unknown level
gets `invalid_params`. The tests: `server/src/sandbox/level.zig` "sandbox level: words, order, the sandbox
switch, an unknown word is an error", `server/src/policy/policy_test.zig` "policy floor: each sandbox level keeps
its floor locks, in full mode too", `server/src/runner/runner_test.zig` "runner: /ymir-sandbox level writes the
session level; an agent may only go stricter".

## Network allowlist and proxy

`sandbox_net` sets the network of a sandboxed process:

| Value | Network |
|---|---|
| `off` | none |
| `localhost` | local addresses only |
| `allowlist` (default) | only the proxy, which allows the listed hosts |
| `on` | open |

The OS sandbox filters addresses and ports; it cannot filter host names. So with `allowlist`, the profile
allows only the two ports of the proxy on 127.0.0.1, and the proxy decides the host name
(`server/src/sandbox/proxy.zig:Proxy`). The proxy has an HTTP port (CONNECT, and plain `http://` requests)
and a SOCKS5 port. The sandbox layer sets `HTTP_PROXY`, `HTTPS_PROXY` and `ALL_PROXY` (and their lower-case
forms) in the process environment. `NO_PROXY` keeps local addresses off the proxy. A tool that ignores these
keys gets no network: the allowlist fails closed.

Each shell has its own token. The shell sends it as the proxy password (`ymir:<token>`). The token names the
shell for the decision and its audit row, and a process without a token cannot use the proxy.

The proxy decides each connection in this order (`server/src/sandbox/net.zig:decide`):

1. A `net` policy rule (`allow net host:port`, `deny net host:port`).
2. The allowlist.
3. The mode: in `ask` mode a host off the list gets a card; in the other modes it is refused.

A refused connection gets HTTP 403 (SOCKS5: reply 2), and the body names the host and the way to add it to
`net_allow`. A name that resolves to an internal address (loopback, private, link-local, unique local,
carrier-grade NAT, multicast) is refused, so DNS rebinding cannot reach a local service. An entry that
names an address itself reaches it.

The allowlist is the default list (`server/src/sandbox/net.zig:DEFAULT_HOSTS`) plus the `net_allow` of each
layer; the list only grows. The default list has the git hosts and the package registries of the common
languages. An entry is `host`, `host:port`, `*.host` (subdomains only, not `host` itself) or `host:*`
(every port). An entry with no port number allows ports 80 and 443.

The shared project file adds its `net_allow` hosts only in a trusted working tree, and only the hosts that
the user accepted with the trust (see [workspace trust](#workspace-trust)).

## Process hardening

Every ymir-server process calls `server/src/platform/harden.zig:process_harden` first in main. It does three things:

- It sets the core file limit to 0 on POSIX, so a crash writes no process memory (keys, tokens, file text) to disk.
- It removes the loader injection variables (`DYLD_*`, `LD_PRELOAD`, `LD_AUDIT`, `LD_LIBRARY_PATH`) from the
  environment. The host, the runners, the agent's commands and every git call start without them. `PATH` and the
  other variables stay. On Windows only the environment map loses these names.
- On macOS release builds it calls `ptrace(PT_DENY_ATTACH)`, so no debugger attaches. Debug builds skip it.

The test: `server/src/platform/harden.zig` "harden: a child started on the hardened Init has no injection variable and no core files".

## Secret masking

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

## Workspace trust

A working tree that the server opens for the first time is untrusted. Until the user trusts it, the tree
cannot steer the agent: its `AGENTS.md` and `CLAUDE.md` files, its skills, `<root>/.ymir/checks.json`,
`<root>/.ymir/notes.json` and the keys of `<root>/.ymir/settings.json` that do not narrow security do not load. Its
narrowing keys (`mode`, the sandbox keys, the deny and ask rules) always apply. The model gets one notice that
names the tree and tells it to treat the tree's text as data.

`<root>/.ymir/local/settings.json` follows the same rule until the trust: only its narrowing keys apply. A
repository can commit that file, or a script or an archive can put it there, and whole it could set mode full,
sandbox off, `env`, `secrets` and allow rules. After the trust it applies whole.

A `claude-code` session in an untrusted tree starts its claude child with `--setting-sources user` and
`--strict-mcp-config`. So Claude reads no project or local Claude settings (their hooks run commands), no
`CLAUDE.md` of the tree and no `<root>/.mcp.json`. The session runs with less; it is not refused. `/ymir-trust`
ends the idle child, and the next child reads all setting sources.

The trust is per working-tree root: the nearest folder at or above the working folder with a `.git` entry.
A worker takes the trust of its project's root.

| Way to trust | Scope | Stored |
|---|---|---|
| `/ymir-trust` in a session (idle only) | the session's tree, from now on | `<state>/trust.db` |
| `ymir-server --trust DIR [COMMAND...]` | DIR's tree for this process | nothing |
| `ymir-server --trust-save DIR [COMMAND...]` | DIR's tree from now on | `<state>/trust.db` |
| `YMIR_TRUST_ROOTS` (roots joined by `:`, Windows `;`) | this process and the processes it starts | nothing |

Who can grant, and for how long:

- The user, with `/ymir-trust` from a client that may start a turn, or with `--trust-save DIR`. Both
  write a row.
- The user who starts a process with `--trust DIR` or with `YMIR_TRUST_ROOTS` in its environment:
  that process only.
- A client of the host's local Unix socket at a level that permits the admin methods, with the create
  key `x-ymir/invocation-trust-root` of `session/create` (what `ymir -p --trust DIR` sends). Another
  transport or level gets `forbidden`. The grant covers only the session that the client creates.
  That session belongs to the creating connection: when the connection ends for any reason, the host
  ends the runner (first in order, then by force after the grace). A reopen is untrusted.
- The host, for a worker: the parent session's trust in `YMIR_TRUST` and its accepted hosts in
  `YMIR_TRUST_HOSTS` (a JSON list, or `null` for every host). A missing or bad list accepts no host.

The authority model: a drive or admin client of the host's own Unix socket acts for the user, because it
can already send `/ymir-trust`, which writes a lasting row. So its create-key grant, which is smaller (one
session, for the life of the connection), is not an escalation.

The limit: a command that the agent runs is the same user and can reach the host socket. So the
create key and `--trust DIR` are not a barrier against the agent itself. The barrier would be the
sandbox's socket deny list, and today no setting puts the host socket in it. The trust code does not
depend on that list.

`<state>/trust.db` is a consent store (`server/src/settings/trust.zig:trust`). The server opens it only when
the file and its folder belong to the user and nobody else can write them. A store that is unsafe or does not
read gives an untrusted tree, and the runner logs why. Only a user's act writes a row: there is no rule that
trusts a tree because the server saw it before. Every folder above the store must be closed to writes by
others, so a store under a sticky folder such as `/tmp` (mode 1777) is untrusted. The checks name paths
and do not pin them: a folder that the same user renames after the check is not detected.

A trust records the `net_allow` hosts that the tree's shared settings file has at that time. When the
repository adds a host later, the host does not apply. `session/read` names it in `x-ymir/state`
(`workspaceTrust` with `x-ymir/hosts_pending`), commands/list offers `/ymir-trust` again, and `/ymir-trust`
accepts it. A root in `YMIR_TRUST_ROOTS` accepts every host of its file. The sandbox reads the list when the
session starts, so an accepted host reaches the shell from the next session.
