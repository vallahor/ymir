# Unified Usage & Cost Analysis across Global, Project, and Session scopes with multi-provider pricing

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Usage and cost tracking only covers individual session files without global/project/session rollups, cache savings, cost-by-type breakdown, or fallback pricing for new models.

## Cause

server/src/spend/prices.zig only returns total USD from models.dev without LiteLLM fallback, proportional provider-reported reconciliation, summary pricing, or an indexed usage_ledger.

## Fix

User 2026-12-08: build unified Usage & Cost Analysis across Global, Project, and Session scopes (covering all providers, subagent subtrees, and summaries) with Cost/Tokens/Limits tabs, Cost by type, Cache savings, daily multi-provider chart, LiteLLM + models.dev live pricing with manual overrides, and proportional provider-reported cost reconciliation. Execute unified roadmap combining both audits after finishing active lanes and backlog.

## Where

- `server/src/spend/prices.zig`
- `server/src/store/ymir_db.zig`
- `server/src/providers/UsageSnapshot.zig`
