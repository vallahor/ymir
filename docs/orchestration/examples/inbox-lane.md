# net inbox-lane

## Purpose

Criterion 1: the inbox note shows a send to `job`, names the refusal for an omitted place,
and links the script test. Return the check for the worker's commit. Do not merge or close.

## Places

| place | capacity | note |
|---|---|---|
| brief | 1 | approved task and script test line |
| candidate | 1 | pinned command, criterion and worker identity |
| verified | 1 | the command found all three literals |
| blocked | 1 | missing prerequisite or unsuccessful command |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| work | brief | candidate, blocked | worker | collect the worker end |
| verify | candidate | verified, blocked | bash | inspect the immutable document |

## Code

```lua work.run
return {task = tok.brief.task .. '\nFinish with done{}: use status="pass" ' ..
  'only if criterion 1 passes; otherwise report issues or blocked. A prose answer is not a report.'}
```

```lua work.done
local line = tok.brief.line
if res.outcome ~= "ok" or res.status ~= "pass" or res.dirty or res.run == "" or
    #res.tip ~= 40 or not res.tip:match("^%x+$") then
  return {blocked = {{n = 1, run = res.run, tip = res.tip, dirty = res.dirty,
    outcome = res.outcome, status = res.status, reason = "no clean passing tip"}}}
end
if type(line) ~= "string" or #line > 8 or not line:match("^[1-9]%d*$") then
  return {blocked = {{n = 1, run = res.run, tip = res.tip, reason = "invalid script test line"}}}
end
local at = "' " .. res.tip .. " -- docs/workers.md"
local grep = "git grep -F -q -e '"
local cmd = grep .. [[msg{to="net_nr_2", place="job", text="by script"}]] .. at .. " && " ..
  grep .. [[msg to a net needs place=: msg{to="net_nr_2", place="P", text="..."}]] .. at ..
  " && " .. grep .. "[script test](../server/src/workers/tools_test.zig#L" .. line .. ")" .. at
return {candidate = {{n = 1, run = res.run, tip = res.tip, cmd = cmd}}}
```

```lua verify.run
return {cmd = tok.candidate.cmd, timeout = 30}
```

```lua verify.done
local c = tok.candidate
local place = res.outcome == "ok" and res.exit == 0 and "verified" or "blocked"
return {[place] = {{n = c.n, tip = c.tip, cmd = c.cmd, exit = res.exit, run = c.run}}}
```

## Notes

Start with `tokens = {brief = {{task = T, line = "523"}}}`. Main pins the expected link line
with the task. For a negative control, change only `line` to `"999999"`. The verifier reads Git
objects in the owner's repository, not files in a sibling worktree. An unavailable object cannot
pass. A worker refusal has no command or exit: the verifier did not run. Main reads the evidence
on the final place, reviews the wording, merges the exact tip and closes criterion 1 manually.
