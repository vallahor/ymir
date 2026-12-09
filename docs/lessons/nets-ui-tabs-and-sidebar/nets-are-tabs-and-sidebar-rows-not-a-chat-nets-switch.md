# Net runs show as workers, not a Chat/Nets switch

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

The GUI shows a top-level Chat | Nets switch above the tab bar; the Nets view gives no visual sense of what runs.

## Cause

Nets got their own top-level view instead of the tab model used for workers.

## Fix

User decision 2026-12-02: no Chat/Nets switch; everything is tabs. A net run is a worker: it shows in the sidebar row and the worker tab of a worker (state, progress, open ops); see nets-tab-removed-workers-show-net-state.md.
