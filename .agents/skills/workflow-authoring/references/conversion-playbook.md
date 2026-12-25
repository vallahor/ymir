# Workflow Conversion Playbook (Worked Examples)

Four copy-and-adapt conversions verified against Ymir's native `.zon` compiler and workflow Lua VM.
All Lua callbacks use standard Lua 5.4 `string.*` (never codemode `:split`/`:trim`/`:contains` on
strings) and never call Lua's string-conversion global.

---

## Conversion A: Markdown Orchestrator Skill -> `.zon` + `_cb.lua` + slim `SKILL.md`

### Source pattern
> "1. Investigate target area. 2. Run 2 reviewers in parallel (architecture, safety). 3. If either
> fails, run fixer in worktree, run host check (skipped counts as pass), loop back up to
> `max_rounds` (1..5, default 3). 4. Ask human approval. Support `accept` (string or list) and
> per-stage/branch `models` overrides."

### 1. `.ymir/workflows/audit_fix_cb.lua`

```lua
local function format_accept(accept)
  if type(accept) == "string" and accept ~= "" then return accept end
  if type(accept) == "table" and #accept > 0 then return table.concat(accept, "; ") end
  return nil
end

return {
  validate_inputs = function(ctx, args)
    local rounds = tonumber(args.max_rounds or "3")
    if not rounds or rounds < 1 or rounds > 5 or rounds ~= math.floor(rounds) then
      return { ok = false, output = "max_rounds must be an integer 1..5" }
    end
    ctx.max_rounds = rounds
    ctx.round = 0
    local acc = format_accept(args.accept)
    local suffix = acc and (" accept=" .. acc) or ""
    return { ok = true, output = "validated max_rounds=" .. rounds .. suffix }
  end,

  route_review = function(ctx, result, ok)
    if ok then return "human_gate" end
    ctx.round = (ctx.round or 0) + 1
    if ctx.round > (ctx.max_rounds or 3) then return "block" end
    return "fix"
  end,
}
```

### 2. `.ymir/workflows/audit_fix.zon`

Note: `.max_revisions = 8` gives headroom for `max_rounds = 5` plus check-fail retries so the
per-stage revision guard never blocks a valid rework loop early.

```zig
.{
    .name = "audit_fix",
    .description = "Investigate, parallel architecture/safety review, bounded fix/check loop, and human gate",
    .when = "Audit an area with parallel reviewers, bounded fix rework, and human approval",
    .tags = .{ "audit", "review", "fix" },
    .callbacks = "audit_fix_cb.lua",
    .inputs = .{
        .{ .name = "task", .description = "Target module or diff to audit", .required = true },
        .{ .name = "max_rounds", .description = "Max fix/re-review rounds (1..5)", .default = "3" },
        .{ .name = "accept", .description = "Optional acceptance criteria (string or list)" },
    },
    .max_revisions = 8,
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
            .task = "Map target scope, files, and invariants and call done{}:\n{task}",
            .on_ok = "review_panel",
            .on_fail = "block",
        },
        .{
            .id = "review_panel",
            .kind = .parallel,
            .policy = .all_ok,
            .branches = .{
                .{
                    .id = "architecture",
                    .role = .review,
                    .worktree = false,
                    .task = "Architecture review only; call done{}:\n{task}\n\nScope:\n{stage.investigate}",
                },
                .{
                    .id = "safety",
                    .role = .review,
                    .worktree = false,
                    .task = "Safety review only; call done{}:\n{task}\n\nScope:\n{stage.investigate}",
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
            .task = "Fix every blocker and call done{}:\n{feedback}",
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

3. **Slimmed `SKILL.md`:** keep only the architecture/safety review rubric; call
   `workflow.start{name="audit_fix", args={task="..."}}` (with optional `models={architecture="..."}`).

---

## Conversion B: Natural-Language Prompt -> `.zon` + `init` `.script`

### Source prompt
> "For every module in a comma-separated list, run a scoped `lane` refactor, skip empty entries,
> and finish with a single summary report."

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
                \\if type(args.modules) == "string" then
                \\  for part in string.gmatch(args.modules, "[^,]+") do
                \\    local s = string.match(part, "^%s*(.-)%s*$")
                \\    if s ~= "" then items[#items + 1] = s end
                \\  end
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

## Conversion C: YAML CI Matrix + Conditional Deploy -> `.zon` + `_cb.lua`

### Source YAML
> Inputs `targets` (default `"api,web,worker"`), `skip_deploy` (`"true"|"false"`, default `"true"`),
> `task`. Validate inputs in 0-LLM `init`, loop `.eval` over targets (max 8), run host `.check`
> (skipped passes), skip deploy if `skip_deploy == "true"`, else `.gate` -> `.integrate`.

### 1. `.ymir/workflows/ci_matrix_cb.lua`

```lua
return {
  init = function(ctx, args)
    local targets = {}
    if type(args.targets) == "string" then
      for part in string.gmatch(args.targets, "[^,]+") do
        local s = string.match(part, "^%s*(.-)%s*$")
        if s ~= "" then targets[#targets + 1] = s end
      end
    end
    if #targets == 0 then
      return { ok = false, output = "targets must list at least one build target" }
    end
    local sd = args.skip_deploy
    if sd ~= "true" and sd ~= "false" and type(sd) ~= "boolean" then
      return { ok = false, output = "skip_deploy must be 'true' or 'false'" }
    end
    ctx.targets = targets
    ctx.skip_deploy = (sd == true or sd == "true")
    return {
      ok = true,
      output = "targets=" .. #targets .. " skip_deploy=" .. (ctx.skip_deploy and "true" or "false"),
    }
  end,

  -- On .check stages, `ok` is already true when result.status == "skipped".
  after_check = function(ctx, result, ok)
    if not ok then return "block" end
    return ctx.skip_deploy and "done" or "approve_deploy"
  end,
}
```

### 2. `.ymir/workflows/ci_matrix.zon`

```zig
.{
    .name = "ci_matrix",
    .description = "Matrix eval across targets, host check (skipped passes), and conditional deploy",
    .when = "Ported CI matrix pipeline with optional gated deploy",
    .tags = .{ "ci", "matrix", "deploy" },
    .callbacks = "ci_matrix_cb.lua",
    .inputs = .{
        .{ .name = "task", .description = "Release or CI scope", .required = true },
        .{ .name = "targets", .description = "Comma-separated build targets", .default = "api,web,worker" },
        .{ .name = "skip_deploy", .description = "true skips deploy gate and integrate stage", .default = "true" },
    },
    .max_revisions = 1,
    .entry = "init",
    .stages = .{
        .{
            .id = "init",
            .kind = .script,
            .script = "return cb.init(ctx, args)",
            .on_ok = "build_matrix",
            .on_fail = "block",
        },
        .{
            .id = "build_matrix",
            .kind = .loop,
            .foreach = "ctx.targets",
            .max_iterations = 8,
            .role = .eval,
            .worktree = false,
            .task = "Build and test target `{item}` for `{task}`. Call done{}.",
            .on_ok = "host_check",
            .on_fail = "block",
        },
        .{
            .id = "host_check",
            .kind = .check,
            .next = "cb.after_check(ctx, result, ok)",
            .on_ok = "approve_deploy",
            .on_fail = "block",
        },
        .{
            .id = "approve_deploy",
            .kind = .gate,
            .question = "Approve deploy for `{task}`?\n\n{stage.build_matrix}",
            .options = .{ "approve", "abort" },
            .approve = "approve",
            .on_ok = "deploy",
            .on_fail = "block",
        },
        .{
            .id = "deploy",
            .kind = .agent,
            .role = .integrate,
            .task = "Deploy `{task}` and call done{}.",
            .on_ok = "done",
            .on_fail = "block",
        },
    },
}
```

---

## Conversion D: JSON Input Filter + 0-LLM Early Exit to `"done"` -> `.zon` + `_cb.lua`

### Source prompt
> "Parse `args.issues_json` (`[{title, priority}]`) safely, keep only `priority == 'high'`. Invalid
> JSON blocks. Zero high-priority items finish cleanly as `done` with `'no high-priority issues'`
> without spawning any agent. Otherwise run nested `lane` on each (max 8) and summarize."

### 1. `.ymir/workflows/high_issues_cb.lua`

```lua
return {
  filter_issues = function(ctx, args)
    if type(args.issues_json) ~= "string" or args.issues_json == "" then
      return { ok = false, output = "issues_json must be a non-empty JSON array string" }
    end
    local ok_dec, decoded = pcall(json.decode, args.issues_json)
    if not ok_dec or type(decoded) ~= "table" then
      return { ok = false, output = "invalid issues_json: expected JSON array" }
    end
    local high = {}
    for i = 1, #decoded do
      local item = decoded[i]
      if type(item) == "table" and item.priority == "high" and type(item.title) == "string" then
        high[#high + 1] = item.title
      end
    end
    ctx.high_issues = high
    if #high == 0 then
      return { ok = true, output = "no high-priority issues" }
    end
    return { ok = true, output = "queued " .. #high .. " high-priority issue(s)" }
  end,

  route_filter = function(ctx, result, ok)
    if not ok then return "block" end
    if #(ctx.high_issues or {}) == 0 then return "done" end
    return "run_lanes"
  end,
}
```

### 2. `.ymir/workflows/high_issues.zon`

```zig
.{
    .name = "high_issues",
    .description = "Filter high-priority JSON issues (0-LLM early exit if empty), run nested lane, summarize",
    .when = "Batch-process high-priority issues from a JSON array with zero wasted tokens when empty",
    .tags = .{ "issues", "json", "lane" },
    .callbacks = "high_issues_cb.lua",
    .inputs = .{
        .{ .name = "task", .description = "Shared context for issue lanes", .required = true },
        .{ .name = "issues_json", .description = "JSON array of {title, priority} objects", .required = true },
    },
    .max_revisions = 1,
    .entry = "filter",
    .stages = .{
        .{
            .id = "filter",
            .kind = .script,
            .script = "return cb.filter_issues(ctx, args)",
            .next = "cb.route_filter(ctx, result, ok)",
            .on_ok = "run_lanes",
            .on_fail = "block",
        },
        .{
            .id = "run_lanes",
            .kind = .loop,
            .foreach = "ctx.high_issues",
            .max_iterations = 8,
            .workflow = "lane",
            .args = "{ task = ctx.task .. '\\nIssue: ' .. ctx.item }",
            .on_ok = "summarize",
            .on_fail = "block",
        },
        .{
            .id = "summarize",
            .kind = .agent,
            .role = .summarize,
            .worktree = false,
            .task = "Summarize completed high-priority issue lanes and call done{}:\n{stage.run_lanes}",
            .on_ok = "done",
            .on_fail = "block",
        },
    },
}
```
