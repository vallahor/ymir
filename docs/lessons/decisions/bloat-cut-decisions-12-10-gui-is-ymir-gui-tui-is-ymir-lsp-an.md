# Bloat cut decisions 12-10: GUI is ymir-gui, TUI is ymir; LSP and pr/issue leave; MCP and fff stay

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

Bloat audit yw_ed2d8c997c3b7e67 proposed cuts that touched earlier user decisions.

## Cause

User 2026-12-10 answered each conflict.

## Fix

GUI stays as binary ymir-gui; TUI becomes ymir, a terminal agent like OpenCode. fff stays mandatory (fff AI mode; lesson 1). Vault: pending explanation (MCP HTTP egress uses it). Delete server/src/lsp; MCP stays (not integrated yet). Native workflow strategies become a short intro plus a Lua guide. pr{}/issue{} leave codemode (external tools). A native plugin only for work beyond codemode+harness, and only when used.

Superseded for the desktop GUI by the-desktop-gui-is-rebuilt-in-rust-on-rune-in-gui.md (2026-12-16).
