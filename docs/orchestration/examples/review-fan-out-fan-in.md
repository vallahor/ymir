# net review-fan-out-fan-in

## Purpose

Review one commit from three sides in parallel: policy, tests and docs. Three workers run at the
same time. When all three ended, the net joins their results into one verdict and sends it.

## Places

| place | capacity | note |
|---|---|---|
| change | 1 | the commit to review |
| todo | 3 | one review to run |
| found | 3 | the result of one review |
| pending | 1 | the commit, kept for the join |
| verdict | 1 | the joined result |
| done | - | the verdict went out |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| split | change | todo, pending | lua | one review token per side |
| review | todo | found | worker | one worker reviews one side |
| join | found*3, pending | verdict | lua | wait for the three results |
| tell | verdict | done | msg | send the verdict |

## Code

```lua split.run
local t = {}
for _, side in ipairs({"policy", "tests", "docs"}) do
  t[#t + 1] = {side = side, head = tok.change.head}
end
return {todo = t, pending = {tok.change}}
```

```lua review.run
return {task = "Review the " .. tok.todo.side .. " side of commit " .. tok.todo.head
  .. ". End with done status pass when nothing blocks, else issues with the findings."}
```

```lua review.done
return {found = {{side = tok.todo.side, status = res.status, summary = res.tail}}}
```

```lua join.run
local ok, lines = true, {}
for _, f in ipairs(tok.found) do
  ok = ok and f.status == "pass"
  lines[#lines + 1] = f.side .. ": " .. f.status .. ": " .. f.summary
end
return {verdict = {{head = tok.pending.head, ok = ok, text = table.concat(lines, "\n")}}}
```

```lua tell.run
local v = tok.verdict
return {text = (v.ok and "approve " or "changes ") .. v.head .. "\n" .. v.text}
```

## Notes

Start: `start{net = TEXT, tokens = {change = {{head = "COMMIT"}}}}`
(or `start{net_strategy = "review-fan-out-fan-in", tokens = ...}`).

The weight of found*3 must equal the number of sides in split.run. The three review firings are
open at the same time; the limit open (default 8) allows it.
