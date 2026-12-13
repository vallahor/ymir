# Post-bench queue: zero-leak credential vault, host approval, and streaming redaction

- Created: 2026-12-07
- Updated: 2026-12-13
- Verified: 2026-12-13 (landed on main in `server/src/vault/`: AES-GCM + AAD in `crypto.zig`/`store.zig`, opaque handles and host/placement egress approval in `handles.zig`/`egress.zig`, 2-layer streaming and multi-form redaction in `redact.zig`, and chained subagent grants in `grants.zig`)

## Symptom

Subagents using API tokens via raw env/args risk leaking secrets into model context, logs, errors, or echoed HTTP responses.

## Cause

Passing raw secret strings into agent execution instead of opaque handles injected at egress with host/placement policy.

## Fix

- Encrypt secrets with AES-GCM + AAD bound to purpose and owner/context.
- Use opaque credential handles; inject at egress after human-approved allowedHosts (default empty) and fillPlacement (default headers-only).
- Add 2-layer redaction: streaming echo redaction (chunk-safe) + run log/error/output redaction across raw/URL/form/JSON/base64 forms, with weak-secret standalone guard.
- Evaluate chained subagent profile grants (live intersection with parent chain, fail-closed on revoke/expiry).

## Where

- `server/src/vault/root.zig`
- `server/src/vault/crypto.zig`
- `server/src/vault/store.zig`
- `server/src/vault/handles.zig`
- `server/src/vault/egress.zig`
- `server/src/vault/redact.zig`
- `server/src/vault/grants.zig`
- `server/src/policy/gate.zig`
- `server/src/sandbox`
