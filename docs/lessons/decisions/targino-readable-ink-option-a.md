# Targino readable ink: option A

- Created: 2026-12-22
- Updated: 2026-12-22
- Verified: not yet

## Symptom

Which colors make the primary button label and the links readable in the Targino theme?

## Cause

The label had 2.60:1 at rest and 1.43:1 while pressed, and accent text had 3.42:1. The
minimum for text is 4.5:1.

## Fix

User decision 2026-12-22, option A: the label on the accent fill is `#ffffff`, the pressed
fill is `#7d4351`, and links and names use `#c07585`. The accent fill stays `#995464`.
