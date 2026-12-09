# Every GUI tab and panel docks and floats like imgui, the chat too

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

DK1 docks only three panels (sidebar, chat, views); DK2 keeps the chat in the main window.

## Cause

User 2026-12-02: 'todas, EH IGUAL O IMGUI, o gui fica livre pra posicionar aonde quiser' and 'sim' to the chat as its own window.

## Fix

Each tab (main chat, worker, diff, file, terminal, views, sidebar) is its own dock panel: it can join a strip, split a pane or float in its own OS window. The chat can float as well. Extends lesson zig-gui-tabs-dock-freely-like-imgui.
