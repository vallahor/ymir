# Keep Antigravity credentials and turn execution inside agy

## Symptom

Quota and model discovery need account-specific data. Treating the subscription as a generic
provider would put both the data access and the tool loop outside the licensed runtime.

## Cause

The Google Antigravity Additional Terms (reviewed 2026-12-04, re-checked 2026-12-20 and
2026-12-24 against the published Terms of Service and FAQ) explicitly permit running the
unmodified Antigravity runtime through its supported interfaces: wrapping it with a third-party
UI via `agy acp`, calling it as a tool or subagent from another harness, running `agy -p`
headless mode, and configuring it through supported customization mechanisms (custom agents, MCP
servers, skills, rules, hooks, plugins, and prompt extensions). They forbid using entitlements or
OAuth credentials outside the official runtime, modifying or bypassing it, repurposing the
Antigravity harness as a raw model proxy for an external agent loop or inference backend, and
sharing or pooling entitlements across users.

The current Terms also state that certain consumer third-party models (for example, Anthropic
Fable 5 and 5.1) require the account telemetry toggle to be enabled for 30-day safety retention
(ineligible for ZDR) and are subject to the model provider's commercial terms. `enableTelemetry`
is stored on the account rather than in `settings.json`, while Ymir currently passes
`--disable-telemetry` on launch (`server/src/backend/products.zig`).

## Fix

Route Antigravity turns exclusively to the unmodified `agy acp` agent so `agy` owns the turn
loop, with ymir tools exposed through MCP (`codemode`) and per-session CLI settings in
`antigravity-cli/settings.json`. Ask the same user's official CLI for read-only quota and model
metadata (`agy usage`, `agy models`). Never import Google tokens, call quota or model endpoints
with agy credentials, rotate users, or run a ymir inference loop on top of agy completions. If
consumer third-party models require telemetry enabled, make `--disable-telemetry` opt-out rather
than altering the runtime. This ruling concerns Antigravity, not other subscription products.
