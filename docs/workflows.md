# Declarative `.zon` Workflows & Deterministic Lua Orchestration

Ymir executes multi-step, multi-agent pipelines as declarative `.zon` blueprints compiled into
deterministic, journal-replayed Lua 5.4 inside `ymir-server`.

- **Zero compiler dependency at runtime:** `ymir-server` parses `.zon` natively with
  `std.zon.parse.fromSlice` (`ignore_unknown_fields = false`) and compiles the stage graph into a
  bounded Lua 5.4 state machine (`server/src/workflow/zon_workflow.zig`).
- **Skills vs. Workflows:** **Skills (`.md`)** teach domain knowledge, checklists, and rules.
  **Workflows (`.zon` + `.lua`)** execute deterministic control flow, fan-out, loops, retries,
  checks, human gates, and agent orchestration. Never trap a multi-agent state machine inside prose.

For model-facing quick reference and copy-and-adapt conversion templates, load
`skill{load="workflow-authoring"}` (`.agents/skills/workflow-authoring/SKILL.md` and
`.agents/skills/workflow-authoring/references/conversion-playbook.md`).

---

## 1. Discovery & 3-tier resolution

Inspect available workflows before authoring a new one:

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
  -- Optional per-stage model overrides (stage id or parallel branch id):
  models = { implement = "antigravity/claude-opus-5-5", review = "antigravity/claude-opus-5-5" },
  -- Optional live read-only context queries pre-loaded before stages:
  context = { src = read{path = "src/foo.zig", lines = {1, 80}} },
}
```

Wait for completion mail (pushed automatically) instead of polling. Management verbs:
`workflow.wait{ids}`, `workflow.status{id?}`, `workflow.cancel{id}`, `workflow.handoff{id}`,
`workflow.list{}`, `workflow.cleanup{}`, `workflow.resume{ref}`, `workflow.patch{run, code}`.

---

## 2. Closed-world `.zon` schema & limits

Source of truth: `server/src/workflow/zon_workflow.zig`. Unknown fields are rejected at load time.

### Hard limits

| Constant | Limit | Meaning |
|---|---|---|
| `STAGES_MAX` | `32` | Max stages per workflow |
| `BRANCHES_MAX` | `16` | Max branches in one `.parallel` stage |
| `STEPS_MAX` | `128` | Max stage transitions executed in one run |
| `ITERATIONS_MAX` | `64` | Max iterations in one `.loop` stage (default `10`) |
| `DECIDE_OPTIONS_MAX` | `8` | Max options on a `.gate` stage |
| `INPUTS_MAX` | `16` | Max declared `.inputs` |
| `TAGS_MAX` | `16` | Max discovery `.tags` |
| `ID_LEN_MAX` | `64` | Max bytes for stage/branch/input IDs |
| `CALLBACKS_PATH_MAX` | `128` | Max bytes for relative `.callbacks` `.lua` filename |
| Nested depth | `8` | Max `.workflow` nesting depth |

### Root fields (`WorkflowSpec`)

- `.name`: optional identifier (`[A-Za-z0-9_-]`)
- `.description`: concise summary shown in `workflow.catalog{}`
- `.when`: trigger hint explaining when a model should route a task to this workflow
- `.tags`: list of discovery tags (`.{ "code", "review" }`)
- `.inputs`: list of `InputSpec`:
  `{ .name = "task", .description = "...", .required = true, .default = "...", .example = "..." }`
  - **Reserved caller choice keys (`ChoiceKey`):** never declare `model`, `effort`, or `models` in
    `.inputs`; callers pass them beside `args` and they override stage values automatically.
  - **`accept` auto-coercion:** when an input named `accept` is declared, the compiled preamble
    coerces a non-empty string `args.accept` into `{ args.accept }` (a list table) and appends
    `Acceptance checks:` to `_task` before stage `.before` runs. Always guard `type(args.accept)`
    before string operations in callbacks.
- `.agent_defaults`: workflow-wide `AgentDefaults` inherited by `.agent` stages and `.parallel`
  branches: `.model`, `.effort`, `.worktree`, `.specialization`, `.instructions`, `.commands`,
  `.skills` (note: `.prompt_mode` lives on `StageSpec` and `ParallelBranch`, not `AgentDefaults`).
- `.callbacks`: optional relative `.lua` filename in the same workflows folder (no `/`, `..`, or
  symlinks). Its returned table is bound as `cb` in every stage callback and `.script`.
- `.target`: default execution target (`"local"` or target name from `targets.zon`).
- `.@"inline"`: `true` to run stages inline in the caller session (default `false`).
- `.max_revisions`: max re-visits to any stage (`0..10`, default `2`).
- `.entry`: starting stage id (defaults to `stages[0].id`).
- `.stages`: non-empty list of `StageSpec`.

### Stage kinds (`StageKind`)

1. **`.agent`** — spawn an isolated agent (must conclude with `done{}`):
   - Required: `.id`, `.kind = .agent`, `.role`, `.task`
   - Closed `.role` enum (`TaskKind`): `.code`, `.fix`, `.review`, `.investigate`, `.design`,
     `.docs`, `.integrate`, `.eval`, `.summarize`
   - Optional: `.of` (stage id to review/continue), `.model`, `.effort` (`.low`|`.medium`|`.high`|`.xhigh`),
     `.worktree`, `.target`, `.specialization`, `.instructions`, `.prompt_mode` (`.append`|`.replace`),
     `.commands`, `.skills`, `.timeout_ms`, `.before`, `.validate`, `.next`, `.on_ok` (`"done"`),
     `.on_fail` (`"block"`)
   - **Rework semantics:** looping back to `.code`, `.fix`, `.design`, or `.docs` resumes its
     earlier run on the same branch with `{feedback}` (or starts a new run from that branch if
     resume is unavailable). `.review` and `.eval` always start a fresh run.
2. **`.workflow`** — invoke a nested workflow (depth cap `8`):
   - Required: `.id`, `.kind = .workflow`, `.workflow = "<name>"`
   - Optional: `.args` (Lua expression returning args table, e.g. `"{ task = ctx.item }"`),
     `.target`, `.before`, `.validate`, `.next`, `.on_ok`, `.on_fail`
3. **`.check`** — deterministic host `check{}` -> `{ ok, status, summary, exit? }`:
   - `status` is `"passed"` (`on_ok`), `"failed"` (`on_fail`), or `"skipped"` (no check configured:
     `ok` is `false`, default transition still takes `on_ok`).
   - Do not write `.validate = "result.ok"` if skipped checks should pass; omit `.validate` or
     write `.validate = "result.ok or result.status == 'skipped'"`.
   - Optional: `.of`, `.before`, `.validate`, `.next`, `.on_ok`, `.on_fail`
4. **`.gate`** — human decision via `decide{}`:
   - Required: `.id`, `.kind = .gate`, `.question`
   - Optional: `.options` (up to `8` strings), `.approve` (defaults to `options[0]` or
     `"approve"|"yes"|"ok"`), `.before`, `.validate`, `.next`, `.on_ok`, `.on_fail`
5. **`.parallel`** — fan-out branches awaited together:
   - Required: `.id`, `.kind = .parallel`, `.branches` (up to `16`; each `ParallelBranch` has
     `.id` + either `.role` + `.task` OR `.workflow` + `.args`, plus optional `.model`, `.effort`,
     `.worktree`, `.target`, `.specialization`, `.instructions`, `.prompt_mode`, `.commands`,
     `.skills`)
   - Optional: `.policy` (`.all_ok` default | `.any_ok`), `.cancel_losers` (`bool`), `.timeout_ms`,
     `.target`, `.before`, `.validate`, `.next`, `.on_ok`, `.on_fail`
6. **`.script`** — deterministic pure Lua stage (zero LLM tokens):
   - Required: `.id`, `.kind = .script`, `.script` (Lua expression or block with `ctx`, `args`, `cb`)
   - Return `bool`, `{ ok = bool, output = "..." }`, or any value (`nil` counts as ok).
   - Ideal for `init` input validation, counter setup, parsing JSON stage outputs, computing
     routing flags, or filtering batch lists before `.loop` / `.parallel`.
   - Optional: `.before`, `.validate`, `.next`, `.on_ok`, `.on_fail`
7. **`.loop`** — bounded iteration (`max_iterations` default `10`, max `64`):
   - Mode A: `.foreach = "<Lua expr returning list>"` (sets `ctx.item`, `ctx.index`, `ctx.iteration`)
   - Mode B: `.while_expr` (pre-check) and/or `.until_expr` (post-check)
   - Body (pick one): `.workflow` (+ optional `.args`), OR `.role` + `.task`, OR `.script`
   - Optional: `.max_iterations`, `.target`, `.before`, `.validate`, `.next`, `.on_ok`, `.on_fail`

### Template placeholders

Inside `.task` and `.question`: `{task}`, `{prev}`, `{feedback}`, `{item}`, `{index}`,
`{stage.<id>}`.

---

## 3. Deterministic Lua callbacks & `.lua` modules

Every inline snippet (`.before`, `.validate`, `.next`, `.script`, `.foreach`, `.while_expr`,
`.until_expr`, `.args`) and external `.callbacks` module is syntax-checked by Ymir's native
Lua 5.4 parser at load time.

### `ctx` table & callback signatures

- `ctx` fields maintained by the compiled state machine:
  `task`, `prev`, `feedback`, `last_run`, `runs` (map `stage_id -> run_id`), `outputs`
  (map `stage_id -> output_text`), `stage`, `revisions`, `item`, `index`, `iteration`.
  Store custom workflow variables on `ctx` (for example `ctx.round = 0`, `ctx.mode = "full"`).
- Signatures:
  - `.before`: `(ctx, args, cb)` — mutate `ctx` or return a string to override `_task`.
  - `.validate`: `(ctx, result, ok, cb)` — return boolean overriding default `_stage_ok`.
  - `.next`: `(ctx, result, ok, cb)` — return next stage id (`"done"`, `"block"`, or `<stage_id>`).
  - `.script`: `(ctx, args, cb)` — return boolean, `{ ok = bool, output = "..." }`, or value.

### Deterministic sandbox rules

- **Available globals:** `args`, `ctx`, `cb`, `json` (`json.encode`/`json.decode`), `re`,
  table/list data helpers (`:where`, `:map`, `:flat_map`, `:order_by`, `:limit`, `:agg`, `:entries`,
  etc.), standard Lua 5.4 `string.*` (`string.gmatch`, `string.match`, `string.find(s, pat, 1, true)`,
  `string.gsub`), `subagent.*`, `workflow.start`, `wait`, `sleep`, `decide`, `state.mail`, and
  deterministic `math.random` (seeded from workflow owner so replay produces identical results).
  Note: codemode string methods (`:split`, `:trim`, `:contains`) are NOT registered on strings in
  the workflow VM — use standard `string.*` helpers instead.
- **Stripped globals:** `debug`, `load`, `loadfile`, `dofile`, `collectgarbage`, `coroutine`,
  `store`, `string.dump`.
- **String conversion:** convert numbers/booleans with `"" .. n` and tables with `json.encode(t)` (never call the Lua string-conversion global).
- **When to extract `.callbacks = "<name>.lua"`:** keep 1-3 line predicates inline in `.zon`;
  move reusable validators, JSON parsers, routing tables, or multi-step loop guards into a sibling
  `.ymir/workflows/<name>.lua` returning a table bound as `cb`.

---

## 4. Converting prompts, orchestrator skills, and YAML/JSON to `.zon` + `.lua`

Follow this 4-step conversion method regardless of source format:

### Step 1: Separate control flow from domain knowledge

| Keep in Markdown skill / `.instructions` | Move into `.zon` + `.lua` |
|---|---|
| Coding rules, checklists, style guides | Step order, dependencies, branching, retries |
| Review rubrics and acceptance criteria | Fan-out parallelism and aggregation policy |
| Domain heuristics and anti-patterns | Input validation, counters, loop bounds (`max_iterations`) |
| Tool-usage guidance | Human approval gates, host `check{}`, nested workflow calls |

### Step 2: Map source patterns to `.zon` primitives

#### A. From an agent-orchestrator Skill (`.md`) or Playbook

1. Turn every numbered phase or agent role into a `.agent` stage (or `.workflow` if a bundled
   workflow such as `lane` or `review` already handles it).
2. Turn "ask 3 models in parallel" / "run N reviewers" into `.parallel` with explicit `.branches`
   and `.policy = .all_ok` (or `.any_ok` + `.cancel_losers = true` for speculative races).
3. Turn "repeat up to N times until score passes / tests pass" into `.next` returning an earlier
   stage id + `.max_revisions` (or a `.loop` stage with `.until_expr` / `.foreach` and
   `.max_iterations`).
4. Turn input validation, mode switches, and result-parsing rules into deterministic `.script`
   stages and `.callbacks = "<name>_cb.lua"`.
5. Keep domain rules in a slim knowledge-only `SKILL.md` referenced via `.skills = .{ "..." }` on
   the stages that need them. See `.ymir/workflows/codemode_fine_tuning.zon` (ported from
   `docs/codemode-fine-tuning.md`) as a production reference.

#### B. From a natural-language prompt

1. Check `workflow.catalog{}` first — reuse `solo`, `lane`, `tdd`, `debate`, `race`, `fanout`, or
   `issue_factory` whenever an existing workflow fits.
2. When writing a new `.zon`: declare clear `.inputs` (with `.required` and `.default`), add a
   zero-LLM `init` `.script` stage to validate arguments and build a shared contract header, give
   every `.agent` stage crisp `.instructions` ending with `done{}`, and keep `.model` optional or
   overridable via `models={<stage>="..."}`.

#### C. From YAML / JSON / External orchestrators

| External source & construct | Ymir `.zon` + `.lua` equivalent |
|---|---|
| **GitHub Actions / GitLab CI** `jobs` + `needs:` | Stage graph connected by `.on_ok` / `.next` |
| **GitHub Actions** parallel jobs / `strategy.matrix` | `.parallel` `.branches` or `.loop` with `.foreach` |
| **GitHub Actions** `if: ${{ ... }}` | `.next` / `.validate` deterministic Lua expression |
| **GitHub Actions** `inputs:` / `workflow_dispatch` | `.inputs` + `init` `.script` validator |
| **LangGraph / CrewAI** nodes, state dict, conditional edges | `stages`, `ctx` table, `.next` callback (`cb.*`) |
| **LangGraph** subgraphs / human-in-the-loop interrupt | `.workflow` nested stage / `.gate` stage |
| **Warp / Oz** triggers, parameterized prompts | `.when`, `.tags`, `.inputs`, `.agent` + `.check` + `.gate` |
| **Ralph / autonomous coding loops** | `.loop` (`.until_expr` / `.foreach`, `.max_iterations`) + `lane` |
| **JSON DAG / step array** | Sequential/branched `stages` + `.script` JSON router |
| **Remote runner / GPU label** | `.target = "<name>"` resolved via `targets.zon` |

### Step 3: Validate & dry-run before using

1. Format check: `zig fmt --check .ymir/workflows/<name>.zon`
2. Native parse + schema + Lua callback syntax check:
   `workflow.catalog{match="<name>"}` (must list every declared input and stage id cleanly; syntax
   errors fail closed with exact file/field diagnostics).
3. Dry-run & smoke execution: `workflow.start{name="<name>", args={...}}` runs a deterministic
   dry-run before spawning any child agent, catching Lua type/concat errors immediately.
4. Keep `.ymir/workflows/<name>.zon` clean of local paths, secrets, and forbidden Lua string-conversion globals.

---

## 5. Common pitfalls

- **Declaring `model`, `effort`, or `models` in `.inputs`:** rejected because they are reserved
  caller choice keys (`ChoiceKey`).
- **Assuming `args.accept` is a string in `.before`:** the compiler normalizes `args.accept` to a
  list table; check `type(args.accept) == "string"` or use `table.concat`.
- **Using `.validate = "result.ok"` on `.check`:** turns `"skipped"` into a failure. Omit
  `.validate` or check `result.ok or result.status == 'skipped'`.
- **Putting `.prompt_mode` inside `.agent_defaults`:** `.prompt_mode` is valid on `StageSpec`
  and `ParallelBranch`, not on `AgentDefaults`.
- **Calling forbidden Lua string-conversion globals in callbacks or `.script`:** forbidden by contract; use `"" .. val` or
  `json.encode(tbl)`.
- **Forgetting `done{}` in `.agent` instructions:** agents inside workflows report completion via
  `done{}` (rework loops require calling `done{}` again on each pass).
