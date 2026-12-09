# Worker timeline clips last tool item behind bottom status bar and cannot scroll further down

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

User 2026-12-06 (uploaded_media_1796574245268.jpg): in worker view with expanded Work block ('Hide Work · 5 tools'), the 5th tool row is clipped behind the bottom status bar ('Requesting', model/tokens footer) and the user cannot scroll further down.

## Cause

Queued for later per user ('deixe na fila pra depois', after workflow/SURFACE finishes). Likely scroll max-offset or bottom padding/viewport height excludes or overlaps the worker footer bar.

## Fix

Later GUI lane (WORKER-SCROLL-BOTTOM): inspect worker timeline scroll container bottom inset/padding and max_scroll calculation so the last expanded tool row scrolls fully clear of the bottom status bar; add a GUI layout/scroll regression test.
