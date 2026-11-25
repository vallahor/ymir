# Zig GUI: no git/jj views, full-window settings, main tab + '+', click-to-open pinnable worker tabs

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

What of the reference GUI to clone, and where it differs.

## Cause

User decisions 2026-11-22.

## Fix

No git/jj views (only the diff view). Settings take the whole window. Tabs: only the main tab is permanent, a '+' right after it opens a menu of views (diff, others). A worker tab opens only on a click on a worker and can be pinned (unpinned = preview, replaced). Split: same rules; tabs drag into the split. Full text: store gui_user_decisions_1.
