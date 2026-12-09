# Goal order: call-count parity through harness input and output first, then speed from Zig's design, then richer answers

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

The same-task bench on main 315c4d61 shows 15 calls against 12 on the reference; main needed the order of the goals after the tie.

## Cause

User, 2026-11-26: the number of model calls depends on the harness input and output. Parity (even a first one) proves the same level of model answers as the reference.

## Fix

1) Parity first: same calls on the same task, by equal harness and codemode input and output. 2) After it: speed from Zig's design (memory layout, Io async, concurrency, threads), so that the wait is bounded by the model. 3) With the time won: more useful facts, next-step hints and tools in each answer, so the model makes fewer calls. Steps 2 and 3 start only after step 1 is measured (3 runs per side).
