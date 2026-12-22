# Standalone Usage screen layout, bar-chart footer icon, and prompt status total cost with main/subagent hover

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Usage was inside Settings with wrong chart/bars, sidebar footer showed stopwatch '$1.05', and prompt status bar showed '$0.00'.

## Cause

Usage lived inside Settings instead of standalone; footer used .timer + $; BackendDriver wrote estimates to estimated while status.zig read only stats.cost without subagents.

## Fix

User 2026-12-08: (1) Usage is a standalone screen (not Settings): compact top bar (Usage/scope/provider; 24h|7d|30d|90d, Cost|Tokens|Limits, refresh, X), 2-col hero (total + providers left; multi-series Daily cost area/line chart right), horizontal Totals strip, slim rounded Cost-by-type bar with formatted $ legend/tooltips, Breakdown table (Model|Day). (2) Sidebar footer uses a 3-bar chart icon only (no stopwatch, no $). (3) Prompt status cost shows TOTAL (main + all subagents, incl. estimates); hover shows Main vs Subagents.

## Where

- `ui/app/pages/usage/UsagePage.zig`
- `ui/app/layouts/sidebar/sidebar.zig`
- `ui/app/layouts/status/status.zig`
- `server/src/runner/backend_driver.zig`
- `server/src/wire/protocol.zig`
