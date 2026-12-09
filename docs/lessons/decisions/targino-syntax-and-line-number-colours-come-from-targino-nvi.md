# Targino syntax and line number colours come from targino.nvim

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

In the Zig GUI file view the line numbers are bright, and syntax colours have few groups: operators (=, ==, not, ~=) and punctuation (;) have no colour of their own.

## Cause

User 12-02: line numbers and syntax colours must look like the user's Neovim with targino.nvim, whose tree-sitter theme has many more capture groups.

## Fix

Take the values from targino.nvim (~/.local/share/nvim/site/pack/core/opt/targino.nvim/lua/targino/init.lua: LineNr #493441, CursorLineNr #a1495c on #291C28, and its @capture groups). Map tree-sitter captures with dotted fallback like Neovim (@keyword.operator -> @keyword).
