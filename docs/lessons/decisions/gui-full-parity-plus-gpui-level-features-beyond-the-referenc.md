# GUI: full parity plus GPUI-level features beyond the reference

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

User 2026-11-22: do everything missing in the GUI and go beyond the reference.

## Cause

ymui Zig lacks reference P1-P12 parts; GPUI has more control (key contexts, group hover, wheel-through popups, hoverable tips, refinements).

## Fix

Do all reference GUI gaps, then add beyond-reference ymui features: key contexts + typed keymap, group_hover/active, wheel-through occluder, hoverable tooltip, style refinement, anchored flip/snap, measured lists, debug capture/diff, roles. Method: microui context API, dvui concepts G1-G11, Clay layout. Parity regions keep the reference look.
