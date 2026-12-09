# Unify generic SQLite and repository/AST queries under query{}

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Agents fall back to raw SQL db{} (prone to syntax/schema errors) and multi-turn grep+read+Lua loops (with spills and hand-written parsers) across code, Markdown, YAML, JSON, and TOML.

## Cause

User decision (2026-12-08): unify DB queries and repository/AST queries under a single declarative query{} surface (with db= for any SQLite DB and path= for repo/fs/AST), teach the model cleanly in prompt/help without dumping tree-sitter grammars into context, then measure turn/token savings.

## Fix

Unify into one declarative query{} DSL (from, where, select, group, agg, order, limit, offset, format, partial results + continue/refine handles): (1) generic SQLite via db= (read-only schema/FK introspection + Ymir entities); (2) repo/AST backend absorbing scout (fff + parallel parse + universal entities files/symbols/calls/strings/comments/imports/headings/code_blocks/links/pairs across all grammars, on-demand ast with node recovery, cloneable handles).

## Where

- `server/src/subagent/query.zig`
- `server/src/scout/query.zig`
- `server/src/codemode/help.zig`
