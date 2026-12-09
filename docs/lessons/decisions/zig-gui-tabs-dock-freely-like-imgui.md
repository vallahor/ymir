# Zig GUI tabs dock freely like imgui

- Created: 2026-12-01
- Updated: 2026-12-01
- Verified: not yet

## Symptom

F11: which tabs drag between splits and what the target pane shows (the reference reorders inside one strip only: src/gui/app_tab_order.odin:126,153).

## Cause

User 2026-12-01: every tab and every pane must be free as in imgui. Correction the same day: "INCLUSIVE O SIDEBAR, tem que ser tudo livre e ter uma forma de salvar os layouts".

## Fix

Every tab (Main, workers, diff, files, terminals, images, plan) can be dragged; drag shows drop hints; a drop joins another tab strip, splits a pane (left, right, top, bottom), or becomes its own window. The sidebar is a dockable panel too: nothing is fixed. The user can save a layout by name and load it again (saved layouts). This differs from the reference by user decision.
