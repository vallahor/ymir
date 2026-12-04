# Keep Antigravity credentials and turn execution inside agy

## Symptom

Quota and model discovery need account-specific data. Treating the subscription as a generic
provider would put both the data access and the tool loop outside the licensed runtime.

## Cause

The Google Antigravity Additional Terms supplied by the user on 2026-12-04 permit third-party
UIs over ACP, headless CLI use, tool or subagent use and supported customizations including MCP.
They forbid using entitlements or OAuth credentials outside the official runtime, modifying or
bypassing it, using it as a raw model proxy, and sharing or pooling entitlements across users.
Violations can suspend access.

## Fix

Route Antigravity turns to the unmodified `agy acp` agent, with ymir tools exposed through MCP.
Ask the same user's official CLI for quota and model metadata. Never import Google tokens,
call quota or model endpoints with agy credentials, rotate users, or run a ymir inference loop
on top of agy completions. This ruling concerns Antigravity, not other subscription products.
