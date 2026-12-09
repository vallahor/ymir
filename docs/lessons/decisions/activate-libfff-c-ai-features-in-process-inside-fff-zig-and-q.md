# Activate libfff_c AI features in-process inside fff.zig and query{} instead of external fff-mcp

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Ymir ships libfff_c 0.11.0 in-process but leaves ai_mode=false, classify_definitions=0, before/after context=0, and does not bind fff_multi_grep_ex or reuse FileItem metadata for query{}.

## Cause

fff-mcp's AI improvements are built on the same libfff_c 0.11.0 core; running external fff-mcp would duplicate the in-memory index, add IPC overhead, and compete with query{} in the codemode prompt.

## Fix

In server/src/search/fff.zig and query{}: (1) enable ai_mode=true, (2) wire classify_definitions (1=classify, 2=definition_only, 3=usage_only) for fast non-Tree-sitter/non-LSP fallback on defs/refs, (3) bind fff_multi_grep_ex for single-pass Aho-Corasick multi-pattern search, (4) add 5-stage fuzzy typo-resistant fallback cascade when exact defs/matches return 0 hits, (5) support configurable & small-result auto-expanded before/after context lines, and (6) serve query{from="files"} metadata (size, mtime, git_status, frecency, is_binary) directly from fff's in-memory FileItem index.

## Where

- `server/src/search/fff.zig`: `VERSION`, `CreateOptions`, `Api`, `Index`
