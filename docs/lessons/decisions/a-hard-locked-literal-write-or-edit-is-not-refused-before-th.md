# A hard-locked literal write or edit is not refused before the run: follow the reference

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

For a literal tools.write{path='.git/...'} in ask mode Zig refused the whole script before the run (no card, no call ran); the reference shows the card 'Allow write?', then the hard lock refuses that one call.

## Cause

Zig prerun.zig:290-293 refuses a literal call that a hard lock blocks; the reference pre-run refuses only a policy Deny (policy.odin:363-372, lua_display.odin:24). User, 2026-11-26: 'segue a referencia'.

## Fix

Zig follows the reference for hard-locked write and edit calls: no pre-run refusal; the card comes; the hard lock refuses the call at run time with the reference text. The write to .git/ never happens on either side. The earlier approved pre-run refusals (inline-code bash, hard-lock reads) are not changed by this order; the lane lists their both-binary outputs for the user. Policy change: independent review before the merge.
