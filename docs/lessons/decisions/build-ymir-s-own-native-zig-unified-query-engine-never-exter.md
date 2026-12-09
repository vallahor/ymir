# Build Ymir's own native Zig unified query engine (never external dirsql)

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Discovery fragments across separate helpers and cannot compose files, AST, LSP, Git, configs, and logs declaratively.

## Cause

Separate helpers bloat the codemode prompt; external tools like dirsql shell out to Python/jq.

## Fix

User 2026-12-09: never use external dirsql; build Ymir's own 100% native Zig query{} engine (described in Ymir's own terms) unifying: SQLite/Ymir DB, lazy FS via in-process libfff_c 0.11.0 AI (ai_mode, classify_definitions, multi_grep, 5-stage fuzzy cascade, context, FileItem), native structured files (json, jsonl, sections, zon, toml, csv, masked key-only env), Tree-sitter AST + imports/callers with line_finder/fff fallback, LSP + check diagnostics, read-only Git (commits/diff/hunks/blame/status/branches/git_coupled/git_churn/symbol_history), logs/procs, and cross-source qid pipelines.

## Where

- `server/src/subagent/query.zig`
- `server/src/scout/query.zig`
- `server/src/search/fff.zig`
