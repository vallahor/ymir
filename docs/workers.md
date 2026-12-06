# Workers

This page is the contract of workers: every unit of work that runs apart from the caller's turn.
A worker is either a **model run** or a **net run**. There are no nets outside workers, and one
API commands both: `start`, `worker`, `msg`, `wait` and `plan`. There is no `net{}` helper for
the model, and no separate Nets panel, tab or switch in the UI. The host side of workers (the
scheduler, slots, worktrees, cleanup, the oracle) is in
[how-ymir-works.md](how-ymir-works.md#7-workers-and-the-planner).

## Actors

A worker is an actor with an address, a parent and an end. Its parent is the session
(`sup:<session>`) or the worker that started it.

- A **model run** (`yw_...`) is a worker running an agent turn loop. Each step that needs judgment
  is a model turn.
- A **net run** (`net_<run>`, where the run id is `nr_<16 hex>`) is a worker running a durable
  strategy (a Petri net). It waits, retries, joins and routes typed results without a model turn
  between firings, and delegates steps that need judgment to child model-run workers.
- A worker ends once. Its parent gets one end notice as mail and does not poll for it.

## Start, msg, wait and plan

| Call | Model run | Net run |
|---|---|---|
| start | `start{task, name?, model?, ...}` | `start{net = TEXT, tokens? = {PLACE = {TOKEN, ...}}}`, or `start{net_strategy = NAME, tokens?}` |
| status | `worker{id = "yw_..."}` | `worker{id = "net_<run>"}` |
| stop | `worker{id, cancel = true}` | `worker{id = "net_<run>", cancel = true}` |
| message | `msg{to = ID, text}` | `msg{to = "net_<run>", place = INBOX, text}` (see "The inbox table") |
| wait for the end | `wait{ids = {ID}}` | `wait{ids = {"net_<run>"}}`, or `wait{mail = true}` |
| plan step | `plan{}` starts a step's worker | not yet: a net run is not a plan step owner |
| rename | `worker{id, name}` | no |

### Worker names

A start never refuses a worker because of its name (`start{}`, `worker{action = "start"}` and plan
steps; `server/src/workers/worker_name.zig`):

- The standard form: each run of blanks and controls is one space, the ends are trimmed, and a
  leading lane code with `:` or `-` becomes `CODE topic` (`NM3: fix` gives `NM3 fix`), as the GUI
  derives display titles. A name in the standard form stays byte-identical.
- A missing or unusable name (empty, no letter or digit, more than 96 bytes) takes the step title
  of a plan step, else the first words of the task's first line (at most 6 words and 48 bytes, up
  to the end of its first sentence).
- With no words to infer, the worker starts as `Unnamed worker`, and the start result ends with
  `It needs a name: worker{id="yw_...", name="..."} renames it.`
- `worker{id, name}` renames a run of the caller's tree: `Done: yw_... is now named NAME.`

- `start{net}` takes only the fields `net` and `tokens`. Other fields refuse:
  `start: unknown field task; fields: net, tokens`. A consultant, a reviewer and an oracle start no
  net run.
- `start{net}` validates the net, starts the run with the caller as its owner, and returns
  `Started net_<run>; its end comes as mail. worker{id="net_<run>"}: status; cancel=true: stop.`
  and the run receipt. A net that does not validate refuses with its md lines.
- `worker{id = "net_<run>"}` shows the state, the token count of each place, the open operations
  and the last error.
- `worker{id = "net_<run>", cancel = true}` checks that the caller owns the run, ends the run's
  open worker operations and stops the run. A run that already ended has nothing to cancel.
- `wait{ids = {"net_<run>"}, seconds?}` waits until the run fails, stops or ends, or the wait
  times out. Its entry has the shape of a worker's: `id`, `state` and `status` (`ended` or
  `timeout`), `net_state` (the run state) and `text` (the status line of `worker{id}`; on a
  timeout, then `No end after N s: you get a message when it ends.`). An unknown run refuses with
  `worker: no net run <run>`. The end notice mail still comes.
- The end notice of a net run is one mail row from `ymir` to the owner:
  `net NAME (RUN) STATE`, with `: FAILURE` when the run failed. It wakes a sleeping worker like the
  end notice of a worker.

### Which net controls go behind `worker{}`

| Control | Where |
|---|---|
| status | `worker{id}` |
| stop | `worker{id, cancel = true}` |
| check (validate, no run) | internal: `start{net}` validates first; the GUI editor validates each change |
| edit | internal: the GUI and plugins, through `x-ymir/net/*`; a later `worker{id, edit, base}` option |
| pause, resume | internal: the GUI and plugins; a later `worker{id, pause = true}` option |
| step, drive | internal: the host's net driver and the engine tests |

There is no `net{}` helper for the model. The workers API (`start`, `worker`, `msg`, `wait`) is
the only model route. The internal `net{}` helper in `server/src/codemode/net_helper.zig` stays
only for engine tests and the host's net driver.

## Strategies

A strategy is a worker's named net that `start{net_strategy = NAME, tokens?}` runs instead of
inline net text. A task kind picks a default strategy.

- `strategy` already names the supervision strategy of a worker start (`one_for_all`,
  `rest_for_one`). A worker's net strategy uses `start{net_strategy = NAME, tokens?}` so the two
  never clash. It takes only the fields `net_strategy` and `tokens`:
  `start: unknown field task; fields: net_strategy, tokens`.
- Strategies are baked native in the binary and overridden by `project.db` rows or plugins. A name
  resolves in this order, first hit wins: session, `project.db` row, plugin, then baked native.
  There is no `.ymir/nets/` strategy folder; the legacy folder lookup
  (`server/src/workers/tools.zig:NET_STRATEGY_FOLDER`) is being removed by slice `STRAT-STORE`.
- A name is `a-z` first, then `a-z`, `0-9`, `_` and `-`, at most 64 bytes. Another name refuses
  with `start: net_strategy is a name of a-z, 0-9, _ and -, at most 64 bytes:
  start{net_strategy="lane"}`.
- An unknown name refuses and lists the known names (at most 32, sorted):
  `start: no net strategy "NAME"; known: a, b`.
- Bad `tokens` refuse as for `start{net}`.
- A task-kind lookup maps a task kind to a default strategy (session, then project, then baked),
  running before the baked names so the resolution order above stays valid.
- The first baked strategies are the built-in worker strategies
  [lane](orchestration/lane.md) and [integrate](orchestration/integrate.md) (decision
  `default-net-strategies-ship-native-in-the-binary-lua-or-nati.md`).

## Recovery and policy of workers

- A model-run worker survives a host restart: a running run is queued again (`host_restart`), and
  a sleeping run stays asleep without a process. A net-run worker is recovered by its engine (see
  "Durability and recovery").
- A model-run worker meets the policy of its worker chain: a child is never wider than its parent.
  A net-run worker's effects meet the policy of the session that owns the run (see "Policy").

## Nets

A net is the durable strategy format of a net-run worker. It is a Petri net: places hold tokens, and
transitions move tokens from place to place. A transition can run one effect: a command, a check, a
worker, a message, a question to the user, a wait or a timer. The server keeps the state of a net on
a durable log. A net goes on after a crash and after a restart of the host.

## What a net is

- A **place** holds tokens. A place can have a capacity.
- A **token** is a Lua value that moves through the net: a PR number, a try count, a result.
- A **transition** takes tokens from its input places, runs its handler and puts tokens on its
  output places. This is a **firing**.
- A **guard** is a pure Lua block. It decides if a transition can fire with the tokens it found.
- A **handler** is the effect of a transition. The set of handlers is closed (see "Handlers").
- A **run** is one start of a net. It has its own copy of the net text, its **marking** (the
  tokens on each place), its open operations and its log.

The text of a net is a Markdown file in one fixed format. The same net is also a Lua table. The two
forms hold the same data. Each form converts to the other with no loss.

## When to use a net

Use a net when work waits for something that is not the model:

- a loop: watch CI, give a failure to a worker, watch again, at most N times;
- a chain: run a lane, gate its commit, merge only the gated commit;
- a wait: poll an outside job on a timer, then report once;
- a fan-out: start N workers in parallel, then join their results;
- a retry: run a command again after a delay that grows.

Without a net, the model polls. Each poll is a turn, and each turn reads the whole context again.
With a net, the model writes the net once, starts it and reads one result at the end. The net holds
no process and no model while it waits.

Do not use a net:

- for one command, or for a script that ends inside the codemode time limit: use codemode;
- when each step needs judgment: that is a model turn. A net can give that step to a worker;
- to explore code or to make a plan;
- to replace the worker scheduler or the planner. That change stays "measure first".

## The Markdown format

### Text rules

- The file is UTF-8 with LF line ends. A CR before a LF is removed when the file is read.
- The file has at most 65536 bytes and ends with one LF.
- Outside Lua blocks and the notes, a line has no tab and no space at its end.
- One blank line separates two parts (a heading, a paragraph, a table, a block). There are no
  two blank lines in a row outside Lua blocks and the notes.
- A net name matches `[a-z][a-z0-9_-]*` and has at most 64 bytes. The file of a project net is
  `NAME.md`.
- A place or transition name matches `[a-z][a-z0-9_]*`, has at most 32 bytes and is not a Lua
  keyword (`end`, `in`, `and` and the others). Place names are unique. Transition names are unique.

### The parts, in this order

| Part | Needed | Content |
|---|---|---|
| `# net NAME` | yes | the first line of the file |
| `## Purpose` | yes | one paragraph: what the net does and when it ends |
| `## Limits` | no | a table of the limits that differ from the defaults |
| `## Places` | yes | the places table |
| `## Inbox` | no | the places that take messages |
| `## Transitions` | yes | the transitions table |
| `## Code` | no | the Lua blocks |
| `## Notes` | no | free Markdown, kept byte for byte |

A part that is not needed is left out when it is empty. Each heading line is exact: one `#` or two,
one space, the text.

The skeleton of a net file:

~~~markdown
# net retry-once

## Purpose

Run a command. When it fails, wait 10 seconds and run it one more time.

## Places

| place | capacity | note |
|---|---|---|
| job | 1 | the command and the try count |
| tried | 1 | the result of one try |
| done | - | the last result |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| attempt | job | tried | bash | run the command |
| again | tried | job | timer | the first try failed |
| finish | tried | done | lua | it passed, or it was the second try |

## Code

```lua attempt.run
return {cmd = tok.job.cmd, timeout = 60}
```

```lua attempt.done
return {tried = {{cmd = tok.job.cmd, tries = tok.job.tries + 1, exit = res.exit}}}
```

```lua again.when
return tok.tried.exit ~= 0 and tok.tried.tries < 2
```

```lua again.run
return {seconds = 10}
```

```lua again.done
return {job = {{cmd = tok.tried.cmd, tries = tok.tried.tries}}}
```

```lua finish.when
return tok.tried.exit == 0 or tok.tried.tries >= 2
```
~~~

### Purpose

One paragraph after `## Purpose`: one or more lines with text, no blank line inside, at most 1024
bytes. Say what the net does and when it ends. The viewer and the status receipt show it.

### Limits

```markdown
| limit | value |
|---|---|
| token_bytes | 16384 |
```

One row per limit that differs from its default, in the order of the limits table (see "Limits").
The value is a decimal integer from 1 to the maximum of that limit.

### The places table

The header is `| place | capacity | note |`, then `|---|---|---|`, then one row per place.

- `place`: the place name.
- `capacity`: an integer from 1 to 4096, or `-` (no capacity; the token limit still holds).
- `note`: free text, or `-` for none. A cell holds no `|`.

### The inbox table

```markdown
| place | note |
|---|---|
| job | the job text |
```

The header is `| place | note |`, then `|---|---|`, then one row per place that takes messages, in
the order of the places table. A place that is not in the table takes no message.

`msg{to="net_RUN", place="PLACE", text="..."}` puts the text, as a Lua string, as one token on that
place of the run `RUN` (for example `net_nr_1`). The log gets a `messaged` event. A paused or failed
run keeps the token until it runs again. The capacity, the `tokens` limit and the `token_bytes`
limit hold. The refusals:

| Text | When |
|---|---|
| `msg: no net run RUN` | no run has this id |
| `msg: the net run RUN has no inbox place "PLACE"; its inbox places: NAMES` | the place is not in the inbox table (NAMES is `-` when the table is empty) |
| `msg: the net run RUN refused the token: the place "PLACE" is full (capacity N)` | the place is full; another broken limit gives its own text |
| `msg: the net run RUN is STATE; it takes no message` | the run is `stopped` or `ended` |
| `msg to a net needs place=: msg{to="net_RUN", place="P", text="..."}` | no `place` |
| `msg: place= needs a net address: to="net_<run>"` | a `place` with another address |

For example, suppose run `nr_2` declares `job` in its inbox and has room for one token:

```lua
return msg{to="net_nr_2", place="job", text="by script"}.text
```

The reply is `Put a token on place "job" of net run nr_2.` The token on `job` is the string
`"by script"`. If you omit `place`, the receiver refuses the send:
`msg to a net needs place=: msg{to="net_nr_2", place="P", text="..."}`.
The [script test](../server/src/workers/tools_test.zig#L523) checks both the reply and the token.

### The transitions table

The header is `| transition | in | out | handler | note |`, then `|---|---|---|---|---|`,
then one row per transition. The order of the rows is the priority of the transitions.

- `transition`: the transition name.
- `in`: one or more input arcs, separated by `, `. An arc is `PLACE` (weight 1) or `PLACE*N` (weight
  N, from 2 to 64). A place shows at most once in a cell.
- `out`: zero or more output places, separated by `, `, or `-` for none.
- `handler`: one of `bash`, `check`, `worker`, `msg`, `ask_user`, `wait`, `timer`, `lua`.
- `note`: free text, or `-` for none.

### Lua blocks

All Lua blocks are in `## Code`. A block is a fenced block whose info string is `lua` and the block
name: `lua init`, `lua T.when`, `lua T.run` or `lua T.done`, where T is a transition name.

| Block | Body of | Returns |
|---|---|---|
| `init` | `function()` | the first marking: `{PLACE = {TOKEN, ...}}` |
| `T.when` | `function(tok)` | `true` when T can fire with these tokens |
| `T.run` | `function(tok, op)` | the handler arguments; for `lua`, the outputs |
| `T.done` | `function(tok, res, op)` | the outputs: `{PLACE = {TOKEN, ...}}` |

- `init` is optional. The start tokens are added after it (see "The whole process").
- `T.when` is optional. With no guard, T fires when its input places hold enough tokens.
- `T.run` is needed for each handler except `lua`. A `lua` transition with no `T.run` needs exactly
  one input arc of weight 1; each output place gets that token.
- `T.done` is optional and only for a handler that is not `lua`. With no `T.done`, each output
  place gets one token: `res`.
- The order of the blocks is `init`, then the transitions in table order, and for each transition
  `when`, `run`, `done`.
- The lines between the fences are the block text, byte for byte. A block is not empty. A block line
  cannot start with three backticks. A block has at most 8192 bytes.

### Notes

All the bytes after the `## Notes` line and its blank line, to the end of the file, are the notes.
The notes are not parsed: a heading or a code block in the notes is text. Trailing blank lines are
removed, and the file ends with one LF.

### The canonical form

Each net has exactly one canonical text. The printer writes it from the Lua table form:

- the parts in the order of the parts table, with one blank line between parts;
- a table row is `| `, the cells joined by ` | `, then ` |`, with no padding to align columns;
- an empty cell is `-`; a list in a cell is joined by `, `; a weight of 1 is not written;
- the limits rows hold only the limits that differ from the default, in the limits order;
- the blocks in the block order, with one blank line between blocks;
- the file ends with one LF.

The parser accepts some text that is not canonical: extra spaces in a table cell, a column
separator like `|:---|`, a limit row with its default value, extra blank lines between parts, a
file with no LF at its end. It never accepts other headings, other
columns, or the parts in another order. Validation returns the canonical text. The store keeps
only canonical text, and the digest is the digest of the canonical text.

## Refusals

A refusal names the file and the md line: `NAME.md:LINE: TEXT`. LINE 0 is the whole file. For a net
given as a Lua table, LINE is the line of the canonical text. The parser reports all refusals of
the file, at most 32, in line order. A net with a refusal does not start.

| Text | When |
|---|---|
| `the first line must be "# net NAME"` | the title is missing or has another form |
| `the net name must match [a-z][a-z0-9_-]* and have at most 64 bytes` | a bad net name |
| `expected "## PART", found "LINE"` | a part is missing or out of order |
| `unknown part "## PART"` | a heading that is not in the parts table |
| `the purpose must be one paragraph of at most 1024 bytes` | an empty or long purpose |
| `the header must be "HEADER"` | a table header or separator row with other columns |
| `a row must have N cells, found M` | a row with another cell count |
| `a cell cannot hold "\|"` | a `\|` inside a cell |
| `the name "NAME" must match [a-z][a-z0-9_]* and have at most 32 bytes` | a bad name |
| `the name "NAME" is a Lua keyword` | a place or transition named `end`, `in` and the like |
| `the place "NAME" is defined twice` | two rows with one place name |
| `the transition "NAME" is defined twice` | two rows with one transition name |
| `the capacity must be an integer 1 to 4096, or -` | a bad capacity |
| `unknown place "NAME"` | an arc or an inbox row names no place |
| `the place "NAME" is in the inbox twice` | two inbox rows with one place name |
| `the place "NAME" is listed twice in one cell; use a weight (NAME*2)` | a repeated arc |
| `the weight of "NAME*N" must be 2 to 64` | a bad weight |
| `a transition needs at least one input place` | an empty `in` cell |
| `the place "NAME" is not used by any transition` | a place with no arc |
| `unknown handler "NAME"; use bash, check, worker, msg, ask_user, wait, timer or lua` | a handler |
| `the block "NAME" names no transition` | a block name with no transition |
| `the block "NAME" is defined twice` | two blocks with one name |
| `the block "NAME" is out of order` | the blocks are not in block order |
| `the transition "NAME" needs a block "NAME.run"` | a handler other than `lua` with no run block |
| `a lua transition has no done block` | a `T.done` block on a `lua` transition |
| `the lua transition "NAME" needs a run block` | no run block, and not one arc of weight 1 |
| `the block "NAME" is empty` | a block with no line |
| `the block "NAME" has more than 8192 bytes` | a long block |
| `the Lua block has no end` | a block with no closing fence |
| `the block "NAME" does not compile: MESSAGE` | a Lua syntax error; LINE is the line of the error |
| `unknown limit "NAME"` | a limit row with another name |
| `the limit "NAME" must be 1 to MAX` | a limit value out of range |
| `too many places: N (at most 64)` | more than 64 places |
| `too many transitions: N (at most 64)` | more than 64 transitions |
| `a tab is not allowed here` | a tab outside Lua blocks and the notes |
| `the file is not UTF-8` | bytes that are not UTF-8 |
| `the file has more than 65536 bytes` | a long file (LINE 0) |

## The Lua table form

The Lua table form is the same net as a table. Codemode and plugins can pass either form.

| Field | md source | Lua value |
|---|---|---|
| `name` | `# net NAME` | string |
| `purpose` | the purpose paragraph | string, its lines joined by LF, no LF at the end |
| `limits` | the limits rows | `{NAME = integer}`; nil when there is no row |
| `places` | the places rows | a list of `{name = s, capacity = n or nil, note = s or nil}` |
| `transitions` | the transitions rows | a list of transitions (below) |
| `init` | the `init` block | string, or nil |
| `notes` | the notes | string with its last LF, or nil |

A transition is `{name, input, output, handler, note, when, run, done}`:

- `name`: string; `handler`: string; `note`: string or nil;
- `input`: a list of arcs as in the cell: `{"found*3", "pending"}`;
- `output`: a list of place names: `{"merged", "blocked"}`; an empty list for `-`;
- `when`, `run`, `done`: the block text (each line with its LF), or nil.

The order of the lists is the order of the rows. The table form has no other field; an unknown field
is refused with its name.

**Round trip.** For a canonical text M, `print(parse(M))` gives the bytes of M. For a valid table T,
`parse(print(T))` gives a table equal to T, field by field. The text of each Lua block and of the
notes is kept byte for byte in both directions.

```lua
{
  name = "retry-once",
  purpose = "Run a command. When it fails, wait 10 seconds and run it one more time.",
  places = {
    {name = "job", capacity = 1, note = "the command and the try count"},
    {name = "tried", capacity = 1, note = "the result of one try"},
    {name = "done", note = "the last result"},
  },
  transitions = {
    {name = "attempt", input = {"job"}, output = {"tried"}, handler = "bash",
      note = "run the command",
      run = "return {cmd = tok.job.cmd, timeout = 60}\n",
      done = "return {tried = {{cmd = tok.job.cmd, tries = tok.job.tries + 1, "
        .. "exit = res.exit}}}\n"},
    -- again and finish follow the same form
  },
}
```

## Semantics

### Tokens

- A token is a boolean, a number, a string, or a table of these. nil is not a token: it means "no
  token". In a table, a nil value means that the key is absent.
- A number is an integer or a finite float. A table key is a string or an integer.
- A table has no cycle and a depth of at most 16. A function, a userdata or a thread is refused.
- The size of a token is the length of its canonical Lua literal (sorted keys, one form per value).
  The limit `token_bytes` bounds it.
- A token that carries no data is `true`.

### Firing

A transition is **enabled** when the run is `running`, each input place holds at least the arc
weight of free tokens, the guard returns `true` for one binding, and the run has fewer open
operations than its limit `open`.

- **Binding.** The engine takes the tokens of each input place oldest first. In a block, `tok.PLACE`
  is the token (weight 1) or a list of tokens, oldest first (weight N). A block gets copies: a
  change to `tok` changes nothing in the net.
- **Choice.** With a guard, the engine tries bindings oldest first and takes the first one whose
  guard returns `true`. It tries at most 64 bindings per transition in one round.
- **Order.** A round tries the transitions in table order. One transition can fire more than once in
  one round, each time with other tokens. Rounds go on until nothing fires. Then the engine waits
  for a settle, a timer, an edit or a control.
- **Conflict.** When two transitions need the same token, the first one in table order takes it.
- **Rate.** A run fires at most `firings_per_second` times in any one second. Above it, the engine
  waits. This is not an error.

### Guards and blocks

- Each block runs on the one Lua evaluator of the server, in a new environment for each call.
- A block gets `tok`, `res` (done blocks) and `op` (the operation id; nil in a guard and in a
  `lua` transition), and the pure
  libraries: `string`, `table`, `math` (with no `math.random` and no `math.randomseed`), `utf8`,
  `json`, `re`, and `type`, `tostring`, `tonumber`, `pairs`, `ipairs`, `next`, `select`, `error`,
  `assert`, `pcall`.
- A block has no effect. It has no harness call, no `io`, no `os`, no `require`, no `load`, no
  `print` and no clock. The same tokens give the same result.
- A block runs at most 100000 Lua steps. Above it, the block fails with
  `the block used more than 100000 steps`.
- A guard returns exactly `true` to enable. Any other value means "not now".
- An outputs table is `{PLACE = {TOKEN, ...}}`. Each key is an output place of the transition. Each
  value is a list of tokens. A missing key puts no token on that place.

A block error stops the run in the state `failed`. The error names the md line:
`NAME.md:LINE: T.KIND: MESSAGE`.

- An error in `T.when` or `T.run` commits nothing. The tokens stay on their places.
- An error in `T.done` keeps the operation open with its result. After an edit that fixes the block,
  `resume` runs `T.done` again on the same result. The effect does not run again.
- The output errors are `T.done: "NAME" is not an output place of T`,
  `T.done: the value of "NAME" must be a list of tokens`, `the place "NAME" is full (capacity N)`
  and `the run holds more than N tokens`.

### Split-phase firing

A firing of a transition whose handler is not `lua` has three steps:

1. **Begin.** One commit: the engine takes the input tokens off their places and opens an operation.
   The operation has an id, `RUN.N` (the run id and the number of the firing), the transition, the
   bound tokens, the handler arguments from `T.run` and their digest.
2. **Effect.** The handler runs with the operation id. A handler that starts something outside the
   engine (a worker, a message, a question) passes the id as its request id.
3. **Settle.** One commit: the engine runs `T.done` on the result, puts the output tokens on their
   places and closes the operation.

The input tokens are never on a place and in an open operation at once. A crash between two commits
leaves an open operation, which recovery settles (see "Durability and recovery"). A `lua` firing is
one commit: it takes the inputs and puts the outputs together.

### Timers and the clock

- The engine reads the time only from its clock. The server gives the wall clock; a test gives a
  clock that it moves by hand.
- A `timer` operation stores its deadline (the clock at begin plus `seconds`) in its begin commit.
  It settles when the clock reaches the deadline.
- After a restart, a deadline in the past settles once, at once. A deadline in the future waits for
  the rest of its time.

### Run states

| State | Meaning |
|---|---|
| `running` | the engine fires enabled transitions |
| `paused` | nothing new fires; open operations go on and settle |
| `failed` | a block failed or a limit was hit; nothing new fires until an edit and `resume` |
| `stopped` | stopped by its owner; open operations were cancelled |
| `ended` | nothing can fire and no operation is open |

When a run ends, fails or stops, its owner session gets one notice with the run id, the state and
the tokens on each place. The model does not need to poll the run.

## Handlers

The set of handlers is closed. Each handler has the arguments that `T.run` returns and the result
`res` that `T.done` gets. An unknown argument is refused with its name.

When codemode is active, each handler is the codemode call itself, on the one evaluator of the
session: `bash` is `tools.bash` with `structured = true`, `check` is `check{}`, `tests` runs
through `tests{}`, `worker` is `start{}` and its wait, `msg` is `msg{}`, `ask_user` is
`ask_user`, and `wait` and `timer` are the codemode wait. The handler calls the same server
function as the codemode helper, with the same policy check, sandbox and receipts. There is no
second implementation of a handler. The engine only orders the calls and stores their typed
results. `T.run` and the other blocks run on the same evaluator.

The result is one typed record. The server fills it from the values of its own route (the exit of
the process, the outcome of the check, the run row), never from a text. One handler call gives each
field that a guard needs. A field that a handler does not fill keeps its default.

| Field | Value | Default |
|---|---|---|
| `outcome` | `ok`, `failed`, `interrupted`, `refused` or `timeout` | always set |
| `exit` | the exit code | -1 |
| `kind` | what the counts count: `none`, `diagnostics` or `tests` | `none` |
| `passed`, `failed`, `skipped` | the counts | 0 |
| `branch` | the branch of the checkout that the effect ran in; `""` when detached | `""` |
| `tip` | the HEAD commit of that checkout | `""` |
| `dirty` | true when the checkout has uncommitted files, or git cannot tell | false |
| `ms` | the time of the effect in milliseconds | 0 |
| `tail` | the output end, the report, the summary or the refusal (4096 bytes) | `""` |
| `run`, `status`, `worktree` | the worker run id, its end and its own checkout | `""` |

- `ok`: the effect ran to its end and passed. `failed`: it ran to its end and did not pass.
- `interrupted`: the effect did not end by itself (a stop, a kill, a crash of the host).
- `refused`: the policy check or the route refused the effect, and nothing ran. `tail` is the
  reason.
- `timeout`: the time limit of the effect passed.
- A guard compares fields, for example: merge only when the check is `ok`, the tree is not `dirty`
  and `branch` is the lane branch.

The git fields are `branch`, `tip` and `dirty`.

| Handler | Arguments | Fields of `res` |
|---|---|---|
| `bash` | `cmd`, `cwd`, `timeout` | `outcome`, `exit`, `kind`, counts, git fields, `ms`, `tail` |
| `check` | `paths` | `outcome`, `kind`, `failed`, git fields, `ms`, `tail` |
| `worker` | `task`, `model`, `scout`, `scout_skip` | `outcome`, `run`, `status`, `worktree`, git fields, `ms`, `tail` |
| `msg` | `text`, `to` | `id`, `state` |
| `ask_user` | `question`, `choices` | `answer` |
| `wait` | `runs` | `ended` |
| `timer` | `seconds` | `at` |
| `lua` | none: `T.run` returns the outputs | none |

- `bash`: `cmd` is the command (needed). `cwd` is a folder relative to the session workspace (the
  default is the workspace; a folder outside it is refused). `timeout` is 1 to 3600 seconds
  (default 600), the limit of the bash tool. `exit` is the exit code, or -1 when the command did
  not end by itself. `tail` is the last 4096 bytes of stdout and stderr. When the output has a
  test result line (`3 passed; 1 failed`), `kind` is `tests` with its counts.
- `check`: runs the check tool on `paths` (a list; the default is the changed files). `outcome` is
  `ok` when the check passed; `kind` is `diagnostics` and `failed` is the number of diagnostics;
  `tail` is the first 4096 bytes of the report. With nothing to check, `kind` is `none`.
- `worker`: starts a worker run with `task` (needed), the optional `model`, and the optional
  `scout` (a list of scout recipes, as `start{scout=...}` takes them) or `scout_skip` (a reason),
  and waits for its end. `start` checks `scout` and `scout_skip`: it refuses both together, and
  it refuses a `scout_skip` on a task that names checkout files. With neither, `start` runs the
  scout of the checkout files the task names; for a task that names none the handler gives its
  own `scout_skip`. `status` is the `done{}`
  status (`pass`, `issues`, `blocked`), or `failed` or `cancelled` when the run ended without it.
  `outcome` is `ok` only for `pass`; `tail` is the run's summary; the git fields are those of the
  run's checkout.
- `msg`: sends `text` (needed) to `to`: `parent` (the default) or a run id. `state` is the state
  of the message when it was sent.
- `ask_user`: asks `question` (needed), with optional `choices` (a list of strings). It settles when
  the user answers. In a worker session, the question goes up like any worker ask.
- `wait`: waits until each run in `runs` (a list of run ids) has ended. `ended` is a list of
  `{run, status}`.
- `timer`: waits `seconds` (0 to 604800) on the engine clock. `at` is the deadline in seconds since
  1970.
- `lua`: no effect. `T.run` maps the tokens to the outputs in one commit.

## Limits

A net can change these limits in `## Limits`, up to the maximum:

| Limit | Default | Maximum | Bounds |
|---|---|---|---|
| `tokens` | 256 | 4096 | the tokens of a run, on places and in open operations |
| `token_bytes` | 4096 | 65536 | one token, as its canonical Lua literal |
| `open` | 8 | 32 | the open operations of a run at one time |
| `firings_per_second` | 10 | 100 | the firings of a run in any one second |
| `history` | 10000 | 100000 | the log events of a run after its last checkpoint |

Fixed limits: a file of 65536 bytes, 64 places, 64 transitions, a block of 8192 bytes, 100000 Lua
steps per block call, 64 bindings per transition in one round, an arc weight of 64, a `bash` timeout
of 3600 seconds, a timer of 604800 seconds, a `tail` or `report` of 4096 bytes.

## Durability and recovery

### The net log

A run keeps its state as a list of events: the net log. The marking and the open operations are a
fold of the log. A replay of the log to an event gives the run as it was after that event.

- Each event has the next `seq` of the run, from 1, with no gap.
- An event is committed before its effect starts and before any client sees it. These are the rules
  of the durable session events (see [how-ymir-works.md](how-ymir-works.md#2-sessions-and-events)).
- The run, not the model, owns its state. The engine runs in the host, so a run goes on when no
  runner and no model runs.

| Event | Data |
|---|---|
| `started` | the canonical text, its digest, the start tokens, the author |
| `fired` | the transition, the bound tokens; for an effect: the operation id, the arguments |
| `settled` | the operation id, `res`, the output tokens |
| `failed` | the transition and block, the md line, the error text |
| `edited` | the new canonical text, the old and new digest, the author |
| `paused`, `resumed`, `stopped` | the author |
| `ended` | the final marking |
| `checkpoint` | the whole marking and the open operations |
| `messaged` | the inbox place and its new token, the author |

When the events after the last checkpoint reach the limit `history`, the engine writes a
`checkpoint`. A replay can go back to the oldest checkpoint that the store keeps. On the wire the
server emits `x-ymir/net.updated` (with `kind` set to the event kind: `started`, `fired`,
`settled`, `failed`, `edited`, `paused`, `resumed`, `stopped`, `ended`, `checkpoint`, or
`messaged`) and serves
`x-ymir/net/list`, `x-ymir/net/get`, `x-ymir/net/edit`, and `x-ymir/net/control` (see
[wire.md](wire.md)). Host `NetDriver` (`server/src/host/net_driver.zig`) drives timers, worker
completions, `wait`, and `msg` on the host loop, broadcasts `x-ymir/net.updated` (once per
subscription) to subscribed clients of the project, and dispatches open `bash` and `check`
operations to the owning idle session runner via `host/net.drive` so every effect runs through
that session's policy, sandbox, and tool catalog without blocking the runner loop. The background
job drives only `bash` and `check` operations; `worker` (and `ask_user`) operations stay on the
runner loop thread (driven between turns or by the next script drive) so they never race with a
running turn. In a background drive, a policy `ask` decision currently settles the operation as
`refused`.

One driver works on a run at a time in a runner process. Each driver keeps its own copy of the
run, and each commit needs the next `seq` (the `net_event` key). With two drivers, the later
commit fails: no event is written twice, but that driver's settle is lost, and the next drive runs
its effect again. So the background job, the loop drive and the internal driver claim
the run first (`net_helper.claim_run`). The background job skips a run that a script drives, and
the script drive of a run that the job holds fails with
`net: run "<id>" has another drive now; drive it again later`. The loop drive waits for the job.
The host `NetDriver` runs in another process: its timer and worker settles and a runner's drive of
the same run can still meet the `seq` key.

### Recovery

When the host starts, the engine folds the log of each run that is `running` or `paused`. Then it
settles each open operation **lookup first**: it looks for the result of the effect before it acts.
It never runs an effect a second time by itself.

| Handler | After a crash |
|---|---|
| `lua` | nothing is open: a `lua` firing is one commit |
| `timer` | waits for the stored deadline |
| `wait` | waits again; a wait only reads |
| `worker` | finds the run by its request id and waits for its end; no run: starts it with that id |
| `msg` | finds the message by its request id and settles; no message: sends it |
| `ask_user` | finds the question by its request id and waits; no question: asks it |
| `bash`, `check` | no lookup is possible; settles with `exit = -1` and `outcome = "interrupted"` |

A start, a message or a question with a known request id adds nothing the second time. So a crash
between the begin commit and the effect gives no lost effect and no double effect. For `bash` and
`check`, the net decides what to do with `"interrupted"`: the example
[retry-with-backoff](orchestration/examples/retry-with-backoff.md) runs the command again after a delay.

The tests of the engine kill it at each commit, end the effects in any order, recover in a new
process and check the invariants of each example net at each commit. Each validator refusal has a
test with a planted defect.

## Concurrent edits

The model, the user and a plugin can edit the same run. A digest fences each edit.

- The digest is the sha256 of the canonical text, as 64 lower-case hex digits.
- A read (`check`, `status`, the viewer) returns the digest.
- An edit sends the new text and `base`, the digest it read. When `base` is not the current digest,
  the edit is refused: `stale edit: the net is at DIGEST and the edit is based on BASE; read it
  again`. Nothing changes.
- The engine validates the whole new text, then commits it as one `edited` event between two
  firings. The marking and the open operations stay.
- An edit cannot remove a place that holds tokens (`the place "NAME" holds N tokens`) or a
  transition with open operations (`the transition "NAME" has N open operations`).
- An edit of a run does not change any stored strategy definition.

## The whole process

1. **Write.** Copy the nearest example and change it. Write the Markdown text, or the Lua table.
2. **Validate.** `start{net = TEXT}` validates the net before starting and refuses with its md
   lines if invalid; the GUI and plugins validate edits through `x-ymir/net/edit`.
3. **Start.** `start{net = TEXT, tokens = {PLACE = {TOKEN, ...}}}` or
   `start{net_strategy = NAME, tokens = ...}` validates the net, folds `init`, adds the start
   tokens and returns the worker address `net_<run>` and the digest.
4. **Watch.** `worker{id = "net_<run>"}` returns the state, the token count of each place, the
   open operations and the last error. `tokens[PLACE]` lists canonical Lua literals (strings), oldest
   first, for places with no outgoing arc to a transition. Status text shows the same literals.
   The preview spends at most `token_bytes` bytes of literals across all places in table order;
   it omits whole tokens and leaves the counts unchanged. The end notice comes as mail without a
   poll.
5. **Edit.** The GUI and plugins change a `running`, `paused` or `failed` net-run worker through
   `x-ymir/net/edit` with `base = DIGEST`.
6. **Pause, step, resume.** The GUI and plugins control a net-run worker through
   `x-ymir/net/control`: `pause` stops new firings, `step` fires one firing of the first enabled
   transition of a paused run, and `resume` goes on and settles a failed `T.done` again.
7. **Stop.** `worker{id = "net_<run>", cancel = true}` (or `x-ymir/net/control` with `stop` from
   the GUI or a plugin) ends the run: it cancels the open operations (it ends a worker run, kills
   a command, withdraws a question) and settles each with `outcome = "interrupted"`.
8. **Recover.** The engine recovers each run when the host starts. Nobody calls it.

There is no `net{}` helper for the model; `server/src/codemode/net_helper.zig` is internal (tests
and the host's net driver). In the GUI, net runs show in the worker views (sidebar row and worker
tab carry the driving net's name, transition, state and failure reason on `WorkerInfo.net`;
decision `nets-tab-removed-workers-show-net-state.md`). There is no Nets panel, tab or switch.

| Operation | The model, in codemode | The user, in the GUI | A plugin |
|---|---|---|---|
| validate | via `start{net}` | yes: on edit (`x-ymir/net/edit`) | yes (`x-ymir/net/edit`) |
| start | `start{net}` / `start{net_strategy}` | yes | yes |
| status, watch | `worker{id}`, `wait{ids}` (its runs and its workers' runs) | each run of the project (`WorkerInfo.net`, `x-ymir/net/*`) | its runs (`x-ymir/net/*`) |
| edit | no (GUI and plugins via `x-ymir/net/edit`) | each run of the project | its runs |
| pause, step, resume | no (GUI and plugins via `x-ymir/net/control`) | each run of the project | its runs |
| stop | `worker{id, cancel = true}` | each run of the project | its runs |
| recover | no: the engine | no: the engine | no: the engine |

## Policy

Each handler effect goes through the policy check, like a tool call of the session that owns the
run (see [security.md](security.md#policy)). A net cannot do what its session cannot. The
handler is the codemode call (see [Handlers](#handlers)), so the action is the action of that
call.

| Handler | Action of the policy check |
|---|---|
| `bash` | `exec CMD`, under the sandbox of the session |
| `check` | `exec` for each command of the check |
| `worker` | `spawn` |
| `msg` | `msg` |
| `ask_user` | a question to the user; in a worker, a worker ask |
| `wait`, `timer`, `lua` | none: no effect |

- The check runs at each effect, with the rules, the mode, the sandbox and the trust of the owner
  session at that time. A rule added after the start applies to the next effect.
- `deny`: the effect does not run. The operation settles with `outcome = "refused"` and the reason
  in `tail`.
- `ask`: the operation stays open until the answer. The question names the net, the transition and
  the call. A timeout is a `deny`.
- A net started by a worker has the limits of that worker.
- The blocks have no effect, so they need no check. No handler starts a net.
- The audit log records each effect of a net like a tool call, with the operation id.

## Examples

Each example is a complete net in the canonical form. Copy the nearest one.

- [pr-until-green](orchestration/examples/pr-until-green.md): watch the PR checks; a worker fixes each
  failure, at most 3 times.
- [pinned-verifier](orchestration/examples/pinned-verifier.md): check the three NW1 literals at a named
  commit without starting a reader worker. Keep semantic review on workers.
- [inbox-lane](orchestration/examples/inbox-lane.md): check this inbox example at a worker’s clean commit.
- [lane-gate-merge](orchestration/examples/lane-gate-merge.md): a worker lane, a gate on its commit, and a
  merge of that commit only.
- [bench-chain](orchestration/examples/bench-chain.md): one build, then N bench rounds, then one report.
- [wait-ci-then-report](orchestration/examples/wait-ci-then-report.md): poll a CI run each minute, then
  report once.
- [review-fan-out-fan-in](orchestration/examples/review-fan-out-fan-in.md): three reviews in parallel, then
  one verdict.
- [retry-with-backoff](orchestration/examples/retry-with-backoff.md): run a command again after 10, 20, 40
  and 80 seconds.
