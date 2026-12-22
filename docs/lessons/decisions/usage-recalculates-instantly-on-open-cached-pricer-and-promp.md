# Usage recalculates instantly on open (cached pricer) and prompt total cost updates event-driven plus throttled while subagents run

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Update prices button looked like manual recalculation ('14608 rows'), opening Usage lagged, and prompt $0.00 cost needs frequent updates without per-tick polling.

## Cause

DbPricer.breakdown runs up to 18 SQLite queries per usage_ledger row in usage_summary.summarize (no per-query model price cache), and subagent costs are not pushed while main session is idle.

## Fix

User decision (2026-12-08): (1) Opening the Usage screen must automatically recalculate with current prices with zero lag: cache (provider,model,rate_model)->?Price in memory per summarize/session_tree_cost call so recalculation is <1 ms; auto-refresh remote price catalog silently on TTL instead of cluttering Usage with Update prices. (2) Prompt status total cost updates event-driven on turn/usage/subagent events plus throttled (e.g. every ~5s) only while subagents run, never every UI tick.

## Where

- `server/src/spend/prices.zig`
- `server/src/spend/usage_summary.zig`
- `ui/app/pages/usage/UsagePage.zig`
- `ui/app/layouts/status/status.zig`
