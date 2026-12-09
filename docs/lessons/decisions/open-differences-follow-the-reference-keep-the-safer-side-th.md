# Open differences: follow the reference, keep the safer side, then make it fast

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

Five user decisions were open on 2026-11-25: scout watch mask, git outside the sandbox, per-file policy check in search, MCP stdio in the sandbox, the root of checks.json and the global policy.

## Cause

User 2026-11-25: 'siga a referencia e o que for mais seguro, sempre focando em performance.'

## Fix

Reference by default; the safer side stays as an approved difference; its cost gets a speed lane. 1 Watch mask: KEEP. 2 git: reference route + 4 hardenings (dir in a policy root, show passes the read check, blame --no-textconv, no repo filters). 3 Search per-entry policy check: KEEP. 4 MCP stdio: stays sandboxed; lane for stderr + network setting. 5 checks.json and global policy root: as the reference. Detail: PLAN.md of 2026-11-25, entry 20:12.
