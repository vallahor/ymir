# net pinned-verifier

## Purpose

Check NW1's inbox send, missing-place refusal and script-test link in the requested Git commit.
Return a verified or blocked receipt. Leave the quality of the explanation to a reviewer.

## Places

| place | capacity | note |
|---|---|---|
| candidate | 1 | expected full commit ID and optional checkout directory |
| verified | 1 | the handler found all three literals at the requested tip |
| blocked | 1 | the literals or their pinned evidence are missing |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| verify | candidate | verified, blocked | bash | read committed blobs, not working files |

## Code

```lua verify.run
local c = tok.candidate
local tip = c.tip
if type(tip) ~= "string" or #tip ~= 40 or not tip:match("^[0-9a-f]+$") then
  return {cmd = "exit 2"}
end
local at = "' " .. tip .. " -- docs/workers.md"
local grep = "git grep -F -q -e '"
return {cwd = c.cwd, timeout = 30, cmd =
  grep .. [[msg{to="net_nr_2", place="job", text="by script"}]] .. at .. " && " ..
  grep .. [[msg to a net needs place=: msg{to="net_nr_2", place="P", text="..."}]] .. at ..
  " && " .. grep .. "[script test](../server/src/workers/tools_test.zig#L523)" .. at}
```

```lua verify.done
local tip = tok.candidate.tip
local pass = res.outcome == "ok" and res.exit == 0 and
  type(tip) == "string" and #tip == 40 and res.tip == tip
local place = pass and "verified" or "blocked"
return {[place] = {{requested = tip, outcome = res.outcome, exit = res.exit, tip = res.tip}}}
```

## Notes

Start the checked net text with `tokens = {candidate = {{tip = SHA, cwd = DIR}}}`. Use a checkout
at SHA inside the session workspace (omit DIR for the workspace itself). Supply only `candidate`.
The verifier does not switch branches or need a clean tree: `git grep` reads the named commit.
The handler separately reports the checkout tip. A missing receipt, an unfinished run, or anything
other than the `verified` token from this firing is not evidence to close the criterion.

For a different literal criterion, change the command in `verify.run`, not the receipt rule.
For a test that reads working files, use an isolated clean checkout pinned before execution.
