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
sees the whole project. A worker sees little; the main session sees the most. The handoff of a
run and the result of a review are rows in the project db, not files in a run folder: read
them with `query{from="reports"}` and `query{from="runs"}` (`full=true` gives the whole text).

## 1. Inventory what exists

Do this first. A friction that a lesson, a rule or a skill already covers is not new.

```lua
text(query{from="lessons", group="topic"}.text)      -- lessons per topic
text(lessons{about="flaky", limit=5})                       -- a topic word; "no lesson about"
text(query{from="lessons", where={fix={like="%gate%"}}, select={"id","title"}}.text)
```

Also read `AGENTS.md` and the skill catalog before you propose a rule or a skill.

## 2. Measure the friction

Count first, then read a few rows. `like` ignores case.

```lua
text(query{from="reports", group="status"}.text)       -- pass / issues / blocked
text(query{from="runs", where={state={["in"]={"failed","died"}}}, group="model"}.text)
for _, w in ipairs{"flaky", "leak", "NOT CHECKED"} do
  local r = query{from="reports", where={status="issues", summary={like="%"..w.."%"}},
    count=true}
  text(w .. ": " .. r.rows[1].count)
end
text(query{from="reports", where={status="issues", summary={like="%flaky%"}},
  select={"run", "status", "summary"}, limit=5}.text)
-- Cross-session codemode errors: list sessions with query{from="sessions"}, then read
-- transcript{id=s.id, role="toolResult", tool="codemode"} (filter on item.is_error) or
-- query{db=s.id, sql="SELECT ... FROM agent_message WHERE json_extract(data,'$.isError')=1"}.
```

The handoffs and review results behind a count, one row per run (`full=true` keeps the whole
cell; without it a long cell is cut). `query{from="handoffs"}` gives what a run filed with
`done{}`: run, status, summary, body, issues, not_checked, created (`where` takes `run` or
`status`; newest first):

```lua
text(query{from="reports", where={summary={like="%flaky%"}}, select={"run", "status"}}.text)
text(query{from="handoffs", where={run="yw_..."}, full=true}.text)  -- one handoff, whole
text(query{from="handoffs", where={status="issues"}, limit=20}.text) -- the newest with issues
text(query{from="runs", where={id="yw_..."}, full=true}.text)       -- its name and state
```

Reading a result:

- `runs.error` with a quota or usage text is a provider limit, not code friction.
- A count is a lead. Read the rows behind it before you call it a pattern.
- `query{}` cannot read the `checks` entity here (it raised `no such table: run_test`) and
  `of=` works only for messages and session settings. Use `query{db="project", sql=...}`
  instead.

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
