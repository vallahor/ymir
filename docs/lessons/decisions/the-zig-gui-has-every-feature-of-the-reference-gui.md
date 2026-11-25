# The Zig GUI has every feature of the reference GUI

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

The Zig GUI (about 14k lines with ui/app) lacks most of the reference GUI (src/gui: 275 files, about 64k lines with tests).

## Cause

Earlier slices built a smaller GUI from the port doc and our own design.

## Fix

User decision 2026-11-22: clone all GUI features, look and behaviour of the reference GUI into the Zig GUI (code in Zig and in our own terms, no citations of the reference in code). Visible behaviour equal first; own improvements later.
