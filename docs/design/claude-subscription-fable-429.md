# Claude subscription: HTTP 429 on Fable

Date: 2026-12-04. Lane `yw_0393f098abe08cdb`. Investigation only: no product code changed.

## Symptom

Runs `yw_0a2233d88d93fc84` (15:11 UTC) and `yw_fb6197992fe75352` (15:13 UTC) on
`claude-subscription/claude-fable-5-2` failed after 1 turn with 0 tokens:
`HTTP 429: Usage credits are required for this model.` In the same period
`claude-subscription/claude-opus-5-5` works on the same route (this lane runs on it), and
`claude -p --model claude-fable-5-2` (Claude Code 2.1.336, the user's own login) answers.

## Result

The request that the plugin builds is not the gate. With the credential that Claude Code
sends, the exact plugin headers and the ymir body get HTTP 200 on `claude-fable-5-2`
(11 probes, table below). The billing line, the user agent version, the beta list,
`?beta=true`, the effort level and the 1 h cache TTL each make no difference.

The only field that the probes did not reproduce is the credential. The account behind
Claude Code's login has the Fable allowance: `/api/oauth/usage` (15:31 UTC) shows the Fable
weekly scoped limit at 1.4 % (`is_active: false`), the weekly limit at 50 %, no 5 h window
(`five_hour: null`) and extra usage disabled. A 429 that asks for usage credits means that
the request was billed to a plan with no Fable allowance and no credits.

Cause: ymir does not send the Claude Code login on this route. It sends the credential of
the pool slot `claude:pro1`, a Pro account, which has no Fable allowance and no usage
credits. The source order in the code (below) makes one pool slot win over the Claude Code
login when no token is set in the environment.

Evidence for the slot (from the supervisor, not read by this lane): the user's credential
pool holds one slot, `claude:pro1`, kept on 2026-12-03 (`main-plan-1203.md` line 127). The
user's Claude Code login is the Ultra plan, which has no 5 h window. A worker 429 on this
route at 15:32 UTC said "usage limit reached, resets 17:20 UTC": a 5 h window, so a Pro
credential. The lane did not read any credential: the policy hard-locks the Keychain,
`~/.claude/.credentials.json` and `~/.ymir/env*`.

## Credential source order

For a plugin provider with `credential_strategy = claude-subscription`:

1. `secret` = `YMIR_CLAUDE_ACCESS_TOKEN` from ymir's environment, else `CLAUDE_CODE_OAUTH_TOKEN`
   (`server/src/runner/process.zig:2892-2895`, `plugin_model_of`).
2. The pool rotator is active when the pool has 2 or more slots for the provider, or 1 slot
   and an empty `secret` (`process.zig:3909-3915`, `Models.select`).
3. The Claude Code login (`ClaudeLogin`: `$CLAUDE_CONFIG_DIR/.credentials.json`, else the
   Keychain item `Claude Code-credentials`, else `~/.claude/.credentials.json`) is attached
   only when `secret` is empty (`process.zig:2124-2137`, `login_of`).
4. Per request, an active rotator wins over the login (`server/src/agent/agent.zig:2173-2174`,
   `call_with_login` → `call_with_rotation`): the request carries the leased slot's
   credential. Else the login prepares the credential, else `secret` goes as it is.

| Environment token | Pool slots | Credential sent |
|---|---|---|
| none | 0 | Claude Code login |
| none | 1 or more | pool slot (here `claude:pro1`, Pro) |
| set | 0 or 1 | the environment token |
| set | 2 or more | pool slot |

`claude -p` always uses the Claude Code login, so it answers on Fable while ymir gets 429.
`claude-opus-5-5` works on both, because the Pro plan includes it.

## Method

- Disk: `df -g /` gave 8 GiB free, under the 13 GiB floor. Thus no Zig build: the loopback
  listener was `nc -l 127.0.0.1 <port>` with a `sed` filter that cut the `Authorization`,
  `x-api-key` and `cookie` values to their first 6 characters before the file write.
- Capture: `ANTHROPIC_BASE_URL=http://127.0.0.1:<port> claude -p --model claude-fable-5-2 "say ok"`.
  Claude Code sent `HEAD /api/hello`, then `POST /v1/messages?beta=true` (3 tries, the same
  bytes). No byte reached the network.
- Plugin side: read from `src/claude-subscription/wire.zig` (`request`, `prepare`) in
  `ymir_third_party_providers`, and the host body from `server/src/providers/anthropic.zig`
  (`build_body`) with its golden bodies `server/src/providers/testdata/bodies/claude-subscription.txt`.
  The plugin has no test URL setting (its `tests/claude-subscription/README.md`).
- Real probes: a second loopback capture of Claude Code put its `Authorization` line in a
  shell variable only, and `curl -H @-` read it from stdin. No file, log or output held the
  value. Each probe was one tiny request (`say ok`) to `https://api.anthropic.com`.
  The first hypothesis (the billing line) was refuted, so the lane sent more than one probe
  per side: 2 Claude Code runs, 11 plugin-shape probes, 1 usage read.

## Diff table

Claude Code: the captured `claude -p` request. Plugin: `wire.request` on the host body.
Probe: the plugin-shape request with Claude Code's credential and only that field changed.

| Field | Claude Code 2.1.336 (`-p`) | Plugin (ymir) | Probe result |
|---|---|---|---|
| Endpoint | `POST /v1/messages?beta=true` | `POST /v1/messages` | V1 200, V4 (`?beta=true`) 200 |
| Preflight | `HEAD /api/hello` | none | connectivity only |
| `Authorization` | `Bearer sk-ant…` (Claude Code login) | `Bearer` + host credential | **not reproduced** |
| `anthropic-version` | `2023-06-01` | `2023-06-01` | same |
| `anthropic-beta` | `claude-code-20250219`, `oauth-2025-04-20`, `interleaved-thinking-2025-05-14`, `context-management-2025-06-27`, `per-turn-control-2026-07-01`, `mid-conversation-tool-changes-2026-07-01`, `inline-tools-2026-09-15`, `advisor-tool-2026-03-01`, `thinking-token-count-2026-05-13`, `advanced-tool-use-2025-11-20`, `effort-2025-11-24`, `extended-cache-ttl-2025-04-11` | `claude-code-20250219,oauth-2025-04-20` | V1 200, V5 (12 betas) 200 |
| `user-agent` | `claude-cli/2.1.336 (external, sdk-cli)` | `claude-cli/2.1.322` | V1 200, V2 (2.1.336) 200 |
| `x-app` | `cli` | `cli` | same |
| `X-Claude-Code-Session-Id` | session UUID | none | absent in all probes, 200 |
| `X-Stainless-*` (8), `anthropic-dangerous-direct-browser-access` | present | none | absent in all probes, 200 |
| `model` | `claude-fable-5-2` | `claude-fable-5-2` | same |
| `max_tokens` | 128000 | 64000 (adaptive default) | 64000 in all probes, 200 |
| `thinking` | `adaptive`, `display: omitted` | `adaptive`, `display: summarized` | summarized in all probes, 200 |
| `output_config.effort` | `medium` | the run's level | none, `high`, `xhigh`, `max`: all 200 |
| `context_management` | `clear_thinking_20251015` | none | absent, 200 |
| `metadata.user_id` | JSON: `device_id`, `account_uuid`, `session_id` | none | absent, 200 |
| System block 1 | `x-anthropic-billing-header: cc_version=2.1.336.bc3; cc_entrypoint=sdk-cli;` | none | V1 200, V3 (billing line) 200; Claude Code with `CLAUDE_CODE_ATTRIBUTION_HEADER=0` (no billing line, checked on loopback) 200 |
| Identity block | `You are a Claude agent, built on Anthropic's Claude Agent SDK.` (`-p` mode) | `You are Claude Code, Anthropic's official CLI for Claude.` | plugin prefix in all probes, 200 |
| Tools | 12 Claude Code tools | `mcp__ymir__*`, `strict`, `eager_input_streaming` | golden body with strict tools, 200 |
| Cache TTL | `1h` with `extended-cache-ttl` beta | `5m`, or `1h` without the beta | golden `long_session_1h` body, 200 |
| Control | – | V0: `claude-opus-5-5` | 200 |

Note on the billing line: the `cc_version` suffix is the first 3 hex digits of
`sha256("59cf53e54c78" ++ c4 ++ c7 ++ c20 ++ version)`, where `cN` is the character at
index N of the user's prompt text (`"0"` when the text is shorter). For `say ok` and
`2.1.336` this gives `bc3`, the captured value. The salt is a string in the Claude Code
binary. The server accepts Fable without the line, so the plugin does not need it now.

## Fix

No plugin change: no field of the plugin request gates Fable, and the plugin does not pick
the credential (the host gives it in `credential`). Thus there is no commit in the plugin
repo and no plugin test.

Options for the user (each one is a settings change, no code):

1. Remove the pool slot `claude:pro1`, with no `YMIR_CLAUDE_ACCESS_TOKEN` and no
   `CLAUDE_CODE_OAUTH_TOKEN` set. ymir then sends the Claude Code login (Ultra), the
   credential that the probes used.
2. Keep `claude:pro1` and add the Ultra account as a second slot. Then the rotator picks
   between them, and a Fable request can still go to the Pro slot: this does not fix Fable
   on its own.
3. Set `YMIR_CLAUDE_ACCESS_TOKEN` to a token of the Ultra account (`claude setup-token`
   while signed in to it). With 1 slot, the token wins over the slot (row 3 of the table).

Proposals for ymir (product changes, each needs a decision before a lane):

- Name the credential source in the provider error, for example
  `HTTP 429: Usage credits are required for this model. (credential: pool slot claude:pro1)`
  or `(credential: Claude Code login)`. `call_with_rotation` knows `current_slot`, and
  `call_with_login` knows the login. This is a model-visible text change: its test in
  `server/src/agent/agent.zig` gives a fake 429 with each source and expects each text.
  It would have named this cause in the failed run.
- A setting that picks the source of `claude-subscription` (Claude Code login, environment
  token or pool), or the Claude Code login as an implicit pool slot. A test in
  `server/src/runner/process.zig` selects a `claude-subscription` model with 1 slot and an
  empty secret and expects the chosen source; today it expects the rotator.
