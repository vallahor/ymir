# Live sample root causes of GUI freezes and 22% server CPU: sync poll_subagent_diffs + mid-frame atlas SDL_UpdateTexture

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Ymir GUI feels slow and freezes even with plenty of free CPU; main ymir-server runner burns ~22.5% CPU continuously.

## Cause

macOS sample of live GUI+runner: (1) 51.4% of GUI main thread frozen in sync link.poll_subagent_diffs calling full vcs/diff + Tree-sitter highlights (100% of runner's 22% CPU) just for +N/-M counts; (2) 3.5% in sync usage_summary; (3) 28% of render in mid-frame SDL_UpdateTexture Metal flushes.

## Fix

1) Add lightweight stats-only (no Tree-sitter, no patch body, git --numstat) diff count mode and stop running full vcs/diff + highlights for sidebar counts; move background polls (subagent diffs, usage) off blocking GUI main-thread waits. 2) Fix glyph atlas thrashing / mid-frame SDL_UpdateTexture flushes in paint.zig/window.zig (upload dirty atlas rects once before issuing draw commands and audit atlas size/eviction). Verify with before/after sample.

## Where

- `ui/app/services/link.zig`
- `ui/app/pages/chat/subagents/SubagentDiff.zig`
- `server/src/runner/runner.zig`
- `ui/gui/paint.zig`
- `ui/gui/window.zig`
