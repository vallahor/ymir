# Hooks and schemas: take the HK recommendations; build only what a measurement shows saves model work

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

docs/design/hooks-and-schemas.md proposes 7 lanes and 4 open questions (verified reports scope, typed test claims, Lua hook blocking, merge enforcement).

## Cause

The user (2026-12-04) does not want all of it: the goal is to move as much work as possible from the models to the harness, deterministic, to cut rounds, tokens and model time. Claude Code gets similar results with a weaker codemode because its harness already does part of this.

## Fix

Take the HK recommendations: (1) verified reports only for explicitly enrolled delegated steps; (2) typed test claims only where the brief requires proof; (3) a Lua hook blocks only when the owner pins it as required; (4) merge policy advises, the full gate stays after merge. Before any hook lane: measure where rounds, tokens and model time go (workers, codemode) and build only the changes with a measured gain.

## Where

- `docs/design/hooks-and-schemas.md`
