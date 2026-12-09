# Workers

This page is the contract of workers: every unit of work that runs apart from the caller's turn.
One API commands workers: `start`, `worker`, `msg`, `wait` and `plan`. The host side of workers
(the scheduler, slots, worktrees, cleanup, the oracle) is in
[how-ymir-works.md](how-ymir-works.md#7-subagents-and-the-planner).

## Actors

A worker is an actor with an address, a parent and an end. Its parent is the session
(`sup:<session>`) or the worker that started it.

- A **worker run** (`yw_...`) is a worker running an agent turn loop. Each step that needs judgment
  is a model turn.
- A worker ends once. Its parent gets one end notice as mail and does not poll for it.

## Start, msg, wait and plan

| Call | Worker run |
|---|---|
| start | `start{task, name?, model?, ...}` |
| status | `worker{id = "yw_..."}` |
| stop | `worker{id, cancel = true}` |
| message | `msg{to = ID, text}` |
| wait for the end | `wait{ids = {ID}}`, or `wait{mail = true}` |
| plan step | `plan{}` starts a step's worker |
| rename | `worker{id, name}` |

### Worker names

A start never refuses a worker because of its name (`start{}`, `worker{action = "start"}` and plan
steps; `server/src/subagent/subagent_name.zig`):

- The standard form: each run of blanks and controls is one space, the ends are trimmed, and a
  leading lane code with `:` or `-` becomes `CODE topic` (`NM3: fix` gives `NM3 fix`), as the GUI
  derives display titles. A name in the standard form stays byte-identical.
- A missing or unusable name (empty, no letter or digit, more than 96 bytes) takes the step title
  of a plan step, else the first words of the task's first line (at most 6 words and 48 bytes, up
  to the end of its first sentence).
- With no words to infer, the worker starts as `Unnamed worker`, and the start result ends with
  `It needs a name: worker{id="yw_...", name="..."} renames it.`
- `worker{id, name}` renames a run of the caller's tree: `Done: yw_... is now named NAME.`

## Recovery and policy of subagents

- A worker survives a host restart: a running run is queued again (`host_restart`), and a sleeping
  run stays asleep without a process.
- A worker's tool calls meet its policy chain (its parent's rules and the session's sandbox).
