# Separate element trees in one parent need at(@src())

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

Frame record identical after a begin/end to elements move, but ctx.duplicate_ids went from 0 to 1.

## Cause

Each elements.open tree starts at position 0; an unnamed root div gets its id from the position, so two trees (or a tree and a mount) in one parent make the same id.

## Fix

Give the root div of each separate tree .at(@src()) (or id/key), and compare ctx.duplicate_ids with the base in the frame dump, not only the record.
