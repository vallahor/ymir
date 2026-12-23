# A session is a page and the sidebar is a layout

- Created: 2026-12-23
- Updated: 2026-12-23
- Verified: not yet

## Symptom

Dock, terminals and diff options of one session show in another session.

## Cause

One copy of the state was in `App`, and a switch moved values in and out by hand.

## Fix

User decision 2026-12-23: the sidebar is a layout, a session is a page, and each page has its own
context. The structure is a part of Titan for all apps (`titan.route`), and the compiler keeps it.
The sidebar is only at the left or right window edge. Floating panels belong to their session.
Subagent tabs use the dock and terminals of the session; position, diff and draft stay per tab.

The user also chose:

- Refuse the 25th terminal and say why. Never end a live terminal to make a place.
- A restart opens the last page, or home if the session is gone.
- Back and Forward are keys and the side buttons of the mouse only, with no buttons on screen.
