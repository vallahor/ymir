# net pr-until-green

## Purpose

Keep a pull request moving until its CI is green. The net watches the PR checks, gives each failure
to a worker that fixes it and pushes, and watches again. It ends in green, or in gave_up after 3
fixes or when the watch itself fails.

## Places

| place | capacity | note |
|---|---|---|
| todo | 1 | the PR number and the fixes so far |
| ci | 1 | the result of one watch |
| green | - | the checks pass |
| gave_up | - | 3 fixes did not make it green, or the watch failed |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| watch | todo | ci | bash | wait until the PR checks end |
| pass | ci | green | lua | the checks pass |
| fix | ci | todo | worker | a worker fixes the failure and pushes |
| give_up | ci | gave_up | lua | too many fixes, or no result |

## Code

```lua watch.run
return {cmd = "gh pr checks " .. tok.todo.pr .. " --watch --fail-fast", timeout = 7200}
```

```lua watch.done
local t = tok.todo
return {ci = {{pr = t.pr, fixes = t.fixes, exit = res.exit, tail = res.tail,
  outcome = res.outcome}}}
```

```lua pass.when
return tok.ci.exit == 0
```

```lua fix.when
return tok.ci.outcome == "failed" and tok.ci.fixes < 3
```

```lua fix.run
local c = tok.ci
return {task = "The CI of PR " .. c.pr .. " fails. Check it out with gh pr checkout " .. c.pr
  .. ", find the cause, fix it, commit and push to the PR branch. The checks say:\n" .. c.tail}
```

```lua fix.done
return {todo = {{pr = tok.ci.pr, fixes = tok.ci.fixes + 1}}}
```

```lua give_up.when
return tok.ci.exit ~= 0 and (tok.ci.outcome ~= "failed" or tok.ci.fixes >= 3)
```

## Notes

Start: `start{net = TEXT, tokens = {todo = {{pr = 42, fixes = 0}}}}`
(or `start{net_strategy = "pr-until-green", tokens = ...}`).

The guards of pass, fix and give_up do not overlap, so exactly one of them takes each result.
