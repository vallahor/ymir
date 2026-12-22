# Chat scroll jumps to stale offset and expanded script state resets across session or subagent switches

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

User 2026-12-08: returning to main jumps chat scroll to an old history position; expanding a script ('show') and switching to another session or subagent and back resets the chat expanded state.

## Cause

Choices saves raw line/row indices (last_first, cursor, open/groups/output bitsets) and relative turn_folds_open instead of item-id anchors; .auto 200-item reloads shift indices, exchange() drops last_row_ids, and session_panel_keeps (cap 64) evicts FIFO (index 0) without LRU promotion.

## Fix

Queued lane (UI-CHAT-STATE-KEEP): key scroll anchor and open/fold/script-show states by stable item_id (plus anchor-relative offset and follow-tail flag), promote reused entries in session_panel_keeps to LRU (and never evict the active root session), and add regression tests for main -> subagent/other-session -> main with new items arriving in between.

## Where

- `ui/app/app.zig`
- `ui/app/pages/chat/timeline/timeline_view.zig`: `Choices`, `restore_scroll_anchor`
