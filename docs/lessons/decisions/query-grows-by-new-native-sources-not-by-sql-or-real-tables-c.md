# query{} grows by new native sources, not by SQL or real tables; codemode shrinks to what is needed

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

Main proposed a SQL string over SQLite virtual tables after the user cited dirsql.

## Cause

dirsql is a reference for the idea only (user 12-10).

## Fix

query{} stays: the host converts from/where/select/order/limit/to/paths=qid into native tool calls (fff-ai, git, tree-sitter, LSP, parsers, obs). Extend it to processes, stat/listing, disk, ports, jobs, lines and ymir state; every read helper whose facts a source gives leaves the model-visible surface. Effects and waits stay.

## Where

- `server/src/runner/coordination.zig`
- `server/src/scout/repo_query.zig`
- `server/src/runner/obs_query.zig`
