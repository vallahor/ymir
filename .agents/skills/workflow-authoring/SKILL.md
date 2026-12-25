---
name: workflow-authoring
description: Author, validate, discover, and convert agent-orchestrator skills (.md), natural-language prompts, YAML/JSON pipelines, or external workflows into declarative Ymir .zon workflows + deterministic Lua callbacks/scripts.
---

# Declarative `.zon` Workflow Authoring & Conversion Guide

Ymir compiles declarative `.zon` blueprints into deterministic, journal-replayed Lua 5.4 inside
`ymir-server` (`std.zon.parse.fromSlice`, `ignore_unknown_fields = false`). **No Zig compiler is
needed on target machines.**

**Core rule:** Skills (`.md`) teach domain knowledge and rules; Workflows (`.zon` + `.lua`) execute
deterministic control flow and agent orchestration. Whenever you receive an agent-orchestrator
skill, a multi-step prompt, or a YAML/JSON pipeline, convert the control flow into `.zon` + `.lua`.

For complete worked conversion examples (Markdown orchestrator skill -> `.zon`+`.lua`, prompt ->
`.zon`, YAML/JSON -> `.zon`), read `references/conversion-playbook.md` and `docs/workflows.md`.

## 1. Discover before writing (3-tier precedence)

```lua
return {
  catalog = workflow.catalog{},
  review_wfs = workflow.catalog{tag = "review"},
  lane = workflow.catalog{match = "lane"},
}
```

Precedence (first match wins; syntax errors fail closed):
1. **Project:** `<workspace>/.ymir/workflows/<name>.{zon,lua}`
2. **User:** `~/.ymir/workflows/<name>.{zon,lua}`
3. **Bundled Tier-3 `.zon` defaults (15):** `adversarial`, `debate`, `design`, `docs`, `fanout`,
   `investigate`, `issue_factory`, `judge`, `lane`, `pipeline`, `race`, `review`, `review_panel`,
   `solo`, `tdd`.

Run & manage workflows via `workflow.*` (no global `subagent` in codemode):
```lua
local w = workflow.start{
  name = "lane",
  args = { task = "Implement feature X" },
  models = { implement = "antigravity/claude-opus-5-5", review = "antigravity/claude-opus-5-5" },
  context = { src = read{path = "src/foo.zig", lines = {1, 80}} },
}
-- workflow.wait{ids={w.run}}, .status{id=w.run}, .cancel{id=w.run}, .handoff{id=w.run},
-- workflow.list{}, .cleanup{}, .resume{ref=w.run}, .patch{run=w.run, code="..."}
```

## 2. Closed-world `.zon` schema (`server/src/workflow/zon_workflow.zig`)

Unknown fields are rejected at load time.

### Root fields (`WorkflowSpec`)
- `name`: optional identifier (`[A-Za-z0-9_-]`)
- `description`: human/model summary shown by `workflow.catalog{}`
- `when`: trigger hint telling models when to route a task to this workflow
- `tags`: discovery tags (`.{ "code", "review" }`, max `16`)
- `inputs`: declared args `.{ .{ .name = "task", .description = "...", .required = true, .default = "...", .example = "..." } }` (max `16`)
  - **Never declare `model`, `effort`, or `models` in `.inputs`** (reserved `ChoiceKey` overrides).
  - **`accept` input auto-coercion:** a declared `accept` string is converted to `{ args.accept }` before `.before` runs — check `type(args.accept)` before string concat!
- `agent_defaults`: workflow-wide defaults inherited by `.agent` stages and `.parallel` branches (`.model`, `.effort`, `.worktree`, `.specialization`, `.instructions`, `.commands`, `.skills`; `.prompt_mode` belongs on stages/branches, not `agent_defaults`).
- `callbacks`: optional relative `.lua` filename in the same workflows folder (no `/`, `..`, or symlinks). Its returned table is bound as `cb` in all callbacks and `.script` stages.
- `target`: default execution target (`"local"` or target name from `targets.zon`).
- `@"inline"`: `true` to run stages inline in the caller session (default `false`).
- `max_revisions`: max re-visits to any stage (`0..10`, default `2`).
- `entry`: starting stage id (defaults to `stages[0].id`).
- `stages`: non-empty list of stages (max `32`; max `128` execution steps).

### Stage kinds (`StageKind`)
1. **`.agent`** — isolated agent (must conclude with `done{}`):
   - Required: `id`, `kind = .agent`, `role` (`.code`|`.fix`|`.review`|`.investigate`|`.design`|`.docs`|`.integrate`|`.eval`|`.summarize`), `task`
   - Optional: `of` (stage id to review/continue), `model`, `effort` (`.low`|`.medium`|`.high`|`.xhigh`), `worktree`, `target`, `specialization`, `instructions`, `prompt_mode` (`.append`|`.replace`), `commands`, `skills`, `timeout_ms`, `before`, `validate`, `next`, `on_ok` (`"done"`), `on_fail` (`"block"`)
   - Rework: edges back to `.code`/`.fix`/`.design`/`.docs` resume the earlier run on the same branch with `{feedback}` (or start from that branch); `.review`/`.eval` always start a fresh run.
2. **`.workflow`** — nested workflow (depth cap `8`):
   - Required: `id`, `kind = .workflow`, `workflow = "<name>"`
   - Optional: `args` (Lua expr returning table, e.g. `"{ task = ctx.item }"`), `target`, `before`, `validate`, `next`, `on_ok`, `on_fail`
3. **`.check`** — deterministic host `check{}` -> `{ ok, status, summary, exit? }`:
   - `status`: `"passed"` (`on_ok`), `"failed"` (`on_fail`), `"skipped"` (`ok=false`, takes `on_ok` by default).
   - Never write `.validate = "result.ok"` if skipped checks should pass; omit `.validate` or write `.validate = "result.ok or result.status == 'skipped'"`.
   - Optional: `of`, `before`, `validate`, `next`, `on_ok`, `on_fail`
4. **`.gate`** — human decision via `decide{}`:
   - Required: `id`, `kind = .gate`, `question`
   - Optional: `options` (max `8`), `approve` (default `options[0]` or `"approve"|"yes"|"ok"`), `before`, `validate`, `next`, `on_ok`, `on_fail`
5. **`.parallel`** — fan-out branches awaited together:
   - Required: `id`, `kind = .parallel`, `branches` (max `16`; each has `id` + either `role`+`task` OR `workflow`+`args`, plus optional `model`, `effort`, `worktree`, `target`, `specialization`, `instructions`, `prompt_mode`, `commands`, `skills`)
   - Optional: `policy` (`.all_ok` default | `.any_ok`), `cancel_losers` (`bool`), `timeout_ms`, `target`, `before`, `validate`, `next`, `on_ok`, `on_fail`
6. **`.script`** — deterministic pure Lua stage (zero LLM tokens):
   - Required: `id`, `kind = .script`, `script` (Lua expr or block with `ctx`, `args`, `cb`, `json`, `re`, table helpers `:where`/`:map`/`:order_by`/`:limit`/`:agg`/`:entries`, and standard Lua `string.gmatch`/`string.match`/`string.find` — NOT codemode `:split`/`:trim`/`:contains` on strings)
   - Return boolean, `{ ok = bool, output = "..." }`, or any value (`nil` counts as ok).
   - Optional: `before`, `validate`, `next`, `on_ok`, `on_fail`
7. **`.loop`** — bounded loop (`max_iterations` default `10`, max `64`):
   - Mode A: `foreach = "<Lua expr returning list>"` (sets `ctx.item`, `ctx.index`, `ctx.iteration`)
   - Mode B: `while_expr` (pre-check) and/or `until_expr` (post-check)
   - Body (pick 1): `workflow` (+ optional `args`), OR `role` + `task`, OR `script`
   - Optional: `max_iterations`, `target`, `before`, `validate`, `next`, `on_ok`, `on_fail`

### Templates & Deterministic Lua Callbacks
- Placeholders in `task` and `question`: `{task}`, `{prev}`, `{feedback}`, `{item}`, `{index}`, `{stage.<id>}`.
- `ctx` fields: `task`, `prev`, `feedback`, `last_run`, `runs`, `outputs`, `stage`, `revisions`, `item`, `index`, `iteration` (plus custom keys you set on `ctx`).
- Callback signatures (syntax-checked at load time by native Lua 5.4; convert numbers/booleans with `"" .. n` and tables with `json.encode(t)`):
  - `before(ctx, args, cb)` — mutate `ctx` or return a string to override `_task`
  - `validate(ctx, result, ok, cb)` — return boolean overriding `_stage_ok`
  - `next(ctx, result, ok, cb)` — return next stage id (`"done"`, `"block"`, or `<stage_id>`)
- External module `.callbacks = "checks.lua"` in `.ymir/workflows/checks.lua`:
  ```lua
  return {
    approve_or_rework = function(ctx, result, ok)
      if ok then return "done" end
      if ctx.revisions >= 2 then return "block" end
      return "implement"
    end,
  }
  ```
  Reference in `.zon`: `.callbacks = "checks.lua"`, `.next = "cb.approve_or_rework(ctx, result, ok)"`.

## 3. Converting orchestrator skills, prompts, or YAML/JSON -> `.zon` + `.lua`

Always follow these 4 steps:

1. **Split control flow from knowledge:**
   - Extract phases, parallel fan-outs, evaluator/reviewer loops, retries, input validation, and human gates into `.ymir/workflows/<name>.zon` + optional `<name>_cb.lua`.
   - Keep domain rules, style guides, and checklists in Markdown (`SKILL.md` referenced via `.skills = .{ "..." }` or concise stage `.instructions`).
2. **Map the source format:**
   - **Markdown orchestrator skill / playbook:** phases -> `.agent` / `.workflow`; "run N models/reviewers in parallel" -> `.parallel`; "iterate up to N times until pass" -> `.next` loop + `max_revisions` or `.loop`; parameter checks & JSON routing -> `init` `.script` + `.callbacks = "<name>_cb.lua"`.
   - **Natural-language prompt:** check `workflow.catalog{}` first (reuse `solo`/`lane`/`tdd`/`debate`/`race`/`fanout`/`issue_factory` when it fits); otherwise author `.inputs` + `init` `.script` validator + stages with explicit `done{}` instructions and overridable `models={}`.
   - **GitHub Actions / GitLab CI YAML:** `jobs`+`needs` -> stages+`on_ok`; parallel jobs -> `.parallel`; `matrix` -> `.loop` (`foreach`); `if:` -> `.validate`/`.next` Lua expr; `inputs` -> `.inputs` + `init` `.script`.
   - **LangGraph / CrewAI / JSON DAG:** nodes -> stages; state dict -> `ctx`; conditional edges -> `.next` (`cb.*`); subgraphs -> `.workflow`; human interrupt -> `.gate`.
   - **Warp / Oz / Ralph loops:** triggers/params -> `when`/`tags`/`inputs`; autonomous loop -> `.loop` (`until_expr`/`foreach`, `max_iterations`) + nested `lane`.
3. **Keep Lua 100% deterministic:**
   - Put input validation, mode parsing, list normalization, and routing logic in `.script` / `.callbacks` (0 LLM tokens).
   - Never rely on wall-clock time or external I/O inside workflow Lua callbacks (`math.random` is owner-seeded; `debug`/`load`/`store` are stripped).
   - Guard `args.accept` with `type(args.accept) == "string"` if inspecting it in Lua.
4. **Validate before running:**
   - `zig fmt --check .ymir/workflows/<name>.zon`
   - `workflow.catalog{match = "<name>"}` (proves native `.zon` schema + Lua 5.4 callback syntax)
   - Smoke-test with `workflow.start{name = "<name>", args = {...}}` (runs deterministic dry-run first and catches Lua type bugs before spawning any agent).

## 4. Remote & Cloud Target Registry (`targets.zon`)

Non-local `.target = "<name>"` stages resolve from `~/.ymir/targets.zon` < `<workspace>/.ymir/targets.zon`.
Closed transports: `.local`, `.ssh`, `.http`, `.unix` (unknown targets/transports or unset `auth_env` fail closed).

```zig
.{
    .targets = .{
        .{
            .name = "build-box",
            .kind = .ssh,
            .host = "build.internal",
            .user = "builder",
            .port = 22,
            .workdir = "/srv/work",
            .command = .{ "ymir-runner" },
            .timeout_ms = 600_000,
            .tags = .{ "linux", "build" },
        },
    },
}
```
