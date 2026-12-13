# The GUI lives in the ymir repo again; restart builds ymir, restart gui adds the GUI

- Created: 2026-12-11
- Updated: 2026-12-11
- Verified: not yet

## Symptom

The GUI in its own repo broke at each ui/client change (ymir tests never compiled it) and TUI and GUI logic was written twice.

## Cause

User decision 2026-12-11: move the GUI back into the ymir repo.

## Fix

ymir holds the GUI again. `zig build restart` builds and restarts only `ymir` (server and TUI); `zig build restart gui` also builds and restarts the GUI. What TUI and GUI both need moves into one shared library so a feature is written once. This replaces the earlier decision that the GUI lives in a separate repo.
