# Retire 'worker' completely: use 'agent' (top-level) and 'subagent' (child) everywhere

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Remaining 'worker' terms in prompts (description.zig Form.worker, roles/worker.txt, help.zig), mail prefixes ([ymir_worker ...]), UI labels (SubagentProfiles, dock, @worker:), wire/schema, and filenames confuse users and models.

## Cause

Legacy 'worker' naming remained across 225 non-test files after SURFACE moved top-level calls to agent.* and subagent.*.

## Fix

User decision (2026-12-08): no 'worker' concept remains; use 'agent' for top-level runs and 'subagent' for child runs everywhere (prompts, enums, mail, UI, wire, filenames, internal symbols). Execute in 2 clean passes after the current wave integrates: (1) external surface, prompts, UI, schema; (2) internal renames and filenames (keep purely OS-thread names like github_worker/pool_worker distinct if technical).

## Where

- `server/src/codemode/description.zig`
- `server/src/agent/roles/worker.txt`
- `ui/app/pages/settings/SubagentProfiles.zig`
