# Segment model-facing prompts strictly by role and capability (never leak inapplicable commands)

- Created: 2026-12-12
- Updated: 2026-12-12
- Verified: not yet

## Symptom

Main got 'MUST end work with done{}' from shared TAIL and failed at runtime; read-only roles (oracle/reviewer/eval/summarizer) got edit/write/claim combos; subagents got duplicate done{} lines; main got parent/orchestrator syntax.

## Cause

server/src/codemode/description.zig and prompts/codemode.zig shared monolithic HEAD, DELEGATE, TAIL, and SUBAGENT_TAIL blocks across roles with different permissions and contracts.

## Fix

User decision 2026-12-12: strictly segment prompt sections by role and active capability. Only roles that can call done{} (subagents, orchestrators — never main, never oracle) see done{}; only main sees workflow.start/deliver{}; only orchestrator sees workflow.run; only write-capable roles see edit/write/Refactor combos; claim{} appears only where parallel lanes exist; never duplicate a rule across REPORT_HELPER and TAIL.

## Where

- `server/src/codemode/description.zig`
- `server/src/prompts/codemode.zig`
- `server/src/prompts/system.zig`
- `server/src/prompts/roles/oracle.txt`
