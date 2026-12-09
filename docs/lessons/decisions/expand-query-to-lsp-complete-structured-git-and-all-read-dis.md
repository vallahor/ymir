# Expand query{} to LSP, complete structured Git, and all read/discovery helpers to shrink codemode

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Codemode teaches ~16 separate read/discovery tools (scout, lsp, grep, find, ls, outline, refs, where, region, db, lessons, search, transcript, git reads, procs), causing prompt bloat and cross-tool field confusion.

## Cause

User decision (2026-12-08): expand unified query{} to absorb LSP, complete read-only Git (better than git CLI), and all read/discovery helpers so codemode only teaches query{} + tools.read{} for inspection, focusing prompt quality on teaching great queries.

## Fix

Extend query{} with: (1) LSP (defs, refs, symbols with auto LSP + Tree-sitter fallback even on folders, hover, diagnostics); (2) complete structured Git reads (commits, changes/diff with staged/unstaged/range/hunks, blame with enclosing symbol, history, branches, tags, stashes, show, dir=); (3) files, matches, lessons/search, messages/transcript, decisions, procs. Shrink description.zig/help.zig to teach only query{} + tools.read{} for discovery.

## Where

- `server/src/subagent/query.zig`
- `server/src/scout/query.zig`
- `server/src/codemode/description.zig`
- `server/src/codemode/help.zig`
