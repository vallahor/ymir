# Bring all Git read and write operations into codemode as typed native Zig helpers

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Models fall back to tools.bash{command='git ...'} for commit inspection, staged diffs, and all Git mutations (add, commit, cherry-pick, merge, tag, switch, etc.).

## Cause

git{} only covered a subset of read-only operations (lacking staged=true and rev-parse) and no typed native helper existed for Git mutations, while description.zig explicitly pointed models to tools.bash for git diff --cached and git commit/merge.

## Fix

User 2026-12-09: implement both (A) complete native read-only Git (staged=true in git{} and query{from='diff'}, rev_parse/tags/stashes, clearer prompt removing bash git escapes) and (B) full typed native Git operations in codemode with closed Zig enums, structured returns, and PolicyGate integration, so models do not need tools.bash for git.

## Where

- `server/src/codemode/helpers.zig`
- `server/src/codemode/description.zig`
- `server/src/codemode/help.zig`
- `server/src/codemode/hint.zig`
- `server/src/scout/git_query.zig`
