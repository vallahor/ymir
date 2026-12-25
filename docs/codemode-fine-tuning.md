# Codemode prompt and helper fine-tuning playbook

> **Mandatory executable orchestration:** do **not** run fine-tuning steps ad hoc from memory.
> Always orchestrate fine-tuning through the declarative workflow
> [`.ymir/workflows/codemode_fine_tuning.zon`](../.ymir/workflows/codemode_fine_tuning.zon) and its
> deterministic Lua callbacks module
> [`.ymir/workflows/codemode_fine_tuning_cb.lua`](../.ymir/workflows/codemode_fine_tuning_cb.lua)
> (authored per [`docs/workflows.md`](workflows.md) and `skill{load="workflow-authoring"}`):
> ```lua
> workflow.start{
>   name = "codemode_fine_tuning",
>   args = {
>     task = "Describe target failure class, prompt/helper change, or payload goal",
>     mode = "full", -- "full" | "probe_only" | "verify_only"
>     base = "<base_commit>",
>     probe_rounds = "3", -- 1..10 alternating Q+P rounds
>     eval_suites = "ymir,natural,edit,oss",
>     eval_suite_model = "claude-subscription/claude-sonnet-5-5",
>     eval_model = "claude-subscription/claude-opus-5-5",
>     replay_repeats = "1", -- 0..3 (Debug arm)
>     peer_repeats = "2", -- 0..3 (0 skips peer bench)
>   },
> }
> ```
> The `.zon` + `_cb.lua` state machine enforces every stage in order (`init` -> `baseline_mine` ->
> `questionnaire_fanout` -> `questionnaire_synth` -> `probe_fanout` -> `probe_score` ->
> `implement` -> `red_team` -> `verify_check` -> `eval_gate` -> `natural_real` ->
> `replay_peer_bench` -> `final_review`) and loops regressions back to `implement` rework. This
> document is the knowledge-only reference companion (rationale, anti-regression rules, 11
> edge-case dimensions, and historical case studies).

This document defines the repeatable, multi-model probe workflow for testing and improving the
codemode prompts (`server/src/prompts/*.zon` and `.ymir/prompts/*.zon`), recipes/snippets, and
data helper ergonomics (`server/src/codemode/`, `server/src/lua/`).

Priority order (lesson 409): **CORRECTNESS > SPEED > TOKENS**.

Read-only prompt-eval probes are fast (~$0.25–$0.40 per round across 4–5 models) and catch
API ambiguities, syntax traps, and prompt gaps **before** writing server code. They complement —
and never replace — end-to-end execution benchmarks (`zig build codemode_eval` / Opus 5.5 high
peer bench).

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
local runs = specs:map(function(s)
  return subagent.investigate{
    name = s.name,
    model = s.model,
    effort = s.effort,
    worktree = false,
    task = task,
    query_skip = "pure read-only prompt codegen probe",
  }.run
end)
wait{runs = runs}
return runs:join(" | ")
]==]

local w = workflow.start{code = wcode, args = {task = prompt_ref .. "\n\n" .. eval_tasks}}
return w
```

Wait for the pushed `[ymir_subagent completed]` mail — never poll children.

### 5. Extract full untruncated scripts (`handoffs full=true` or `session.db`)

`query{from="reports"}` truncates `summary` at 2000 bytes, and raw `SELECT data FROM agent_message`
truncates cells at 4000 bytes (breaking `json.decode`). Prefer `query{from="handoffs",
where={run=item.id}, full=true}` (keeps up to 32 KiB per handoff; note `full=true` cannot be
combined with `sql=` or `schema=true`). When a run wrote its scripts outside the handoff body,
extract the final `done{}` call's Lua argument directly in SQL via `json_each`:
```lua
local runs = {
  {id = "yw_...", label = "SONNET 5.5 LOW"},
  {id = "yw_...", label = "SONNET 5.5 MED"},
  {id = "yw_...", label = "SONNET 4.6 MED"},
  {id = "yw_...", label = "OPUS 5.5 MED"},
  {id = "yw_...", label = "NEON MED"},
}
return runs:map(function(item)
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
  return {label = item.label, id = item.id, code = (#r.rows > 0) and r.rows[1].code or nil}
end)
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

## Real case study: Plan P989 (11 rounds, 55 tasks)

During Plan P989 (data helpers + unified `git{args}` + strict result fields + low-boilerplate TOON
output), 11 rounds tested 55 tasks (`A`–`AY`) across 54+ model runs (`sonnet-5-5` `low`/`med`,
`sonnet-4-6` `med`, `opus-5-5` `med`/`high`, `gemini-4-neon` `med`/`high`).

| Round | Candidate | Models | Tasks | Cost | Score | Key changes triggered |
|---|---|---|---|---|---|---|
| 1 | v1 | 7 (incl. high + low) | A–E | ~$0.62 | 33/35 | Mixed `show_sections`, `count(..., plain?)`, `query{}` pushdown snippet, `ipairs(r)` warning |
| 2 | v2 | 4 (`med`) | F–J | ~$0.59 | 19/20 | Omit `from=` on SQLite `db=`/`sql=`, document `json` global, tab-safe `git log` (`%x09`), `git{args, dir}`, `run{expect="any"}` |
| 3 | v3 | 4 (`med`) | K–O | ~$0.29 | 20/20 | Document `local m, why = wait{mail=true}` and SQL `NULL -> nil` |
| 4 | v3.1 | 4 (`med`) | P–T | ~$0.35 | 20/20 | Real session forensics (`messages` `of=`, `json_each`), `workflow.start` `.run`, git writes (0 `git.<verb>`); clarify `git{}` non-zero abort + `select={...}` |
| 5 | v3.2 | 5 (incl. `low`) | U–Y | ~$0.29 | 25/25 | Smart `count(r, "field")` disambiguation in Zig + optional identity `group_by(xs)` |
| 6 | v3.3 | 5 (incl. `low`) | Z1–Z5 | ~$0.38 | 25/25 | Verified `read{json=true}` + `store`/`load`, Zig `\n`/`\"`/`]=]` raw brackets, dotted helpers, `subagent.review` `query_skip`, multi-range `read` + `pcall(git, ...)` |
| 7 | v3.4 | 5 (incl. `low`) | AA–AE | ~$0.33 | 25/25 | Verified `zon`/`logs` queries, `help{load}` + `ask_user` destructive guard, multi-arg `text()`, 3000L symbol+#tag edit, git maintenance + `pcall` cherry-pick abort |
| 8 | v3.5 | 5 (incl. `low`) | AF–AJ | ~$0.40 | 24/25 | Caught `search{in=}` Lua keyword trap on `low`/`med` -> add `scope=` alias + document `["in"]` |
| 9 | v3.6 | 5 (incl. `low`) | AK–AO | ~$0.88 | 25/25 | Large-codebase stress (15.8kL multi-hunk `#tag` edits, spills, 3-lane parallel code+review); caught critical runtime gap: `workflow/runtime.zig:setup_env` did not register `data_helpers` |
| 10 | v3.7 | 5 (incl. `low`) | AP–AT | ~$0.42 | 25/25 | Heavy HTTP truncation retry (4 MiB), MCP hyphenated tools, orchestrator role, git impact analytics; caught compression regressions (`sort_by` boolean dir, omitted `"a.b"`) and MCP optional-field fallback vs strict `__index` |
| 11 | v3.8 | 5 (incl. `low`) | AU–AY | ~$0.40 | 25/25 | System/logs/JSONL diagnostics, rich coordination (`plan`/`backlog`/`claim`/`msg`/`ask_user`), AST call-graph `having`/`agg`, `resume{}` + `pcall(git)` rollback, Lua 5.4 sharp edges (`json.array{}`, `plain=true`, `:replace()`, `store`/`load`) |
| Wave 2 | v4 (`24d314ad1`..`a107b59d3`) | Multi-model + real tasks | Chaining, `try`, contracts | — | Locked | Added VM `try(expr)`, `:` method-call data helpers (no list metatable, raw fields win), full closed-world return contracts `->{...}`, Lesson 426 (no arbitrary bloat cap), Lesson 427 (omit `gemini-4-carbon`), literal `#` in regex outside `(?x)`, compressed main prompt to 14.9 KB while tightening contracts |

**Result:** Rounds 3–11 achieved **214/215 clean scripts** across 5 models (including `sonnet-5-5`
`low`), with zero `git.<verb>`, zero `tostring()`, zero `ipairs(r)` bugs, zero shell-outs, and
zero manual filter/sort/format `for` loops — while surfacing high-impact runtime bugs before code
merged. Wave 2 eliminated remaining `pcall` boilerplate via `try(expr)` and nested helper calls via
`:` method chaining while shrinking the main codemode prompt to 14.9 KB without dropping contracts.

## Proven fine-tuning techniques (anti-regression checklist)

Keep these techniques intact across `server/src/prompts/codemode.zig`, `server/src/codemode/`,
`server/src/lua/`, `.agents/skills/codemode-style/SKILL.md`, and `docs/development.md` so future
edits do not reintroduce solved failure modes:

1. **Closed-world contracts (`->{...}` + finite enums):** Every core tool declares its exact input
   arguments, finite enum values (`a|b|c`), and return fields inline; cold details live in
   `help{load="..."}` cards. Never drop return fields or optional-field notes to save prompt bytes.
2. **No arbitrary prompt bloat caps (Lesson 409, Lesson 426):** Priority order is strictly
   **CORRECTNESS > SPEED > TOKENS**. Compress prose and repetition (as in `a107b59d3`, 14.9 KB),
   never drop tool contracts, return shapes, or empirically proven trap guards.
3. **Prefer VM/runtime fixes over prompt warnings (3-bucket rule):** When multiple models stumble on
   the same pattern, make the runtime handle it cleanly:
   - **`try(expr)` as a VM primitive (`24d314ad1`):** Returns the value (adding `ok=true` if absent)
     or `{ok=false, text, error, rows={}, items={}, lines={}}` on throw, keeping consecutive
     `try(read/grep)` in parallel batches without `pcall` boilerplate.
   - **Method-call-only `:` helper dispatch (`10b48b5c7`, `bbb5ce9c0`, `59ad3c5a5`):** Dispatch data
     helpers via `OP_SELF` (`Eval.on_table_method`) on lists, strings, and tool results with **raw
     fields winning** (`d.map = nil` stays `nil`, `q.count` shadows `:count`) and **no list
     metatable** so table identity and TOON serialization stay pure.
   - **Auto-unwrap + smart disambiguation:** Helpers auto-unwrap `read`/`grep`/`query`/`try`-fail
     results; `count()` disambiguates text vs rows; `pick()` returns a strict receipt; `show_sections`
     renders mixed values in `return {k = v}`; `data_helpers` is registered in both codemode and
     workflow VMs.
   - **Regex & raw-string ergonomics:** Match literal `#` outside `(?x)` mode (`1f2f65808`),
     recommend `[=tag[...]=tag]` raw brackets, and ban `tostring()` (Lesson 414, `diff_lint`).
4. **Targeted inline negation guards:** Keep concise `never ...` guards exclusively for empirically
   observed model hallucinations (`never tostring()`, `never try()` on `run`/`git`,
   `test r.ok == false` never `not r.ok`, `({"a","b"}):map(f)` parens on table literals,
   `use :, not .map`, `NEVER write for/ipairs/pairs/gmatch loops`, and `from=` entities take no
   `target=`).
5. **One-line copy-and-adapt recipes & on-demand cold cards (Lesson 428):** Keep compact 1-line
   recipes inline for hot-path patterns (Batch reads, AST jump & callers, Query, Extract,
   Edit/insert, AST rename, Run argv & expect, Parallel try & fallback, Fan-out skip/keep fail;
   `Hits->files` and `Bulk replace-all` remain in Core tools `read{qid=...}` and `edit` bulk
   `replace-all` after Round 2 36/36 & Round 3 validation). Keep low-frequency or repo-configured
   details (`plan`, `workflow`
   management, `waits` & `run{}` bg jobs, `ask_user` kinds, full `done` rules, `Batch runs`, `git`
   report mode, optional `check{}`/`tests{}` schemas — named once in `system.zig`'s end-of-edit
   guardrail — and edge-case helper details) in deduplicated
   on-demand `help{load="..."}` / `signature("...")` cards, and avoid leaking internal host/VM
   algorithm details (such as `"bottom-up"` edit sorting or TOON rendering internals).
6. **Canary-tier probes + natural human-style tasks + Fable 5.2 review:** Include a weak/fast canary
   (`sonnet-5-5` `low`) in multi-model probes, **never use `gemini-4-carbon`** (Lesson 427), run
   natural unguided tasks in throwaway worktrees after 100% synthetic pass (Lesson 416), and gate
   code changes with `claude-fable-5-2` `high` review plus `contract_parity_test` and `diff_lint`.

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

9. **Data helpers absent in workflow VM (`workflow/runtime.zig:setup_env`, Round 9 Task AM)**
   - *Failure:* 3/5 models naturally used `map(...)` inside `workflow.start{code=...}`, which would
     fail at runtime because the workflow VM did not register `data_helpers`.
   - *Runtime fix:* Register pure deterministic `data_helpers` inside `workflow/runtime.zig:setup_env`.

10. **Prompt over-compression regressions & strict `__index` optional fields (Round 10 Tasks AP, AQ)**
    - *Failure:* Compressing `sort_by(xs, "a.b"|fn?, "asc"|"desc"?)` to `sort_by` caused 2/5 models
      to pass boolean `true` for descending; dropping explicit `"a.b"` caused fallback closures;
      3/5 models wrote `res.json or res.rows or res` on MCP results.
    - *Runtime + prompt fix:* Keep `"a.b"` and `"asc"|"desc"` explicit in `prompts/codemode.zig`,
      and make `Eval.on_text_table_miss` return `nil` for legitimate optional fields (`json`,
      `more`, `qid`, `job`, `pid`, `truncated`, `content`) while failing loudly on unknown typos.

11. **Live dogfooding catches (during coordinator execution)**
    - *Failures:* `plan{id=...}` refused by `static_check` until `help.zig` `ARGUMENTS` lists `"id"`;
      `resume{run="rN", ...}` rejected when wrapped in `text(resume{...})` (must be sent bare as
      the sole statement); `query{from=..., full=true}` cannot be combined with `sql=`/`schema=true`.
    - *Fix:* Fold every live coordinator friction immediately into the acceptance criteria, runtime
      contract, or prompt one-liner.

---

## How to cover the full surface and hunt blind spots

Probing only happy-path tools misses the sharp edges that fail in long real sessions. Follow a
four-step coverage method before declaring a prompt or helper change complete:

### A. Inventory the actual surface in code (ground truth first)

Never design coverage from memory. Query and inspect the real definitions:
1. **All helper & tool signatures:** `server/src/codemode/help.zig` (signatures, `ARGUMENTS`,
   topics), `server/src/codemode/surface.zig`, `server/src/codemode/static_check.zig`, and
   `server/src/codemode/description.zig`.
2. **All prompt layers:** the texts in `server/src/prompts/*.zon` ([prompts.md](prompts.md)) and
   `server/src/prompts/{hints,coordination}.zig`.
3. **All execution VMs:** both main codemode (`server/src/codemode/codemode.zig`) and the journaled
   workflow VM (`server/src/workflow/runtime.zig:setup_env`), checking which globals are registered
   or stripped in each environment.

### B. Cover all 11 orthogonal edge-case dimensions

Track tested tasks (`A`..`Z`, `AA`..`ZZ`) against these 11 dimensions so no area stays dark:

1. **Nested JSON / JSONL + optional fields:** `read{json=true}` (`.data`), `read{jsonl=true}`
   (`.rows`), `flat_map` with missing arrays, dotted paths, `pcall(json.decode)`.
2. **Query pushdown + SQLite forensics:** `where` (`in`, `gt`, `lt`, `ne`, `like`, `contains`,
   `prefix`, `suffix`), `group`/`agg`/`having`/`order`/`limit`, cross-backend `qid` pipes,
   `continue=r.qid` pagination, `from="messages"` with `of=`, `from="handoffs"` with `full=true`,
   SQLite `schema=true` first then `db=`/`sql=` (no `from=`) with `json_each`/`json_extract`,
   structured files (`zon`/`toml`/`json`/`logs`).
3. **Large-codebase reads, AST/call-graph & surgical edits:** >800L and >15kL files (`outline`,
   `symbol`/`symbols`, `grep{body=true}`, multi-range `lines={{a,b},{c,d}}`), `callers`/`refs`/
   `imports`/`git_coupled`/`git_churn`/`symbol_history`, spill `tail=N` (never re-run), positional
   multi-hunk `edits={...}` with `#tag`, `seen=true` after fresh `check{}`/diff, `before`/`after`
   (never `replace` to insert), raw brackets `[==[...]==]` / `[===[...]===]` preserving Zig
   `\n`, `\t`, `\"`, `]=]`, `]==]`, and bulk `edit{glob|qid, dry=true, kinds={"code"}, insert/after/last=true, expect=N}`.
4. **Unified `git{}` across read, write, and recovery:** cwd shorthand `git{"status","-s"}`,
   other worktrees `git{args={...}, dir=...}`, write ops (`add`, `commit`, `merge`, `cherry-pick`,
   `checkout --`), `pcall(git, ...)` recovery + `--abort`, zero `git.<verb>` relapse,
   destructive-op refusal via `ask_user{}`.
5. **Data helpers & output rendering:** all 10 helpers (`filter`, `map`, `flat_map`, `count`,
   `uniq`, `group_by`, `sort_by`, `keys`, `split`, `pick`), literal `count(..., true)` on magic
   chars, dotted `"a.b"`, explicit `"asc"|"desc"`, identity `group_by(xs)`, mixed-section
   `return {...}`, multi-arg `text(...)`, zero `tostring()`, zero `.. text(r)`, zero `ipairs(r)`.
6. **Lua 5.4 & Ymir runtime sharp edges:** Lua keyword table keys (`["in"]`), `json.array{}` for
   empty JSON arrays (never `{}`), `:trim()` / `:replace()` (avoiding `string.gsub` pattern magic),
   `re.match`/`re.find`, `expect="ok"|"any"|"fail"`, `always=true`, `structured=true`, `store()`/
   `load()`, strict `__index` optional fields vs typo errors.
7. **HTTP egress & MCP dynamic tools:** `http.get|post|put|patch|delete`, `r.truncated` retry up to
   4 MiB, `r.json` vs `r.body` (never `json.decode(r.text)`), `help{kind="mcp"}`, `signature()`/
   `contract()`, hyphenated MCP tool names `mcp.srv["my-tool"]{..., expect="any"}`.
8. **Zero shell-out, system inspection & verification/UI E2E:** `stat{}`, `procs{}`, `disk_free{}`,
   `check{}`, `tests{}`, `steps{}`, `headless{}`, `gate{}`, `run{cmd=..., expect="any"}` for
   builds/tests only, `wait_for{job=...}` on background/auto-promoted jobs, `help{load="..."}`.
9. **Error recovery & rollback:** bare `resume{run="rN", ...}` (sole statement, never inside
   `text(...)`), partial-write recovery without re-running completed effects, `pcall` around
   fallible ops + git rollback on failed `check{}`.
10. **Coordination & knowledge tools:** `plan{}` create/step/id, `backlog{}`, `claim{}`, `msg{}`
    (`[ymir finding]` / `[ymir decision]`), `ask_user{}`, `lessons{}`, `lesson{}`,
    `search{["in"]|scope}`, `decision{}`, `transcript{}`.
11. **Delegation, workflows & role boundaries:** `main` (`workflow.start`) vs `orchestrator`
    (`workflow.run` + `subagent.wait` + `subagent.handoff` + `branch` + `done`) vs workers/
    reviewers/investigators, workflow `code` replay determinism (`.run`, `wait{runs={...}}`
    before `subagent.review{of=, query|query_skip}`, `workflow.patch` auto-resume, pure
    `data_helpers` inside workflow VM), `wait{mail=true}` (no polling).

### C. Use an adversarial `claude-fable-5-2` (`high`) blind-spot hunter

After covering the obvious dimensions, spawn one read-only `subagent.investigate` using
`claude-subscription/claude-fable-5-2` at `high` effort (`worktree = false`) with:
1. The exact list of tasks already probed (`A`–`...`).
2. The ground-truth files to inspect (`help.zig`, `prompts/*`, `codemode.zig`, `helpers.zig`,
   `static_check.zig`, `workflow/runtime.zig`).
3. A directive to return:
   - 10–15 ranked, genuinely uncovered blind spots with `file:line` citations.
   - Ready-to-run task specs for the next 2–3 probe rounds.
   - Any real prompt/runtime mismatches or footguns to fold into the code lane's acceptance
     criteria.

Then fan out those new rounds across the 5-model probe harness and feed every new finding back
into the 3-bucket loop before locking the implementation.

### D. Fold live dogfooding into the loop

Every error you personally hit while orchestrating probes or merging lanes (stale `help.zig`
argument lists, `resume{}` wrapper restrictions, `query{}` flag incompatibilities) is a real-world
reproduction. Add it to the task checklist and acceptance criteria immediately.

---

## Acceptance criteria and post-fix leak/correctness verification

Before launching the implementation lane, lock every validated finding into the active plan's
acceptance criteria (`plan{action="step", plan=N, step=K, accept={...}}`; keep each criterion a
single line <= 240 bytes). After code lands and before closing the plan, verify all 5 gates:

### 1. Functional & contract parity criteria
- Every runtime change validated in the probe rounds has focused unit and live integration tests
  (strict `__index` optional vs typo keys, unified `git{args, dir}` + zero `git.<verb>`, mixed
  `show_sections`, `data_helpers` in both codemode and workflow VMs, `count(..., plain?)` smart
  disambiguation, `group_by` identity, `pick` dotted paths, `plan{id=}`, `search{scope=}`,
  MCP timeout auto-promote/hint, auto-emit bare calls).
- Contract and golden suites pass (`codemode description`, `contract parity`, `coordination tools`,
  `codemode hint`, `capability`, `vm_golden`, `bench request: `).
- Zero deprecated syntax (`git.<verb>`, `db{}`) remains in prompts, topics, hints, surface, or
  static checks (`grep` returns 0 hits outside intentional rejection/migration tests).

### 2. Zero memory leaks (Zig allocator verification)
- All affected server test filters run via `tests{names={...}}` / `zig build test_server -Dfilter=...`
  using `std.testing.allocator`, which automatically fails on any leaked allocation or double free.
- Verify any newly added arena/table/string allocations in `lua/`, `codemode/`, `git/`, and
  `workflow/` have explicit `defer`/`errdefer` ownership and pass `test_server` with **0 leaks**.

### 3. Zero hardcoded local-path or secret leaks
- Run `zig build diff_lint -Dbase=<base>` and confirm **0 fail** — including the permanent
  `local_path_leak` fail rule in `tools/diff_lint.zig` (which rejects hardcoded user home paths
  across strings, multiline strings, and comments outside synthetic placeholder names).
- Audit the full merged diff (`git{range="<base>..HEAD", hunks=true}`) for any stray debug code (for
  example temporary golden-dump hooks in `process.zig`), local home paths, or untracked artifacts.

### 4. Compile, format, and independent diff review
- Run `zig build check` (all targets, not only `-Dui=none`), `zig fmt --check` on all changed
  `.zig` files, and `zig build verify_table -Dbase=<base>`.
- Run an independent diff review using `claude-subscription/claude-fable-5-2` at `high` effort
  (`subagent.review{of=<run_id>, query_skip=...}`) and resolve every blocker before merging onto
  `main`.

### 5. Real end-to-end execution benchmark
- Run the end-to-end bench (`zig build bench` / Opus 5.5 `high` bench) on the merged tip to prove
  the prompt + helper changes improve real tool-calling accuracy, script compactness, and error
  rates without regressions.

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

## Closed fine-tuning loop with natural human-style real tasks

Explicit API probes catch contract gaps fast, but real users do not name tools or helper chains.
Run the full closed loop (user decision 2026-12-16, lesson 416):

```
acceptance criteria -> refactor / fix -> acceptance criteria 100%
  -> natural human-style real tasks (throwaway worktrees)
  -> audit full transcripts + model observations -> flaws
  -> fix runtime/prompt -> back to acceptance criteria
```

Design each real-task battery with 3 short, realistic tasks (small feature, small refactor, small
bugfix/investigation) phrased the way a human asks in chat — concept and goal only, no tool hints.
After the runs finish, inspect the **entire transcript** of every run (not only `done{}`):
- What did the model write **too much** of in codemode (verbose loops, redundant reads, boilerplate)?
- What did it write **too little** of (missing discovery, partial reads, skipped verification)?
- Which runtime errors, truncations, or retries happened, and what did the model itself notice?
Discard throwaway worktrees (`subagent.cleanup{ids={...}, discard=true}`), fold every real flaw
into runtime fixes or criteria, and repeat.

After a few iterations of `criteria -> fix -> criteria 100% -> real -> fix`, run the full
execution bench + **peer bench** to measure progress against the main target: **fewer peer calls
and lower model time**. When gains on the current set plateau, expand to untested criteria and
fresh real tasks. Stay alert throughout for opportunities to add a new high-leverage helper and
measure its impact.

Once prompt/ergonomics fine-tuning stabilizes with diminishing returns, branch into two tracks:
1. **Helper profiling and internal optimization:** profile hot codemode helpers/VM paths in
   `ReleaseFast` and optimize internal execution speed.
2. **Result-format fine-tuning:** review Ymir and Odin lessons on model-facing outputs
   (`docs/architecture/model-text.md`, `lessons{}`) to tune density, truncation, and result
   structure for better model accuracy and speed.

---

## Script errors: read the failures before you change the text (plan P1205)

User decisions (2026-12-22):
- Speed is the time of the model: `provider_ms` without retry waits. The wall time also contains our
  execution, so report that part alone and correct it in code.
- Script errors must go near 0. A capable model that fails again and again on the same call is a
  sign of a defect on our side. Look there first.

Evidence: 68 failed scripts from the first 170 or so runs of the phase 2 comparison (two models, old
and new text). By reading, about 58 came from our runtime, or from a text that promised what the
runtime refused. About 10 were errors of the model.

| Failure | Count | Side |
|---|---|---|
| `not enough memory` when a script parses the files of a real source tree | 13 | runtime |
| `edit{find=, with=}` refused without `path`, which the text shows as optional | 12 | text and runtime differ |
| `check{}` fails because a file is over the formatter limit | 10 | runtime |
| A folder `edit` stops at an image | 6 | runtime |
| A failed `check{}` stops the script, but the text says "no throw" | 5 | text and runtime differ |
| Others: `stat` has no `found`, regex limits, mixed `agg` groups, look-around with `context=` | 12 | runtime |
| `x:method and ...` without a call | 3 | model |
| A guessed `expect=` count | 2 | model, after its guard was removed |
| `python3 -c` in `run{}` | 2 | model |
| An operator that does not exist, a raw string not closed, a guessed path | 3 | model |

**Guards that say what the model must not do.** They are for the errors of the model, not for our
defects. A history check of `server/src/prompts/codemode.zig` found that most guards were moved or
made shorter, not lost. One lost guard has the same error in this evidence: "omit expect unless
guarding an exact known count (never guess)" was removed in `61e25799d` (2026-12-19), and two runs
then guessed `expect=13` and `expect=16` where 18 was correct.
- Before you remove a guard, find the failure that it prevents and run a task that causes it.
- Add a guard only for an error that was seen. Put it beside the call that it limits, with the
  correct form.
- If the wrong form has only one meaning, accept it in the runtime and write no guard.

Rules for the next runs:
1. **Read each failure of the complete tasks before a new round of wording.** Group them by message.
   The same message in many tasks is one defect, not many mistakes.
2. **Compare the failed call with the text.** If the text permits the call, the model is right:
   correct the runtime. Do not add a warning that teaches the model to avoid our defect.
3. **Accept a natural form that has one meaning.** Keep the refusal when the call is ambiguous: a
   silent wrong result is worse than an error.
4. **Test each promise of the text.** Each optional argument, "no throw" and result field needs a
   test that makes that call.
5. **Keep the failed scripts and run them again after the correction.** The work is complete when
   the remaining failures are errors of the script itself.
6. **Use large real repositories.** Images, minified lines, files over 256 KiB and thousands of
   files cause failures that a small fixture does not show.
7. **Count script errors in each comparison,** with correct answers, model time, output tokens and
   turns. A tool that is not installed in the test repository is not a script error.

Rules for the measurement:
- Write the decision rule before the first result. If it changes later, record when and why, and
  report the old rule too.
- Interleave the two arms and compare complete pairs only. Do not mix totals of different cells.
- Report each model alone. In the partial result (82 pairs) the new text gave Gemini 13 % less
  model time and gave Opus no change; one total hides that.
- One run for each task is not proof of a small difference. Say so beside the number.
- Report the result also without the tasks that are near the examples of the prompt.
- Read each refused answer without its arm name: the grader can refuse a correct form.
- A background run can end with the session. Make it continue from the finished cells, and append
  to its log.
- Do not build during a run that measures wall time.

---

## Payload de-bloat & thinking-latency fine-tuning playbook (Plan P1179)

When the codemode tool description grows too large or models spend excessive thinking tokens
deciding which syntax/alias to emit, run this repeatable **10-loop probe + adversarial hardening +
live benchmark** procedure. Every step preserves the priority order **CORRECTNESS > SPEED > TOKENS**
(lessons 409, 426) and closed-world `->{...}` contracts.

### Phase 1: Baseline capture and section-by-section audit

1. Measure the baseline payload across all role projections:
   ```sh
   zig build codemode_eval -- --prompt-stats
   ```
2. Dump the rendered baseline description to a scratch file (e.g. `/tmp/cm_baseline.txt`) and
   profile bytes by section in `server/src/prompts/codemode.zig` and
   `server/src/codemode/description.zig`.
3. Run a baseline `codemode_eval` snapshot before any edits so before/after deltas are comparable:
   ```sh
   zig build codemode_eval -- --suite natural \
     --model claude-subscription/claude-sonnet-5-5 --thinking medium \
     --out /tmp/cm_eval_before_sonnet
   ```
4. Target the four primary sources of bloat and thinking hesitation:
   - **Duplicate aliases** (e.g. teaching both `:where` and `:filter`, `:order_by` and `:sort_by`,
     `:limit` and `:take`, `:distinct` and `:uniq`) — every synonym forces the model to spend
     thinking tokens picking one. Teach **one canonical verb** per operation.
   - **Repeated prose & meta-rules** scattered across header, recipes, and tool descriptions —
     consolidate each rule into a single authoritative line.
   - **Verbose parameter prose** where compact closed-world signatures (`arg?`, `a|b`, `->{...}`)
     already carry the full contract.
   - **Over-long recipes** — keep 3–4 short, canonical copy-and-adapt patterns covering parallel
     reads, unified ORM ranking, positional/batch edits, and check+tests.

### Phase 2: 10-loop alternating questionnaire + blind codegen probes

Alternate **diagnostic questionnaires (`Q`)** (3 models at `medium`: `claude-sonnet-5-5`,
`claude-opus-5-5`, `antigravity/gemini-4-neon`) with **blind codegen stress probes (`P`)**
(4 models: `sonnet-5-5` `low` + `med`, `opus-5-5` `med`, `gemini-4-neon` `med`). Never include
`gemini-4-carbon` (lesson 427). Launch each loop as a single read-only fan-out workflow with
explicit guardrails (*pure read-only, no repo/DB access, ignore open backlog/plan items*).

Recommended 10-loop cadence (actual Plan P1179 run):

| Loop | Type | Target candidate | Focus / Goal |
|---|---|---|---|
| 1 (`Q1`) | Questionnaire | `baseline` (18,431 B) | Rank top bloat sections & top thinking-friction points |
| 2 (`Q2`) | Questionnaire | `baseline` (18,431 B) | Line-by-line cut/keep/merge votes -> draft `v1` (12,544 B) |
| 3 (`Q3`) | Questionnaire | `v1` (12,544 B) | Audit `v1` for lost contracts, ambiguity, and remaining drag |
| 4 (`P1`) | Blind codegen | `v1` (12,544 B) | 5 trap/ORM/edit tasks -> catch silent contract loss -> `v2` (11,790 B) |
| 5 (`Q5`) | Questionnaire | `v2` (11,790 B) | Hunt second-order bloat & wording ambiguity in `v2` |
| 6 (`P2`) | Blind codegen | `v2` (11,790 B) | Fresh multi-step tasks -> tighten cuts -> `v3` (11,493 B) |
| 7 (`Q7`) | Questionnaire | `v3` (11,493 B) | Check for over-compression or missing return-shape keys |
| 8 (`P3`) | Blind codegen | `v3` (11,493 B) | High-trap suite -> restore critical micro-contracts (+33 B) -> `v4` (11,526 B) |
| 9 (`Q9`) | Questionnaire | `v4` (11,526 B) | Confirm Pareto frontier (no further safe cuts without risk) |
| 10 (`P4`) | Blind codegen | `v4` (11,526 B) | Final blind bake-off across all 4 models (**20/20 pass**, 0 regressions) |

Rules for iterating candidates (`v1` -> `v4`):
- **Restore immediately** any micro-contract that causes even 1 model in a `P` round to guess a
  return key, drop a tagged raw string `[=tag[...]=tag]`, or write a manual `for` loop.
- **Stop trimming** once `Q` + `P` converge on the Pareto frontier (typically ~11.4–11.9 KB for
  `main + check + tests`), where further cuts increase thinking uncertainty.

### Phase 3: Adversarial hardening (`/workflow:adversarial`)

Read-only prompt probes cannot see server-side switches or lint rules. Always launch
`workflow.start{name="adversarial", args={task="..."}}` to implement and attack the candidate:

1. **Build** applies the prompt refactor to `server/src/prompts/codemode.zig`, updates comptime
   `checked_cuts` and tests in `server/src/codemode/description.zig`, and syncs
   `.agents/skills/codemode-style/SKILL.md`.
2. **Red-Team** audits the full diff against the Zig runtime, static checker, and lint rules.
   In Plan P1179, Red-Team (`yw_703695936803e8ba`) caught 3 critical blockers that read-only
   probes could never detect:
   - **Canonical ORM switch parity (`server/src/codemode/lazy_collection.zig`):** removing legacy
     aliases (`:sort_by/:take/:drop/:uniq/:join_by/:concat`) from the prompt exposed 6 switches
     that still checked only legacy names (`is_batchable_agg_leaf`, `materialize_distinct_keys_inner`,
     `post_truncated`, `grep` `all_refining`, `grep_agg_scan`, `grep_limit`, `sql` `all_refining`),
     which would cause silent 1-page truncation, broken `Collection` return shapes, and disabled
     shared-scan batching on `:agg():limit(N)`.
   - **Static schema checker parity (`server/src/codemode/schema_check.zig`):** `.order_by`,
     `.distinct`, and `.union_all` were routed to no-op arms instead of validating column names
     like `.sort_by`, `.uniq`, and `.concat`.
   - **Line-length lint (`tools/diff_lint.zig`):** 66 added prompt/test lines exceeded
     `LINE_BYTES_MAX = 100` (must wrap every added `.zig` line to `<= 100 B` with 0 rendered byte
     change).
3. **Patch + regression tests:** fix every Red-Team blocker and add a focused regression test in
   `server/src/codemode/codemode_test.zig` covering the newly exposed runtime/checker paths.
4. **Independent diff review:** run `workflow.start{name="review", args={task="..."}}` against
   the committed diff (`<base>..HEAD`) and resolve any blockers before pushing.

### Phase 4: Verification & live benchmark gate (exact commands)

Run the full verification ladder once after the final edit:

```sh
# 1. Format & compile check
zig fmt --check server/src/prompts/codemode.zig server/src/codemode/description.zig \
  server/src/codemode/lazy_collection.zig server/src/codemode/schema_check.zig \
  server/src/codemode/codemode_test.zig
zig build check -Dui=none

# 2. Payload size verification
zig build codemode_eval -- --prompt-stats

# 3. Focused server unit & contract suites (0 memory leaks)
for f in "codemode description:" "contract parity" "agent prompt" \
         "codemode lazy" "codemode ORM"; do
  zig build test_server_unit -Dfixtures=false -Dfilter="$f"
done

# 4. Diff lint (0 fail, 0 review)
zig build diff_lint -Dbase=<base_commit>

# 5. ORM stress benchmark (ReleaseFast: it measures host speed)
zig build bench_query_db -Doptimize=ReleaseFast -- 2 --orm-only

# 6. Live codemode_eval suites
zig build codemode_eval -- --suite ymir \
  --model claude-subscription/claude-sonnet-5-5 --thinking low \
  --out /tmp/cm_eval_after_ymir
zig build codemode_eval -- --suite natural \
  --model claude-subscription/claude-sonnet-5-5 --thinking medium \
  --out /tmp/cm_eval_after_sonnet
```

Finally, run the **self-contained Ymir Zig replay benchmark** (`--suite replay`, no private repo
required). Each task checks out a real historical Ymir commit in a disposable `git worktree`,
gives the candidate Debug binary an issue description in `--mode full`, overlays only the
canonical regression test file(s) from the fix commit, and grades via `zig build test_server_unit`:

| Task ID | Base -> Fix | Subsystem & Codemode Leverage |
|---|---|---|
| `replay-regex-groups32` | `85e068130` -> `358672f14` | 11 files across `regex/`, `lua/`, `codemode/`: cross-subsystem limit + error switch discovery |
| `replay-repo-query-pushdown` | `66510e436` -> `fa2e2cbb1` | Real session regression (`s_04266199106b7409`): `where.any` + `collect_distinct` pushdown |
| `replay-file-query-regex` | `fa2e2cbb1` -> `fb415e59f` | Multi-file `match`/`not_match` regex pushdown + `file_query`/`query_next` parity |
| `replay-orm-switch-parity` | `0c6ed9bf6` -> `47f5d6812` | Adversarial Red-Team audit: 6 `lazy_collection.zig` switches + `schema_check.zig` |

```sh
# 7. Verify all 4 replay graders reproduce the bug on base commits (0 LLM tokens)
zig build codemode_eval -- --suite replay --verify-graders --out /tmp/cm_replay_verify

# 8. Build an isolated Debug arm (never overwrite a running binary) and run 3-repeat replay
zig build bench_arm -- /tmp/ymir-eval-arm
zig build codemode_eval -- --suite replay --repeats 3 \
  --bin /tmp/ymir-eval-arm/bin/ymir-server \
  --model claude-subscription/claude-opus-5-5 --thinking high \
  --out /tmp/cm_replay_after
```

Compare mean `wall_s`, `turns`, `tokens`, `cost_usd`, and `pass/total` across repeats against the
prior baseline commit. External private-repo peer harnesses (if available locally) are optional
secondary cross-checks and never required to reproduce this benchmark.

### Plan P1179 results snapshot (commit `47f5d6812`, base `0c6ed9bf6`)

- **Payload size (`--prompt-stats`):**
  - `main (bare)`: **17,813 B -> 11,428 B** (**-35.8%**)
  - `main + check + tests`: **18,431 B -> 11,929 B** (**-35.3%**)
  - `subagent (report)`: **17,353 B -> 11,386 B** (**-34.4%**)
  - `oracle (read-only)`: **15,611 B -> 10,339 B** (**-33.8%**)
- **Verification:** `zig fmt --check` PASS, `zig build check -Dui=none` PASS, **44/44** targeted
  unit/contract/ORM tests PASS, `diff_lint` **0 fail / 0 review** (480 lines), independent review
  (`yw_604138b24b5be7d2`) **Approved**.
- **ORM stress & evals:** `bench_query_db` ReleaseFast **10/10 `ok`** (0 `PARTIAL`);
  `codemode_eval --suite ymir` **5/5** in 49.9 s (1 turn/task); `--suite natural` **2/2**
  (`natural-ymir-top-calls` -19.1% tokens; `natural-ymir-deadcode` 12 true dead fns vs 273 false
  positives before); `--suite replay --verify-graders` **4/4** `parent_pass=false (test failed)`.
- **Local peer cross-check (`claude-subscription/claude-opus-5-5` `high`, `ReleaseFast`):**
  compared against prior `peer-format-f-v1` mean (`90.7s wall`, `8.3 calls`, `8,362 out`, `$0.487`,
  `70.2s provider_s`, 3/3 pass), `peer-debloat-v1` completed `r1` (`76s`, `7 calls`, `6,849 out`,
  `$0.425`, `59.4s provider_s`) and `r2` (`98s`, `9 calls`, `9,102 out`, `$0.505`, `79.7s
  provider_s`) — 2-run mean **`87.0s wall`, `8.0 calls`, `7,976 out`, `$0.465`, `69.6s provider_s`,
  2/2 `task_pass=true`** (`r3` was interrupted by session fold).

---

## Operational pitfalls to avoid

- **Project backlog bleed:** Subagents inherit open project `backlog` items in context. Always
  include *"Do NOT touch `backlog{}` or `plan{}` — ignore open project items"* in read-only probe
  instructions.
- **Truncated summaries:** Never grade probes from `query{from="reports"}` alone (cut at 2000B).
  Use `query{from="handoffs", where={run=...}, full=true}` (up to 32 KiB) or read `session.db` via
  `json_each`.
- **Missing `query_skip`:** Both `subagent.investigate` and `subagent.review` reject launches
  without `query` or a non-empty `query_skip`.
- **Do not leak local paths in goldens or debug hooks:** Never leave temporary dump paths or
  hardcoded local home directories in code, tests, or regenerated fixtures. `zig build diff_lint`
  enforces `local_path_leak` as a hard failure.
- **Do not use `gemini-4-carbon` in probe or audit runs (Lesson 427):** Omit `gemini-4-carbon`
  from every test, probe, and audit model matrix.
- **Keep `codemode-style` skill and prompts in sync:** Whenever a codemode signature, helper, or
  error form changes in `server/src/prompts/codemode.zig`, update
  `.agents/skills/codemode-style/SKILL.md` in the same commit so agents loading the skill never
  receive stale forms (`old/new`, `ipairs` loops, `db{}`, `{structured=true}`).
- **Do not run codegen probes as a substitute for execution benches:** Once prompt/helper changes
  land in code, always run `zig build check`, affected `-Dfilter` server tests (0 memory leaks),
  `zig build diff_lint` (0 path leaks / 0 fail), an independent Fable 5.2 `high` review, and an
  end-to-end bench to verify real runtime behavior.
- **Verify runtime & static-checker parity whenever pruning prompt aliases:** When collapsing
  synonymous verbs in `server/src/prompts/codemode.zig` to one canonical verb (e.g. keeping
  `:order_by`/`:limit`/`:distinct`/`:union_all` and dropping `:sort_by`/`:take`/`:uniq`/`:concat`),
  audit every `switch` in `server/src/codemode/lazy_collection.zig` and
  `server/src/codemode/schema_check.zig` so canonical verbs get identical pushdown, batching,
  return-shape wrapping, and column validation.
- **Respect `LINE_BYTES_MAX = 100` in prompt literals:** `tools/diff_lint.zig` hard-fails added
  `.zig` lines > 100 bytes; wrap long Zig string literals across lines using `++` or `\\` so the
  rendered payload is identical while keeping `diff_lint` at 0 fail.
