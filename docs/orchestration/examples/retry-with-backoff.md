# net retry-with-backoff

## Purpose

Run a command until it passes, at most 5 times. After each failure, wait twice as long as the last
time: 10, 20, 40 and 80 seconds. It ends in ok with the last result, or in failed.

## Places

| place | capacity | note |
|---|---|---|
| job | 1 | the command and the tries so far |
| tried | 1 | the result of one try |
| ok | - | the command passed |
| failed | - | 5 tries failed |

## Transitions

| transition | in | out | handler | note |
|---|---|---|---|---|
| attempt | job | tried | bash | run the command |
| pass | tried | ok | lua | it passed |
| backoff | tried | job | timer | it failed: wait, then try again |
| give_up | tried | failed | lua | the fifth try failed |

## Code

```lua attempt.run
return {cmd = tok.job.cmd, timeout = 300}
```

```lua attempt.done
local j = tok.job
return {tried = {{cmd = j.cmd, tries = j.tries + 1, exit = res.exit, tail = res.tail}}}
```

```lua pass.when
return tok.tried.exit == 0
```

```lua backoff.when
return tok.tried.exit ~= 0 and tok.tried.tries < 5
```

```lua backoff.run
return {seconds = 10 * 2 ^ (tok.tried.tries - 1)}
```

```lua backoff.done
return {job = {{cmd = tok.tried.cmd, tries = tok.tried.tries}}}
```

```lua give_up.when
return tok.tried.exit ~= 0 and tok.tried.tries >= 5
```

## Notes

Start: `start{net = TEXT, tokens = {job = {{cmd = "curl -fsS URL", tries = 0}}}}`
(or `start{net_strategy = "retry-with-backoff", tokens = ...}`).

An interrupted try (the host stopped while the command ran) has exit -1, so it counts as a failure
and the net tries again after its delay. Use it only for a command that is safe to run again.
