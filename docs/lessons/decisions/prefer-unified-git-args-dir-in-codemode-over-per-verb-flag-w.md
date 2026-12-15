# Prefer unified git{args={...}, dir?} in codemode over per-verb flag whitelists

- Created: 2026-12-15
- Updated: 2026-12-15
- Verified: not yet

## Symptom

git.<verb> rejected valid git flags (e.g. git.show --format=%ct %h) due to per-verb flag whitelists and bloated the codemode prompt with 25 verbs and dozens of fields.

## Cause

User 2026-12-15: maintaining closed flag whitelists per git verb causes avoidable errors and prompt complexity when git CLI accepts standard argv directly.

## Fix

Expose git{args={...}, dir?} (and array call git{'show', ...}) as the primary codemode git interface, passing safe flags directly via argv with closed-enum subcommand risk classification and PolicyGate enforcement (blocking confinement escapes like -c/--git-dir/--work-tree/-C and gating mutating/network/destructive flags). Keep git.<verb> as compatibility aliases without restrictive safe-flag whitelists.

## Where

- `server/src/git/ops.zig`
- `server/src/codemode/description.zig`
- `server/src/codemode/surface.zig`
