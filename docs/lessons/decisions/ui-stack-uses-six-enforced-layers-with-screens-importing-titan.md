# The UI stack uses six enforced layers with screens importing Titan

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

Screens in `ui/app/` mixed direct `ymui` core imports, generic kit components, and app-specific widgets without layer boundaries, making component reuse and framework evolution fragile.

## Cause

User decision 2026-12-18 (Decision 1 — layers): enforce a strict bottom-up six-layer UI stack across both GUI and TUI:
- L0 Platform (`ui/gui/`, `ui/tui/`): SDL3 window, input, renderer, fonts, a11y bridge, headless runner (imported by app entry points only).
- L1 Core (`ui/ymui/` core files): `Context`, ids, events, focus, render command contract, text wrap/edit, scroll, state slots, zones (imported by Titan only).
- L2 Levi (`ui/ymui/levi/`): pure native Zig layout engine (imported by Core and Titan).
- L3 Titan (`ui/ymui/titan/`): headless behaviors, design-system machinery, generic components, subtree cache, virtual lists, testing engine (imported by design systems and `ui/app/`).
- L4 App components (`ui/app/components/`, recommended not required): Ymir's own design system built solely from Titan; move a widget here once two screens share it.
- L5 Screens (`ui/app/`): Ymir layouts, pages, and state (imported by app entry points only).

## Fix

Enforce layer import rules in a native Zig build check run under `zig build check`. Migrate `ui/app/` so screens import only `titan` (via `ui/ymui/titan/root.zig`) and `ui/app/components/`, with zero direct `ymui` imports.
