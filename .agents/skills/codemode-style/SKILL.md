---
name: codemode-style
description: >-
  Style guide for codemode scripts: parallel batched reads, composable grep{}/files{}/symbols{}/db{} piped via qid,
  whole definitions by symbol name, chained data helpers (:filter/:map/:count_by/:pick) with zero
  manual loops, try(expr) for independent fallible ops, positional line/#tag edits with check{} in
  the same call, native mv{}/cp{}/mkdir{}/rm{}/chmod{}/ln{}/touch{}/du{}/sha256{}/which{}/diff{}/tar{}/unzip{} for filesystem/util/archive ops, return {k=v} sections, and no shell for reads, file ops, archives, hashes, git, or waits.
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

Turn 1 is ONE parallel call: named files (for example `AGENTS.md`) and `<=800L` files whole via
`read{path={...}}`, `symbols{body=true}` / `grep{body=true}` for named symbols and events, and the
`*_test.*` listing. Never spend turn 1 on `files{}` or `grep{}:select{"line","text"}` alone.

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

### CM2b. Default to `symbols{}` (AST) over `grep{}`/`read{}` for structured code search

Use `symbols{}` FIRST for any structured code search on any language (AST + text fallback;
skips comment/string noise); reserve `grep{}` for string literals, comments, TODOs, logs, or non-code.
Return `symbols{...}` results **directly** (NOT `.rows`) so `body=true`, `callers`, and `refs`
render `N#tag` lines authorized for immediate `edit{}` without a follow-up `read{}`:
- `name="fn"|{"fn","Type"}` (exact match; `names` also accepted as alias), `match="a|b"` (case-insensitive substring/OR on symbol names; with regex syntax such as `^New` it is a regex with letter case, `(?i)` ignores it), `context=N` (`0..10` surrounding `N#tag` lines for multi-line calls or insertion context)
- `defs` (default): `path, line, end_line, name, kind, enclosing, signature, text, body?` (omit `name`/`match` for file outline; `body=true` emits `N#tag` bodies)
- `callers`: call sites (`path, line, enclosing, callee, test_block, snippet`, emits `N#tag` lines; pass `context=3` for multi-line calls)
- `refs`: all code identifiers — `kind="definition"|"call"|"use"` (`path, line, name, enclosing, enclosing_type, kind, text`, emits `N#tag` lines; for unused/dead symbols anti-join `defs` against `refs:where{kind={ne="definition"}}` so callbacks and function values count as used)
- `imports`: `path, line, target, alias, kind, resolved_path, module`
- `calls`: `path, line, callee, receiver, leaf, resolved_callee, test_block, enclosing, enclosing_type, text` (direct call sites; `resolved_callee` expands per-file imports and chained local aliases like `const a = m.sub; a.fn() -> m.sub.fn`; `test_block` is true in a Zig `test` block and in a Rust `#[test]` or `#[cfg(test)]` item; in other languages select tests with `glob="*_test.go"` or `glob="!*_test.go"`)
- `into="dir/or/file"` (on `calls`, `callers`, `imports`, or `refs`): narrows to rows targeting definitions under that folder or file, adding `target` (canonical target name), `via` (`"import"|"type"|"chain"|"name"|"text"`), and `target_path`/`target_kind`/`target_line` (the file, kind, and first line of the definition; `""`/`0` when unresolved, never nil) columns on `calls`, `callers`, and `refs` (plus `enclosing_type` on `callers`); unproved calls are omitted from rows and summarized in the footer (pushdown `where` and `agg` work on `target`, `via`, `target_path`, and `target_kind`, e.g. `:where{target_path={ne=""}}:agg({"target_path","target_kind"},{n="count"},"-n")`)

Wrong (regex-grepping for defs and line-hunting with `:select{"line", "text"}`, forcing a follow-up `read{}`):

```lua
local ar = grep{pattern=[=r[pub const AliasRules|binding_nodes]=r], path="server/src/syntax/import_config.zig"}:select{"line", "text"}
local g = grep{pattern=[=r[language: |pub const Grammar =]=r], path="server/src/syntax/grammars.zig"}:select{"line", "text"}:limit(6)
```

Right (whole definitions with `N#tag` in 1 call; use `grep{..., body=true}` only for literals/fields/errors):

```lua
return {
  ar = symbols{path="server/src/syntax/import_config.zig", name={"AliasRules"}, body=true},
  g = symbols{path="server/src/syntax/grammars.zig", name={"Grammar"}, body=true},
}
```

Signature refactor or fuzzy lookup in 1 call (ready for immediate `edit{}`):

```lua
return {
  defs = symbols{path="server/src", name={"render_call", "format_row"}, body=true},
  callers = symbols{kind="callers", name="render_call", path="server/src", context=3},
  fuzzy = symbols{path="server/src/codemode", match="schema|budget", body=true},
}
```
Surgical AST-scoped rename (`symbols{kind="refs"}` -> `edit{qid=...}` with `kinds={"code"}`):

```lua
local refs = symbols{kind="refs", name="old_helper", path="server/src", glob="*.zig"}
return {
  edited = edit{
    qid = refs.qid,
    find = [=r[\bold_helper\b]=r],
    with = "new_helper",
    regex = true,
    kinds = {"code"},
  },
  check = check{paths = refs:uniq("path"):map("path")},
}
```

Inspect callers before signature / error-return edits (`symbols{kind="callers"}`):

```lua
local callers = symbols{kind="callers", name={"fn_a", "fn_b"}, path="src"}
local missing_try = callers:where(function(c)
  return not c.snippet:find("try ", 1, true)
end)
return {
  sites = missing_try:select{"path", "line", "enclosing", "snippet"},
  by_file = missing_try:group_by("path"),
}
```

Whole-repo module usage exploration (prod-only, Collection-first chaining with lazy pushdown):

```lua
local imp = symbols{kind="imports", path="src"}
  :where{resolved_path={contains="src/core/"}, path={not_prefix="src/core/", not_suffix="_test.zig"}}
  :take(500)
local imp_paths = imp:uniq("path"):map("path")
return {
  aliases = imp:select{"path", "alias", "resolved_path"}:take(20),
  top_calls = #imp_paths > 0 and symbols{kind="calls", path=imp_paths}
    :where{path={not_suffix="_test.zig"}, enclosing={not_prefix="\""}}
    :agg("leaf", {calls="count", files="count_distinct(path)"}, "-calls")
    :take(30) or {},
}
```

Key Collection & `symbols{}` rules that prevent silent 0-row queries and OOMs:
- All query sources (`files{}`, `symbols{}`, `grep{}`, `db{}`) take ONLY source params and return a `Collection`; prefer canonical ORM verbs `:where{}` (with `any={{...}}`, `not_={...}`, or `:where(fn(r))`), `:select{}`, `:rename{}`, `:extend{}`, `:pluck()`, `:agg()`, `:having()`, `:order_by()`, `:offset()`, `:limit()`, `:distinct()`, `:top_per()`, `:window{}`, `:inner_join()`, `:left_join()`, `:union_all()`, `:union()`, `:count()` (legacy aliases like `:sort_by`/`:take`/`:drop`/`:uniq`/`:reject`/`:join_by` still work at runtime and are documented in `help{load="data"}`).
- Prefer `not_suffix` / `not_prefix` / `not_contains` / `not_like` in `:where{}` over negative lookaround `^(?!...)` when filtering prefixes/suffixes.
- Several values of one op go in one list: `:where{path={not_contains={"test","Test"}}}` (also `contains`, `prefix`, `suffix`). Never repeat a key in one table (`{not_contains="a", not_contains="b"}`): Lua keeps only the last value, and the static check refuses it.
- `edit{}` throws on a tag or find mismatch, so an `if not e.ok` branch after it never runs.
- For structured text/API extraction & aggregation over code/comments, use `grep{pattern=..., kinds={"code"}, glob="*.zig,!*_test.zig", multiline=true}` with named captures `(?<k>...)` and chain `:agg(...)` (automatically scans up to 50k hits).
- Prefer `:agg(group?, {col="count"|"count_if(f|!f|f=='v'|f!='v'|f [not_]prefix|suffix|contains 's'|f:starts_with('p')|not_prefix(f,'p'))"|"count_distinct(f)"|"count_distinct_if(f,expr)"|"sum(f)"|"avg(f)"|"min(f)"|"max(f)"|"first(f)"}, "-col"?)` over manual `:group_by():entries():map()` boilerplate (the order is a 3rd positional string, never `order=`; `!f` counts nil/false/`""`/0; `f == nil` is refused: write `!f`); `:order_by("-col")` or `:order_by({"path", "-line"})` sorts single or multi-key.
- Join `defs:agg("name", {defs="count", path="first(path)", line="first(line)"})` in the same call as `refs:agg(...)` to get ranking, homonym counts, and `path:line` at once (`#ref:ast`); check `agg.more` rather than forcing raw `base.more`/`base:limit()`, use `:left_join`/`:index_by` instead of nested `:where(fn)` + `:any(fn)` (`#ref:orm`), and note `count_if` supports both `f:starts_with('p')` and `prefix`/`not_prefix`/`suffix`/`not_suffix`/`contains`/`not_contains(f,'s')`.
- Chain result pipes directly: `r:next()`, `r:all(max_pages?=32)` (drains `files`/`symbols`/`db` and `grep`), `r:read(opts?)`, `r:edit(opts)` (scopes bulk/steps ONLY to matched files), `symbols{kind="refs", name="old"}:rename("new", {max_files=30})`, and `e:check()`.
- Use `r:slice(first, last)` (respects `read{}.first`, clamps bounds) and `symbols{body=true}` (`d.body` raw source) instead of `r.lines:take(end-start+1, start):join("\n")`.
- Combine multiple results cleanly with `union(a, b, ...)`; check exact list membership with `xs:contains(val)` (and trust a passing `tests{packages=...}` run without re-running `names=`).
- Collections include `r.totals = {rows, files, groups?}` across all scanned matches (no duplicate 2nd query needed).
- For indexed filter+map over lines without `for i, l in ipairs(...)` loops, return a scalar (or `nil` to skip) directly from `:flat_map`:
  `r.lines:flat_map(function(l, i) if l:contains("FAIL") then return i .. ": " .. l end end)`.
- Use functional generators instead of `for`/`while` (which are refused pre-run; never write recursion as a loop substitute): `range(a, b, step?)`, `iterate(init, fn, max?)`, `:take_while(pred)`, `:scan(init, fn)`, `:each(fn)` (return `false` to stop), `:chunk(n)`, `:zip(b)`, `:partition(p)`, `:enumerate()`, `:compact()`.
- Avoid `sh -c`: filter command output in Lua (`run{cmd={...}, expect="any"}.text:where("..."):take(N)` — `.stdout` aliases `.text`), chain multi-command background jobs with `run{cmds={{"a"}, {"b"}}, background=true}`, and probe tools/paths with `which{"a","b"}` and `files{depth=1}`.
- Exclude test files via `glob="*.zig,!*_test.zig"` on `files`/`symbols`/`grep`/`edit`; a pattern with `/` is read from `path` (`path="server/src", glob="git/*.zig"`) (and exclude multiple prefixes with list operators `:where{path={not_prefix={"ui/app/","ui/ymui/titan/"}}}`); exclude Zig inline `test "..."` blocks with `:where{enclosing={not_prefix="\""}}`.
- `defs.kind` values are `function`, `method`, `variable`, `test` (`:where{kind="fn"}` auto-expands to `function`+`method`; top-level defs have `enclosing=""`).
- Always guard `path` lists (`#ps > 0`) before `symbols{path=ps}` and never `read{}` hundreds of files into Lua memory.

### CM3. Read a definition whole, or read <=800L files whole once

Wrong (arbitrary partial slices that cut a function in half):

```lua
return read{path="server/src/agent/guide.zig", lines={745, 784}}
```

Right (whole symbols by exact name via `symbols{body=true}` in >800L files, or full read via `read{path={...}}` for <=800L files — never slice <=800L files):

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
Bind `local base = files{}|symbols{}|grep{}|db{}` and branch `base:where{...}` / `base:agg(...)` / joins freely — shared scan & source cache run each source once without truncating to 1 page. Prefer ORM query chains (`files{}` `dir`/`name`/`within="7d"`, `:where_any{...}`, immutable `:extend{...}`, `:concat(...)`, unified `:agg` with `count_if(a and b)`, `{alias=fn}`, `collect_distinct(col)`, `grep{regex=false, icase=true, extract=true}`, and `read{path=f}:enumerate()`) over manual loops.

## Shape and bound output

### CM5. Chain `:` data helpers and return structured sections (`return {k = v}`)

Method-call `:` dispatches data helpers directly on lists, strings, and tool results (with callable
fields winning and no list metatable; non-callable data fields like `q.count` or `r.first` fall back
to the helper so `q:count()` and `q:count(pred)` work; wrap table literals in parens:
`({"a","b"}):map(f)`). For multi-line/raw strings, ALWAYS use tagged `[=tag[...]=tag]` (pick a tag
absent from the body, e.g. `[=e[...]=e]`, `[=r[...]=r]`, `[=edit[...]=edit]`), and always close
with BOTH `]` brackets (`{replace=[=e[...]=e]}`, never `{replace=[=e[...]=e}`).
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

### CM6. Push QueryOpts (`where`, `select`, `order`, `limit`) into `grep{}`, `files{}`, `symbols{}`, and `db{}`

Push `where`, `select`, `order`, and `limit` directly into `grep{}`, `files{}`, `symbols{}`, and `db{}` instead of fetching unfiltered tables; all four return the unified `{rows, count, more, qid, text}` shape.
Note the split: `files{}`, `symbols{}`, and `db{}` accept full `QueryOpts` (`offset`, `schema`, `continue`, `full`, and `where` with `between`/`contains`/`like`, no `match`); `grep{}` accepts only `where`, `select`, `order`, `limit` (no `offset`/`full`, and its `where` uses `:filter` ops including `match`, no `between`).
For Ymir internal DBs (`session`, `project`, `planner`, `ymir`) or SQLite queries (`db{target=...}`),
call `help{db="session"|"project"|"planner"|"ymir"}` (or `help{load="db"}`) first to load exact
tables, `of=` scoping, the 4000B cell-cap rule, and optimized SQL recipes (auto-deduped per session).
Always call `schema=true` before querying unknown columns or tables, and guard empty results
(`if r.rows[1] then ...` or `r:first()`) before indexing `r.rows[1].col`.
In `filter()`, operators are `contains`, `prefix`/`starts_with`, `suffix`/`ends_with`, `match`, `ne`, `lt`, `le`/`lte`, `gt`, `ge`/`gte`, `["in"]`/`one_of`/`any_of`, `not_in` (no `between`); unknown operators throw instead of silently returning `{}`.
Use `:partition(pred?) -> {ok, err}` to split `try()` failures (`ok == false` into `err`) or predicate
matches in one pass, `:or_else(val|fn)` on any value (table, nil, primitive) to recover `nil`/`ok == false` lazily, and
`retry{attempts=N, fn=..., delay_ms?=0}` for flaky calls; `:` data helpers and pure string methods on nil locals/fields/calls return safe empties (with a footer note and write-taint guard; undefined globals still throw); `:pick({...})` supports both `p[1]` and
`p.items[1]` and chains with any helper. Prefer terse 1-statement-per-line Lua (short locals `r`/`g`/`s`, no comments).
- Compact FP NO->DO (never `for`/`ipairs`/`pairs`/`while` loops):
  `for/ipairs` -> `xs:where(p):map(f)` | line/diff scan -> `s:re_find_all([=r[(?m-s)^.*p.*$]=r])`
  or `:reduce(a,fn)` | count/map -> `:agg()` / `:entries()` | multi-file IO -> `read{path=ps}` /
  `grep{path=ps}` | defs regex `grep{}` -> `symbols{path=p, name={"f","T"}, body=true}` (works on external paths too).
  | Lua `:where(fn(r))` over `symbols{}`/`files{}`/`grep{}` -> `:where{any={...}, col={prefix|contains|match=...}}` (server pushdown; avoids raw row caps)
  | excluding tests -> pair `glob="!*test*,!*Test*"` (slash-less `!` excludes matching dirs too, case-sensitive) with `:where{test_block=false}`
  | cross-module refs -> `symbols{kind="refs", into=<dir>, path={src}}` + `name={not_in=...}` (not repo-wide `refs` on `.` or >4KB regexes; `partial`/`more=true` cannot prove absence); the `Syntax:` line lists the grammars of this workspace (an external `path=` gets AST only with an installed grammar; no-grammar fallback: `grep{extract=true}` + `:agg("path")` + `files{}:inner_join`)
  | window & git lines -> `:window{order="-col", row_number=true, rank=true, pct="col", running_sum="col"}` (writes `row_number`, `rank`, `pct_<col>`, `running_<col>`; `pct="col"` never overwrites `col`); `git{args={"log","-n","40","--name-only","--pretty=format:"},expect="any"}.stdout:split("\n"):reduce(function(a,p) if p~="" then a[p]=(a[p] or 0)+1 end return a end,{}):entries():rename{key="path",value="n"}:inner_join(files{...}, {on="path"})`
  | most-used types -> `local t = symbols{kind="defs", path=p, glob="!*test*,!*Test*"}:where{test_block=false, kind={one_of={"struct","enum","union","type","interface"}}}; symbols{kind="refs", into=p, glob="!*test*,!*Test*"}:where{test_block=false, kind="use", name={one_of=t:pluck("name")}}:agg("name", {uses="count", files="count_distinct(path)"}, "-uses"):limit(15)` (never `^[A-Z]` regex hacks, duplicating `path=` + `into=`, or re-scanning an already-complete target; join `t:agg("name", {path="first(path)", line="first(line)"})` if def sites are needed in the same call).
`git{}` report mode and argv mode both return `{ok, exit, text, stdout, stderr}` (run string ops on `.stdout`, e.g. `g.stdout:split("\n")`, not `g:split`); `run{}` returns `{ok, exit, state, text, tail, ms, job?}` (no `.stdout`; prefer `timeout=N` over `background=true`; `ok = true` only when `exit == 0`); `read{path=p, lines={{a,b},{c,d}}}` returns `{mode, entries={{first,last,content,lines,text}}, text, total}` (no top-level `.lines`), `read{path=p, tail=N}` (without `match=`) refreshes read state, `read{qid=g.qid}` on a 0-hit handle returns empty `items={}`, and `paths`/`qid` cannot combine with `lines=`; `wait{mail=true}` returns a table `{woke, text, why?}`.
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

### CM7. Positional `lines`/`line` + `#tag` with tagged `[=tag[...]=tag]` brackets (DEFAULT after read)

Whenever lines were already shown by `read{}` or `symbols{body=true}`, use positional `edit{}` (zero old text echoed). Put all edits for one file into a single `edits={...}` list (disjoint pre-call ranges in original numbers, any order, applied atomically — tag mismatch writes nothing; `before` on line `N` and `after` on line `M` are disjoint from a `replace` on `N..M`). Use standard Lua tagged raw brackets `[=tag[...]=tag]` (pick a tag absent from the body, e.g. `[=e[...]=e]`, `[=edit[...]=edit]`), and close with both `]` brackets. Use `line="N#tag", replace=...` for a 1-line replace, `line="N#tag", before|after=[=e[...]=e]` for insertions (`"\n"` inserts 1 empty line; a line end is added only when the text has none; `replace=""` deletes), and `lines={"a#tag","b#tag"}, replace=...` for ranges. Plain ints from `read{}` need no `seen` (read history resolves and remaps them). Formatters (`zig fmt`) and `run{}` commands that touch a file invalidate prior `read{}` snapshots (`write{content=...}` and `write{append=...}` keep read-state authorized for written/appended lines, and `check{}`/`tests{}` failure snippets authorize their rendered line windows): re-read or pass `seen=true` (positional only, plain int `lines={a,b}` without fake `#00` tags, never with `steps`) only when lines come from check/lint/diff output.

```lua
edit{
  path = p,
  edits = {
    {lines = {"10#a1", "10#a1"}, replace = [=edit[    const limit: u32 = 8;]=edit]},
    {line = "24#b2", after = [=edit[    const retry_max: u32 = 3;]=edit]},
  },
}
```
To append to an already-read file (test files too), use `{line="<last>#tag", after=[=e[...]=e]}`,
never `find`/`with`. Lua drops the first newline after `[=e[`: leave one empty line to separate blocks:

```lua
edit{path = "src/a_test.zig", edits = {{line = "120#c3", after = [=e[

test "new case" {
}]=e]}}}
```

### CM7b. Single-file anchor & bulk replace (`edit{}` with `find`/`with` or `steps`)

- **Use for unread files, quick 1-line unique edits, or bulk multi-file replacements:** `edit{path=p, find=[=a[old]=a], with=[=b[new]=b], expect=1}` or atomic multi-hunk `steps={{find=..., with=...}, ...}` (`expect=N` counts **total** replacements over all steps and files, never a file count: `1` for one unique `find`/`with`, `#steps` when each `find` is unique; a step with 0 matches fails; `path="src", glob="*.zig"` matches at any depth). Updates read-state automatically.
- **Single pattern replace-all (no `steps` needed):** replaces every occurrence of `find` with `with`
  in one file (`path=`) or many (`paths=`/`glob=`/`qid=`). Add `kinds={"code"}` to skip comments and
  strings via Tree-sitter.
- **`expect?` is optional and top-level only (never inside `steps`):** omit `expect` unless you need
  an exact-count guard from a known count (never guess a number — use `dry=true` to preview exact
  counts without writing).
- **Large files (`>8 MiB`):** a search or a bulk edit of a folder, glob or query leaves out files over 8 MiB and says so; `huge=true` takes them, or use positional `edit{path, edits={...}}`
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

### CM8. Edit + Verify in ONE turn: source, tests, `check{}` and narrow `tests{}`

Once the source and test files are read, apply the source edits, the test append (when the task needs
a test), `check{}` and the narrow `tests{}` in the SAME script. If `not c.ok`, return `{check=c}` and
fix once. Skip `check{}` on docs/copy.

Wrong: source edits in call 1, test edits + `check{}` + `tests{}` in call 2.

Right:

```lua
edit{path = p, edits = {{lines = {10, 10}, replace = [=edit[    const limit: u32 = 8;]=edit]}}}
edit{path = t, edits = {{line = "120#c3", after = [=edit[

test "limit" {
}]=edit]}}}
local c = check{paths = {p, t}}
if not c.ok then return {check = c} end
return {tests = tests{names = {"<narrow filter>"}}}
```

Decide the exact edits once, without a new explanation of the code that you read, then send the full
script. Reply in at most 4 short one-line bullets (`<=80` words unless the task asks for a report):
the fix with `path:line`, the checks run, and what was not checked.

## Failures and recovery

### CM9. Use `try(expr)` for throwing ops and `expect="any"` for `run`/`git`/`check`/`tests`

- Wrap independent throwing calls (`read`, `grep`, `files`, `symbols`, `db`, `edit`, helpers) in `try(expr)` and
  test `r.ok == false` (never `not r.ok`).
- Never wrap `run`, `git`, `check`, or `tests` in `try()` — pass `expect="any"` so `exit`, `tail`,
  `ms`, and `ok` stay intact. Check `r.exit == 0` for `run`/`git` and `r.ok` for `check`/`tests`.
- If an unguarded read fails while >= 1 sibling read succeeds, codemode returns a Line 1 TOON
  `issues[N]{line,tool,arg,error:raw}:` banner plus the healthy sibling keys (failed keys render as
  `error: <compact msg>` and propagate through joins/`one_of`/`not_in`; `:none()`/`:every()` return
  `false`). Any unguarded failed read blocks later mutating calls; wrap expected misses in `try()`.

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
- Start / run: `workflow.start{name|path|code, args?, context?}` (main, async; `context={wake=symbols{...}}` runs again in each agent) or `workflow.run{name|path|code, args?, inline?}`
- Manage runs: `workflow.wait{ids}`, `workflow.status{id?}`, `workflow.cancel{id}`, `workflow.handoff{id}`, `workflow.list{}`, `workflow.cleanup{}`, `workflow.resume{ref}`, `workflow.patch{run, code}`
- Agents inside workflows still finish with `done{}`. Author or port project `.zon` workflows with `help{load="workflow"}` or `skill{load="workflow-authoring"}`.

## Refactoring and creation recipes

### CM14. AST-bounded edits and single-call same-file batching

Use `symbols{}` to get exact `d.line`..`d.end_line` bounds, then pass one `edit{path=p, edits={...}}` with disjoint pre-call ranges (prevents tag mismatches and broken closing braces). Pick a raw-string tag absent from the body (for example `[=body[...]=body]`):

```lua
local d = symbols{path = p, name = "parse_header"}.rows[1]
edit{
  path = p,
  edits = {
    {lines = {d.line, d.end_line}, replace = [=body[fn parse_header() void { ... }]=body]},
    {line = 5, after = [=body[const MAX_HDR: usize = 64;]=body]},
  },
}
return {check = check{paths = {p}}}
```

### CM15. Large files (>48 KiB) without `io.open`

Whole-file `read{path=p}` and batch `read{path={...}}` cap at `<=800` lines per file (`<=48 KiB` single; per batch `<=44 KiB` / `1750` lines total, `84 KiB` / `2800` lines from a 180K-token window). Check `r.last < r.total`; read targeted slices in one call or read a committed file cleanly with `git{"show", "HEAD:" .. p}`:

```lua
local r = read{path = p}
local rest = (r.last < r.total) and read{path = p, lines = {{r.last + 1, r.last + 400}, {r.last + 401, r.last + 800}}} or nil
local full_committed = git{"show", "HEAD:" .. p}.stdout:split("\n")
return {total = r.total, last = r.last, rest = rest, head_lines = #full_committed}
```

### CM16. Extract/parse code blocks without char loops

Prefer `symbols{}` + `ls:take(...)` + `re.gsub` + `re.find_all` + `try(json.decode(s)):or_else(s)` over `while` char parsers or fragile whole-file multiline regexes:

```lua
local r = read{path = p}
local ls = r.last < r.total and git{"show", "HEAD:" .. p}.stdout:split("\n") or r.lines
return symbols{path = p, kind = "defs"}:map(function(d)
  local body = ls:take(d.end_line - d.line + 1, d.line):join("\n")
  local clean = re.gsub(body, [=r[(?m)^\s*//[^\n]*]=r], "")
  local vals = re.find_all(clean, [=r["(?:\\.|[^"\\])*"]=r]):map(function(s)
    return try(json.decode(s)):or_else(s)
  end)
  return {name = d.name, vals = vals}
end)
```

### CM17. Scaffold, wire import, and verify in 1 call (clone a neighbor first)

Inspect a neighbor's imports and definitions first, then create the new module, wire its import, and verify in one call:

```lua
-- Discovery call: clone neighbor pattern
return {
  imports = symbols{kind = "imports", path = "server/src/foo.zig"},
  example = read{path = "server/src/foo.zig", symbols = {"init", "run"}},
}
```

```lua
-- Creation call: scaffold + wire + check in 1 call
write{path = "server/src/bar.zig", content = [=mod[const std = @import("std");
pub fn run() void {}
]=mod]}
edit{path = "server/src/root.zig", line = 12, after = [=mod[pub const bar = @import("bar.zig");]=mod]}
return {check = check{paths = {"server/src/bar.zig", "server/src/root.zig"}}}
```

### CM18. Caller impact map and dead-code audit

Map every caller with `±3` lines of context in one call, or run `symbols{kind="refs"}` and `grep{}` in parallel to verify dead code (catching string/doc references too):

```lua
-- Caller impact map
local callers = symbols{kind = "callers", name = "target_fn", path = "server/src"}
return callers:map(function(c)
  return {
    path = c.path,
    line = c.line,
    enclosing = c.enclosing,
    ctx = read{path = c.path, lines = {math.max(1, c.line - 3), c.line + 3}}.text,
  }
end)
```

```lua
-- Dead-code audit (parallel AST refs + text grep)
return {
  refs = symbols{kind = "refs", name = "old_helper", path = "server/src"},
  text = grep{pattern = "old_helper", path = "server/src"},
}
```

### CM19. Move, copy, create, or remove files/dirs and update AST imports
- Any file or directory move/copy/mkdir/rm: use native cross-platform `mv{"a", "b"}`, `cp{"-r", "a", "b"}`, `mkdir{"-p", "a/b"}`, `rm{"-rf", "a"}` (git-style argv or `{args={...}, dir?, dry?, expect?}`, executed via Zig stdlib under Ymir's sandbox/policy; full card: `help{load="fs"}`). For tracked git renames that must stage in git index immediately, `git{"mv", old_path, new_path}` also works.

```lua
mkdir{"-p", "server/src/new_dir"}
mv{"server/src/old.zig", "server/src/new_dir/new.zig"}
local imps = symbols{kind = "imports", path = "server/src"}:where{target = {contains = "old.zig"}}
if imps.count > 0 then
  edit{qid = imps.qid, find = "old.zig", with = "new_dir/new.zig", kinds = {"string"}}
end
local touched = imps:uniq("path"):map("path")
return {moved = "server/src/new_dir/new.zig", check = check{paths = touched}}
```

### CM20. Check+inspect on fail and batch JSON/JSONL audit

Save a full round trip on compile failures by reading `±6` lines around diagnostics in the same script, and audit many JSON/JSONL files in parallel with `try()` + `:partition()`:

```lua
-- Check + inspect on fail
local c = check{paths = {p}, expect = "any"}
if c.ok == false then
  return {
    check = c,
    ctx = c.items:take(5):map(function(it)
      return {msg = it.message, code = read{path = it.path, lines = {math.max(1, it.line - 6), it.line + 6}}.text}
    end),
  }
end
return {check = c}
```

```lua
-- Batch JSON/JSONL audit
local res = files{path = "config", glob = "*.json"}:map(function(f)
  return try(read{path = f.path, json = true})
end):partition()
return {ok = res.ok:map("path"), bad = res.err:map("error")}
```

### CM21. Cross-turn state, `db{select=...}` before `:pick()`, and `try()` on string tools

- Persist computed data across turns with `store(key, val)` and `load(key)` instead of re-reading or re-parsing.
- Push `select={...}` into `db{from=..., select={...}}` (and `files{}`/`symbols{}`/`grep{}`) before using `:pick()` so fewer columns cross the bridge.
- Tools that return strings on success (`help{}`, `write{}`) return a string on ok and `{ok=false, ...}` on error; guard with `type(r) == "table" and r.ok == false` (never `r.ok == false` directly on a string, which throws):

```lua
store("audit_paths", paths)
local saved = load("audit_paths")
local open_items = db{from = "backlog", where = {state = "open"}, select = {"id", "text"}, limit = 10}
local w = try(write{path = out_path, content = "ok\n"})
local failed = (type(w) == "table" and w.ok == false)
return {saved = #saved, open_items = open_items, write_failed = failed}
```

### CM22. Everyday zero-loop idioms (argv, concat, short-circuit, homonym-safe rename, file filter)

- **Build `argv` from a list (`table.unpack`):** `table.unpack(paths)` avoids manual `for` loops when passing a list of paths to `run{cmd=...}`. In Lua 5.4, `table.unpack` expands all elements **only** in the last table slot.
- **Concat & dedupe lists:** `list_a:concat(list_b)` (or `:concat(list_b):uniq()`) joins lists in order without `for`.
- **2-line `run{}` -> `git{"commit"}` short-circuit:** `run{}` defaults to `expect="ok"`, so a failed check/test run stops the script before `git{"commit", ...}` with no `if r.ok` branch needed. When `check{}` or `tests{}` appear in Core tools (configured or auto-detected zero-config from project markers + `PATH`), prefer them over `run{}` for diagnostics and parsed test failures.
- **Zero-loop side effects, folding, and key-value maps:** use `:each(fn)` instead of abusing `:map` for side effects, `:reduce(init, fn)` (or `:reduce(fn, init)`) for stateful accumulation/pairing, `:index_by(k, val_k_or_fn?)` for key-value maps, `:agg(spec)` (1-row list) or `:agg("col"|{"c1","c2"}, spec, "-col")` for aggregate+sort in one step, and `re.match(s, pat)` (returns multiple strings `str|c1,c2|nil`, NOT a table; `re.find_all` with 1 unnamed group returns `cap1` strings directly; `re.gsub` uses `%0-%9`, table, or fn).
- **Lazy pushdown & shared scan on `files{}`/`symbols{}`:** `files{}` and `symbols{}` return lazy collections that are statically row-schema checked before any I/O. Chain `:filter`/`:reject`/`:sort_by`/`:take`/`:drop`/`:pick`/`:map`/`:agg`/`:top`/`:count`/`:sum`/`:first`/`:any`/`:none`/`:min_by`/`:max_by` freely — the runtime pushes them down natively and merges multiple queries in `return {...}` into one shared disk/AST scan (with strict pre-mutation snapshotting before `edit{}`/`write{}`/`run{}`/`git{}`).
- **Relational hash joins & FP combinators:** combine multi-source queries in O(N+M) without loops using `:join_by(rhs, lk, rk?)` (inner), `:left_join(rhs, lk, rk?)` (enrich), `:semi_join(rhs, lk?, rk?)` (exists / set intersection), `:anti_join(rhs, lk?, rk?)` (dead code / missing tests / set difference), plus `:reject`, `:any`, `:every`, `:none`, `:min_by`, `:max_by`, `:last`, `:drop`, `:reverse`, `:compact`, `:chunk`, `:zip`, and `:pipe(fn, ...)`. `:filter()` and `:reject()` share full operator parity with `where=` (`icontains`, `between`, `null`, list-OR on string ops).
- **1-call edit + check + gated tests:** once discovery is done, batch all source + test edits, run `local c = check{paths={...}}`, and if `c.ok` immediately run `tests{packages={...}}` in the same script; stop as soon as tests pass.
- **String slicing & literal checks:** `s:take(n)` splits a string into a line list; use `s:sub(1, n)` to slice characters before chaining `:replace(...)` or `:trim()`, and use `s:starts_with(p)`, `s:ends_with(p)`, or `s:contains(p)` for literal checks (and `group={"col1","col2"}` or `group="col1,col2"` for multi-column grouping).
- **Homonym-safe multi-file rename:** query `symbols{kind="defs", ...}` first to exclude unrelated homonyms in other modules, then preview with `edit{paths=..., regex=true, kinds={"code"}, dry=true}`.
- **File-only size queries:** include `kind="file"` in `files{where=...}` so directories (which lack `lines`/`bytes`) are excluded cleanly.

```lua
-- Build argv from list (last slot only) & concat/dedupe lists without for loops
local all = ({list_a, list_b}):flat_map():uniq()
local fmt = run{cmd = {"zig", "fmt", table.unpack(all)}}

-- Filter files only (excludes dirs lacking lines/bytes)
local big = files{
  path = "server/src",
  glob = "*.zig",
  where = {kind = "file", lines = {gt = 300}},
  select = {"path", "lines"},
  order = "-lines",
  limit = 10,
}

-- Homonym-safe multi-file rename preview
local defs = symbols{kind = "defs", name = "kind_of", path = "server/src"}
local target_paths = defs:filter({path = {contains = "codemode"}}):uniq("path"):map("path")
local plan = edit{
  paths = target_paths,
  find = [=rx[\bkind_of\b]=rx],
  with = "builtin_kind_of",
  regex = true,
  kinds = {"code"},
  dry = true,
}
return {fmt = fmt, big = big, plan = plan}
```

```lua
-- 2-line run{} -> git{"commit"} short-circuit (default expect="ok" stops on non-zero exit)
local r = run{cmd = {"zig", "build", "test_server_unit", "-Dfixtures=false", "-Dfilter=codemode description"}, timeout = 300}
return {tests = r, commit = git{"commit", "-am", "Fix X"}}
```

### CM23. Functional algorithms & zero-loop parsing (`re.find_all`, `:reduce`, `:zip`, `:entries`, `:anti_join`)

Never write `while pos <= #s` character scanners, `for i = 1, #xs - 1` window loops, or `for k, v in pairs(tbl)` dict loops. Express parsing, state machines, interval merging, and graph building functionally:

Wrong (40-line nested `while` + `sub` char scanner with escape `if/elseif` chain):

```lua
local pos = 1
while pos <= #rhs do
  local s = rhs:find('"', pos, true)
  local id_s, id_e, id_m = re.find(rhs, [[\b([A-Z][A-Z0-9_]{2,})\b]], pos)
  -- ... manual char-by-char escape loop with buf[#buf + 1] ...
end
```

Right (single-pass named-alternation `re.find_all` + `:map` + `re.gsub` lookup; chain `:reduce` to fold):

```lua
local esc = { n = "\n", t = "\t", r = "\r", ['"'] = '"', ['\\'] = '\\' }
local parts = re.find_all(rhs, [=r["(?<str>(?:\\.|[^"\\])*)"|\b(?<ref>[A-Z][A-Z0-9_]{2,})\b]=r])
  :map(function(m)
    if m.str then
      return { kind = "str", val = (re.gsub(m.str, [=r[\\(.)]=r], function(c) return esc[c] or c end)) }
    end
    return { kind = "ref", val = m.ref }
  end)
```

Core functional algorithms (all O(N) / O(N log N), zero manual loops; `acc[#acc+1]=x` inside `:reduce` is fine; `re.find_all` always returns `{}` never `nil`, with unmatched named groups `nil`; `re.gsub` `tbl`/`fn` receives `cap1..` or full match if 0 groups, and `nil` keeps match):

```lua
-- 1. Stateful line parser / accumulator (:reduce — mutate & return acc for O(N))
local st = lines:reduce({ cur = nil, defs = {} }, function(s, line)
  local name = re.match(line, [=r[const\s+([A-Z0-9_]+)\s*=]=r])
  if name then s.cur = name; s.defs[name] = {} end
  if s.cur then s.defs[s.cur][#s.defs[s.cur] + 1] = line end
  return s
end)

-- 2. Merge overlapping intervals / collapse consecutive runs
local merged = ranges:sort_by("a"):reduce({}, function(acc, r)
  local last = acc[#acc]
  if last and r.a <= last.b then last.b = math.max(last.b, r.b) else acc[#acc + 1] = { a = r.a, b = r.b } end
  return acc
end)

-- 3. Pairwise deltas / sliding window & chunked batching
local gaps = nums:zip(nums:drop(1)):map(function(p) return p[2] - p[1] end)
local batches = paths:chunk(10):map(function(b) return read{path = b} end)

-- 4. Dict filter/sort (no pairs), set algebra (no nested loops), and pipeline composition
local top_kv = tbl:entries():where{value = {gt = 0}}:sort_by("-value"):take(10)
local leaves = read{path = "package.json", json = true}.data:entries{leaves = true}  -- key = "scripts.build", "files[1]"
-- Chain inline in return {...} (never local RHS) so anti_join pushes down full scope:
return { unused = symbols{kind = "defs", path = p}:where{enclosing = "", kind = {ne = "test"}}
  :anti_join(symbols{kind = "refs", path = "src"}:where{kind = {ne = "definition"}}, "name") }
local result = rows:where{ok = true}:pipe(normalize):pipe(summarize, 5)
```

## Drizzle/Kysely-Style Fluent Collection ORM

Every queryable source (`files{}`, `symbols{}`, `grep{}`, `db{}`, `read{}`, lists) returns a lazy,
immutable `Collection` that maps SQL/Drizzle/Kysely clauses directly to fluent `:` methods with
server-side pushdown and shared-scan caching:

- **Uniform columns:** `dir` exists on `files`, `defs`, `calls`, `callers`, `refs`, `imports`,
  and `grep`, and `test_block` on each of them but `files`; `calls.is_external`, `calls.resolved_path`, `imports.is_external`,
  `imports.resolved_dir` eliminate hardcoded prefix blacklists.
- **Subquery predicates (`IN` / `NOT IN`):** `:where{leaf = {one_of = defs:pluck("name")}}` and
  `:where{name = {not_in = live:pluck("leaf")}}` compile automatically to server-side
  `semi_join`/`anti_join` pushdown.
- **Named join options:** `:left_join(rhs, {on = {leaf = "name"}, prefix = "def_", select = {"path", "line"}})`
  (and `:inner_join`) drops duplicate right join keys by default when `lk ~= rk`.
- **Canonical SQL verbs & windowing:** `:where` (table with `any`/`not_` or `fn(r)`), `:having`, `:order_by`, `:limit`, `:offset`, `:distinct`, `:pluck`,
  `:rename{old="new"}`, `:select{"a", alias="col", calc=fn}`, `:union_all`, `:union`,
  `:top_per(group, "-col", n)`, `:window{partition?, order?, limit?, row_number?, rank?, pct?, running_sum?}`.
- **Dirsql `--on-file` & regex extraction:** `files{...}:sections(pat?)`, `files{...}:parse_files({json=true}|{jsonl=true}|fn)`,
  `xs:extract(col, pat, {keep?}?)`, chainable 1-value `s:re_gsub(pat, repl)`, `s:re_find_all(pat)`, and `re.unescape(s)`.
- **Compact tabular output:** bounded `collect_distinct(path, 3)` renders inline `[a;b;c]` inside
  1-line CSV rows instead of exploding into multi-line YAML.
- **1-Turn Anti-Bloat Discipline:** pick ONE grain, return 1–2 keys (`<=20–25` rows via `:limit`),
  filter relationally instead of writing 5+ item blacklists, and check `tools/`/`build.zig` in
  parallel before static-scraping computed runtime metrics.

## Images (`img{}`)

Use `img{}` (full guide: `help{load="img"}`; never `read{}` or external shell tools like `python`, `sips`, or `convert`) to inspect, crop, visually compare, or sample colors from PNG/JPEG/GIF/WebP files:

```lua
-- View with positional labels (attaches multimodal blocks in order)
local v = img{paths = {"ref.png", "actual.png"}, labels = {"REF", "ACTUAL"}}

-- 1:1 zoom crops (integer pixels or normalized 0..1 coordinates)
local c = img{path = "shot.png", crops = {{label = "SIDEBAR", x = 0, y = 0, w = 320, h = 900}}}

-- Visual + numeric diff (mode = "both" | "side_by_side" | "diff" | "metrics"; supports ROI crop / ref_crop / actual_crop + changed_regions)
local d = img{compare = {ref = "ref.png", actual = "actual.png"}, crop = {x = 0, y = 0, w = 1400, h = 40}, mode = "both", threshold = 8, tile = false}

-- Zero-vision-token exact eyedropper, WCAG 2.1 contrast & palette (attach defaults to false; coords in original image space; {x=N,y=N} or {x,y} tuples)
local p = img{path = "shot.png", sample = {{x = 100, y = 700}, {10, 18}}, contrast = {fg = {120, 42}, bg = {120, 18}, label = "title"}, palette = 8}

-- Compose crop + palette/sample/contrast in one call (palette inherits crop rect when x/y/w/h omitted; tile=false|N caps auto-tiling)
local cp = img{path = "shot.png", crop = {x = 0, y = 0, w = 296, h = 900, label = "SIDEBAR"}, palette = 6, tile = false}
return {v = v, c = c, d = d, p = p, cp = cp}
```

Limits: max 6 attached images and 12 MiB total base64 payload per codemode call (`max_side` defaults to `1568`, cap `2048`; `tile` defaults to `true` and counts toward the 6-image call limit, including `compare` — pass `tile=false` or `1..6` when batching multiple `img{}` calls). Single-image calls expose top-level `width`/`height`, and every `images[i]` entry includes `orig_width`/`orig_height` (the source image dimensions even when downscaled). `compare` composes with `crop` (or `compare.{crop,ref_crop,actual_crop}`) and returns ROI-relative `ref_size`/`actual_size`/`changed_bbox`/`changed_regions`, and is mutually exclusive with `path`/`paths`/`crops`/`sample`/`contrast`/`palette`. `contrast` composites semi-transparent `fg` alpha over `bg` before computing WCAG 2.1 ratios. On text-only models, `img{}` never fails: it sets `attached = 0`, includes a notice in `text`, and returns all numeric metrics normally.
