# Post-bench queue: compaction-resilient compact lesson auto-surfacing (n=2, no hide)

- Created: 2026-12-07
- Updated: 2026-12-07
- Verified: not yet

## Symptom

Project lessons or user constraints surfaced early disappear after context folding if deduplicated per session.

## Cause

Hiding a surfaced memory after first display fails when folding drops earlier turns; n=1 misses rank-2 rules; full text costs 2-4x tokens.

## Fix

- Bench compact auto-surfacing on fast deterministic fold window sims + short LLM bench: 1-line 'subject — summary', top n=2, dedupe_key slot guard, NO post-first-show hide.
- Keep automatic agent memory personal/session-scoped; shared project rules stay human-curated docs/lessons/skills.
- Evaluate optional MCP Skills Extension (SEP-2640) progressive adapter + digest refresh for Ymir skills.

## Where

- `server/src/agent/keeper.zig`
- `server/src/lessons`
