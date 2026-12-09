# Workflows are Lua code referenced from AGENTS.md; the Markdown net format goes away

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

The nets code keeps a Markdown format, converters, a store and builtin nets for workflows.

## Cause

Nets were designed as a declarative format before workflows became plain codemode scripts.

## Fix

User 2026-12-06: remove the Markdown net format and converters without fear; keep only a small fraction of nets. A workflow is Lua codemode code in a place AGENTS.md names (or a file it tells the agent to load): an example the model adapts, or the workflow the host runs durably. NETS-AUDIT yw_fcc32dcdb64de50a decides the rest.
