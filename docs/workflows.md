# Declarative `.zon` Workflows & Deterministic Lua Orchestration

Ymir executes multi-step, multi-agent pipelines as declarative `.zon` blueprints compiled into
deterministic, journal-replayed Lua 5.4 inside `ymir-server` (`server/src/workflow/zon_workflow.zig`).

- **No Zig compiler required at runtime:** `ymir-server` parses `.zon` natively with
  `std.zon.parse.fromSlice` (`ignore_unknown_fields = false`) and compiles the stage graph into a
  bounded Lua 5.4 state machine.
- **Skills vs. Workflows:** **Skills (`.md`)** teach domain knowledge, checklists, and rules.
  **Workflows (`.zon` + `.lua`)** execute deterministic control flow, fan-out, loops, retries,
  checks, human gates, and agent orchestration. Never trap a multi-agent state machine inside prose.

Model-facing quick reference & conversion templates: `skill{load="workflow-authoring"}`
(`.agents/skills/workflow-authoring/SKILL.md` and `references/conversion-playbook.md`).

---

## 1. Discovery, 3-tier resolution & execution

```lua
return {
  all = workflow.catalog{},
  reviews = workflow.catalog{tag = "review"},
  lane = workflow.catalog{match = "lane"},
}
```

Precedence (first match wins; parse or Lua syntax errors fail closed without silent fallback):

1. **Project:** `<workspace>/.ymir/workflows/<name>.{zon,lua}`
2. **User:** `~/.ymir/workflows/<name>.{zon,lua}`
3. **Bundled Tier-3 `.zon` defaults (15):** `adversarial`, `debate`, `design`, `docs`, `fanout`,
   `investigate`, `issue_factory`, `judge`, `lane`, `pipeline`, `race`, `review`, `review_panel`,
   `solo`, `tdd` (`server/src/workflow/bundled.zig`).

Execute and manage runs from codemode (`workflow.*`):

```lua
local w = workflow.start{
  name = "lane",
  args = { task = "Implement feature X", accept = { "zig build check", "zig build test" } },
  -- Optional per-stage or per-parallel-branch model overrides (also forwarded into nested workflows):
  models = { implement = "antigravity/claude-opus-5-5", review = "antigravity/claude-opus-5-5" },
  -- Optional live read-only context queries pre-loaded before stages:
  context = { src = read{path = "src/foo.zig", lines = {1, 80}} },
}
```

Use `workflow.start{...}` for async runs (completion arrives as pushed mail — do not poll) or
`workflow.run{name|path|code, args?, inline?, models?}` for synchronous/inline runs (ideal for
0-LLM validation tests). Management verbs: `workflow.wait{ids}`, `workflow.status{id?}`,
`workflow.cancel{id}`, `workflow.handoff{id}`, `workflow.list{}`, `workflow.cleanup{}`,
`workflow.resume{ref}`, `workflow.patch{run, code}`.

---

## 2. Normative closed-world `.zon` schema & limits

Source of truth: `server/src/workflow/zon_workflow.zig`. Unknown fields are rejected at load time.

### ZON syntax quick-primer

- Root object starts with `.{` and ends with `}`. Lists/tuples use `.{ a, b }`.
- Enum values use leading dots (`.agent`, `.review`, `.high`, `.all_ok`); strings use `"..."`.
- Reserved Zig keywords as field names use `@"..."` (specifically `.@"inline" = true`).
- Multiline strings use `\\` prefix on each line; put the trailing `,` on its own line after the
  last `\\` line. Inside normal `"..."` strings, escape Lua newlines as `"\\n"`.

### Hard limits

| Constant | Limit | Meaning |
|---|---|---|
| `STAGES_MAX` | `32` | Max stages per workflow |
| `BRANCHES_MAX` | `16` | Max branches in one `.parallel` stage |
| `STEPS_MAX` | `128` | Max stage transitions in one run (`.loop` internal iterations do NOT count as stage steps) |
| `ITERATIONS_MAX` | `64` | Max iterations in one `.loop` stage (default `10`) |
| `DECIDE_OPTIONS_MAX` | `8` | Max options on a `.gate` stage |
| `INPUTS_MAX` | `16` | Max declared `.inputs` |
| `TAGS_MAX` | `16` | Max discovery `.tags` |
| `ID_LEN_MAX` | `64` | Max bytes for stage/branch/input IDs (`[A-Za-z0-9_-]`) |
| `CALLBACKS_PATH_MAX` | `128` | Max bytes for relative `.callbacks` `.lua` filename |
| Nested depth | `8` | Max `.workflow` nesting depth |

### Exact field types & defaults

```zig
// Root: WorkflowSpec
.{
    .name = null,                // ?[]const u8  (identifier [A-Za-z0-9_-])
    .description = "",           // []const u8   (catalog summary)
    .when = "",                  // []const u8   (routing hint)
    .tags = .{},                 // []const []const u8 (max 16)
    .inputs = .{},               // []const InputSpec  (max 16)
    .agent_defaults = .{},       // AgentDefaults (inherited by .agent, .parallel branches, .loop .role)
    .callbacks = null,           // ?[]const u8  (sibling "<name>.lua" in same folder; bound as `cb`)
    .target = null,              // ?[]const u8  ("local" or target name in targets.zon)
    .@"inline" = false,          // bool         (true runs inline in caller session)
    .max_revisions = 2,          // u32 (0..10)  (max re-visits PER STAGE: visits - 1 > max_revisions blocks)
    .entry = null,               // ?[]const u8  (defaults to stages[0].id)
    .stages = .{},               // []const StageSpec (non-empty, max 32)
}

// InputSpec
.{
    .name = "task",              // []const u8   (NEVER "model", "effort", or "models" — reserved ChoiceKey)
    .description = "",           // []const u8
    .required = false,           // bool         (true blocks before entry if nil or "")
    .default = null,             // ?[]const u8  (applied as string to args[name] when nil, before entry)
    .example = null,             // ?[]const u8  (optional Lua literal for catalog call example)
}

// AgentDefaults (NOTE: .prompt_mode is NOT on AgentDefaults; set it on StageSpec or ParallelBranch)
.{
    .model = null,               // ?[]const u8
    .effort = null,              // ?Effort      (.low | .medium | .high | .xhigh)
    .worktree = null,            // ?bool        (null = role default: true for code/fix/design/docs/integrate, false for read-only)
    .specialization = null,      // ?[]const u8
    .instructions = null,        // ?[]const u8
    .commands = .{},             // []const []const u8
    .skills = .{},               // []const []const u8
}
```

### Input typing & `accept` auto-coercion

- Declared `.default` values are injected into `args[name]` as strings before `entry` runs (omitted
  optional inputs with no `.default` are `nil`). Callers may still pass numbers, booleans, or tables
  at runtime, so coerce defensively (`tonumber(args.max_rounds)`, `type(v) == "string"`).
- **Reserved caller choice keys (`ChoiceKey`):** never declare `model`, `effort`, or `models` in
  `.inputs`. Callers pass them beside `args`; `models` targets any stage ID or parallel branch ID
  (keep branch IDs unique across `.parallel` stages) and forwards into nested `.workflow` stages.
- **`accept` auto-coercion:** if an input named `accept` is declared, the compiled preamble converts
  a non-empty string `args.accept` into `{ args.accept }` (a list table) and appends
  `\n\nAcceptance checks:\n- ...` to `_task` (`{task}`) BEFORE `entry`'s `.before` runs. Always
  check `type(args.accept)` before string operations.

### Stage kinds (`StageKind`) & reserved IDs

Reserved terminal IDs: **`"done"`** and **`"block"`** cannot be used as stage IDs. Any stage
transition can target `"done"`, `"block"`, or any declared stage ID (default `.on_ok = "done"`,
`.on_fail = "block"`).

1. **`.agent`** — isolated agent (must conclude with `done{}`):
   - Required: `.id`, `.kind = .agent`, `.role`, `.task`
   - Closed `.role` enum (`TaskKind`): `.code`, `.fix`, `.review`, `.investigate`, `.design`,
     `.docs`, `.integrate`, `.eval`, `.summarize`
   - **Required for `.role = .eval`:** `.of = "<stage_id>"` (`subagent.eval` fails at runtime if `.of` is omitted; in `verify_only` mode, seed `ctx.runs.<stage_id> = args.existing` in `init`).
   - Optional: `.of` (stage ID to review/continue), `.model`, `.effort`, `.worktree`, `.target`,
     `.specialization`, `.instructions`, `.prompt_mode` (`.append`|`.replace`), `.commands`,
     `.skills`, `.timeout_ms`, `.before`, `.validate`, `.next`, `.on_ok`, `.on_fail`
   - **Rework:** looping back to `.code`, `.fix`, `.design`, or `.docs` resumes its earlier run on
     the same branch with `{feedback}` (or starts a new run from that branch); `.review` and `.eval`
     always start a fresh run.
2. **`.workflow`** — nested workflow (depth cap `8`):
   - Required: `.id`, `.kind = .workflow`, `.workflow = "<name>"`
   - Optional: `.args` (Lua expression returning args table, e.g. `"{ task = ctx.item }"`),
     `.target`, `.before`, `.validate`, `.next`, `.on_ok`, `.on_fail`
3. **`.check`** — deterministic host `check{ run = _runs[of] or _last_run }`:
   - Returns `result = { ok, status, summary, exit? }`, where `status` is `"passed"`, `"failed"`,
     or `"skipped"` (no check configured).
   - **Important:** when `result.status == "skipped"`, `result.ok` is `false`, **but the compiler
     sets default `_stage_ok = (result.ok == true or result.status == "skipped")` (`true`)**. Thus
     the `ok` argument passed to `.validate` and `.next` is ALREADY `true` on `"skipped"`!
     - Omit `.validate` (or check `ok`) to let `"skipped"` pass.
     - Set `.validate = "result.status == 'passed'"` only if you want `"skipped"` to fail.
   - Optional: `.of` (stage ID whose worktree/run to check; defaults to `_last_run`), `.before`,
     `.validate`, `.next`, `.on_ok`, `.on_fail`
4. **`.gate`** — human decision via `decide{}`:
   - Required: `.id`, `.kind = .gate`, `.question`
   - Optional: `.options` (max `8`), `.approve` (defaults to `options[0]`, or case-insensitive
     `"approve"|"yes"|"ok"` when `options` is empty), `.before`, `.validate`, `.next`, `.on_ok`,
     `.on_fail`
5. **`.parallel`** — fan-out branches awaited together:
   - Required: `.id`, `.kind = .parallel`, `.branches` (max `16`; each `ParallelBranch` has `.id` +
     either `.role` + `.task` OR `.workflow` + `.args`, plus optional `.model`, `.effort`,
     `.worktree`, `.target`, `.specialization`, `.instructions`, `.prompt_mode`, `.commands`,
     `.skills`)
   - Optional: `.policy` (`.all_ok` default = waits for ALL branches; `.any_ok` = race mode via `wait{mode="any"}`, returns as soon as the FIRST winning branch finishes!), `.cancel_losers` (`bool`), `.timeout_ms`,
     `.target`, `.before`, `.validate`, `.next`, `.on_ok`, `.on_fail`
6. **`.script`** — deterministic pure Lua stage (0 LLM tokens):
   - Required: `.id`, `.kind = .script`, `.script` (Lua expr or block receiving `ctx, args, cb`)
   - Return `bool`, `{ ok = bool, output = "..." }`, or any value (`nil` counts as `ok = true`).
   - Returning `{ ok = true, output = "msg" }` sets `ctx.outputs[id] = "msg"` and `{prev} = "msg"`;
     routing to `"done"` finishes the workflow with `ok = true, status = "done", output = "msg"`.
   - Optional: `.before`, `.validate`, `.next`, `.on_ok`, `.on_fail`
7. **`.loop`** — bounded iteration (`max_iterations` default `10`, max `64`):
   - Mode A: `.foreach = "<Lua expr returning list>"` — `ctx.index` & `ctx.iteration` are **1-based**
     (`1..n`); empty/non-table list runs 0 iterations with `ok = true`; lists longer than
     `max_iterations` **truncate cleanly** to `max_iterations` (no error).
   - Mode B: `.while_expr` (pre-check) and/or `.until_expr` (post-check; when set, `_stage_ok` is
     whether `until_expr` became truthy before `max_iterations` ran out).
   - Body (pick one): `.workflow` (+ optional `.args`), OR `.role` + `.task` (+ optional `.model`,
     `.effort`, `.worktree`, `.skills`, `.instructions`, `.commands`, `.specialization`; when
     `foreach == null` and `worktree == true`, iterations reuse one worktree), OR `.script`.
   - After the loop finishes, `ctx.item = nil`, `ctx.index = 0`, `ctx.iteration = 0`.
   - Note: on `.loop`, `.validate` applies **per iteration**, while `.next` runs **once at loop
     end** with `result` = list of per-iteration results.

---

## 3. Execution order, `result` shapes & templates

### Stage lifecycle & transition precedence

Every stage executes in this exact order (`emit_transition`):

1. **Per-stage revision check:** `_visits[id] - 1 > max_revisions` -> workflow immediately stops as
   `"blocked"` (`"revision limit exceeded at stage <id>"`). Always set `.max_revisions >=` your max
   rework rounds (default `2` allows only 2 revisits!).
2. **`.before(ctx, args, cb)`:** mutate `ctx` (all mutations persist across stages) or return a
   string to replace `_task` (`{task}`) for this stage AND subsequent stages until overwritten
   (braces inside `.before`'s return value are NOT re-templated).
3. **Stage body runs:** populates `_outputs[id]`, `_prev`, default `_stage_ok`, and `_feedback` on
   failure; syncs `ctx`.
4. **`.validate(ctx, result, ok, cb)`** (optional): return value overrides
   `_stage_ok = (val == true)` (strict boolean `true`).
5. **Feedback sync:** if `_stage_ok` then `_feedback = ""`, else if `_feedback == ""` then
   `_feedback = _prev`.
6. **`.next(ctx, result, ok, cb)`** (optional, receives post-validate `ok`):
   - Non-empty string return -> next stage is that string (overrides `.on_ok`/`.on_fail`).
   - `nil` or `""` return -> falls back to `.on_ok` (when `_stage_ok`) or `.on_fail` (otherwise).
   - Unknown stage ID -> stops workflow as `"blocked"`.

### `result`, `{stage.<id>}`, `{prev}`, and `{feedback}` per `StageKind`

| `StageKind` | `result` in `.validate`/`.next` | `{stage.<id>}` & `{prev}` | `{feedback}` when failed |
|---|---|---|---|
| `.agent` | Child run table (`{id, state, status, verdict, result, answer, error}`) | Agent summary / result text | Failure summary or error |
| `.workflow` | Nested workflow run table | Nested workflow output text | Nested feedback / error |
| `.check` | `{ok, status, summary, exit?}` (`ok` param already `true` if `"skipped"`) | `summary` / `error` / `text` | Check failure summary |
| `.gate` | Decision string or `{answer, choice}` | Chosen answer text | Rejected answer text |
| `.parallel` | Map `{ [branch_id] = run_table }` | Joined branch outputs (and `{stage.<branch_id>}` per branch!) | Joined failed branch outputs |
| `.script` | Raw Lua return value (bool / table / string / nil) | `res.output or res.summary or res.error or json.encode(res)` | Same text when `ok == false` |
| `.loop` | List of per-iteration results (`.next` only) | Iteration outputs joined by `"\n"` | Failed iteration outputs joined by `"\n"` |

### Template placeholders (in `.task` and `.question`)

`{task}`, `{prev}`, `{feedback}`, `{item}` (tables auto-encoded with `json.encode`), `{index}`,
`{stage.<id>}` (works for both stage IDs and `.parallel` branch IDs), `{input.<name>}`.
Unset placeholders (unvisited stage or `nil` input) stay literal without crashing. Default agent
`_run_ok` passes when `state == "done"`, `status` is not `"blocked"`/`"issues"`, and `verdict` is
not `"changes"`/`"fail"`/`"reject"` (`.review` expects `approve` or pass; `.eval` expects `pass`).

---

## 4. Deterministic Lua 5.4 callbacks & VM comparison

### Expression vs. statement-block rule

Every inline Lua field (`.before`, `.validate`, `.next`, `.script`, `.args`, `.foreach`,
`.while_expr`, `.until_expr`) is classified by the compiler (`classify_lua_snippet`):

- **Single expression** (e.g. `"cb.route(ctx, result, ok)"`, `"ctx.modules"`, `"{ task = ctx.item }"`)
  -> auto-wrapped as `return (<expr>)`.
- **Statement block** (e.g. `"if not ok then return 'block' end; return 'done'"`) -> compiled as-is
  (must include explicit `return`).

### `ctx` fields & Lua runtime sandbox

- Built-in `ctx` fields: `task`, `prev`, `feedback`, `last_run`, `runs` (`stage_id -> run_id`),
  `outputs` (`stage_id -> text`), `stage`, `revisions` (`max(_visits[id] - 1)`), `item`, `index`,
  `iteration`. Store custom state directly on `ctx` (e.g. `ctx.round = 0`, `ctx.targets = {...}`).
- **Workflow VM vs. Codemode VM:**

| Feature | Workflow VM (`.script` / callbacks / `_cb.lua`) | Codemode VM (tool calls) |
|---|---|---|
| Lua 5.4 stdlib | `type`, `tonumber`, `pcall`, `xpcall`, `pairs`, `ipairs`, `next`, `select`, `table.*`, `math.*` (owner-seeded `math.random`), `string.*` (`gmatch`, `match`, `find`, `gsub`, `sub`, `lower`, `upper`, `format`) | Same + `store`/`load` |
| Table/list methods | `:where`, `:map`, `:flat_map`, `:order_by`, `:limit`, `:agg`, `:entries`, `:or_else` | Same + lazy query pushdown |
| String methods (`:split`, `:trim`, `:contains`, `:replace`) | **NOT registered on strings** — use `string.gmatch`, `string.match`, `string.find(s, pat, 1, true)` | Registered on strings |
| `..` concatenation | Joins `string`, `number`, and `boolean` (`"a=" .. b` works in Ymir; `(b and "true" or "false")` is portable standard Lua) | Joins `string`, `number`, `boolean` |
| Forbidden / stripped | Never call Lua's string-conversion global (`"" .. n` / `json.encode(t)`). Stripped: `debug`, `load`, `loadfile`, `dofile`, `collectgarbage`, `coroutine`, `store`, `string.dump`. | Same no-string-conversion rule |
| Agent/workflow verbs | `subagent.*`, `workflow.start`, `wait`, `sleep`, `decide`, `state.mail`, `json`, `re` | `workflow.*` (no global `subagent`) |

- **When to extract `.callbacks = "<name>_cb.lua"`:** keep 1-line expressions inline; move input
  validation, JSON parsing, list splitting, and multi-branch routing into a sibling
  `.ymir/workflows/<name>_cb.lua` returning a table bound as `cb`.

---

## 5. Converting skills, prompts, and YAML/JSON -> `.zon` + `.lua`

1. **Separate control flow from domain knowledge:** move phases, parallelism, retries, loop bounds,
   checks, gates, and input validation into `.zon` + `_cb.lua`; keep coding/review checklists in a
   slim knowledge-only `SKILL.md` referenced via `.skills = .{ "..." }`.
2. **Map source constructs:**
   - **Markdown orchestrator skill / playbook:** phases -> `.agent`/`.workflow`; multi-model fan-out
     -> `.parallel`; "repeat up to N times" -> `.next` loop + `.max_revisions >= N` (or `.loop`);
     validation & routing -> `init` `.script` + `.callbacks = "<name>_cb.lua"`. Production example:
     `.ymir/workflows/codemode_fine_tuning.zon` + `codemode_fine_tuning_cb.lua`.
   - **Natural-language prompt:** check `workflow.catalog{}` first (reuse `solo`/`lane`/`tdd`/
     `debate`/`race`/`fanout`/`issue_factory` when it fits); otherwise declare `.inputs` + `init`
     `.script` + stages ending with `done{}`.
   - **YAML / JSON / external engines:**
     - GitHub Actions / GitLab CI: `jobs`+`needs` -> stages+`on_ok`; parallel jobs -> `.parallel`;
       `strategy.matrix` -> `.loop` (`foreach`); `if:` -> `.validate`/`.next`; `inputs` -> `.inputs`
       + `init` `.script`.
     - LangGraph / CrewAI / JSON DAG: nodes -> stages; state dict -> `ctx`; conditional edges ->
       `.next` (`cb.*`); subgraphs -> `.workflow`; human interrupt -> `.gate`.
     - Warp / Oz / Ralph loops: triggers/params -> `when`/`tags`/`inputs`; autonomous loop ->
       `.loop` (`until_expr`/`foreach`, `max_iterations`) + nested `lane`.
     - Remote runners / GPU labels: `.target = "<name>"` resolved via `~/.ymir/targets.zon` <
       `<workspace>/.ymir/targets.zon` (`.local`, `.ssh`, `.http`, `.unix`).
3. **Validate & dry-run before using:**
   - `zig fmt --check .ymir/workflows/<name>.zon`
   - `workflow.catalog{match="<name>"}` (proves native Zig `.zon` parse + `_cb.lua` syntax check)
   - Run 0-LLM deterministic validation tests (`workflow.run{name="<name>", args={...}, inline=true}`
     with invalid inputs) to verify `init` and `cb.*` execute cleanly before spawning any agent.
