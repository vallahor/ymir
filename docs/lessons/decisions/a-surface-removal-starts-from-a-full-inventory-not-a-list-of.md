# A surface removal starts from a full inventory, not a list of names

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

The user asked several times to remove the legacy codemode surface; each pass left forms behind (tools., bash{, scout, bash hints, ALL_TOOLS/TOOL_CATALOG, start{}).

## Cause

Main scoped each pass by the names the user had just quoted and grepped for those only; no list of the current surface was the reference, and the request was closed when the named forms were gone.

## Fix

Before a removal lane: take the live globals of a VM of the target build as the reference, extract every call form NAME{ / NAME( / NAME. from all model-visible text (descriptions, help, role texts, hints, skills, docs, goldens), and give the lane the full diff list at once. Before the merge: run the same inventory again; the request stays open until it is empty.
