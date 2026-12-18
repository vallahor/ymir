# EnumFieldStruct optional fields need a typed null default

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

`PartOverrides` and `PartSlots` built with `std.enums.EnumFieldStruct` did not accept `.{}`, or the default did not coerce.

## Cause

`EnumFieldStruct(E, ?T, default)` takes the default as a value of the field type; a bare `null` has type `@TypeOf(null)`, not `?T`.

## Fix

Pass `@as(?T, null)` as the default, so every field is optional and an empty literal changes nothing.
