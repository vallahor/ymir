# Titan enables composable design systems with keyed state

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

The legacy `ui/ymui/kit/` component folder closed looks in core (`StyleId`), encoded only colors in `Look`, coupled variants to core styles, lacked named parts/slots, used hand-picked numeric state slots, and mixed Ymir-specific widgets with generic ones.

## Cause

User decision 2026-12-18 (Decision 4 — design systems): Titan must allow any team to build its own design system on top of Titan without editing Titan itself — defining custom tokens, variants, data-driven recipes, and composed components with retained state reused across the app.

## Fix

Make design systems comptime Zig types over three-level tokens (primitive, semantic, component), recipes (`variant x size x state -> full style`), named parts and replaceable slots, headless behaviors in `titan/base/`, scoped overrides, and retained state keyed by element id path and state type (no numeric slots). Build Ymir's own components in `ui/app/components/` strictly on top of Titan.
