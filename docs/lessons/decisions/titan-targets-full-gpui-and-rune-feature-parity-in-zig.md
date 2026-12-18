# Titan targets full GPUI and Rune feature parity in Zig

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

The Zig GUI and `ui/ymui` lacked several framework, layout, motion, theming, testing, and cross-platform capabilities needed for a modern desktop workbench on macOS, Windows, and Linux.

## Cause

User decision 2026-12-18 (Decision 3 — full feature set): Titan must match the full functionality and flexibility of GPUI and Rune (core, components, layout, motion, theming, testing) at equal or better performance on macOS, Windows, and Linux, while keeping 100% native Zig and keeping SDL3 in L0 for now. `gpui-component` is used only as a secondary reference where Rune has no equivalent.

## Fix

Scope Titan and core work packages to match GPUI and Rune behavior (written in our own terms with zero copied code), preserve zero allocations per frame, support both GUI and TUI, and deliver cross-platform SDL_GPU rendering, text shaping, IME, accessibility, and fast headless/live test tooling.
