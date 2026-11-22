# Client file search runs in the server, over the wire

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

A client (TUI, GUI) reads project files or server storage itself for @ mentions or file pickers.

## Cause

User decision 2026-11-22: with ymir on a cloud instance, the client must see the server's files, not the local machine's.

## Fix

- The @ file finder and every file picker call the server through an x-ymir/ wire method; the client links no finder.
- The server runs the search with the order fff > rg > own (see the search backends decision).
