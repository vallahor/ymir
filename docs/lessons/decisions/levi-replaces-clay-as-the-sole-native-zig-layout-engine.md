# Levi replaces Clay as the sole native Zig layout engine

- Created: 2026-12-18
- Updated: 2026-12-18
- Verified: not yet

## Symptom

Clay 0.14 C lacks weighted grow/shrink, `flex_basis`, `flex_wrap`, `align_content`, `space-*` justify, `align_self`, baseline alignment, margins, absolute insets, CSS Grid, intrinsic min/max-content sizes, and cross-frame layout caching, forcing full tree recomputation every frame.

## Cause

User decision 2026-12-18 (Decision 2 — layout): build a native Zig Taffy-level layout engine named Levi (`ui/ymui/levi/`), iterative and SoA with zero allocations per frame, and remove Clay completely once parity and performance baselines pass. Supersedes the earlier Clay usage note in `tui-and-gui-present-the-same-server-data-the-tui-uses-clay-a.md`.

## Fix

Implement Levi with full flex, block, absolute, intrinsic sizing, device-pixel snapping, and CSS Grid, validated against a Clay oracle and CSS conformance suite, plus layered caches (measure cache, layout cache, subtree cache, virtualization). Remove `ui/ymui/clay.zig`, the Clay dependency in `build.zig.zon`, the link step, its `THIRD_PARTY.md` row, and its license file in one commit after oracle and benchmark verification.
