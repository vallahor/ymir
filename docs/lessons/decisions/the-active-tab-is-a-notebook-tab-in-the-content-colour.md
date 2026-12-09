# The active tab is a notebook tab in the content colour

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

Lane TB drew the active tab as a floating pill with four rounded corners; the user rejected it.

## Cause

User 12-02: the active tab joins its content: round top, square bottom, down to the strip bottom, with feet (reference src/gui/app_tabs.odin:285-538). Targino tab colour = content bg #121112. Approved: tb2-tabs-s1.png of lane yw_1685c1b11738f451.

## Fix

Keep the notebook tab in every strip (main, dock, views). Targino tab_active = content background; the strip stays #191319. Inactive tabs have no box.
