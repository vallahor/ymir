# Payload length is not the cost; judge payload lines by the tokens and time they save

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Main told the SURFACE design lane to keep the payload short so each line earns its tokens; user 12-06: the problem is not spending tokens on the payload, it is the tokens and time they will save.

## Cause

Payload tokens are small and cached; wrong calls, redo rounds and re-reads cost far more.

## Fix

Do not trim descriptions, guides or role texts for length. A line stays when bench shows it saves end to end: first-delivery pass, main-model rounds, total task tokens, wall time. Remove a line only when the bench shows it does not help.
