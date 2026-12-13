# Access is free by default: no sandbox, no per-tool confinement, one critical set

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

The policy and sandbox code (about 29k lines with tests) blocked reviews and lanes: per-tool root checks, several secret floors, trust gates; a review found a skipped secret check and an inert keychain entry.

## Cause

ymir confined reads and writes inside every tool and layered several policy floors, while the market keeps reads open and limits only secrets, writes and network, mostly around the shell.

## Fix

User decision 12-10: remove the sandbox and about 99% of the policy code. Keep one module with the critical set only (the secret floor, a short destructive-action list), active by default, plus a user-scope allow/ask/deny rule list and a full-access switch. Sandbox around run{} only if cheap; default off. Native tools are never routed through a sandboxed shell.
