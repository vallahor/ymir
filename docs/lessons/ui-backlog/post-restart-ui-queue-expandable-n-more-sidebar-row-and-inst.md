# Post-restart UI queue: expandable +N more sidebar row and instant Model/Full access popups

- Created: 2026-12-09
- Updated: 2026-12-13
- Verified: 2026-12-13 (landed on main: clickable "+N more" / "Show less" pagination in `ui/app/layouts/sidebar/sidebar.zig`; Full access skips `palette_load` in `ui/app/app.zig` and Model refreshes asynchronously via `begin_palette_load_async` in `ui/app/services/link.zig`)

## Symptom

1) Sidebar '+N more' is static non-clickable text in ui/app/layouts/sidebar/sidebar.zig:2324-2336. 2) Clicking Model (~2s) or Full access (~1s) blocks the GUI thread before opening.

## Cause

1) PlainLine .rest .more has no click/pagination/filter handler. 2) ui/app/app.zig:6043 triggers synchronous ui/app/services/link.zig:2819 load_palette (7 sequential wire RPCs) on every Model click and first Full access click.

## Fix

1) Make '+N more' clickable to expand/paginate or filter active vs ended subagents. 2) Skip palette_load for Full access; open Model immediately from cache and refresh load_palette asynchronously off the UI thread.

## Where

- `ui/app/layouts/sidebar/sidebar.zig`
- `ui/app/app.zig`
- `ui/app/services/link.zig`
