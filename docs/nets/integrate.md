# net integrate

## Purpose

Integrate a batch of lane commits on a clean non-main integration worktree, enforce at least
14 GiB of free disk space before starting the gate, run every gate step with bounded retries
only for named known flakes, enforce `zig build reference_tests`, and publish ready for
fast-forward merge or escalate failures.

## Limits

| limit | value |
|---|---|
| token_bytes | 16384 |

## Places

| place | capacity | note |
|---|---|---|
| batch | 1 | integration batch parameters and commit list |
| merging | 1 | verified clean non-main worktree merging lane commits |
| merged | 1 | all lane commits merged; awaiting disk floor check |
| gate_ready | 1 | disk floor passed; running ordered gate steps |
| gate_failed | 1 | failed gate step awaiting flake check or escalation |
| ref_ready | 1 | gate steps passed; ready for reference_tests |
| ready_to_publish | 1 | all checks passed; ready to report ff-merge readiness |
| escalate | 1 | hard failure or guard violation awaiting user escalation |
| ready | - | batch is green and reported ready for ff-merge |
| blocked | - | batch stopped and escalated |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| preflight | batch | batch, merging, merged, escalate | bash | verify clean non-main worktree |
| merge_commit | merging | batch, merging, merged, escalate | bash | merge one lane commit |
| check_disk | merged | merged, gate_ready, escalate | bash | enforce 14 GiB free disk floor |
| run_gate | gate_ready | gate_ready, gate_failed, ref_ready | bash | run the current gate step |
| retry_flake | gate_failed | gate_ready | timer | retry named known flake within cap |
| fail_gate | gate_failed | escalate | lua | escalate unknown failure or exhausted retries |
| run_ref_tests | ref_ready | ref_ready, ready_to_publish, escalate | bash | run reference_tests |
| publish_ready | ready_to_publish | ready | msg | report batch ready for ff-merge |
| escalate_user | escalate | blocked | ask_user | escalate blocked integration |

## Code

```lua preflight.run
local b = tok.batch
local cmd = b.preflight_cmd
  or 'test "$(git rev-parse --git-dir)" != "$(git rev-parse --git-common-dir)"'
local args = {cmd = cmd, timeout = 60}
if b.worktree and b.worktree ~= "" then args.cwd = b.worktree end
return args
```

```lua preflight.done
local b = tok.batch
if res.outcome == "interrupted" and (b.interrupts or 0) < 3 then
  return {batch = {{
    batch = b.batch,
    worktree = b.worktree,
    base = b.base,
    commits = b.commits,
    merge_idx = b.merge_idx or 1,
    known_flakes = b.known_flakes,
    flake_max = b.flake_max,
    flake_backoff_s = b.flake_backoff_s,
    disk_floor_gib = b.disk_floor_gib,
    disk_cmd = b.disk_cmd,
    preflight_cmd = b.preflight_cmd,
    slot_wrap = b.slot_wrap,
    gate_steps = b.gate_steps,
    interrupts = (b.interrupts or 0) + 1,
  }}}
end
local wt_ok = b.worktree ~= nil and b.worktree ~= ""
local branch_ok = res.branch ~= "" and res.branch ~= "main"
if res.outcome ~= "ok" or res.exit ~= 0 or res.dirty or not wt_ok or not branch_ok then
  local reason = "preflight_failed"
  if not wt_ok then
    reason = "missing_worktree"
  elseif not branch_ok then
    reason = "on_main_or_detached"
  elseif res.dirty then
    reason = "dirty_tree"
  end
  return {escalate = {{
    batch = b.batch,
    stage = "preflight",
    reason = reason,
    branch = res.branch,
    dirty = res.dirty,
    exit = res.exit,
    outcome = res.outcome,
    tail = string.sub(res.tail or "", 1, 2048),
  }}}
end
local commits = b.commits or {}
local idx = b.merge_idx or 1
if idx <= #commits then
  return {merging = {{
    batch = b.batch,
    worktree = b.worktree,
    base = b.base,
    commits = commits,
    merge_idx = idx,
    known_flakes = b.known_flakes,
    flake_max = b.flake_max,
    flake_backoff_s = b.flake_backoff_s,
    disk_floor_gib = b.disk_floor_gib,
    disk_cmd = b.disk_cmd,
    preflight_cmd = b.preflight_cmd,
    slot_wrap = b.slot_wrap,
    gate_steps = b.gate_steps,
    branch = res.branch,
    head = res.tip,
    interrupts = 0,
  }}}
end
return {merged = {{
  batch = b.batch,
  worktree = b.worktree,
  base = b.base,
  commits = commits,
  known_flakes = b.known_flakes,
  flake_max = b.flake_max,
  flake_backoff_s = b.flake_backoff_s,
  disk_floor_gib = b.disk_floor_gib,
  disk_cmd = b.disk_cmd,
  slot_wrap = b.slot_wrap,
  gate_steps = b.gate_steps,
  branch = res.branch,
  head = res.tip,
  interrupts = 0,
}}}
```

```lua merge_commit.run
local m = tok.merging
local sha = m.commits[m.merge_idx]
return {cmd = "git merge --no-edit " .. sha, cwd = m.worktree, timeout = 120}
```

```lua merge_commit.done
local m = tok.merging
if res.outcome == "interrupted" and (m.interrupts or 0) < 3 then
  return {batch = {{
    batch = m.batch,
    worktree = m.worktree,
    base = m.base,
    commits = m.commits,
    merge_idx = m.merge_idx,
    known_flakes = m.known_flakes,
    flake_max = m.flake_max,
    flake_backoff_s = m.flake_backoff_s,
    disk_floor_gib = m.disk_floor_gib,
    disk_cmd = m.disk_cmd,
    preflight_cmd = m.preflight_cmd,
    slot_wrap = m.slot_wrap,
    gate_steps = m.gate_steps,
    interrupts = (m.interrupts or 0) + 1,
  }}}
end
local branch_ok = res.branch ~= "" and res.branch ~= "main"
if res.outcome == "ok" and res.exit == 0 and not res.dirty and branch_ok then
  local head = res.tip ~= "" and res.tip or m.head
  if m.merge_idx < #m.commits then
    return {merging = {{
      batch = m.batch,
      worktree = m.worktree,
      base = m.base,
      commits = m.commits,
      merge_idx = m.merge_idx + 1,
      known_flakes = m.known_flakes,
      flake_max = m.flake_max,
      flake_backoff_s = m.flake_backoff_s,
      disk_floor_gib = m.disk_floor_gib,
      disk_cmd = m.disk_cmd,
      preflight_cmd = m.preflight_cmd,
      slot_wrap = m.slot_wrap,
      gate_steps = m.gate_steps,
      branch = res.branch,
      head = head,
      interrupts = 0,
    }}}
  end
  return {merged = {{
    batch = m.batch,
    worktree = m.worktree,
    base = m.base,
    commits = m.commits,
    known_flakes = m.known_flakes,
    flake_max = m.flake_max,
    flake_backoff_s = m.flake_backoff_s,
    disk_floor_gib = m.disk_floor_gib,
    disk_cmd = m.disk_cmd,
    slot_wrap = m.slot_wrap,
    gate_steps = m.gate_steps,
    branch = res.branch,
    head = head,
    interrupts = 0,
  }}}
end
local reason = "merge_failed"
if res.dirty then
  reason = "dirty_tree"
elseif not branch_ok then
  reason = "on_main_or_detached"
end
return {escalate = {{
  batch = m.batch,
  stage = "merge",
  reason = reason,
  branch = res.branch,
  dirty = res.dirty,
  exit = res.exit,
  outcome = res.outcome,
  tail = string.sub(res.tail or "", 1, 2048),
}}}
```

```lua check_disk.run
local m = tok.merged
local floor = math.max(14, m.disk_floor_gib or 14)
local cmd = m.disk_cmd or ("df -Pk . | awk -v f=" .. floor
  .. " 'NR==2 { exit ($4 >= f * 1048576 ? 0 : 1) }'")
return {cmd = cmd, cwd = m.worktree, timeout = 60}
```

```lua check_disk.done
local m = tok.merged
if res.outcome == "interrupted" and (m.interrupts or 0) < 3 then
  return {merged = {{
    batch = m.batch,
    worktree = m.worktree,
    base = m.base,
    commits = m.commits,
    known_flakes = m.known_flakes,
    flake_max = m.flake_max,
    flake_backoff_s = m.flake_backoff_s,
    disk_floor_gib = m.disk_floor_gib,
    disk_cmd = m.disk_cmd,
    slot_wrap = m.slot_wrap,
    gate_steps = m.gate_steps,
    branch = m.branch,
    head = m.head,
    interrupts = (m.interrupts or 0) + 1,
  }}}
end
local branch_ok = res.branch ~= "" and res.branch ~= "main"
if res.outcome == "ok" and res.exit == 0 and not res.dirty and branch_ok then
  local wrap = m.slot_wrap or ""
  local steps = m.gate_steps
  if not steps or #steps == 0 then
    steps = {
      {name = "fmt", cmd = "zig fmt --check --exclude zig-pkg ."},
      {name = "test", cmd = wrap .. "zig build test -Dgui --summary all"},
      {name = "conformance", cmd = wrap .. "zig build conformance"},
      {name = "doc_check", cmd = wrap .. "zig build doc_check"},
    }
  end
  return {gate_ready = {{
    batch = m.batch,
    worktree = m.worktree,
    base = m.base,
    commits = m.commits,
    known_flakes = m.known_flakes,
    flake_max = m.flake_max or 2,
    flake_backoff_s = m.flake_backoff_s or 5,
    slot_wrap = m.slot_wrap,
    gate_steps = steps,
    step_idx = 1,
    step_retries = 0,
    total_retries = 0,
    branch = res.branch,
    head = res.tip ~= "" and res.tip or m.head,
    interrupts = 0,
  }}}
end
local reason = "disk_below_floor"
if res.outcome == "ok" and res.exit == 0 then
  if res.dirty then
    reason = "dirty_tree"
  elseif not branch_ok then
    reason = "on_main_or_detached"
  end
end
return {escalate = {{
  batch = m.batch,
  stage = "disk_check",
  reason = reason,
  branch = res.branch,
  dirty = res.dirty,
  exit = res.exit,
  outcome = res.outcome,
  tail = string.sub(res.tail or "", 1, 2048),
}}}
```

```lua run_gate.run
local g = tok.gate_ready
local step = g.gate_steps[g.step_idx]
return {cmd = step.cmd, cwd = g.worktree, timeout = step.timeout or 3600}
```

```lua run_gate.done
local g = tok.gate_ready
if res.outcome == "interrupted" and (g.interrupts or 0) < 3 then
  return {gate_ready = {{
    batch = g.batch,
    worktree = g.worktree,
    base = g.base,
    commits = g.commits,
    known_flakes = g.known_flakes,
    flake_max = g.flake_max,
    flake_backoff_s = g.flake_backoff_s,
    slot_wrap = g.slot_wrap,
    gate_steps = g.gate_steps,
    step_idx = g.step_idx,
    step_retries = g.step_retries,
    total_retries = g.total_retries,
    branch = g.branch,
    head = g.head,
    interrupts = (g.interrupts or 0) + 1,
  }}}
end
local branch_ok = res.branch ~= "" and res.branch ~= "main"
local head = res.tip ~= "" and res.tip or g.head
if res.outcome == "ok" and res.exit == 0 and res.failed == 0 and not res.dirty and branch_ok then
  if g.step_idx < #g.gate_steps then
    return {gate_ready = {{
      batch = g.batch,
      worktree = g.worktree,
      base = g.base,
      commits = g.commits,
      known_flakes = g.known_flakes,
      flake_max = g.flake_max,
      flake_backoff_s = g.flake_backoff_s,
      slot_wrap = g.slot_wrap,
      gate_steps = g.gate_steps,
      step_idx = g.step_idx + 1,
      step_retries = 0,
      total_retries = g.total_retries,
      branch = res.branch,
      head = head,
      interrupts = 0,
    }}}
  end
  return {ref_ready = {{
    batch = g.batch,
    worktree = g.worktree,
    base = g.base,
    commits = g.commits,
    slot_wrap = g.slot_wrap,
    branch = res.branch,
    head = head,
    interrupts = 0,
  }}}
end
local step = g.gate_steps[g.step_idx]
return {gate_failed = {{
  batch = g.batch,
  worktree = g.worktree,
  base = g.base,
  commits = g.commits,
  known_flakes = g.known_flakes,
  flake_max = g.flake_max,
  flake_backoff_s = g.flake_backoff_s,
  slot_wrap = g.slot_wrap,
  gate_steps = g.gate_steps,
  step_idx = g.step_idx,
  step = step.name,
  step_retries = g.step_retries,
  total_retries = g.total_retries,
  branch = res.branch,
  head = head,
  dirty = res.dirty,
  exit = res.exit,
  outcome = res.outcome,
  failed = res.failed,
  tail = string.sub(res.tail or "", 1, 2048),
}}}
```

```lua retry_flake.when
local f = tok.gate_failed
local known = f.known_flakes and f.known_flakes[f.step] == true
local cap = f.flake_max or 2
return known and not f.dirty and f.branch ~= "" and f.branch ~= "main"
  and f.step_retries < cap and f.total_retries < cap
```

```lua retry_flake.run
return {seconds = tok.gate_failed.flake_backoff_s or 5}
```

```lua retry_flake.done
local f = tok.gate_failed
return {gate_ready = {{
  batch = f.batch,
  worktree = f.worktree,
  base = f.base,
  commits = f.commits,
  known_flakes = f.known_flakes,
  flake_max = f.flake_max,
  flake_backoff_s = f.flake_backoff_s,
  slot_wrap = f.slot_wrap,
  gate_steps = f.gate_steps,
  step_idx = f.step_idx,
  step_retries = f.step_retries + 1,
  total_retries = f.total_retries + 1,
  branch = f.branch,
  head = f.head,
  interrupts = 0,
}}}
```

```lua fail_gate.when
local f = tok.gate_failed
local known = f.known_flakes and f.known_flakes[f.step] == true
local cap = f.flake_max or 2
return not (known and not f.dirty and f.branch ~= "" and f.branch ~= "main"
  and f.step_retries < cap and f.total_retries < cap)
```

```lua fail_gate.run
local f = tok.gate_failed
local known = f.known_flakes and f.known_flakes[f.step] == true
local reason = "flake_retries_exhausted"
if f.dirty then
  reason = "dirty_tree"
elseif f.branch == "" or f.branch == "main" then
  reason = "on_main_or_detached"
elseif not known then
  reason = "unknown_gate_failure"
end
return {escalate = {{
  batch = f.batch,
  stage = "gate:" .. f.step,
  reason = reason,
  branch = f.branch,
  dirty = f.dirty,
  exit = f.exit,
  outcome = f.outcome,
  tail = f.tail or "",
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
    batch = r.batch,
    worktree = r.worktree,
    base = r.base,
    commits = r.commits,
    slot_wrap = r.slot_wrap,
    branch = r.branch,
    head = r.head,
    interrupts = (r.interrupts or 0) + 1,
  }}}
end
local branch_ok = res.branch ~= "" and res.branch ~= "main"
if res.outcome == "ok" and res.exit == 0 and res.failed == 0 and not res.dirty and branch_ok then
  return {ready_to_publish = {{
    batch = r.batch,
    branch = res.branch,
    head = res.tip ~= "" and res.tip or r.head,
    worktree = r.worktree,
    commits = r.commits,
    status = "ready",
  }}}
end
local reason = "reference_tests_failed"
if res.dirty then
  reason = "dirty_tree"
elseif not branch_ok then
  reason = "on_main_or_detached"
end
return {escalate = {{
  batch = r.batch,
  stage = "reference_tests",
  reason = reason,
  branch = res.branch,
  dirty = res.dirty,
  exit = res.exit,
  outcome = res.outcome,
  tail = string.sub(res.tail or "", 1, 2048),
}}}
```

```lua publish_ready.run
local p = tok.ready_to_publish
return {
  to = "parent",
  text = "batch " .. p.batch .. " green on " .. p.branch .. " at " .. p.head
    .. "; ready for git merge --ff-only",
}
```

```lua publish_ready.done
return {ready = {tok.ready_to_publish}}
```

```lua escalate_user.run
local e = tok.escalate
return {
  question = "Integration batch " .. e.batch .. " blocked at " .. e.stage .. " (" .. e.reason
    .. ", branch=" .. (e.branch or "") .. ", exit=" .. tostring(e.exit or -1) .. ").\n"
    .. (e.tail or ""),
  choices = {"abort"},
}
```

```lua escalate_user.done
local e = tok.escalate
return {blocked = {{
  batch = e.batch,
  stage = e.stage,
  reason = e.reason,
  branch = e.branch or "",
  dirty = e.dirty == true,
  exit = e.exit or -1,
  answer = res.answer or "",
  status = "blocked",
}}}
```

## Notes

Start: `net{start = "integrate", tokens = {batch = {{batch = "B1", worktree = W,
base = "ba3e7033", commits = {C1, C2}, known_flakes = {conformance = true}, flake_max = 2}}}}`.

`preflight` enforces a linked worktree, a non-main branch, and a clean tree before any merge runs.
`check_disk` enforces at least 14 GiB free before any gate step runs. Only steps listed in
`known_flakes` retry up to `flake_max`; `run_ref_tests` always runs after the gate steps and never
retries on failure.
