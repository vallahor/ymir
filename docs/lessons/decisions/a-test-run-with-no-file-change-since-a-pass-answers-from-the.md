# A test run with no file change since a pass answers from the last result

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

Bench zig-refp-r2: the model ran tests 3 times (28 s, 12 s, 13 s); the third asked by name for a test that had passed in the package run before it, with no file changed. The reference reruns it.

## Cause

tests{} and test commands in bash always run, even when the harness already knows the result is still valid (trace 'verified: ...; still valid').

## Fix

User 2026-11-28 ~01:20 ('teste fazer isso entao e rode o bench de novo'): approved difference from the reference. Generic for every project: key = resolved test command + arguments + the project file state the harness tracks for 'still valid'. Same key: answer from the stored result with a note. A name inside a wider passed run counts only when the output format lists test names. A settings switch turns it off per project. Measure with the same-task bench.

## Where

- `server/src/harness/outcome_pieces.zig`
- `server/src/codemode/trace.zig`
- `server/src/settings/languages.json`
- `server/src/harness/bash_known.zig`
