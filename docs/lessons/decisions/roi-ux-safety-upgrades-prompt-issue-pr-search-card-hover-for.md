# ROI UX/safety upgrades, prompt # issue/PR search, card hover, force_stop, and table selection fix

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Selecting the last Markdown table row jumps to the heading below; cards lack multi-issue/PR hover and clean preview truncation; prompt lacks # issue/PR search; rewind lacks case-only safety.

## Cause

User 2026-12-09 approved item 1, prompt issue/PR search, all ROI items plus MCP force_stop (no pop-out threads), and reported the table selection bug.

## Fix

Fix Markdown table selection hit-testing; add card display polish + multi-issue/PR hover popover, prompt # search (title/text/number), Waiting-on-you alerts, case-only rewind safety, background-process preservation on edit/rewind, and external MCP force_stop. Skip pop-out threads.

## Where

- `ui/app/pages/chat/timeline/timeline_view.zig`
- `ui/app/layouts/overlays/card.zig`
- `server/src/backend/mcp_server.zig`
