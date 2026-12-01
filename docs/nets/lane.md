# net lane

## Purpose

Run one development lane in its own worktree, enforce a clean non-main branch and the lane checks
(`zig build check`, filtered tests, `zig fmt --check`, and `zig build reference_tests`), allow at
most one resume on `issues`, wait on a timer for quota reset, inspect stalls before escalating,
and report the outcome.

## Limits

| limit | value |
|---|---|
| token_bytes | 16384 |

## Places

| place | capacity | note |
|---|---|---|
| todo | 1 | lane brief, check parameters and retry counters |
| resume_budget | 1 | guarded counter token capping resumes on issues to one |
| worked | 1 | typed worker result awaiting routing |
| quota_wait | 1 | quota stop waiting for reset timer |
| stalled | 1 | stalled worker awaiting wait.log and slot pid inspection |
| inspected | 1 | stall inspection output awaiting escalation |
| check_ready | 1 | clean non-main worktree ready for zig build check |
| test_ready | 1 | check passed; ready for filtered tests |
| fmt_ready | 1 | filtered tests passed; ready for zig fmt --check |
| ref_ready | 1 | format passed; ready for zig build reference_tests |
| verified | 1 | all lane checks passed; ready to report |
| to_block | 1 | failure awaiting blocked report |
| passed | - | lane passed all checks and reported |
| blocked | - | lane stopped or failed a guard |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| work | todo | worked | worker | run the lane worker |
| accept_work | worked | check_ready, to_block | lua | verify clean non-main worktree |
| resume_work | worked, resume_budget | worked, resume_budget | worker | single resume on issues |
| cap_issues | worked, resume_budget | to_block, resume_budget | lua | cap issues after one resume |
| queue_quota | worked | quota_wait, to_block | lua | route quota stop to timer wait |
| wait_quota | quota_wait | todo | timer | wait for quota reset then retry the lane |
| queue_stall | worked | stalled | lua | route worker stall to diagnostic inspection |
| inspect_stall | stalled | stalled, inspected | bash | inspect wait.log and slot pids |
| escalate_stall | inspected | todo, to_block | ask_user | escalate stall for retry or stop |
| fail_work | worked | to_block | lua | route other non-pass worker results to blocked |
| run_check | check_ready | check_ready, test_ready, to_block | bash | run zig build check |
| run_test | test_ready | test_ready, fmt_ready, to_block | bash | run filtered tests |
| run_fmt | fmt_ready | fmt_ready, ref_ready, to_block | bash | run zig fmt --check |
| run_ref_tests | ref_ready | ref_ready, verified, to_block | bash | run reference_tests |
| report_pass | verified | passed | msg | send pass report to parent |
| report_blocked | to_block | blocked | msg | send blocked report to parent |

## Code

```lua init
return {resume_budget = {{used = 0, max = 1}}}
```

```lua work.run
local t = tok.todo
return {task = t.task, model = t.model}
```

```lua work.done
local t = tok.todo
return {worked = {{
  lane = t.lane,
  task = t.task,
  model = t.model,
  base = t.base,
  filter = t.filter,
  fmt_paths = t.fmt_paths,
  slot_wrap = t.slot_wrap,
  inspect_cmd = t.inspect_cmd,
  quota_wait_s = t.quota_wait_s,
  quota_max = t.quota_max,
  quota_waits = t.quota_waits or 0,
  run = res.run,
  outcome = res.outcome,
  status = res.status,
  branch = res.branch,
  head = res.tip,
  dirty = res.dirty,
  worktree = res.worktree,
  tail = string.sub(res.tail or "", 1, 2048),
}}}
```

```lua accept_work.when
return tok.worked.outcome == "ok" and tok.worked.status == "pass"
```

```lua accept_work.run
local w = tok.worked
local wt_ok = w.worktree ~= nil and w.worktree ~= ""
local branch_ok = w.branch ~= nil and w.branch ~= "" and w.branch ~= "main"
if wt_ok and branch_ok and not w.dirty then
  return {check_ready = {{
    lane = w.lane,
    base = w.base,
    filter = w.filter,
    fmt_paths = w.fmt_paths,
    slot_wrap = w.slot_wrap,
    branch = w.branch,
    head = w.head,
    worktree = w.worktree,
    interrupts = 0,
  }}}
end
local reason = "dirty_tree"
if not wt_ok then
  reason = "missing_worktree"
elseif not branch_ok then
  reason = "invalid_branch"
end
return {to_block = {{
  lane = w.lane,
  stage = "git_guard",
  reason = reason,
  branch = w.branch or "",
  dirty = w.dirty == true,
  exit = -1,
  outcome = w.outcome,
  tail = w.tail or "",
}}}
```

```lua resume_work.when
return tok.worked.status == "issues" and tok.resume_budget.used < tok.resume_budget.max
```

```lua resume_work.run
local w = tok.worked
return {
  task = "Resume lane " .. w.lane .. " (final resume) and resolve the reported issues:\n"
    .. (w.tail or ""),
  model = w.model,
}
```

```lua resume_work.done
local w = tok.worked
local b = tok.resume_budget
return {
  worked = {{
    lane = w.lane,
    task = w.task,
    model = w.model,
    base = w.base,
    filter = w.filter,
    fmt_paths = w.fmt_paths,
    slot_wrap = w.slot_wrap,
    inspect_cmd = w.inspect_cmd,
    quota_wait_s = w.quota_wait_s,
    quota_max = w.quota_max,
    quota_waits = w.quota_waits or 0,
    run = res.run,
    outcome = res.outcome,
    status = res.status,
    branch = res.branch,
    head = res.tip,
    dirty = res.dirty,
    worktree = res.worktree,
    tail = string.sub(res.tail or "", 1, 2048),
  }},
  resume_budget = {{used = b.used + 1, max = b.max}},
}
```

```lua cap_issues.when
return tok.worked.status == "issues" and tok.resume_budget.used >= tok.resume_budget.max
```

```lua cap_issues.run
local w = tok.worked
local b = tok.resume_budget
return {
  to_block = {{
    lane = w.lane,
    stage = "worker",
    reason = "resume_cap",
    branch = w.branch or "",
    dirty = w.dirty == true,
    exit = -1,
    outcome = w.outcome,
    tail = w.tail or "",
  }},
  resume_budget = {b},
}
```

```lua queue_quota.when
return tok.worked.outcome == "refused" and tok.worked.status ~= "issues"
```

```lua queue_quota.run
local w = tok.worked
local waits = w.quota_waits or 0
local cap = w.quota_max or 3
if waits < cap then
  return {quota_wait = {{
    lane = w.lane,
    task = w.task,
    model = w.model,
    base = w.base,
    filter = w.filter,
    fmt_paths = w.fmt_paths,
    slot_wrap = w.slot_wrap,
    inspect_cmd = w.inspect_cmd,
    quota_wait_s = w.quota_wait_s or 300,
    quota_max = cap,
    quota_waits = waits + 1,
  }}}
end
return {to_block = {{
  lane = w.lane,
  stage = "quota",
  reason = "quota_waits_exhausted",
  branch = w.branch or "",
  dirty = w.dirty == true,
  exit = -1,
  outcome = w.outcome,
  tail = w.tail or "",
}}}
```

```lua wait_quota.run
return {seconds = tok.quota_wait.quota_wait_s or 300}
```

```lua wait_quota.done
local q = tok.quota_wait
return {todo = {{
  lane = q.lane,
  task = q.task,
  model = q.model,
  base = q.base,
  filter = q.filter,
  fmt_paths = q.fmt_paths,
  slot_wrap = q.slot_wrap,
  inspect_cmd = q.inspect_cmd,
  quota_wait_s = q.quota_wait_s,
  quota_max = q.quota_max,
  quota_waits = q.quota_waits,
}}}
```

```lua queue_stall.when
local w = tok.worked
return (w.outcome == "timeout" or w.outcome == "interrupted" or w.status == "cancelled")
  and w.status ~= "issues" and w.outcome ~= "refused"
```

```lua queue_stall.run
local w = tok.worked
return {stalled = {{
  lane = w.lane,
  task = w.task,
  model = w.model,
  base = w.base,
  filter = w.filter,
  fmt_paths = w.fmt_paths,
  slot_wrap = w.slot_wrap,
  inspect_cmd = w.inspect_cmd,
  quota_wait_s = w.quota_wait_s,
  quota_max = w.quota_max,
  quota_waits = w.quota_waits or 0,
  outcome = w.outcome,
  status = w.status,
  branch = w.branch or "",
  dirty = w.dirty == true,
  tail = w.tail or "",
  interrupts = 0,
}}}
```

```lua inspect_stall.run
local s = tok.stalled
local cmd = s.inspect_cmd
  or "tail -n 40 .ymir/local/runs/wait.log 2>/dev/null; "
  .. "ls -la .ymir/local/runs/main-build-slots 2>/dev/null; "
  .. "ps -o pid,etime,command -p $(cat .ymir/local/runs/main-build-slots/*.pid 2>/dev/null) "
  .. "2>/dev/null || true"
return {cmd = cmd, timeout = 60}
```

```lua inspect_stall.done
local s = tok.stalled
if res.outcome == "interrupted" and (s.interrupts or 0) < 3 then
  return {stalled = {{
    lane = s.lane,
    task = s.task,
    model = s.model,
    base = s.base,
    filter = s.filter,
    fmt_paths = s.fmt_paths,
    slot_wrap = s.slot_wrap,
    inspect_cmd = s.inspect_cmd,
    quota_wait_s = s.quota_wait_s,
    quota_max = s.quota_max,
    quota_waits = s.quota_waits,
    outcome = s.outcome,
    status = s.status,
    branch = s.branch,
    dirty = s.dirty,
    tail = s.tail,
    interrupts = (s.interrupts or 0) + 1,
  }}}
end
return {inspected = {{
  lane = s.lane,
  task = s.task,
  model = s.model,
  base = s.base,
  filter = s.filter,
  fmt_paths = s.fmt_paths,
  slot_wrap = s.slot_wrap,
  inspect_cmd = s.inspect_cmd,
  quota_wait_s = s.quota_wait_s,
  quota_max = s.quota_max,
  quota_waits = s.quota_waits,
  outcome = s.outcome,
  status = s.status,
  branch = s.branch,
  dirty = s.dirty,
  inspect_exit = res.exit,
  inspect_tail = string.sub(res.tail or "", 1, 2048),
}}}
```

```lua escalate_stall.run
local i = tok.inspected
return {
  question = "Lane " .. i.lane .. " stalled (" .. i.outcome .. "/" .. i.status
    .. "). wait.log and slot pids:\n" .. (i.inspect_tail or ""),
  choices = {"retry", "stop"},
}
```

```lua escalate_stall.done
local i = tok.inspected
if res.answer == "retry" then
  return {todo = {{
    lane = i.lane,
    task = i.task,
    model = i.model,
    base = i.base,
    filter = i.filter,
    fmt_paths = i.fmt_paths,
    slot_wrap = i.slot_wrap,
    inspect_cmd = i.inspect_cmd,
    quota_wait_s = i.quota_wait_s,
    quota_max = i.quota_max,
    quota_waits = i.quota_waits,
  }}}
end
return {to_block = {{
  lane = i.lane,
  stage = "stall",
  reason = "stall_escalated",
  branch = i.branch or "",
  dirty = i.dirty == true,
  exit = i.inspect_exit or -1,
  outcome = i.outcome,
  tail = i.inspect_tail or "",
}}}
```

```lua fail_work.when
local w = tok.worked
local pass = w.outcome == "ok" and w.status == "pass"
local issues = w.status == "issues"
local quota = w.outcome == "refused"
local stall = w.outcome == "timeout" or w.outcome == "interrupted" or w.status == "cancelled"
return not pass and not issues and not quota and not stall
```

```lua fail_work.run
local w = tok.worked
return {to_block = {{
  lane = w.lane,
  stage = "worker",
  reason = "worker_" .. (w.status ~= "" and w.status or w.outcome),
  branch = w.branch or "",
  dirty = w.dirty == true,
  exit = -1,
  outcome = w.outcome,
  tail = w.tail or "",
}}}
```

```lua run_check.run
local c = tok.check_ready
local wrap = c.slot_wrap or ""
return {cmd = wrap .. "zig build check", cwd = c.worktree, timeout = 600}
```

```lua run_check.done
local c = tok.check_ready
if res.outcome == "interrupted" and (c.interrupts or 0) < 3 then
  return {check_ready = {{
    lane = c.lane,
    base = c.base,
    filter = c.filter,
    fmt_paths = c.fmt_paths,
    slot_wrap = c.slot_wrap,
    branch = c.branch,
    head = c.head,
    worktree = c.worktree,
    interrupts = (c.interrupts or 0) + 1,
  }}}
end
local branch_ok = res.branch ~= "" and res.branch ~= "main"
if res.outcome == "ok" and res.exit == 0 and res.failed == 0 and not res.dirty and branch_ok then
  return {test_ready = {{
    lane = c.lane,
    base = c.base,
    filter = c.filter,
    fmt_paths = c.fmt_paths,
    slot_wrap = c.slot_wrap,
    branch = res.branch,
    head = res.tip ~= "" and res.tip or c.head,
    worktree = c.worktree,
    interrupts = 0,
  }}}
end
local reason = "check_failed"
if res.dirty then
  reason = "dirty_tree"
elseif not branch_ok then
  reason = "invalid_branch"
end
return {to_block = {{
  lane = c.lane,
  stage = "check",
  reason = reason,
  branch = res.branch,
  dirty = res.dirty,
  exit = res.exit,
  outcome = res.outcome,
  tail = string.sub(res.tail or "", 1, 2048),
}}}
```

```lua run_test.run
local t = tok.test_ready
local wrap = t.slot_wrap or ""
local filter = t.filter or "nets"
return {
  cmd = wrap .. "zig build test -Dfilter=" .. filter .. " --summary all",
  cwd = t.worktree,
  timeout = 1800,
}
```

```lua run_test.done
local t = tok.test_ready
if res.outcome == "interrupted" and (t.interrupts or 0) < 3 then
  return {test_ready = {{
    lane = t.lane,
    base = t.base,
    filter = t.filter,
    fmt_paths = t.fmt_paths,
    slot_wrap = t.slot_wrap,
    branch = t.branch,
    head = t.head,
    worktree = t.worktree,
    interrupts = (t.interrupts or 0) + 1,
  }}}
end
local branch_ok = res.branch ~= "" and res.branch ~= "main"
if res.outcome == "ok" and res.exit == 0 and res.failed == 0 and not res.dirty and branch_ok then
  return {fmt_ready = {{
    lane = t.lane,
    base = t.base,
    fmt_paths = t.fmt_paths,
    slot_wrap = t.slot_wrap,
    branch = res.branch,
    head = res.tip ~= "" and res.tip or t.head,
    worktree = t.worktree,
    passed = res.passed,
    skipped = res.skipped,
    interrupts = 0,
  }}}
end
local reason = "tests_failed"
if res.dirty then
  reason = "dirty_tree"
elseif not branch_ok then
  reason = "invalid_branch"
end
return {to_block = {{
  lane = t.lane,
  stage = "test",
  reason = reason,
  branch = res.branch,
  dirty = res.dirty,
  exit = res.exit,
  outcome = res.outcome,
  tail = string.sub(res.tail or "", 1, 2048),
}}}
```

```lua run_fmt.run
local f = tok.fmt_ready
local paths = f.fmt_paths or "--exclude zig-pkg ."
return {cmd = "zig fmt --check " .. paths, cwd = f.worktree, timeout = 300}
```

```lua run_fmt.done
local f = tok.fmt_ready
if res.outcome == "interrupted" and (f.interrupts or 0) < 3 then
  return {fmt_ready = {{
    lane = f.lane,
    base = f.base,
    fmt_paths = f.fmt_paths,
    slot_wrap = f.slot_wrap,
    branch = f.branch,
    head = f.head,
    worktree = f.worktree,
    passed = f.passed,
    skipped = f.skipped,
    interrupts = (f.interrupts or 0) + 1,
  }}}
end
local branch_ok = res.branch ~= "" and res.branch ~= "main"
if res.outcome == "ok" and res.exit == 0 and not res.dirty and branch_ok then
  return {ref_ready = {{
    lane = f.lane,
    base = f.base,
    slot_wrap = f.slot_wrap,
    branch = res.branch,
    head = res.tip ~= "" and res.tip or f.head,
    worktree = f.worktree,
    passed = f.passed,
    skipped = f.skipped,
    interrupts = 0,
  }}}
end
local reason = "fmt_failed"
if res.dirty then
  reason = "dirty_tree"
elseif not branch_ok then
  reason = "invalid_branch"
end
return {to_block = {{
  lane = f.lane,
  stage = "fmt",
  reason = reason,
  branch = res.branch,
  dirty = res.dirty,
  exit = res.exit,
  outcome = res.outcome,
  tail = string.sub(res.tail or "", 1, 2048),
}}}
```

```lua run_ref_tests.run
local r = tok.ref_ready
local wrap = r.slot_wrap or ""
return {
  cmd = wrap .. "zig build reference_tests -- " .. r.base,
  cwd = r.worktree,
  timeout = 600,
}
```

```lua run_ref_tests.done
local r = tok.ref_ready
if res.outcome == "interrupted" and (r.interrupts or 0) < 3 then
  return {ref_ready = {{
    lane = r.lane,
    base = r.base,
    slot_wrap = r.slot_wrap,
    branch = r.branch,
    head = r.head,
    worktree = r.worktree,
    passed = r.passed,
    skipped = r.skipped,
    interrupts = (r.interrupts or 0) + 1,
  }}}
end
local branch_ok = res.branch ~= "" and res.branch ~= "main"
if res.outcome == "ok" and res.exit == 0 and res.failed == 0 and not res.dirty and branch_ok then
  return {verified = {{
    lane = r.lane,
    branch = res.branch,
    head = res.tip ~= "" and res.tip or r.head,
    worktree = r.worktree,
    passed = r.passed,
    skipped = r.skipped,
    status = "pass",
  }}}
end
local reason = "reference_tests_failed"
if res.dirty then
  reason = "dirty_tree"
elseif not branch_ok then
  reason = "invalid_branch"
end
return {to_block = {{
  lane = r.lane,
  stage = "reference_tests",
  reason = reason,
  branch = res.branch,
  dirty = res.dirty,
  exit = res.exit,
  outcome = res.outcome,
  tail = string.sub(res.tail or "", 1, 2048),
}}}
```

```lua report_pass.run
local v = tok.verified
return {
  to = "parent",
  text = "lane " .. v.lane .. " passed on " .. v.branch .. " at " .. v.head,
}
```

```lua report_pass.done
return {passed = {tok.verified}}
```

```lua report_blocked.run
local b = tok.to_block
return {
  to = "parent",
  text = "lane " .. b.lane .. " blocked at " .. b.stage .. " (" .. b.reason .. ")",
}
```

```lua report_blocked.done
local b = tok.to_block
return {blocked = {{
  lane = b.lane,
  stage = b.stage,
  reason = b.reason,
  branch = b.branch or "",
  dirty = b.dirty == true,
  exit = b.exit or -1,
  status = "blocked",
}}}
```

## Notes

Start: `net{start = "lane", tokens = {todo = {{lane = "N7", task = T, base = "ba3e7033",
filter = "nets"}}}}`.

`init` places the guarded counter token `{used = 0, max = 1}` on `resume_budget`, enforcing at
most one worker resume on `issues`. Every guard inspects typed handler fields (`outcome`, `status`,
`exit`, `branch`, `dirty`, `failed`, `worktree`), never free text.
