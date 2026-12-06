# net lane-gate-merge

## Purpose

Run one lane as a worker, gate the exact commit that the lane made, and merge that commit only when
the gate passes. The merge is `git merge --ff-only HEAD`: git itself refuses it when main moved, so
a commit that the gate did not see is never merged. It ends in merged or in blocked.

## Places

| place | capacity | note |
|---|---|---|
| brief | 1 | the task of the lane and the gate command |
| built | 1 | the end of the lane |
| gated | 1 | the gate result of one commit |
| merged | - | the gated commit is on main |
| blocked | - | the lane, the gate or the merge failed |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| work | brief | built | worker | the lane does the task and commits |
| gate | built | gated | bash | run the gate in the lane's worktree |
| refuse | built | blocked | lua | the lane did not pass |
| merge | gated | merged, blocked | bash | merge the gated commit, and only it |
| red | gated | blocked | lua | the gate failed |

## Code

```lua work.run
return {task = tok.brief.task}
```

```lua work.done
return {built = {{status = res.status, summary = res.tail, head = res.tip,
  worktree = res.worktree, gate = tok.brief.gate}}}
```

```lua gate.when
return tok.built.status == "pass"
```

```lua gate.run
return {cmd = tok.built.gate, cwd = tok.built.worktree, timeout = 3600}
```

```lua gate.done
return {gated = {{head = tok.built.head, outcome = res.outcome, dirty = res.dirty,
  exit = res.exit, tail = res.tail}}}
```

```lua refuse.when
return tok.built.status ~= "pass"
```

```lua merge.when
return tok.gated.outcome == "ok" and not tok.gated.dirty
```

```lua merge.run
return {cmd = "git merge --ff-only " .. tok.gated.head, timeout = 120}
```

```lua merge.done
local place = res.exit == 0 and "merged" or "blocked"
return {[place] = {{head = tok.gated.head, exit = res.exit, tail = res.tail}}}
```

```lua red.when
return tok.gated.outcome ~= "ok" or tok.gated.dirty
```

## Notes

Start: `start{net = TEXT, tokens = {brief = {{task = T, gate = G}}}}`
(or `start{net_strategy = "lane-gate-merge", tokens = ...}`), where T is the
task of the lane and G the gate command, for example "zig build test".

The merge runs in the session workspace, which must be on main.
