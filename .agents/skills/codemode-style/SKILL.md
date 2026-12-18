---
name: codemode-style
description: >-
  Style guide for codemode scripts: parallel batched reads, composable grep{}/files{}/symbols{}/db{} piped via qid,
  whole definitions by symbol name, chained data helpers (:filter/:map/:count_by/:pick) with zero
  manual loops, try(expr) for independent fallible ops, positional line/#tag edits with check{} in
  the same call, return {k=v} sections, and no shell for reads, git, or waits.
---

# Codemode style

The codemode tool description gives every closed-world signature and return shape (`->{...}`). This
guide says which script shape to write. Query cold topics inline with `help{load="..."}`,
`help("topic")`, `signature(name)`, and `contract(name)`.

Priority order (Lesson 409, Lesson 426): **CORRECTNESS > SPEED > TOKENS**.
Goal: fewer calls, each with a richer, bounded answer. A call is a full model round trip; an op
inside Lua costs milliseconds.

## Read and discover

### CM1. Put every read and grep you can name in one script

Consecutive `read{}`, `grep{}`, `files{}`, and `symbols{}` calls (including inside `return {...}` and `try(...)`) run in
parallel automatically. Do reads/searches first; `db{}`, effects, and helper callbacks end the parallel
batch.

Wrong (3 calls):

```lua
-- call 1
return {a = read{path="server/src/agent/guide.zig", symbols={"pick", "GUIDE_HINT_MAX"}}}
-- call 2
return {b = read{path="server/src/codemode/description.zig", symbol="build"}}
-- call 3
return {g = grep{pattern="GUIDE_HINT_MAX", path="server/src/agent", glob="*.zig"}}
```

Right (1 call; all three run in parallel):

```lua
return {
  a = read{path="server/src/agent/guide.zig", symbols={"pick", "GUIDE_HINT_MAX"}},
  b = read{path="server/src/codemode/description.zig", symbol="build"},
  g = grep{pattern="GUIDE_HINT_MAX", path="server/src/agent", glob="*.zig"},
}
```

### CM2. Pipe `grep{}`, `files{}`, and `symbols{}` directly into `read{qid=...}` or `edit{qid=...}`

Wrong (call 1 prints hits; call 2 reads the files):

```lua
return {hits = grep{pattern="GUIDE_HINT_MAX", path="server/src/agent"}}
```

Right (discover and read matching files in one script via `qid`):

```lua
local g = grep{pattern="GUIDE_HINT_MAX", path="server/src/agent"}
return {hits = g, files = read{qid=g.qid}}
```

For bulk literal/regex replace-all across discovered files (use direct `find`/`with` for a single
pattern; `expect?` is optional — never guess a count):

```lua
local g = grep{pattern="OLD_SYM", path="server/src"}
return edit{qid=g.qid, find="OLD_SYM", with="NEW_SYM"}
```

### CM2b. Prefer `symbols{}` (AST) over `grep{}`/`read{}` for defs, callers, refs, and imports

`symbols{}` parses ASTs and skips comment/string noise. Columns by `kind`:
- `defs` (default): `path, line, end_line, name, kind, enclosing, signature, text`
- `refs`: `path, line, name, enclosing, kind, text`
- `callers`: `path, line, enclosing, callee, snippet`
- `imports`: `path, line, target, kind, resolved_path`
- `calls`: `path, line, callee, enclosing, text`

Jump straight to a definition's exact lines and inspect real callers in 1 call:

```lua
local s = symbols{path="server/src", name="render_call"}
local d = s.rows[1]
return {
  def = d,
  code = d and read{path=d.path, lines={d.line, d.end_line}},
  callers = symbols{kind="callers", name="render_call", path="server/src"}
    :pick({"path", "line", "enclosing", "snippet"}),
}
```

Surgical AST-scoped rename (`symbols{kind="refs"}` -> `edit{qid=...}` with `kinds={"code"}`):

```lua
local refs = symbols{kind="refs", name="old_helper", path="server/src", glob="*.zig"}
return {
  edited = edit{
    qid = refs.qid,
    find = [=[\bold_helper\b]=],
    with = "new_helper",
    regex = true,
    kinds = {"code"},
  },
  check = check{paths = refs:uniq("path"):map("path")},
}
```

Module-boundary import audit (`kind="imports"`):

```lua
return {
  violations = symbols{kind="imports", path="ui/ymui", where={target={contains="sdl"}}},
  top_imports = symbols{kind="imports", path="server/src/codemode"}:count_by("target", 15),
}
```

### CM3. Read a definition whole, or read <=800L files whole once

Wrong (arbitrary partial slices that cut a function in half):

```lua
return read{path="server/src/agent/guide.zig", lines={745, 784}}
```

Right (whole symbols by exact name after `outline=true`/`grep{}`, or full read for <=800L files):

```lua
return {
  defs = read{path="server/src/agent/guide.zig", symbols={"hint_edits", "pick"}},
  small = read{path="server/src/codemode/discovery.zig"},
}
```

### CM4. Select follow-up reads in Lua with data helpers (never manual `for`/`ipairs` loops)

Wrong (manual `for` loop and `out[#out+1]` boilerplate):

```lua
local q = symbols{kind="refs", path="server/src/agent", name="GUIDE_HINT_MAX"}
local seen, names = {}, {}
for _, row in ipairs(q.rows) do
  if row.enclosing and not seen[row.enclosing] then
    seen[row.enclosing] = true
    names[#names + 1] = row.enclosing
  end
end
return read{path="server/src/agent/guide.zig", symbols=names}
```

Right (method-chained data helpers; auto-unwraps `q.rows`, skips nils):

```lua
local names = symbols{kind="refs", path="server/src/agent", name="GUIDE_HINT_MAX"}
  :map("enclosing")
  :uniq()
return read{path="server/src/agent/guide.zig", symbols=names}
```

## Shape and bound output

### CM5. Chain `:` data helpers and return structured sections (`return {k = v}`)

Method-call `:` dispatches data helpers directly on lists, strings, and tool results (with callable
fields winning and no list metatable; non-callable data fields like `q.count` or `r.first` fall back
to the helper so `q:count()` and `q:count(pred)` work; wrap table literals in parens:
`({"a","b"}):map(f)`). For multi-line/raw strings, always close `[=tag[` with BOTH `]` brackets
(`{replace=[=e[...]=e]}`, never `{replace=[=e[...]=e}`).
Prefer `return {k = v}` over `text(...)` and manual string conversion (`..` joins strings, numbers, and booleans directly — Lesson 414).

Wrong (dumps 139 raw grep rows or builds text manually with loops):

```lua
return grep{pattern="DIRECT_", path="server/src"}
```

Right (filter, sort, bound, project via `:pick` last; or aggregate with `:count_by`):

```lua
return {
  top = grep{pattern="DIRECT_", path="server/src"}
    :filter({path={contains="codemode"}})
    :sort_by("line", "desc")
    :take(10)
    :pick({"path", "line", "text"}),
  by_file = grep{pattern="DIRECT_", path="server/src"}:count_by("path", 10),
}
```

### CM6. Push shared QueryOpts (`where`, `select`, `order`, `limit`) into `grep{}`, `files{}`, `symbols{}`, and `db{}`

Push `where`, `select`, `order`, and `limit` directly into `grep{}`, `files{}`, `symbols{}`, and `db{}` instead of fetching unfiltered tables; all four return the unified `{rows, count, more, qid, text}` shape.
For Ymir internal DBs (`session`, `project`, `planner`, `ymir`) or SQLite queries (`db{target=...}`),
call `help{db="session"|"project"|"planner"|"ymir"}` (or `help{load="db"}`) first to load exact
tables, `of=` scoping, the 4000B cell-cap rule, and optimized SQL recipes (auto-deduped per session).
Always call `schema=true` before querying unknown columns or tables, and guard empty results
(`if r.rows[1] then ...` or `r:first()`) before indexing `r.rows[1].col`.
In `filter()`, operators align with `where` (`contains`, `prefix`/`starts_with`,
`suffix`/`ends_with`, `match`, `ne`, `lt`, `le`/`lte`, `gt`, `ge`/`gte`, `["in"]`/`one_of`/`any_of`,
`not_in`); unknown operators throw instead of silently returning `{}`.
Use `:partition(pred?) -> {ok, err}` to split `try()` failures (`ok == false` into `err`) or predicate
matches in one pass, `:or_else(val|fn)` to recover `nil`/`ok == false` lazily, and
`retry{attempts=N, fn=..., delay_ms?=0}` for flaky calls; `:pick({...})` supports both `p[1]` and
`p.items[1]` and chains with any helper.
`git{}` report mode and argv mode both return `{ok, exit, text, stdout, stderr}`; `run{}` sets
`ok = true` only when `exit == 0` (`state="running"` has `ok=false`); `wait{mail=true}` returns
a table `{woke, text, why?}`.
```lua
return {
  big = files{
    path = "server/src",
    where = {lines = {gt = 500}},
    select = {"path", "lines"},
    order = "-lines",
    limit = 10,
  },
}
```

## Edit and verify

### CM7. Edit by positional `lines`/`line` + `#tag` with raw `[=edit[...]=edit]` brackets

Put all edits for one file into a single `edits={...}` list (disjoint pre-call ranges). Use
`line=N, before|after=[=edit[...]=edit]` for pure insertions, and `lines={a,b}, replace=...` for
replacements. Pass `seen=true` only when lines came from `check{}`/compiler/diff output.

```lua
edit{
  path = p,
  edits = {
    {lines = {"10#a1", "10#a1"}, replace = [=edit[    const limit: u32 = 8;]=edit]},
    {line = "24#b2", after = [=edit[    const retry_max: u32 = 3;]=edit]},
  },
}
```
### CM7b. Bulk replace-all (`edit{}` with `find`/`with` or `steps`)

- **Single pattern replace-all (no `steps` needed):** replaces every occurrence of `find` with `with`
  in one file (`path=`) or many (`paths=`/`glob=`/`qid=`). Add `kinds={"code"}` to skip comments and
  strings via Tree-sitter.
- **`expect?` is optional and top-level only (never inside `steps`):** omit `expect` unless you need
  an exact-count guard from a known count (never guess a number — use `dry=true` to preview exact
  counts without writing).
- **Large files (`>1 MiB`):** bulk edit skips files over 1 MiB; use positional `edit{path, edits={...}}`
  (at most 64 edits per call).

```lua
-- Replace every match in one file (no steps wrapper, no guessed expect):
edit{path="server/src/a.zig", find="old_name", with="new_name", kinds={"code"}}

-- Preview multi-step counts first with dry=true, then apply:
local plan = edit{
  path = "server/src/a.zig",
  steps = {
    {find = "old_a", with = "new_a"},
    {find = "old_b", with = "new_b"},
  },
  dry = true,
}
```

### CM8. Run `check{}` in the editing call; run narrow tests once after the final edit

Wrong: edit in call 1, run full tests in call 2, hit a syntax error.

Right (edit + `check{}` in one call; skip `check{}` on docs/copy):

```lua
edit{path = p, edits = {{lines = {10, 10}, replace = [=edit[    const limit: u32 = 8;]=edit]}}}
return {check = check{paths = {p}}}
```

After the final edit, run narrow tests once (return the tool result so `.text` is emitted):

```lua
return {tests = tests{names = {"<narrow filter>"}}}
```

## Failures and recovery

### CM9. Use `try(expr)` for throwing ops and `expect="any"` for `run`/`git`/`check`/`tests`

- Wrap independent throwing calls (`read`, `grep`, `files`, `symbols`, `db`, `edit`, helpers) in `try(expr)` and
  test `r.ok == false` (never `not r.ok`).
- Never wrap `run`, `git`, `check`, or `tests` in `try()` — pass `expect="any"` so `exit`, `tail`,
  `ms`, and `ok` stay intact. Check `r.exit == 0` for `run`/`git` and `r.ok` for `check`/`tests`.

```lua
local a = run{cmd = {"zig", "fmt", "--check", p}, expect = "any"}
local b = check{paths = {p}, expect = "any"}
if a.exit == 0 and b.ok then
  git{"add", p}
end
return {fmt = a, check = b, optional = try(read{path = "optional.txt"})}
```

### CM10. Use `resume{run="rN", ...}` after a partial failure

When a script throws partway, completed writes stand. Send `resume{run="rN", ...}` as the sole
statement (never wrapped in `text(...)`) to replace only the failed statement while keeping locals.

## Native tools and discovery

### CM11. Never shell out for reads, searches, git, HTTP, or sleeps

`run{}` is strictly for builds, tests, and project scripts. Use `read{}`, `grep{}`, `files{}`, `symbols{}`, `db{}`,
`git{args}` (argv, no shell), `http{}`, `stat{}`, `procs{}`, `disk_free{}`, `wait{mail=true}`,
and `wait_for{job=J}` instead of `sh -c`, `rg`, `find`, `cat`, `git`, `curl`, `sqlite3`, or `sleep`.

### CM12. Discover closed-world contracts before guessing

Never guess column names, tool args, or enum variants. Check `db{..., schema=true}` / `files{schema=true}`,
`help{db="session"|"project"|"planner"|"ymir"}`, `help{load="..."}`, `signature("name")`, or
`contract("name")` in the same call as initial reads (repeat topic loads auto-dedup per session).
### CM13. Delegate and manage runs via unified `workflow.*`

Top-level `subagent.*` is not exposed in model codemode; all delegation and run management live under `workflow.*`:
- Discover available 3-tier `.zon`/`.lua` workflows: `workflow.catalog{match?, tag?, tier?}`
- Start / run: `workflow.start{name|path|code, args?}` (main, async) or `workflow.run{name|path|code, args?, inline?}`
- Manage runs: `workflow.wait{ids}`, `workflow.status{id?}`, `workflow.cancel{id}`, `workflow.handoff{id}`, `workflow.list{}`, `workflow.cleanup{}`, `workflow.resume{ref}`, `workflow.patch{run, code}`
- Agents inside workflows still finish with `done{}`. Author or port project `.zon` workflows with `help{load="workflow"}` or `skill{load="workflow-authoring"}`.
