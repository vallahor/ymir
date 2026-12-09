# Use codepoint/codepoints instead of rune/runes in Zig code

- Created: 2026-12-01
- Updated: 2026-12-01
- Verified: not yet

## Symptom

Zig code introduced identifiers like PILL_RUNES_MAX, runes, or hidden_rune carried over from Go/Odin vocabulary.

## Cause

Translating reference Odin identifiers literally instead of using Zig Unicode terminology.

## Fix

Use codepoint/codepoints (for example PILL_CODEPOINTS_MAX, codepoint_count, hidden_codepoint) for u21 Unicode scalar values in Zig code.

## Where

- `ui/app/WorkerProfiles.zig`
