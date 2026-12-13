# Bloat cuts in codemode keep what helps the model understand codemode

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

Cut 3 of the bloat audit (focus, guide, notes, keeper, keepwarm, cache_watch, hints; about 18k lines) can remove text the model uses to learn codemode.

## Cause

Size alone does not show which nudges help the model; next-step hints and error-as-prompt texts teach the codemode surface.

## Fix

User 2026-12-10: do not cut so much that the model has a harder time with codemode. Keep next-step hints, error-as-prompt texts, help and contract. Cut a model-facing nudge only as one bench arm (opus high, 5 runs), and land it only if the bench is not worse. Host-only code with no model text (keepwarm, cache_watch, focus false positives on read-only lanes) can go by the normal checks.
