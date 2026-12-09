# Keep codemode as primary tool path and route or convert standalone tools to deliver optimal model responses

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Standalone tool calls outside codemode or raw bash wrappers return uncomposed, noisy, or multi-turn outputs that waste model turns.

## Cause

Direct tool paths and bash wrappers bypass codemode's composition, projection, and high-signal response shaping.

## Fix

User 2026-12-08: the goal is to practically never use standalone tooling outside codemode while keeping it as an option — and even convert/route direct tool calls through codemode so responses always reach the model in the highest-signal, fewest-turns form.

## Where

- `server/src/codemode/codemode.zig`
- `server/src/codemode/helpers.zig`
- `server/src/codemode/description.zig`
