# Durable nets: a fixed Markdown format, a native Zig engine, Lua prototypes and nets written by the model in codemode

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

Petrus (pi durable) shows an agent that writes durable Petri nets in a md file and a viewer to edit, watch and debug them; zig-port 12-durable-workflows.md section 1 had 'measure first; default: drop'.

## Cause

User 2026-11-30: wants it, beyond the reference: the md text must be a fixed format with a doc that teaches it and the whole process; native in Zig for speed; prototypes in Lua; the model writes nets in codemode, with good recurring examples.

## Fix

Approved new feature (not in the reference). Fixed canonical md format <-> Lua table, byte-identical round trip, digest fencing for concurrent edits; engine, converter and wire native Zig; Lua prototype as tools/*.lua first; a net starts as a worker through start{net=TEXT} or start{net_strategy=NAME}, with recurring examples in docs/workers.md; its state shows in the worker views. Workers are nets: there are no nets outside workers (user 2026-12-06).
