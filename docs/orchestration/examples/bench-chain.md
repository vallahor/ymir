# net bench-chain

## Purpose

Build once, then run the bench a fixed number of rounds, one after the other, then send one report
with the tail of each round. A failed build or a failed round ends the chain early with a report.

## Limits

| limit | value |
|---|---|
| token_bytes | 16384 |

## Places

| place | capacity | note |
|---|---|---|
| start | 1 | the build and bench commands and the round count |
| built | 1 | the build result |
| round | 1 | the rounds so far and their tails |
| done | - | the report went out |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| build | start | built | bash | build once |
| first | built | round | lua | the build passed |
| broken | built | done | msg | the build failed |
| bench | round | round | bash | one bench round |
| report | round | done | msg | all rounds ran, or one failed |

## Code

```lua build.run
return {cmd = tok.start.build, timeout = 1800}
```

```lua build.done
local s = tok.start
return {built = {{bench = s.bench, rounds = s.rounds, exit = res.exit, tail = res.tail}}}
```

```lua first.when
return tok.built.exit == 0
```

```lua first.run
local b = tok.built
return {round = {{bench = b.bench, rounds = b.rounds, n = 0, ok = true, tails = {}}}}
```

```lua broken.when
return tok.built.exit ~= 0
```

```lua broken.run
return {text = "bench chain: the build failed\n" .. tok.built.tail}
```

```lua bench.when
return tok.round.ok and tok.round.n < tok.round.rounds
```

```lua bench.run
return {cmd = tok.round.bench, timeout = 3600}
```

```lua bench.done
local r = tok.round
local tails = {table.unpack(r.tails)}
tails[#tails + 1] = "round " .. (r.n + 1) .. ": exit " .. res.exit .. "\n" .. res.tail:sub(-3000)
return {round = {{bench = r.bench, rounds = r.rounds, n = r.n + 1, ok = res.exit == 0,
  tails = tails}}}
```

```lua report.when
return not tok.round.ok or tok.round.n >= tok.round.rounds
```

```lua report.run
return {text = "bench chain:\n" .. table.concat(tok.round.tails, "\n")}
```

## Notes

Start: `start{net = TEXT, tokens = {start = {{build = B, bench = C, rounds = 3}}}}`
(or `start{net_strategy = "bench-chain", tokens = ...}`),
where B is the build command (for example "zig build -Doptimize=ReleaseFast") and C the bench
command.

The limit token_bytes is raised because the round token keeps up to 3000 bytes of each tail. Keep
rounds at 5 or less.
