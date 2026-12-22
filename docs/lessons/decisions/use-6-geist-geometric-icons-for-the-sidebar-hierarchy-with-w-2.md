# Use 6 Geist geometric icons for the sidebar hierarchy with Workflow as layers-2

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Intermediate workflow runs in the sidebar had no distinct role label or icon and shared Lucide role icons with Subagent.

## Cause

The sidebar hierarchy needed a distinct intermediate Workflow node and a cohesive geometric icon language.

## Fix

Replace Lucide role glyphs for the 6 hierarchy roles with unified Geist-style 16x16 stroke geometry via tools/lucide_glyphs.zig and ui/gui/icon.zig: Session (Main) = pyramid, Orchestrator = diamond, Workflow = layers-2 (two stacked isometric planes), Subagent = square, Reviewer = circle, Oracle = triangle. Label intermediate workflow nodes as Workflow in the sidebar.

## Where

- `tools/lucide_glyphs.zig`
- `ui/gui/icon.zig`
- `ui/app/pages/chat/subagents/subagent_activity.zig`
