# Sidebar icons and tree: role shapes, connected tree lines, equal worker row insets

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

Lesson 206 named reviewer eye and oracle glasses; worker rows had less room above the name than below the state line, and fills touched.

## Cause

User decisions 2026-12-04 (role icons, connected tree) and 2026-12-05 (#9775 insets and gap).

## Fix

Session pyramid; supervisor diamond; worker square; reviewer circle; oracle triangle; status changes color only. Tree: one .faint line from under the parent icon ink past the children; a tick into each child icon ink (triangle ink_half x 7.45/24); children indent 14 px; icon on the name line, detail under it. Worker row: fill top to cap top == last baseline to fill bottom (1 physical px, s1/s2); Sizes.worker_gap parts worker rows, the tree line runs through it. No child badge chosen.

## Where

- `ui/app/layouts/sidebar/sidebar.zig`
- `ui/gui/tab_paint_test.zig`
