---
name: workflow-authoring
description: Author, validate, discover, and convert agent-orchestrator skills (.md), natural-language prompts, YAML/JSON pipelines, or external workflows into declarative Ymir .zon workflows + deterministic Lua callbacks/scripts.
---

# `.zon` Workflow Authoring & Conversion Skill

Ymir parses `.zon` workflows natively (`std.zon.parse.fromSlice`, `ignore_unknown_fields = false`)
and compiles them to deterministic, journal-replayed Lua 5.4 inside `ymir-server` (no Zig compiler
needed on target hosts).

**Core rule:** Skills (`.md`) hold domain knowledge; Workflows (`.zon` + `.lua`) execute control
flow and agent orchestration. Full reference: `docs/workflows.md`. Worked examples (Markdown skill,
prompt, YAML CI matrix, JSON filter + early exit): `references/conversion-playbook.md`.

## 1. Discover first (`workflow.catalog{}`)

```lua
return { catalog = workflow.catalog{}, lane = workflow.catalog{match = "lane"} }
```
Precedence: `<workspace>/.ymir/workflows/` > `~/.ymir/workflows/` > 15 bundled defaults (`adversarial`,
`debate`, `design`, `docs`, `fanout`, `investigate`, `issue_factory`, `judge`, `lane`, `pipeline`,
`race`, `review`, `review_panel`, `solo`, `tdd`). Run via `workflow.start{name=..., args={...},
models={<stage_or_branch_id>="..."}, context={...}}`.

## 2. Normative `.zon` schema (closed-world)

```zig
.{
    .name = "my_wf",             // optional [A-Za-z0-9_-]
    .description = "...",        // shown in workflow.catalog{}
    .when = "...",               // routing trigger hint
    .tags = .{ "review" },       // max 16
    .callbacks = "my_wf_cb.lua", // optional sibling .lua returning `cb` table (no / or ..)
    .target = "local",           // optional ("local" or targets.zon name)
    .@"inline" = false,          // optional bool
    .max_revisions = 2,          // 0..10 PER-STAGE revisits (raise >= max rework rounds!)
    .entry = "init",             // optional (default: stages[0].id)
    .agent_defaults = .{         // optional; inherited by .agent, .parallel branches, .loop .role
        .model = null, .effort = null, .worktree = null, .specialization = null,
        .instructions = null, .commands = .{}, .skills = .{}, // NO .prompt_mode here!
    },
    .inputs = .{                 // max 16; NEVER declare "model", "effort", or "models"
        .{ .name = "task", .description = "...", .required = true, .default = null, .example = null },
    },
    .stages = .{ /* 1..32 StageSpec; NEVER use "done" or "block" as stage .id */ },
}
```

### 7 `StageKind`s & exact `result` shapes

| Kind | Required fields | Key optional fields | `result` in `.validate`/`.next` & `{stage.<id>}` |
|---|---|---|---|
| `.agent` | `id`, `role`, `task` (**+ `of` REQUIRED when `role = .eval`**) | `of` (seed `ctx.runs.<id> = args.existing` for `verify_only`), `model`, `effort`, `worktree`, `target`, `specialization`, `instructions`, `prompt_mode` (`.append`/`.replace`), `commands`, `skills`, `timeout_ms` | `result`=run table; `{stage.<id>}`=summary. Roles: `.code`/`.fix`/`.review`/`.investigate`/`.design`/`.docs`/`.integrate`/`.eval`/`.summarize`. Rework resumes `.code`/`.fix`/`.design`/`.docs` branch; `.review`/`.eval` start fresh. |
| `.workflow` | `id`, `workflow` | `args` (Lua expr returning table), `target` | `result`=child run table; `{stage.<id>}`=child output. Depth cap 8. |
| `.check` | `id` | `of` (stage ID to check; default `_last_run`) | `result`=`{ok, status, summary, exit?}`. **`ok` param is ALREADY `true` when `status=="skipped"`** (even though `result.ok==false`); omit `.validate` to let skipped pass. |
| `.gate` | `id`, `question` | `options` (max 8), `approve` (default `options[0]` or `approve`/`yes`/`ok`) | `result`=chosen answer; `{stage.<id>}`=answer text. |
| `.parallel` | `id`, `branches` (max 16) | `policy` (`.all_ok` default = wait all; `.any_ok` = race, returns on 1st winner!), `cancel_losers`, `timeout_ms`, `target` | `result`=`{[branch_id]=run}`; sets `{stage.<parallel_id>}` AND `{stage.<branch_id>}`. Branch: `id` + (`role`+`task` OR `workflow`+`args`). Keep branch IDs globally unique for `models={}`. |
| `.script` | `id`, `script` | `before`, `validate`, `next`, `on_ok`, `on_fail` | Return `bool`, `{ok=bool, output="..."}`, or value (`nil`->ok). `output` sets `{stage.<id>}`/`{prev}` AND final workflow `output` when routing to `"done"`. |
| `.loop` | `id` + (`foreach` OR `while_expr`/`until_expr`) + body (`workflow` OR `role`+`task` OR `script`) | `max_iterations` (default 10, max 64), `args`, `model`, `effort`, `worktree`, `skills`, `instructions`, `target` | 1-based `ctx.index`/`ctx.iteration`; empty `foreach`->`ok=true`; list > `max_iterations` truncates cleanly; `{stage.<id>}`=joined outputs. `.validate` runs per iteration; `.next` runs once at end with `result`=list. |

All stages accept optional `.before`, `.validate`, `.next`, `.on_ok` (default `"done"`), `.on_fail` (default `"block"`).
Templates in `.task`/`.question`: `{task}`, `{prev}`, `{feedback}`, `{item}` (tables auto-JSON-encoded), `{index}`, `{stage.<id>}`, `{input.<name>}`.

## 3. Execution order & deterministic Lua rules

- **Transition precedence:** per-stage revision check -> `.before(ctx, args, cb)` (string return persists into `{task}` for later stages, not re-templated) -> stage body -> `.validate(ctx, result, ok, cb)` (`ok = (val == true)`) -> `.next(ctx, result, ok, cb)` (non-empty string wins; `nil`/`""` falls back to `on_ok`/`on_fail`).
- **Expression vs. block:** every inline Lua snippet is parsed as an expression first (auto-wrapped in `return (...)`), else as a statement block (must `return`).
- **`ctx` fields:** `task`, `prev`, `feedback`, `last_run`, `runs`, `outputs`, `stage`, `revisions`, `item`, `index`, `iteration` (plus custom keys persisted across stages).
- **Workflow VM globals:** `args`, `ctx`, `cb`, `json`, `re`, `type`, `tonumber`, `pcall`, `xpcall`, `pairs`, `ipairs`, `table.*`, `math.*` (seeded `math.random`), `string.*` (`gmatch`, `match`, `find`, `gsub`, `sub`), table methods (`:where`, `:map`, `:order_by`, `:limit`, `:entries`, `:or_else`).
- **Critical traps:**
  - **No codemode string methods in workflow VM:** `:split`/`:trim`/`:contains` are NOT on strings — use `string.gmatch(s, "[^,]+")`, `string.match(s, "^%s*(.-)%s*$")`, `string.find(s, pat, 1, true)`.
  - **`args.accept` auto-coercion:** declared `accept` strings become `{ args.accept }` before `.before` runs; guard with `type(args.accept)`.
  - **Boolean/number formatting:** use `"" .. n`, `(b and "true" or "false")`, or `json.encode(t)` (never call Lua's string-conversion global).
  - **ZON syntax:** put `,` on its own line after multiline `\\` strings; escape Lua newlines in `"..."` strings as `"\\n"`.

## 4. Four-step conversion algorithm (Skills / Prompts / YAML / JSON -> `.zon` + `.lua`)

1. **Split:** extract phases, fan-out, loops, retries, checks, gates, and input validation into `.ymir/workflows/<name>.zon` + `<name>_cb.lua`; keep domain rubrics in a slim `SKILL.md` via `.skills = .{ "..." }`.
2. **Map:**
   - **Orchestrator `.md` skill:** phases->`.agent`/`.workflow`; multi-model fan-out->`.parallel`; retry loop->`.next` + `.max_revisions >= rounds` (or `.loop`); parsing/guards->`init` `.script` + `_cb.lua`.
   - **Prompt:** reuse a bundled workflow if it fits; else declare `.inputs` + `init` `.script` + stages ending with `done{}`.
   - **YAML/JSON (GHA/GitLab/LangGraph/CrewAI/Warp/Ralph):** `jobs`/`needs`->`on_ok`; `matrix`->`.loop` `foreach`; `if:`->`.next`/`.validate`; state dict->`ctx`; subgraphs->`.workflow`; human interrupt->`.gate`; remote runner->`.target` (`targets.zon`).
3. **Determinize:** put input validation, JSON decoding (`pcall(json.decode, ...)`), filtering, and routing in 0-LLM `.script` / `_cb.lua` (if 0 items match, route directly to `"done"` with `{ ok = true, output = "..." }`).
4. **Pre-flight check & validate:**
   - No reserved `model`/`effort`/`models` in `.inputs`; no `"done"`/`"block"` as stage `.id`; `.max_revisions >=` max loop rounds; every `.agent` calls `done{}`; no `:split`/`:trim`/`:contains` on strings in workflow Lua.
   - Run `zig fmt --check .ymir/workflows/<name>.zon`, `workflow.catalog{match="<name>"}`, and a 0-LLM invalid-input dry-run via `workflow.run{name="<name>", args={...}, inline=true}`.
