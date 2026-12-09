# Worker steps call codemode, tools and MCP, not bash

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

Nets use a bash handler for effects (gate runs, df, cat of a summary file).

## Cause

bash was the first effect handler; it bypasses typed tool results and the tool policy shape.

## Fix

User 2026-12-03: steps of workers (model runs and net runs) do not use bash. They run pure codemode, MCP tools or native tooling (tools.read, check, tests, git, plugin handlers), with typed results and the same policy. Builds and gates run as tooling steps, not shell lines. Extends lesson 176.
