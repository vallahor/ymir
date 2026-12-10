---
name: codemode-style
description: >-
  Style guide for codemode scripts: all the reads you can name in one call, composable
  query{}/grep{} piped into read{}/edit{}, whole definitions by name, follow-up reads selected
  in Lua, bounded output, exact old/new edits with a check in the same call, tests once, read
  outcomes, no shell for a read, git, or a wait. Load it for a task with more than a few tool
  calls, and when a report shows single-read calls or shell reads.
---

# Codemode style

The codemode tool description says what each call does. This guide says which call to write.
It does not repeat signatures: `help("topic")`, `signature(name)`, and `contract(name)` answer
in the call.

Goal: fewer calls, each with a richer answer. A call is a round trip of the model: it waits
for the first token and reads the whole context again. An operation inside a script costs
milliseconds.

How to read the rules:

- Terms: a *call* is one use of the codemode tool (one model response). A *script* is the Lua
  of one call. An *op* is one tool or helper that a script runs.
- Ids: each rule has one (CM3). Cite the id in a report, a review or a brief.
- Levels are in the verb. "Never" and "no": a break is a fault. A plain imperative: follow it,
  or name the rule and the reason in the report. "Prefer": a default.
- Each rule has the same parts in the same order: the rule, a **Wrong** and a **Right** script
  on the same case, the **Exception** (a closed list), **Why** (the measured cost), and
  **Count** (the column of `references/measure.md` that shows a break).
- Each Right script ran in this repository on 2026-12-05, except where the rule says "not run".
  Each quoted message is the text that this harness printed.

The form (imperative title, a marked pair of examples, a closed list of exceptions, the reason
last, a named check) follows the Google Rust style guide,
<https://google.github.io/styleguide/rustguide.html>. The text and the scripts are ours.

Evidence, by name:

- *Baseline*: 34 finished runs of claude-opus-5-5 from the 2 days before 2026-12-05,
  2169 codemode calls (`references/measure.md`).
- *Bench*: three runs of one task in this harness against a 12-call reference run (run
  yw_3cdc3293d765f56f): 14 to 18 calls a run, 1.6 to 3.3 s to the first token of each call,
  585,000 to 873,000 cached tokens read again per run.

## Read

<a id="cm1"></a>

### CM1. Put every read that you can name in one script

Wrong (3 calls):

```lua
-- call 1
text(read{path="server/src/agent/guide.zig", symbols={"pick", "GUIDE_HINT_MAX"}})
-- call 2
text(read{path="server/src/codemode/description.zig", symbol="build"})
-- call 3
text(grep{pattern="GUIDE_HINT_MAX", path="server/src/agent", glob="*.zig"})
```

Right (1 call; the three reads start together):

```lua
text(read{path="server/src/agent/guide.zig", symbols={"pick", "GUIDE_HINT_MAX"}})
text(read{path="server/src/codemode/description.zig", symbol="build"})
text(grep{pattern="GUIDE_HINT_MAX", path="server/src/agent", glob="*.zig"})
```

Exception: a read whose target you can choose only after you reason about an earlier result.
A target that code can choose is [CM4](#cm4).

Why: the two extra calls cost 3 to 7 s and two more reads of the context (Bench). Baseline: 189
read-only calls came directly after a read-only call.

Count: read-after-read calls; ops per call.

<a id="cm2"></a>

### CM2. Pipe `query{}` / `grep{}` directly into `read{}` for unknown locations

Wrong (call 1 gives lines; call 2 must read the code around them):

```lua
text(grep{pattern="GUIDE_HINT_MAX", path="server/src/agent"})
```

Right (discover and read the matching code in one script via `qid`):

```lua
local g = grep{pattern="GUIDE_HINT_MAX", path="server/src/agent"}
text(read{paths=g.qid})
```

Or use `query{}` for AST/symbol pipelines:

```lua
local s = query{from="symbols", path="server/src/agent", where={name="pick"}}
local c = query{from=s.qid, to="callers", callee="pick"}
text(c.text)
```

Exception: a known path, symbol or line goes to `read{}` ([CM3](#cm3)). A count or file list
goes to `grep{path="...", glob="..."}` (omit `pattern` to list/find files). Evidence already
supplied as a `qid` comes first via `query{recall=qid}` or `read{paths=qid}`.

Why: piping `qid` into `read{paths=g.qid}` or `query{from=s.qid, ...}` eliminates follow-up
round trips and keeps output structured and bounded.

Count: read-after-read calls; grep ops.

<a id="cm3"></a>

### CM3. Read a definition whole, by name

Wrong (a range that ends inside the function, then a second call for the rest):

```lua
text(read{path="server/src/agent/guide.zig", offset=745, limit=40})
```

Right:

```lua
text(read{path="server/src/agent/guide.zig", symbols={"hint_edits", "pick"}})
```

Exception: a file type with no grammar (the prompt lists the covered types): read one range that
holds the whole unit. A file that you will edit in several places: read it whole, once
(`read{path=p, whole=true}`).

Why: Bench: 3 to 4 calls of each run were a second range of a file already read ("split
read"). The opposite fault is in the same runs: a 23 KB file read whole for an edit of two call
lines and one helper.

Count: single-read calls.

<a id="cm4"></a>

### CM4. Select the follow-up reads in Lua

Wrong: print the grep hits, read them yourself, then send a second call for the functions.

Right (one call: query the symbols or grep hits, then read the definitions that hold them):

```lua
local q = query{from="refs", path="server/src/agent", where={text={contains="GUIDE_HINT_MAX"}}}
local seen, names = {}, {}
for _, row in ipairs(q.rows) do
  if row.enclosing and not seen[row.enclosing] then
    seen[row.enclosing] = true
    names[#names + 1] = row.enclosing
  end
end
text(read{path="server/src/agent/guide.zig", symbols=names})
```

Why: "read the functions that hold the hits" is a choice that code can make. The same holds for
"read the first failure" ([CM8](#cm8)) and "read the lines around each match".

Count: read-after-read calls.

## Output

<a id="cm5"></a>

### CM5. Process a structured result in Lua; print the answer, not the data

Wrong (2916 bytes come back to answer "which files call it most"):

```lua
text(grep{pattern="run{", path="server/src/agent", glob="*.zig"})
```

Right (3 lines come back, with the flag that says if the list is complete):

```lua
local r = grep{pattern="run{", path="server/src/agent", glob="*.zig"}
local count, files = {}, {}
for _, row in ipairs(r.rows) do
  if not count[row.path] then count[row.path] = 0; files[#files + 1] = row.path end
  count[row.path] = count[row.path] + 1
end
table.sort(files, function(a, b) return count[a] > count[b] end)
for i = 1, math.min(3, #files) do text(count[files[i]] .. " " .. files[i]) end
text("hits " .. #r.rows .. ", truncated " .. tostring(r.truncated))
```

Exception: source that you will edit or cite is not data to reduce: print it whole ([CM3](#cm3)).

Why: Bench: a grep with 139 hits returned 9582 bytes, and 9 rows were used. Every byte of a
result is read again in each later call.

Count: out bytes p50; calls over 16 KB.

<a id="cm6"></a>

### CM6. Bound what a call prints

Wrong: `text(run{cmd="zig build test 2>&1"})` (a whole log), or a loop that prints each hit.

Right (a count without the content; a loop with a limit; the cut said):

```lua
local n = read({path="server/src/agent/guide.zig", limit=1}, {structured=true}).total
text("guide.zig: " .. n .. " lines")
local g = grep{pattern="GUIDE_HINT_MAX", path="server/src/agent"}
for i = 1, math.min(5, #g.rows) do text(g.rows[i].path .. ":" .. g.rows[i].line) end
if #g.rows > 5 then text("(" .. #g.rows - 5 .. " more)") end
```

Keep failures, exit codes, completeness flags and log paths in the output. Never hide a failure
to save bytes. A read stops at 51,200 bytes and says "read on with offset="; ask for the symbol
or the range, do not print the file in parts.

Why: Baseline: 77 calls returned more than 16 KB.

Count: calls over 16 KB.

## Edit and verify

<a id="cm7"></a>

### CM7. Edit with the exact text; put all edits of a file in one `edits` list

Wrong (`= 1` is in two lines; nothing is written, and the call is spent):

```lua
edit{path=p, old="= 1", new="= 2"}
-- edit 1: old is found more than once in <path>. Expand old with exact surrounding
-- context until it is unique.
```

Right (whole lines, copied from a read of this session; the list is checked before a write):

```lua
edit{path=p, edits={
  {old="limit = 1", new="limit = 8"},
  {old="retry = 1", new="retry = 3"},
}}
```

Exception: the same change in many files goes to multi-file `edit{glob|paths|qid, find, with,
steps?, expect=N}`, where N comes from the scope, not from a first dry run.

Why: a refused edit writes nothing and costs a call. Copy `old` from the newest read or from
the "[current text]" block after a fold, never from memory. No baseline number separates this
fault from the other errors.

Count: error %.

<a id="cm8"></a>

### CM8. Check in the call that edits; run the tests once, after the last edit

Wrong: call 1 edits, call 2 runs the tests for 30 s and finds a compile error.

Right (edit, then the type check, and stop on a problem):

```lua
edit{path=p, edits={{old="limit = 1", new="limit = 8"}}}
local ok, report = check{paths={p}}
text(report)
if not ok then return end
```

Right, after the last edit (not run here: the brief of this skill did not allow a build; the
form is from `help("tests")` and the guide text of this harness):

```lua
local r = tests{names={"<the new test>"}}
text(r.text)
if not r.ok then return end
```

`r.text` has the counts and each failure with its code, so no second call reads the failure.

When `check` answers "no check for: <path>", the project has no checker for that file type: run
the project's type check as a step, `steps{{"check", "zig build check"}}`, in the same script.

Why: Bench: the check answered in under 1 s; the tests took 15 to 31 s. Baseline: 194 of 196
calls with an edit had no `check` or `tests` op (a build through shell in the same call is not
in that number; the column "edit calls with nothing after the edit" counts it).

Count: edit calls with nothing after the edit; tests before check.

## Failures

<a id="cm9"></a>

### CM9. Read the outcome of each call that can fail

Wrong (the pipe hides the exit of the build; the script goes on with a failed build):

```lua
text(run{cmd="zig build check 2>&1 | tail -5"})
```

Right (the exit is a field; the script reads it and decides):

```lua
local r = run({cmd="zig build check"}, {structured=true})
if r.exit ~= 0 then text("exit " .. r.exit .. ": " .. r.tail) return end
```

- A structured failure that the script does not read (`r.ok`, `r.exit`) stops the run before
  the next call with effects: "run failed (expected ok)".
- An expected failure: `edit({...}, {expect="fail"})` gives the error as the value.
- `pcall` is only for a read that may miss: `local ok, err = pcall(read, {path=p})`. The miss
  names close paths ("Close names there: guide.zig"). Never wrap a write in `pcall`.
- `steps{{"fmt", "..."}, {"test", "..."}}` stops at the first failure and names the step.

Count: error %.

<a id="cm10"></a>

### CM10. After a failed or paused script, send only what did not run

The failure report lists the statements that ran ("edits in place: ... a retry must not redo
them") and those that did not ("not_run"). The effects that ran stand. Wrong: send the whole
script again (a second write, a second commit). Right: a script with only the failed statement,
fixed, and the statements after it. When the report offers `resume{run="r1", code=[[...]]}`,
use it: it runs your code in place of the failed statement, then the statements after it with
the kept locals. For a paused wait script, send
`continue{run="r1"}` to resume with locals intact instead of rewriting the wait loop.

Why: Bench: one refused helper at the start of a script cost 2 calls, 28.8 s and 3703 output
tokens over three runs, because the edits after it were sent again whole (4418 and 3248 bytes
of code).

Count: error %.

## Shell, Git, Forge, and Waits

<a id="cm11"></a>

### CM11. Use no shell for a read, a search, git, GitHub, or a wait

Wrong:

```lua
text(run{cmd="grep -rn GUIDE_HINT_MAX server/src/agent | head -20"})
```

Right (the definition and each use with the function that holds it):

```lua
text(query{from="refs", path="server/src/agent", where={name="GUIDE_HINT_MAX"}})
```

Use native typed globals for Git and GitHub instead of `git`/`gh` in `run{}`:

```lua
text(git{staged=true, hunks=true})
text(pr.list{state="open"})
text(issue.get{number=42})
```

Wait for a producer by its job, not with `sleep`:

```lua
local j = run({cmd="sleep 2; echo BUILD DONE", background=true}, {structured=true}).job
local w = wait_for{job=j, match="DONE", seconds=30}
text(w.text)
```

Exception: builds, project scripts, and external programs with no codemode global.

Why: a shell read has no structure, no enclosing definition, no bound, and no hint when the
path is wrong. Baseline: 752 shell ops; 348 of them ended in under 1 s in a call with no edit.

Count: short bash ops.

<a id="cm12"></a>

### CM12. Ask for the contract with `help()`; do not guess a field

Wrong: `query{from="mail", order="-created"}`, then a second call with another guess.

Right (in the same call as the first reads, before the first use of a helper):

```lua
text(help("wait_for"))
```

A wrong field stops the script before any effect and names the valid fields ("query: unknown
field created in mail; fields: id, at, sender, ..."). Read that list; do not try a third name.

Lua faults seen in this harness: `text(...)` returns nil, so write `text(f(x).text)`. There is
no `+=`, and Lua has no `continue` statement (use `continue{run="rN"}` only to resume a paused
wait script).

Count: error %.
