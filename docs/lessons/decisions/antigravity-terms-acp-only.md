# Keep Antigravity credentials and turn execution inside agy

## Symptom

Quota and model discovery need account-specific data. Treating the subscription as a generic
provider would put both the data access and the tool loop outside the licensed runtime.

## Cause

The Google Antigravity Additional Terms (reviewed 2026-12-04 and re-checked 2026-12-20 against
Section 6 and the official FAQ) permit third-party UIs over unmodified `agy acp`, tool or subagent
use, and supported customizations including MCP. Wrapping `agy -p` (print mode) for turns inside a
third-party coding agent is not supported under consumer plans and risks suspension under Section 6.
They also forbid using entitlements or OAuth credentials outside the official runtime, modifying or
bypassing it, using it as a raw model proxy, and sharing or pooling entitlements across users.

## Fix

Route Antigravity turns exclusively to the unmodified `agy acp` agent (never `agy -p`), with ymir
tools exposed through MCP. Ask the same user's official CLI for read-only quota and model metadata
(`agy usage`, `agy models`). Never import Google tokens, call quota or model endpoints with agy
credentials, rotate users, or run a ymir inference loop on top of agy completions. This ruling
concerns Antigravity, not other subscription products.
