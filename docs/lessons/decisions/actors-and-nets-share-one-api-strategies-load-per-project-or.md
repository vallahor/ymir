# Actors and nets share one API; strategies load per project or session from native, Lua, plugin or MCP

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

Nets (net{}) and workers (start{}, msg{}, wait{}) were separate payloads and APIs, and orchestration is only for code lanes.

## Cause

They grew apart; the goal of combining them was not written down.

## Fix

User 2026-12-03: one API and payload; since 2026-12-06 workers are nets and there are no nets outside workers. start{} for supervisors and workers stays as is and gains strategy and communication options. Strategies load per project or session from built-in native, Lua plugin, native plugin or MCP. Scope goes beyond code: agents for other tasks talk to other parts of the system, giving full programmable workflows, later edited visually (n8n-like). Goals: resilience, fault tolerance, speed, token cost. Extends lessons 173-175.
