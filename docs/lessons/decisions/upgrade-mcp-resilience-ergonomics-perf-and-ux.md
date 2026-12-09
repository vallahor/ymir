# Upgrade MCP resilience/ergonomics and adopt perf and UX improvements

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

One failing MCP server kills all session MCPs, stdio stderr goes to /dev/null, remote errors are opaque, skills picker only triggers at prompt start, and cherry-picked/rebased worktrees are not auto-cleaned.

## Cause

User 2026-12-09 requested upgrading MCP resilience, mid-prompt skills, startup perf, and worktree cleanup and implementing them in Ymir.

## Fix

Implement: (1) per-server MCP startup isolation in server/src/mcp/servers.zig, bounded stderr ring buffer in stdio.zig, sanitized remote errors with Next step in protocol.zig/tools.zig, mcp.<server>.<tool> codemode namespace indexed in help(), and resources/skills over MCP support; (2) mid-prompt skill picker (/ and $) across local + ACP + MCP skills; (3) patch-id/cherry-pick worktree cleanup; (4) Antigravity startup perf and subagent continuity checks.

## Where

- `server/src/mcp/servers.zig`
- `server/src/mcp/stdio.zig`
- `server/src/mcp/tools.zig`
- `server/src/subagent/cleanup.zig`
