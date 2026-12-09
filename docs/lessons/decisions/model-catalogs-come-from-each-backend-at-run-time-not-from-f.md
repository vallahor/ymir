# Model catalogs come from each backend at run time, not from fixed tables

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

Fable 5.2 did not show under Claude Code and could not start: claude.zig MODELS is a fixed list (sonnet, opus, haiku).

## Cause

User 2026-12-04: 'temos que conseguir os modelos de codex, claude code e antigravity de forma dinamica, sempre estar atualizando com o que tem disponivel neles. nao algo estatico, o mesmo para as direct apis'.

## Fix

- Each route lists its models from its own source: Codex app-server model list, Claude Code, `agy models`, and the /models endpoint of each direct API provider.
- Cache the list, refresh it on an interval or on demand, never per frame; a failed refresh keeps the last list and shows its age.
- A fixed table is only a seed for the first run without a cache, never the gate of what is usable.

## Where

- `server/src/runner/claude.zig`: `MODELS`
- `server/src/runner/backend_driver.zig`: `ANTIGRAVITY_MODELS`
