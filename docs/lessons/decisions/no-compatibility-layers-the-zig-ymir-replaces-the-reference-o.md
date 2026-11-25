# No compatibility layers: the Zig ymir replaces the reference once it works

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Work spent on fallbacks or on the Zig client against the reference host.

## Cause

User 2026-11-22: only the user runs ymir; when the Zig ymir works, the user switches to it.

## Fix

No fallbacks, shims or compat code for the reference host or old state. The Zig client targets the Zig host; a gap against the reference host is not a bug to fix. Still kept: same names, same state layout, same wire schema, codemode text byte-equal (fine-tuned model).
