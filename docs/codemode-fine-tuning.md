# Codemode prompt and helper fine-tuning playbook

This document defines the repeatable, multi-model probe workflow for testing and improving the
codemode prompt (`server/src/prompts/codemode.zig`), recipes/snippets, and data helper ergonomics
(`server/src/codemode/data_helpers.zig`, `server/src/lua/host.zig`).

Priority order (lesson 409): **CORRECTNESS > SPEED > TOKENS**.

Read-only prompt-eval probes are fast (~$0.25–$0.40 per round across 4–5 models) and catch
API ambiguities, syntax traps, and prompt gaps **before** writing server code. They complement —
and never replace — end-to-end execution benchmarks (`zig build bench` / Opus 5.5 high bench).

---

## When to run this loop

Run 2–7 probe rounds whenever you:
- Change or add tools, helper functions, or output formats in `server/src/prompts/codemode.zig`.
- Deprecate an older call shape (for example, migrating from `git.<verb>{}` to unified `git{args}`).
- Mine a repeated codemode failure or high-boilerplate pattern from real session logs
  (`docs/lessons/codemode-fine-tuning/`, `query{from="messages"}`).
- Want to A/B test two prompt/snippet variants before committing to one.

---

## The 7-step probe loop

### 1. Mine real errors and heavy scripts from recent sessions

Do not invent artificial puzzles alone. Pull real failures and verbose loops from the current
session tree and recent runs:

```lua
-- 1) Recent runs and codemode lessons
local runs = query{from="runs", order="-created", limit=30}
local ls = query{from="lessons", where={topic="codemode-fine-tuning"}, select={"id","title"}}

-- 2) Failed codemode messages for a specific run (always use of=, not where={run=...})
local errs = query{from="messages", of="yw_<run_id>", where={error=1}, select={"n","role","tool","error"}}

-- 3) Inspect exact tool-call errors in a run's session.db (use json_each to avoid 4000B truncation)
local raw = query{
  db = ".ymir/local/runs/yw_<run_id>/session.db",
  sql = [=[
    SELECT m.n, substr(json_extract(c.value, '$.text'), 1, 300) AS err
    FROM agent_message m, json_each(m.data, '$.content') c
    WHERE json_extract(m.data, '$.role') = 'toolResult'
      AND json_extract(m.data, '$.isError') = 1
    LIMIT 10
  ]=],
}
return {runs=runs, lessons=ls, errs=errs, raw=raw}
```

### 2. Draft candidate reference + snippets (`vN`)

Keep the candidate prompt self-contained in one long-bracket Lua string (`[====[...]====]`)
with:
1. Core tool signatures and return shapes.
2. Output and data-helper contracts (auto-unwrap, dotted paths, rendering rules, Lua gotchas).
3. 5–6 compact copy-and-adapt snippets showing real multi-step compositions.

### 3. Design 5 high-signal tasks per round

Each round tests 5 distinct, realistic tasks (not trivial 1-liners). Include explicit guardrails
in the probe prompt so read-only evaluators stay focused and cheap:

- Do NOT inspect repository files, do NOT query DBs, and do NOT execute the generated scripts.
- Do NOT touch `backlog{}` or `plan{}` (explicitly tell probes to ignore any open project
  backlog items or active plans injected into system context).
- Write the exact, ready-to-execute Lua script for each task based SOLELY on the candidate
  reference.
- Call `done{}` immediately with all 5 labeled Lua code blocks **and** a short list of anything
  in the reference that felt ambiguous, awkward, or bug-prone.

Asking models to report ambiguities is half the signal: models frequently spot API footguns even
when they manage to work around them.

### 4. Fan out across model tiers in one workflow

Use `workflow.start{code=..., args={...}}` to test multiple models in parallel without creating
worktrees (`worktree = false`). Always include a **canary fast/weak tier** (such as
`claude-sonnet-5-5` at `low` effort) alongside mid/high tiers — if a rule is clear enough for the
canary tier to pass 100%, stronger models will also pass reliably.

> **Policy note:** Keep `claude-subscription/claude-fable-5-2` at `high` effort for real code
> lanes and independent diff reviews. Multi-model fan-out here is strictly for read-only
> prompt-evaluation probes.

Ready-to-use launcher template:

```lua
local prompt_ref = [====[
=== YMIR CODEMODE REFERENCE (vN candidate) ===
...
]====]

local eval_tasks = [====[
INSTRUCTIONS (READ CAREFULLY):
- Do NOT inspect repository files, do NOT query any DBs, do NOT touch `backlog{}` or `plan{}`
  (ignore any open project backlog items or active plans in your system context), and do NOT
  execute the generated scripts.
- Based SOLELY on the YMIR CODEMODE REFERENCE above, write the exact Lua codemode script you
  would send for EACH of the 5 tasks below.
- Keep each script minimal, idiomatic, and ready to execute as-is.
- Immediately call `done{status="pass", summary=...}` with all 5 labeled Lua code blocks and a
  brief note on anything that felt ambiguous, awkward, or bug-prone.

TASKS:
Task 1 (...): ...
Task 2 (...): ...
Task 3 (...): ...
Task 4 (...): ...
Task 5 (...): ...
]====]

local wcode = [==[
local task = args.task
local specs = {
  {name="probe-sonnet55-low", model="claude-subscription/claude-sonnet-5-5", effort="low"},
  {name="probe-sonnet55-med", model="claude-subscription/claude-sonnet-5-5", effort="medium"},
  {name="probe-sonnet46-med", model="claude-subscription/claude-sonnet-4-6", effort="medium"},
  {name="probe-opus55-med",   model="claude-subscription/claude-opus-5-5",   effort="medium"},
  {name="probe-neon-med",     model="antigravity/gemini-4-neon",             effort="medium"},
}
local runs = {}
for _, s in ipairs(specs) do
  local r = subagent.investigate{
    name = s.name,
    model = s.model,
    effort = s.effort,
    worktree = false,
    task = task,
    query_skip = "pure read-only prompt codegen probe",
  }
  runs[#runs + 1] = r.run
end
wait{runs = runs}
return table.concat(runs, " | ")
]==]

local w = workflow.start{code = wcode, args = {task = prompt_ref .. "\n\n" .. eval_tasks}}
return w
```

Wait for the pushed `[ymir_subagent completed]` mail — never poll children.

### 5. Extract full untruncated scripts from `session.db`

`query{from="reports"}` truncates `summary` at 2000 bytes, and raw `SELECT data FROM agent_message`
truncates cells at 4000 bytes (breaking `json.decode`). Always extract the final `done{}` call's
Lua argument directly in SQL via `json_each`:

```lua
local runs = {
  {id = "yw_...", label = "SONNET 5.5 LOW"},
  {id = "yw_...", label = "SONNET 5.5 MED"},
  {id = "yw_...", label = "SONNET 4.6 MED"},
  {id = "yw_...", label = "OPUS 5.5 MED"},
  {id = "yw_...", label = "NEON MED"},
}
for _, item in ipairs(runs) do
  local r = query{
    db = ".ymir/local/runs/" .. item.id .. "/session.db",
    sql = [=[
      SELECT json_extract(c.value, '$.arguments.code') AS code
      FROM agent_message m, json_each(m.data, '$.content') c
      WHERE json_extract(m.data, '$.role') = 'assistant'
        AND json_extract(c.value, '$.type') = 'toolCall'
      ORDER BY m.n DESC
      LIMIT 1
    ]=],
  }
  text("================ " .. item.label .. " (" .. item.id .. ") ================")
  if #r.rows > 0 and r.rows[1].code then text(r.rows[1].code) end
end
```

If a model emitted its code blocks in assistant text instead of inside `done{summary=...}`,
query `COALESCE(json_extract(c.value, '$.text'), json_extract(c.value, '$.arguments.code'))`
ordered by `m.n ASC`.

### 6. Classify every finding into 3 buckets

Grade every generated script against the real Ymir runtime rules (correct API shape, zero syntax
traps, zero deprecated calls, zero manual loops where a helper/pushdown exists, zero shell-outs).
Sort every defect or reported ambiguity into one of three buckets, preferring bucket 1 over 2:

1. **Runtime / API improvement (preferred):** Fix the Zig implementation so the mistake becomes
   impossible or harmless — no prompt warning needed.
2. **Prompt / snippet improvement:** Add one surgical clause or adapt an existing copy-and-adapt
   snippet (never bloat the prompt with prose paragraphs).
3. **Out-of-scope / noise:** Ignore one-off preferences that do not cause errors or boilerplate.

### 7. Iterate and lock in

Bump `vN` -> `v(N+1)`, design 5 fresh tasks covering both regressions from the prior round and
new surfaces, and repeat until even the canary model (`sonnet-5-5` `low`) scores 100% cleanly.
Then bake the winning prompt + runtime ergonomics into a code+review lane (Fable 5.2 `high`)
and verify end-to-end with the narrow test suite + a real execution benchmark.

---

## Real case study: Plan P989 (7 rounds, 35 tasks, ~$2.50)

During Plan P989 (data helpers + unified `git{args}` + low-boilerplate TOON output), 7 rounds
tested 35 tasks (`A`–`AE`) across 34 model runs (`sonnet-5-5` `low`/`med`, `sonnet-4-6` `med`,
`opus-5-5` `med`/`high`, `gemini-4-neon` `med`/`high`).

| Round | Candidate | Models | Tasks | Cost | Score | Key changes triggered |
|---|---|---|---|---|---|---|
| 1 | v1 | 7 (incl. high + low) | A–E | ~$0.62 | 33/35 | Mixed `show_sections`, `count(..., plain?)`, `query{}` pushdown snippet, `ipairs(r)` warning |
| 2 | v2 | 4 (`med`) | F–J | ~$0.59 | 19/20 | Omit `from=` on SQLite `db=`/`sql=`, document `json` global, tab-safe `git log` (`%x09`), `git{args, dir}`, `run{expect="any"}` |
| 3 | v3 | 4 (`med`) | K–O | ~$0.29 | 20/20 | Document `local m, why = wait{mail=true}` and SQL `NULL -> nil` |
| 4 | v3.1 | 4 (`med`) | P–T | ~$0.35 | 20/20 | Real session forensics (`messages` `of=`, `json_each`), `workflow.start` `.run`, git writes (0 `git.<verb>`); clarify `git{}` non-zero abort + `select={...}` |
| 5 | v3.2 | 5 (incl. `low`) | U–Y | ~$0.29 | 25/25 | Smart `count(r, "field")` disambiguation in Zig + optional identity `group_by(xs)` |
| 6 | v3.3 | 5 (incl. `low`) | Z1–Z5 | ~$0.38 | 25/25 | Verified `read{json=true}` + `store`/`load`, Zig `\n`/`\"`/`]=]` raw brackets, dotted helpers, `subagent.review` `query_skip`, multi-range `read` + `pcall(git, ...)` |
| 7 | v3.4 | 5 (incl. `low`) | AA–AE | ~$0.33 | 25/25 | Verified `zon`/`logs` queries, `help{load}` + `ask_user` destructive guard, multi-arg `text()`, 3000L symbol+#tag edit, git maintenance + `pcall` cherry-pick abort |

**Result:** Rounds 3–7 achieved **115/115 clean scripts (100%)**, including `sonnet-5-5` `low`,
with zero `git.<verb>`, zero `tostring()`, zero `ipairs(r)` bugs, zero shell-outs, and zero manual
filter/sort/format `for` loops.

### Real defects caught and how they were fixed

1. **`ipairs(r)` on a tool result (`sonnet-5-5` `low`, Round 1 Task A)**
   - *Failure:* Because `flat_map(r, "cases")` auto-unwrapped `r = read{..., jsonl=true}`, the
     model assumed `r` was a Lua array and wrote `for _, row in ipairs(r)` (silently iterates 0
     times).
   - *Prompt fix:* Explicit warning beside auto-unwrap: `r` itself is a result table, never write
     `ipairs(r)` — use helpers or `ipairs(r.rows)` / `ipairs(r.items)`.

2. **Client-side filtering instead of `query{}` pushdown (all 7 models, Round 1 Tasks B & E)**
   - *Failure:* Without an example showing `where={lines={gt=300}}`, `order="lines desc"`,
     `limit=8`, `group`, `agg`, models fetched unfiltered rows and filtered/sorted in Lua.
   - *Prompt fix:* Added Snippet 1 demonstrating pushdown `where`/`group`/`agg`/`order`/`limit`
     and `qid` pipes. In Round 3 Task K, 4/4 models used pushdown cleanly.

3. **Lua pattern magic chars + `count(r, "field")` overload collision (Rounds 1, 2, 5)**
   - *Failure:* `count(src, "error.OutOfMemory")` and `count(src, "zig-out")` treated `.` and `-`
     as Lua pattern characters. Later, models noted that `count(r, "answer")` on a `query{}` result
     collided between text search and truthy-field counting.
   - *Runtime fix:* Add `plain?:boolean` 3rd arg to `count()` in `data_helpers.zig`, AND
     disambiguate by result shape: explicit `plain` -> text; `.content` -> text; `.rows`/`.items`
     without `plain` -> truthy-field row count; `.text` only -> text. Eliminates the footgun for
     both `count(r, "answer")` and `count(r.rows, "answer")`.

4. **Mixing `from=` with SQLite `db=`/`sql=` (`sonnet-5-5` `med`, Round 2 Task H)**
   - *Failure:* Wrote `query{from="runs", db="metrics.db", sql="SELECT ..."}` because no snippet
     showed raw SQLite queries.
   - *Prompt fix:* Added explicit rule ("omit `from=` when using `db=`/`sql=`") and Snippet 5.
     In Rounds 3–4, 8/8 scripts omitted `from=` correctly.

5. **`split(l, "|")` truncating git commit subjects (Round 2 Task J)**
   - *Failure:* Any commit subject containing `|` was cut off at `p[3]`.
   - *Prompt fix:* Switched Snippet 6 to `--format=%h%x09%an%x09%s` + `split(l, "\t")`.

6. **Identity `group_by` boilerplate (all 5 models, Round 5 Task W)**
   - *Failure:* Every model had to write `group_by(tags, function(t) return t end)` to count a flat
     list of strings.
   - *Runtime fix:* Allow omitting the 2nd arg in `group_by(xs)` for identity grouping. Verified
     5/5 in Round 6 Task Z3 (`group_by(flat_map(r, "labels"))`).

7. **Mixed-value `return {diff=git{...}, rows=..., count=...}` (Round 1 consensus)**
   - *Failure:* `show_sections` in `server/src/lua/host.zig` only worked when every map value was
     a `.text` tool result, forcing mixed `text(...)` + `return ...` boilerplate.
   - *Runtime fix:* Generalize `show_sections` to render each value via `host.show` (tool results
     as text, uniform row lists as TOON tables, scalars inline).

8. **Missing `query_skip` on `subagent.review` and `.run` vs `.id` in workflows**
   - *Failure:* Workflow scripts failed at phase 3 when `subagent.review{of=...}` omitted
     `query_skip`, or failed when accessing `.id` instead of `.run`.
   - *Prompt fix:* Documented both explicitly under Delegation and verified 5/5 in Round 6 Task Z4.

---

## Reusable task-design checklist (7 dimensions)

When building a new probe suite, cover all 7 orthogonal dimensions across rounds:

1. **Nested JSON / JSONL + optional fields:** `read{json=true}` (`.data`), `read{jsonl=true}`
   (`.rows`), `flat_map` with missing arrays, dotted paths, `pcall(json.decode)`.
2. **Query pushdown + SQLite forensics:** `where` (`in`, `gt`, `like`), `group`/`agg`/`order`/`limit`,
   cross-backend `qid` pipes, `from="messages"` with `of=`, SQLite `db=`/`sql=` (no `from=`) with
   `json_each`/`json_extract` for >4000B cells, structured files (`zon`/`json`/`logs`).
3. **Surgical reads & edits:** >800L files (`outline`, `symbol`, `grep{body=true}`, multi-range
   `lines={{a,b},{c,d}}`), spill `tail=N`, positional `edits={...}` with `#tag`, `before`/`after`
   (never `replace` to insert), raw brackets `[==[...]==]` / `[===[...]===]` preserving Zig
   `\n`, `\t`, `\"`, `]=]`, `]==]`, and bulk `grep -> read{qid} -> edit{qid, expect=N}`.
4. **Unified `git{}` across read, write, and recovery:** cwd shorthand `git{"status","-s"}`,
   other worktrees `git{args={...}, dir=...}`, write ops (`add`, `commit`, `merge`, `cherry-pick`),
   `pcall(git, ...)` recovery + `--abort`, zero `git.<verb>` relapse, destructive-op refusal via
   `ask_user{}`.
5. **Data helpers & output rendering:** all 10 helpers (`filter`, `map`, `flat_map`, `count`,
   `uniq`, `group_by`, `sort_by`, `keys`, `split`, `pick`), literal `count(..., true)` on magic
   chars, mixed-section `return {...}`, multi-arg `text(...)`, zero `tostring()`, zero `.. text(r)`.
6. **Zero shell-out & session state:** `stat{}`, `procs{}`, `disk_free{}`, `store()`/`load()`,
   `run{cmd=..., expect="any"}` for builds/tests only, `help{load="..."}` before non-core tools.
7. **Coordination & delegation:** `plan{}`, conditional `backlog{}`, `workflow.start` (built-in
   `"lane"` and custom `code` with `.run` + `wait{runs={...}}`), `subagent.code` + `subagent.review`
   with `query`/`query_skip`, `subagent.handoff{id=...}`, `wait{mail=true}` (no polling).

---

## A/B testing prompt variations

To compare two prompt variants (`A` vs `B`) objectively:
1. Keep `eval_tasks` **byte-for-byte identical**.
2. Launch two workflows in parallel (or one workflow launching `A` and `B` arms for each model)
   with identical model/effort lists (`sonnet-5-5` `low` + `med`, `opus-5-5` `med`, `neon` `med`).
3. Score every script on four numbers:
   - **Correctness:** compiles and obeys all Ymir contracts (pass/fail).
   - **Boilerplate:** count of manual `for` loops and script byte length.
   - **Relapses:** count of deprecated calls (`git.<verb>`, `tostring()`, shell-outs).
   - **Ambiguities:** number of distinct runtime/API questions flagged by the models.
4. Prefer the shorter candidate whenever correctness ties; prefer a Zig runtime fix over a prompt
   rule whenever multiple models stumble on the same edge.

---

## Operational pitfalls to avoid

- **Project backlog bleed:** Subagents inherit open project `backlog` items in context. Always
  include *"Do NOT touch `backlog{}` or `plan{}` — ignore open project items"* in read-only probe
  instructions.
- **Truncated summaries:** Never grade probes from `query{from="reports"}` alone (cut at 2000B).
  Always read `session.db` via `json_each`.
- **Missing `query_skip`:** Both `subagent.investigate` and `subagent.review` reject launches
  without `query` or a non-empty `query_skip`.
- **Do not run codegen probes as a substitute for execution benches:** Once prompt/helper changes
  land in code, always run `zig build check`, affected `-Dfilter` server tests, `zig build diff_lint`,
  and an end-to-end bench (`zig build bench`) to verify real runtime behavior.
