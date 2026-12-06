# net wait-ci-then-report

## Purpose

Wait for a CI run without the model. The net reads the run status once a minute, at most 120 times,
then sends one message with the conclusion, or one message that the run did not end in time.

## Places

| place | capacity | note |
|---|---|---|
| watch | 1 | the CI run id and the polls so far |
| polled | 1 | the status of one poll |
| reported | - | the message went out |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| poll | watch | polled | bash | read the run status |
| report | polled | reported | msg | the run completed |
| sleep | polled | watch | timer | not completed yet: wait one minute |
| timeout | polled | reported | msg | 120 polls and the run is not completed |

## Code

```lua poll.run
return {cmd = "gh run view " .. tok.watch.run .. " --json status,conclusion", timeout = 60}
```

```lua poll.done
local ok, s = pcall(json.decode, res.tail)
if not ok or type(s) ~= "table" then s = {} end
return {polled = {{run = tok.watch.run, polls = tok.watch.polls + 1,
  status = s.status or "unknown", conclusion = s.conclusion or ""}}}
```

```lua report.when
return tok.polled.status == "completed"
```

```lua report.run
return {text = "CI run " .. tok.polled.run .. ": " .. tok.polled.conclusion}
```

```lua sleep.when
return tok.polled.status ~= "completed" and tok.polled.polls < 120
```

```lua sleep.run
return {seconds = 60}
```

```lua sleep.done
return {watch = {{run = tok.polled.run, polls = tok.polled.polls}}}
```

```lua timeout.when
return tok.polled.status ~= "completed" and tok.polled.polls >= 120
```

```lua timeout.run
return {text = "CI run " .. tok.polled.run .. ": not completed after 120 polls"}
```

## Notes

Start: `start{net = TEXT, tokens = {watch = {{run = 123456, polls = 0}}}}`
(or `start{net_strategy = "wait-ci-then-report", tokens = ...}`).

A poll that fails (no network, a denied command) gives the status "unknown" and counts as a poll.
