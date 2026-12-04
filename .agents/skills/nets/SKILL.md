---
name: nets
description: >-
  Write, validate, start, inspect, edit, and control durable Petri nets with the `net{}` codemode
  helper. Use when work waits on CI, retries with backoff, chains a lane to a gate and merge, or
  fans out workers without polling in model turns.
---

# Durable nets (`net{}`)

A durable net is a fixed-format Markdown Petri net executed by Ymir's native engine in `project.db`.
Transitions fire deterministically without model turns between firings, survive crashes and restarts,
and pass every effect through the session's policy check and sandbox.

Full specification: `docs/nets.md`.
Ready-to-copy canonical examples: `docs/nets/examples/*.md`:
- `docs/nets/examples/pr-until-green.md` — watch PR checks, send failures to a fixer worker (max 3).
- `docs/nets/examples/lane-gate-merge.md` — run a worker lane, gate its exact commit, ff-merge only that commit.
- `docs/nets/examples/bench-chain.md` — build once, run N bench rounds, report once.
- `docs/nets/examples/wait-ci-then-report.md` — poll CI on a 60s timer, report once.
- `docs/nets/examples/review-fan-out-fan-in.md` — three parallel review workers, then one joined verdict.
- `docs/nets/examples/retry-with-backoff.md` — retry a command after 10, 20, 40, and 80 seconds.

## `net{}` helper contract

Choose exactly one action field per call (unknown or conflicting fields are refused):

| Call | Purpose | Key fields returned |
|---|---|---|
| `net{check = TEXT}` | Validate Markdown, print canonical text, compute sha256 digest (nothing runs) | `{ok, text, canonical, digest, refusals, receipt}, receipt` |
| `net{start = TEXT, tokens? = {PLACE = {TOKEN, ...}}}` | Start durable run in `project.db` and advance immediate pure-Lua firings | `{run, name, digest, state, seq, firings, places, tokens, open, error?, text}` |
| `net{status = RUN}` | Recover/read durable state, place counts, terminal tokens, open ops, and last error | `{run, name, purpose, state, digest, seq, firings, places, tokens, open, error?, text}` |
| `net{edit = RUN, text = TEXT, base = DIGEST}` | Edit a live run (`running`/`paused`/`failed`) fenced by current digest | `{ok, run, digest, state, error?, refusals, text}` |
| `net{pause = RUN}` | Pause a `running` run (open ops keep settling; no new firings) | `{run, name, state, digest, places, tokens, open, error?, text}` |
| `net{resume = RUN}` | Resume a `paused` or `failed` run (re-settles failed `T.done` on same `res`) | `{run, name, state, digest, places, tokens, open, error?, text}` |
| `net{stop = RUN}` | Stop a live run | `{run, name, state, digest, places, tokens, open, error?, text}` |
| `net{step = RUN}` | Run one round (`engine.round`) on a `running` or `paused` run | `{run, name, state, digest, progress, places, tokens, open, error?, text}` |
| `net{drive = RUN}` | Tick due timers and drive open live handlers (`bash`, `check`, `worker`) | `{run, name, state, digest, settled, progress, places, tokens, open, error?, text}` |
| `net{list = true}` | List durable net runs in `project.db` | `{runs={{run, name, owner, state, started, updated}}, count, text}` |

`tokens[PLACE]` contains a FIFO list of canonical Lua literal strings for each terminal place
(no transition consumes it). The receipt prints the same literals. Their total byte budget is
`token_bytes`; `places[PLACE] - #tokens[PLACE]` counts omitted tokens on that place.

## Fixed Markdown grammar

Parts MUST appear in this exact order (UTF-8, LF line endings, no tabs outside Lua blocks/Notes, max 65536 bytes):

1. `# net NAME` (`[a-z][a-z0-9_-]*`, max 64 bytes)
2. `## Purpose` — one non-empty paragraph (max 1024 bytes)
3. `## Limits` *(optional)* — `| limit | value |` (`tokens`, `token_bytes`, `open`, `firings_per_second`, `history`)
4. `## Places` — `| place | capacity | note |` (capacity `1..4096` or `-`; names `[a-z][a-z0-9_]*`, not Lua keywords)
5. `## Transitions` — `| transition | in | out | handler | note |` (table order = priority; `in`: `PLACE` or `PLACE*N`, `out`: places or `-`)
6. `## Code` *(optional)* — fenced blocks in order: `lua init`, then per transition `lua T.when`, `lua T.run`, `lua T.done`
7. `## Notes` *(optional)* — free Markdown kept byte for byte

Lua blocks run pure (no `io`/`os`/`print`/`math.random`, max 100000 steps) with locals `tok`, `res` (in `T.done`), and `op` (`RUN.N` in effect blocks).
- `init` returns `{PLACE = {TOKEN, ...}}`.
- `T.when` returns `true` to enable; any other value means not enabled.
- `T.run` returns handler args table (or outputs table for `lua`; required for all non-`lua` handlers).
- `T.done` returns outputs `{PLACE = {TOKEN, ...}}` (forbidden on `lua`; optional on others: defaults to putting `res` on each output place).

## Handlers and typed `res` fields

Closed handler set: `bash`, `check`, `worker`, `msg`, `ask_user`, `wait`, `timer`, `lua`.

Always compare typed `res` fields in guards instead of parsing text:

| Field | Values | Default |
|---|---|---|
| `res.outcome` | `"ok"`, `"failed"`, `"interrupted"`, `"refused"`, `"timeout"` | always set |
| `res.exit` | process exit code | `-1` |
| `res.kind` | `"none"`, `"diagnostics"`, `"tests"` | `"none"` |
| `res.passed`, `res.failed`, `res.skipped` | integer counts | `0` |
| `res.branch`, `res.tip`, `res.dirty` | git facts of the checkout where the effect ran | `""`, `""`, `false` |
| `res.ms` | effect duration in milliseconds | `0` |
| `res.tail` | bounded output/report/refusal summary (max 4096 bytes) | `""` |
| `res.run`, `res.status`, `res.worktree` | worker run id, end status (`pass`/`issues`/`blocked`/`failed`/`cancelled`), own worktree | `""` |

Handler arguments:
- `bash`: `{cmd, cwd?, timeout?}` (`timeout` 1..3600s, default 600)
- `check`: `{paths?}` (list of paths; omit for changed files)
- `worker`: `{task, model?, scout?, scout_skip?}`; `scout` is a list of scout recipes as
  `start{scout=...}` takes them; with neither, the handler gives its own `scout_skip`
- `msg`: `{text, to?}` (`res`: `{id, state}`)
- `ask_user`: `{question, choices?}` (`res`: `{answer}`)
- `wait`: `{runs}` (`res`: `{ended}`)
- `timer`: `{seconds}` (0..604800; `res`: `{at}`)
- `lua`: no effect (`T.run` returns `{PLACE = {TOKEN, ...}}`)

Messages to a live run: list the places that take them in an optional `## Inbox` table
(`| place | note |`, between `## Places` and `## Transitions`). Then
`msg{to="net_" .. s.run, place="job", text="..."}` puts the text, as a Lua string, as one token on
that place. Refused: an unknown run, a place not in the inbox, a full place, a stopped or ended run.

## Workflow

1. Copy the nearest template from `docs/nets/examples/*.md` and edit it.
2. Validate with `local c, r = net{check = md}` and verify `c.ok`.
3. Start with `local s = net{start = c.canonical, tokens = {...}}`; save `s.run` and `s.digest`.
4. Watch with `net{status = id}`, drive live effects with `net{drive = id}`, or control with `pause`/`step`/`resume`/`stop`.
5. Edit safely with `net{edit = id, text = updated_md, base = s.digest}` (stale digests are refused without mutating state).
