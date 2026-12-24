---
name: workflow-authoring
description: Author, validate, discover, and port declarative .zon workflows with deterministic Lua callbacks, nested workflows, bounded loops, and remote target dispatch.
---

# Declarative `.zon` Workflow Authoring & Porting Guide

Ymir executes workflows from declarative `.zon` blueprints compiled into deterministic,
journal-replayed Lua 5.4 inside `ymir-server`. **No Zig compiler is needed on target
machines** — `ymir-server` parses `.zon` natively with `std.zon.parse.fromSlice`
(`ignore_unknown_fields = false`).

## 1. Discover before writing (3-tier precedence)

Always inspect existing workflows first:

```lua
return { catalog = workflow.catalog{} }
-- Filter by tag, substring, or tier ("project" | "user" | "bundled"):
return { review_wfs = workflow.catalog{tag = "review"} }
-- Inspect one workflow's full input contract & call signature without reading source:
return { lane = workflow.catalog{match = "lane"} }
```

Resolution precedence (first match wins; syntax errors fail closed without silent fallback):
1. **Project:** `<workspace>/.ymir/workflows/<name>.{zon,lua}`
2. **User:** `~/.ymir/workflows/<name>.{zon,lua}`
3. **Bundled Tier-3 `.zon` defaults (15):** `adversarial`, `debate`, `design`, `docs`, `fanout`,
   `investigate`, `issue_factory`, `judge`, `lane`, `pipeline`, `race`, `review`, `review_panel`,
   `solo`, `tdd`.
Run any workflow from codemode:
```lua
local w = workflow.start{
  name = "lane",
  args = {task = "Implement feature X"},
  -- Optional: pre-load live read-only queries before each stage so children skip discovery:
  context = {src = read{path = "src/foo.zig", lines = {1, 80}}},
}
-- Manage runs under workflow.* (no global subagent in codemode):
-- workflow.wait{ids = {w.run}}, workflow.status{id = w.run}, workflow.cancel{id = w.run},
-- workflow.handoff{id = w.run}, workflow.list{}, workflow.cleanup{}, workflow.resume{ref = w.run},
-- workflow.patch{run = w.run, code = "..."}
```

## 2. Closed-world `.zon` schema

Unknown fields are rejected at load time.

### Root fields (`WorkflowSpec`)
- `name`: optional identifier (`[A-Za-z0-9_-]`)
- `description`: human/model summary shown by `workflow.catalog{}`
- `when`: **skill-like trigger hint** telling models when to route a task to this workflow
- `tags`: list of short discovery tags (`.{ "code", "review" }`, max 16)
- `inputs`: declared args `.{ .{ .name = "task", .description = "...", .required = true, .default = "..." } }` (max 16)
- `agent_defaults`: workflow-wide agent defaults inherited by all `.agent` stages and `.parallel` branches (`.model`, `.effort`, `.specialization`, `.instructions`, `.prompt_mode` [`.append`|`.replace`], `.commands`, `.skills`)
- `callbacks`: optional relative `.lua` filename in the same `.ymir/workflows/` folder (no `/` or `..`, no symlinks). Its returned table is bound as `cb` in all stage callbacks.
- `target`: default execution target (`"local"` or remote host/endpoint string)
- `@"inline"`: `true` to run stages inline in the caller session (default `false`)
- `max_revisions`: max re-visits to any stage (`0..10`, default `2`)
- `entry`: starting stage id (defaults to `stages[0].id`)
- `stages`: non-empty list of stages (max `32`)
### Stage kinds (`StageKind`)
1. **`.agent`** — spawn an isolated agent (agent ends with `done{}`):
   - Required: `id`, `kind = .agent`, `role` (`.code`|`.fix`|`.review`|`.investigate`|`.design`|`.docs`|`.eval`|`.summarize`), `task`
   - Optional: `of` (stage id to review/continue), `model`, `effort` (`.low`|`.medium`|`.high`|`.xhigh`), `worktree`, `target`, `specialization`, `instructions`, `prompt_mode` (`.append`|`.replace`), `commands`, `skills`, `timeout_ms`, `before`, `validate`, `next`, `on_ok` (`"done"`), `on_fail` (`"block"`)
   - Rework: when an edge goes back to a `.code`, `.fix`, `.design` or `.docs` stage, the stage resumes its earlier run on the same branch with `{feedback}`. If that run cannot resume, a new run starts from its branch; its task names the branch and asks for the feedback only. The stage must end with `done{}` again: the report of the last turn does not count. A `.review` or `.eval` stage always starts a new run.
2. **`.workflow`** — invoke a **nested workflow** (depth cap 8):
   - Required: `id`, `kind = .workflow`, `workflow = "<name>"`
   - Optional: `args` (Lua expression returning args table, e.g. `"{ task = ctx.item }"`), `target`, `before`, `validate`, `next`, `on_ok`, `on_fail`
3. **`.check`** — deterministic host `check{}` -> `{ok, status, summary, exit?}`:
   - `status` is `"passed"` (`on_ok`), `"failed"` (`on_fail`) or `"skipped"` (no check command: `ok` is false, the stage takes `on_ok`). `workflow.status` and the end mail show the reason of a failed or skipped check.
   - A callback gets this result, and a skipped check has `ok=false` and `status="skipped"`. Thus `.validate = "result.ok"` makes a skipped check a failure. Omit `.validate` to keep the default, or test `status`:
     - go on when the check passed or was skipped: `.validate = "result.ok or result.status == 'skipped'"`
     - go on only when a check ran and passed: `.validate = "result.status == 'passed'"`
   - Optional: `of` (stage id), `before`, `validate`, `next`, `on_ok`, `on_fail`
4. **`.gate`** — human decision via `decide{}`:
   - Required: `question`
   - Optional: `options` (up to 8 strings), `approve` (default: `options[0]` or `"approve"|"yes"|"ok"`), `before`, `validate`, `next`, `on_ok`, `on_fail`
5. **`.parallel`** — fan-out branches awaited together:
   - Required: `branches` (up to 16; each branch has `id` + either `role`+`task` OR nested `workflow`+`args`, plus optional `model`, `effort`, `worktree`, `target`, `specialization`, `instructions`, `prompt_mode`, `commands`, `skills`)
   - Optional: `policy` (`.all_ok` default | `.any_ok`), `cancel_losers` (`true` cancels remaining branches once winner finishes), `timeout_ms`, `target`, `before`, `validate`, `next`, `on_ok`, `on_fail`
   - Required: `script` (Lua expression or block; has `ctx`, `args`, `cb`, `json`, `check`, `inspect_tree`, and all codemode data helpers `:filter`, `:map`, `:sort_by`, etc.)
   - Return boolean, `{ ok = bool, output = "..." }`, or any value (`nil` counts as ok)
7. **`.loop`** — bounded loop (`max_iterations` default 10, max 64):
   - Mode A: `foreach = "<Lua expr returning list>"` (sets `ctx.item`, `ctx.index`, `ctx.iteration`)
   - Mode B: `while_expr` (pre-check) and/or `until_expr` (post-check)
   - Body (pick 1): `workflow` (+ optional `args`), OR `role` + `task`, OR `script`
   - Optional: `target`, `before`, `validate`, `next`, `on_ok`, `on_fail`

### Templates & Deterministic Lua Callbacks
- Template placeholders in `task` and `question`: `{task}`, `{prev}`, `{feedback}`, `{item}`, `{index}`, `{stage.<id>}`.
- Inline callbacks (`before`, `validate`, `next`, `script`, `foreach`, `while_expr`, `until_expr`, `args`) are syntax-checked by the native Lua 5.4 parser at load time. Convert numbers/booleans with `"" .. n` and tables with `json.encode(t)`.
- Signature of callbacks:
  - `before(ctx, args, cb)` — mutate `ctx` or return a string to override `_task`
  - `validate(ctx, result, ok, cb)` — return boolean overriding default `_stage_ok`
  - `next(ctx, result, ok, cb)` — return next stage id (`"done"`, `"block"`, or `<stage_id>`)
- External `.lua` module example (`.ymir/workflows/checks.lua`):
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

## 3. Porting external workflows to `.zon`

| External concept | Ymir `.zon` equivalent |
|---|---|
| **Warp Workflows / Oz** (parametrized commands, triggers, prompts) | `when`, `tags`, `inputs`, `.agent` + `.check` + `.gate` |
| **GitHub Actions** (`jobs`, `needs`, `if:`, `matrix`) | `.parallel` branches, `on_ok` edges, `validate`/`next` Lua exprs, `.loop` with `foreach` |
| **LangGraph / CrewAI** (nodes, state dict, conditional edges, subgraphs) | `stages`, `ctx` table, `next` callback, `.workflow` nested stages |
| **Ralph / autonomous coding loops** (iterate until tests pass or queue empty) | `.loop` with `until_expr` or `foreach` + `max_iterations` + nested `lane` or `.agent` + `.check` |
| **Remote build/GPU runners** | `target = "build-box"` on root, stage, or parallel branch |
### Remote & Cloud Target Registry (`targets.zon`)

Non-local `.target = "<name>"` stages and nested workflows resolve through a dynamic `.zon` target registry (no hostnames or credentials in source code):
1. Embedded empty default
2. User tier: `~/.ymir/targets.zon`
3. Project tier: `<workspace>/.ymir/targets.zon` (overrides user targets with the same `name`)

Supported closed transport kinds: `.local`, `.ssh`, `.http`, `.unix`. Unknown targets, unknown transports, and unset `auth_env` variables fail closed.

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
        .{
            .name = "cloud-runner",
            .kind = .http,
            .url = "https://runner.example.invalid/v1/dispatch",
            .auth_env = "YMIR_CLOUD_RUNNER_TOKEN",
            .timeout_ms = 300_000,
            .labels = .{ "remote" },
        },
    },
}
```

### Example: Issue Factory with callbacks & remote target

```zig
.{
    .name = "nightly_factory",
    .description = "Process queued issues via nested lane workflows on a build host",
    .when = "Run a batch of issues autonomously with per-issue review",
    .tags = .{ "factory", "issues", "remote" },
    .target = "local",
    .inputs = .{
        .{ .name = "issues", .description = "List of issue descriptions", .required = true },
    },
    .max_revisions = 0,
    .stages = .{
        .{
            .id = "run_issues",
            .kind = .loop,
            .foreach = "args.issues",
            .max_iterations = 16,
            .workflow = "lane",
            .args = "{ task = ctx.item }",
            .on_ok = "done",
            .on_fail = "block",
        },
    },
}
```
