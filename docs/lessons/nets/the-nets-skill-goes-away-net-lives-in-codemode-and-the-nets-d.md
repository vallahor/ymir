# The nets skill goes away and the nets doc joins the workers doc

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

Nets need a separate skill (.agents/skills/nets) to be usable, and docs/nets.md is apart from the worker docs.

## Cause

User 2026-12-04: after the integration we no longer need the nets skill; part of its info goes into codemode, and the nets docs join the workers docs.

## Fix

There is no net{} helper for the model: a net starts as a worker (nets-are-reached-through-the-workers-api-there-is-no-separat.md). Merge docs/nets.md into one workers-and-nets doc (docs/workers.md). Delete .agents/skills/nets after the move; doc_check follows the new paths.
