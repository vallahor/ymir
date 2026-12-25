# Workflow Conversion Playbook (Skills, Prompts, YAML/JSON -> `.zon` + `.lua`)

Use these three copy-and-adapt conversions whenever turning prose orchestration, prompts, or
external YAML/JSON pipelines into deterministic Ymir `.zon` workflows + Lua callbacks.

---

## Conversion A: Markdown Agent-Orchestrator Skill -> `.zon` + `.lua` + slim `SKILL.md`

### Source pattern (Markdown skill doing orchestration in prose)

```markdown
# My Audit Skill
1. Run an investigator to collect candidate issues.
2. Spawn 3 reviewers in parallel (security, perf, tests).
3. If any reviewer finds blockers, run a fixer in a worktree, run checks, and re-review (max 2 rounds).
4. Ask the human to approve before merging.
```

### Converted output

1. **Deterministic callbacks module** (`.ymir/workflows/audit_fix_cb.lua`):

```lua
return {
  validate_inputs = function(ctx, args)
    local rounds = tonumber(args.max_rounds or "2")
    if not rounds or rounds < 1 or rounds > 5 then
      return { ok = false, output = "max_rounds must be 1..5" }
    end
    ctx.max_rounds = rounds
    ctx.round = 0
    return { ok = true, output = "validated max_rounds=" .. rounds }
  end,

  route_review = function(ctx, result, ok)
    if ok then return "human_gate" end
    ctx.round = (ctx.round or 0) + 1
    if ctx.round > (ctx.max_rounds or 2) then return "block" end
    return "fix"
  end,
}
```

2. **Declarative workflow** (`.ymir/workflows/audit_fix.zon`):

```zig
.{
    .name = "audit_fix",
    .description = "Investigate, run 3-lens parallel audit, bounded fix/check rework, and human approval gate",
    .when = "Audit an area across security/perf/tests and fix blockers with bounded rework",
    .tags = .{ "audit", "review", "fix" },
    .callbacks = "audit_fix_cb.lua",
    .inputs = .{
        .{ .name = "task", .description = "Target module or diff to audit", .required = true },
        .{ .name = "max_rounds", .description = "Max fix/re-review rounds (1..5)", .default = "2" },
    },
    .max_revisions = 5,
    .entry = "init",
    .stages = .{
        .{
            .id = "init",
            .kind = .script,
            .script = "return cb.validate_inputs(ctx, args)",
            .on_ok = "investigate",
            .on_fail = "block",
        },
        .{
            .id = "investigate",
            .kind = .agent,
            .role = .investigate,
            .worktree = false,
            .task = "Collect scope, files, and invariants for:\n{task}",
            .on_ok = "review_panel",
            .on_fail = "block",
        },
        .{
            .id = "review_panel",
            .kind = .parallel,
            .policy = .all_ok,
            .branches = .{
                .{
                    .id = "security",
                    .role = .review,
                    .worktree = false,
                    .task = "Security audit only:\n{task}\n\nContext:\n{stage.investigate}",
                },
                .{
                    .id = "perf",
                    .role = .review,
                    .worktree = false,
                    .task = "Performance audit only:\n{task}\n\nContext:\n{stage.investigate}",
                },
                .{
                    .id = "tests",
                    .role = .review,
                    .worktree = false,
                    .task = "Test coverage audit only:\n{task}\n\nContext:\n{stage.investigate}",
                },
            },
            .next = "cb.route_review(ctx, result, ok)",
            .on_ok = "human_gate",
            .on_fail = "fix",
        },
        .{
            .id = "fix",
            .kind = .agent,
            .role = .fix,
            .worktree = true,
            .skills = .{ "zig-lang" },
            .task = "Fix every blocker from the audit and call done{}:\n{feedback}",
            .on_ok = "verify",
            .on_fail = "block",
        },
        .{
            .id = "verify",
            .kind = .check,
            .of = "fix",
            .on_ok = "review_panel",
            .on_fail = "fix",
        },
        .{
            .id = "human_gate",
            .kind = .gate,
            .question = "Approve audit_fix result?\n\n{prev}",
            .options = .{ "approve", "reject" },
            .approve = "approve",
            .on_ok = "done",
            .on_fail = "block",
        },
    },
}
```

3. **Slimmed `SKILL.md`:** keep only the security/perf/tests review rubric and checklists; point
   the user/model to `workflow.start{name="audit_fix", args={task="..."}}` to run it.

---

## Conversion B: Natural-Language User Prompt -> `.zon` + `.lua`

### Source prompt

> "For every module in a comma-separated list, run a scoped refactor lane, skip empty entries, and
> finish with a single summary report."

### Converted `.zon` (`.ymir/workflows/batch_refactor.zon`)

```zig
.{
    .name = "batch_refactor",
    .description = "Refactor a list of modules via nested lane workflows and summarize results",
    .when = "Refactor multiple independent modules sequentially with per-module check and review",
    .tags = .{ "refactor", "batch", "lane" },
    .inputs = .{
        .{ .name = "task", .description = "Refactor goal applied to each module", .required = true },
        .{ .name = "modules", .description = "Comma-separated module paths", .required = true },
    },
    .max_revisions = 1,
    .entry = "prepare",
    .stages = .{
        .{
            .id = "prepare",
            .kind = .script,
            .script =
                \\local items = {}
                \\for part in string.gmatch(args.modules, "[^,]+") do
                \\  local s = string.match(part, "^%s*(.-)%s*$")
                \\  if s ~= "" then items[#items + 1] = s end
                \\end
                \\if #items == 0 then
                \\  return { ok = false, output = "no non-empty modules provided" }
                \\end
                \\ctx.modules = items
                \\return { ok = true, output = "queued " .. #items .. " module(s)" }
            ,
            .on_ok = "run_modules",
            .on_fail = "block",
        },
        .{
            .id = "run_modules",
            .kind = .loop,
            .foreach = "ctx.modules",
            .max_iterations = 16,
            .workflow = "lane",
            .args = "{ task = ctx.task .. '\\nModule: ' .. ctx.item }",
            .on_ok = "summarize",
            .on_fail = "block",
        },
        .{
            .id = "summarize",
            .kind = .agent,
            .role = .summarize,
            .worktree = false,
            .task = "Summarize all completed module refactors and call done{}:\n{stage.run_modules}",
            .on_ok = "done",
            .on_fail = "block",
        },
    },
}
```

---

## Conversion C: YAML / JSON Pipeline (GitHub Actions / State Graph) -> `.zon` + `.lua`

### Source YAML / JSON pattern

```yaml
# CI / release pipeline with matrix + conditional deploy gate
on:
  workflow_dispatch:
    inputs:
      targets: { default: "tui,gui" }
      dry_run: { default: "true" }
jobs:
  build_matrix:
    strategy:
      matrix: { target: [tui, gui] }
  check:
    needs: [build_matrix]
  release:
    needs: [check]
    if: inputs.dry_run != 'true'
```

### Converted `.zon` (`.ymir/workflows/release_pipeline.zon`)

```zig
.{
    .name = "release_pipeline",
    .description = "Matrix build/verify across targets with deterministic dry-run gate",
    .when = "Ported CI release pipeline with per-target validation and optional release step",
    .tags = .{ "ci", "release", "matrix" },
    .inputs = .{
        .{ .name = "task", .description = "Release notes or scope", .required = true },
        .{ .name = "targets", .description = "Comma-separated build targets", .default = "tui,gui" },
        .{ .name = "dry_run", .description = "true skips release stage", .default = "true" },
    },
    .max_revisions = 2,
    .entry = "init",
    .stages = .{
        .{
            .id = "init",
            .kind = .script,
            .script =
                \\local targets = {}
                \\for part in string.gmatch(args.targets, "[^,]+") do
                \\  local s = string.match(part, "^%s*(.-)%s*$")
                \\  if s ~= "" then targets[#targets + 1] = s end
                \\end
                \\ctx.targets = targets
                \\ctx.dry_run = (args.dry_run == "true")
                \\if #ctx.targets == 0 then return { ok = false, output = "empty targets" } end
                \\return { ok = true, output = "targets=" .. #ctx.targets .. " dry_run=" .. ctx.dry_run }
            ,
            .on_ok = "build_matrix",
            .on_fail = "block",
        },
        .{
            .id = "build_matrix",
            .kind = .loop,
            .foreach = "ctx.targets",
            .max_iterations = 8,
            .role = .eval,
            .task = "Build and verify target `{item}` for release `{task}`. Call done{}.",
            .on_ok = "host_check",
            .on_fail = "block",
        },
        .{
            .id = "host_check",
            .kind = .check,
            .next = "if not ok then return 'block' end; return ctx.dry_run and 'done' or 'approve_release'",
            .on_ok = "approve_release",
            .on_fail = "block",
        },
        .{
            .id = "approve_release",
            .kind = .gate,
            .question = "Proceed with release?\n\n{stage.build_matrix}",
            .options = .{ "release", "abort" },
            .approve = "release",
            .on_ok = "publish",
            .on_fail = "block",
        },
        .{
            .id = "publish",
            .kind = .agent,
            .role = .integrate,
            .task = "Execute release steps for `{task}` and call done{}.",
            .on_ok = "done",
            .on_fail = "block",
        },
    },
}
```

## Verification checklist (run after every conversion)

1. `zig fmt --check .ymir/workflows/<name>.zon`
2. `workflow.catalog{match = "<name>"}` — confirms `.zon` closed-world schema + Lua 5.4 callback syntax.
3. `workflow.start{name = "<name>", args = {...}}` — triggers deterministic dry-run before any child agent spawns.
