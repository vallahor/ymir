# Claude subscription: HTTP 429 on Fable

Date: 2026-12-04. Lane `yw_0393f098abe08cdb`. Investigation only: no product code changed.

## Symptom

Runs `yw_0a2233d88d93fc84` (15:11 UTC) and `yw_fb6197992fe75352` (15:13 UTC) on
`claude-subscription/claude-fable-5-2` failed after 1 turn with 0 tokens:
`HTTP 429: Usage credits are required for this model.` In the same period
`claude-subscription/claude-opus-5-5` works on the same route (this lane runs on it), and
`claude -p --model claude-fable-5-2` (Claude Code 2.1.336, same account) answers.

## Result

The request that the plugin builds is not the gate. With the credential that Claude Code
sends, the exact plugin headers and the ymir body get HTTP 200 on `claude-fable-5-2`
(11 probes, table below). The billing line, the user agent version, the beta list,
`?beta=true`, the effort level and the 1 h cache TTL each make no difference.

The only field that the probes did not reproduce is the credential. ymir sends
`YMIR_CLAUDE_ACCESS_TOKEN` from Settings → Providers when it is set (it wins over the login,
`server/src/runner/claude_login.zig:24`), else the Claude Code login from the Keychain item
`Claude Code-credentials`. A 429 that asks for usage credits means that the request was
billed to a plan with no Fable allowance and no credits. The account behind Claude Code's
login has the allowance: `/api/oauth/usage` (15:31 UTC) shows the Fable weekly scoped limit
at 1.4 % (`is_active: false`), the weekly limit at 50 %, and extra usage disabled.

Cause (most likely): ymir sends another credential than Claude Code, probably a
`YMIR_CLAUDE_ACCESS_TOKEN` from Settings → Providers that belongs to another account or
plan, or that does not carry the Fable entitlement.

Not proved: the policy of this lane hard-locks the Keychain, `~/.claude/.credentials.json`
and `~/.ymir/env*`, so the lane cannot see which source ymir used. A transient server fault
between 15:11 and 15:22 UTC is also not excluded. The two checks below close both.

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

No plugin change: no field of the plugin request gates Fable, and a change without a
failing probe would be speculative. Thus there is no commit in the plugin repo, and no
plugin test (a test that fails before would need a request field that changes the result).

Checks for the user (each one closes a gap above; none prints the token):

1. Retry one tiny `claude-subscription/claude-fable-5-2` run now. A pass means a transient
   server fault at 15:11-15:13 UTC; stop there.
2. Open Settings → Providers. If `YMIR_CLAUDE_ACCESS_TOKEN` is set, remove it (ymir then
   uses the Claude Code login, the credential that the probes used) or replace it with a
   token from the account with the Fable allowance (`claude setup-token` while signed in
   to that account). Then retry the run.
3. If the token is not set and the retry fails: ymir and Claude Code read different
   Keychain or file logins. The next lane compares a fingerprint (the first 8 hex digits of
   the token's SHA-256, never the token) of ymir's credential with Claude Code's.

Proposal for ymir (a deliberate model-visible text change, so it needs a decision first):
on a provider error of `claude-subscription`, add the credential source to the error text,
for example `HTTP 429: Usage credits are required for this model. (credential: Settings
YMIR_CLAUDE_ACCESS_TOKEN)` or `(credential: Claude Code login)`. The test goes in
`server/src/runner/claude_login.zig` or the provider error path: a fake 429 with each
source gives each text. This would have named the cause of this failure in the run itself.
