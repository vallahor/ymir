# GUI diff colors: light red/green tint, solid sign bar, syntax colors kept readable

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

Diff lines in the chat and the Diff panel use red/green backgrounds so strong that the syntax colors are almost unreadable.

## Cause

User 2026-11-29: wants a new red and green that mark the change without hurting the syntax highlight.

## Fix

Line background: theme red/green at about 10-14 % alpha; '-'/'+' sign and a 2-3 px left bar in the solid color; changed words at about 25-30 % alpha; every syntax color keeps a contrast ratio of at least 4.5 on both tints. One token set for the chat and the Diff panel. A difference from the reference approved by the user.
