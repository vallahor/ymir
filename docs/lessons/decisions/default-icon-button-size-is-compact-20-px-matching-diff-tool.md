# Default icon button size is compact 20 px (matching diff toolbar segment) across the GUI

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Toolbar and panel icon buttons show visible size disparities (e.g. diff toolbar stacked/split 20 px next to wrap/ws/tests/tree 24 px, plus mixed 22/24/26/28 px icon buttons across screens).

## Cause

Call sites pass ad-hoc IconButton.fixed sides (20, 22, 24, 26, 28) instead of one unified compact default.

## Fix

User decision (2026-12-08, screenshot of diff toolbar): the default icon button size across Ymir GUI must be the compact 20 px size of the left stacked/split button (diff_view Sizes.PIXELS.segment = 20). Audit all IconButton call sites across ui/ymui and ui/app (toolbars, strips, headers, footers, panels) and unify disparate icon button sizes to this consistent default.

## Where

- `ui/app/pages/diff/diff_view.zig`
- `ui/ymui/kit/icon_button.zig`
