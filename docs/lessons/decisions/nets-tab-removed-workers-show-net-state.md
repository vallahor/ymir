# Nets tab removed; worker views show net state

Superseded 2026-12-06 by nets-become-workflow-plus-agents: the net engine is removed.

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

A separate Nets dock tab split the status of net-driven work from the worker sidebar and worker
tab. Users had to switch to another panel to see why a worker lane was running, waiting or
blocked.

## Cause

Durable nets started with their own standalone inspector panel (`ui/app/net_panel.zig` and
`ui/client/nets.zig`) before net features joined with workers (see
`nets-combine-with-workers-and-supervisors-they-do-not-replac.md`).

## Fix

User decision 2026-12-04 ("the nets tab can be removed, since we join the net features with the
workers. What we can do is give the workers a better description of what is happening."):

- Delete the Nets dock tab, its panel (`ui/app/net_panel.zig`, `ui/app/net_panel_test.zig`),
  its launcher item and `.nets` dock/surface cases, and its client-only state
  (`ui/client/nets.zig`, `ui/client/nets_test.zig`).
- Worker rows in the sidebar and the worker tab show a one-line "what is happening now"
  (running tool with elapsed seconds, or state such as queued, waiting on X, blocked reason,
  done/issues) plus a short detail with the plan step title and, when a net drives the lane,
  the net name, transition and failure reason from `WorkerInfo.net`.
