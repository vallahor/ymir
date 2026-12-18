# A type id from a marker struct must name its type

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

Keyed state of two different types under one element returned the same slot, and one value overwrote the other.

## Cause

Zig 0.18 may give one instance to equal generic structs that do not depend on their argument, so a `var` inside a marker struct is shared between types and its address no longer tells them apart.

## Fix

Make the marker depend on `T` (`pub const Target = T;`), keep a `var` in it, and `comptime assert(Marker.Target == T)`. See `type_id` in `ui/ymui/titan/state.zig`.
