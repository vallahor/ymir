# Highlight is always tree-sitter; no grammar means no colour

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

The client coloured codemode rows with a hand Lua tokenizer.

## Cause

User decision 2026-11-22: highlight always comes from tree-sitter, in every language.

## Fix

Remove hand lexers (ui/app/lua_highlight.zig). A language without an installed grammar shows plain text. On project open, detect the project's languages and offer the missing grammars, saying they help the harness (outline, symbols, refs) and the highlight.
