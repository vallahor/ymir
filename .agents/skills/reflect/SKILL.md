---
name: reflect
description: >-
  Find repeated friction in ymir's own runs, reports and lessons, and propose the smallest
  fix. Use when the user asks what keeps going wrong, or before you write a new lesson, skill
  or rule.
---

# Reflect on our own runs

Goal: find a failure that repeats, with evidence, and propose one small change. "No repeated
friction found" is a good result: create nothing then. Propose first; change nothing until the
user or the owner agrees.

Reach: `query{}` sees your own session tree only (runs, reports, mail, plans), and `lessons{}`
sees the whole project. A worker sees little; the main session sees the most. Files in run
folders (`handoff.md`, `review.md`) are not in `query{}`: search them with `bash` and `grep`.
The run folders are in the main checkout (`<repo>/.ymir/local/runs/`), not in a worktree.

## 1. Inventory what exists

Do this first. A friction that a lesson, a rule or a skill already covers is not new.

```lua
text(tools.query{from="lessons", group="topic"}.text)      -- lessons per topic
text(lessons{about="flaky", limit=5})                       -- a topic word; "no lesson about"
text(tools.query{from="lessons", where={fix={like="%gate%"}}, select={"id","title"}}.text)
```

Also read `AGENTS.md` and the skill catalog before you propose a rule or a skill.

## 2. Measure the friction

Count first, then read a few rows. `like` ignores case.

```lua
text(tools.query{from="reports", group="status"}.text)       -- pass / issues / blocked
text(tools.query{from="runs", where={state={["in"]={"failed","died"}}}, group="model"}.text)
for _, w in ipairs{"flaky", "leak", "NOT CHECKED"} do
  local r = tools.query({from="reports", where={status="issues", summary={like="%"..w.."%"}},
    count=true}, {structured=true})
  text(w .. ": " .. tostring(r.rows[1].count))
end
text(tools.query{from="reports", where={status="issues", summary={like="%flaky%"}},
  select={"run", "summary"}, limit=5}.text)
```

Files of the run folders, one line per run (set `R` to the main checkout's folder):

```lua
local R = "/path/to/repo/.ymir/local/runs"
text(tools.bash{command="cd "..R.." && grep -l -i -E 'flaky' */handoff*.md */review*.md | "
  .."sed 's#/.*##' | sort -u | wc -l"})
```

Reading a result:

- `runs.error` with a quota or usage text is a provider limit, not code friction.
- A count is a lead. Read the rows behind it before you call it a pattern.
- `query{}` cannot read the `checks` entity here (it raised `no such table: run_test`) and
  `of=` works only for messages and session settings. Use `db{}` or the files instead.

## 3. Score each candidate

Keep a candidate only when it has all of these:

- Seen in at least 3 runs, with a run id for each.
- Costly: lost turns, a red gate, a blocked review or a wrong result that reached main.
- Stable: the same cause each time, not a one-off.
- Not covered: step 1 found no lesson, rule or skill line for it.

## 4. Choose the smallest form

In this order, and stop at the first that fits:

1. Nothing (the cost is low, or one run explains it).
2. A type or an API change that makes the fault impossible to write.
3. A check: a lint, a test or a build step (a Zig program in `tools/` that `build.zig` runs).
4. A lesson (`lesson{}`), when the user decided something or a cause needs a record.
5. A line in an existing skill or `AGENTS.md`, only for what a type or a check cannot hold.
6. A new skill, only when 3 or more distinct lines belong together.

A change to the model-visible head, a tool text or the provider payload needs the user's
approval and a same-task bench (decisions "The provider payload of Zig is the same as the
reference's" and "The prompt head uses the reference text ..."). Propose skill, brief or
script text first.

## 5. Report

One short list: each candidate, its run ids and counts, its cost, the form you propose, and
what you did not check. Do not edit files in this skill's run.
