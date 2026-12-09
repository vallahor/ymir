# Add anti-shortcut completeness checks (laws proof, diff shortcut scanner, and mutation calibration)

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Models can satisfy generic pass criteria with happy-path stubs, weak/skipped assertions, or test filters that match unrelated tests, forcing repeated rework.

## Cause

Host end_checks verified only exit codes without checking 1:1 rule-to-test coverage, new-test execution, diff shortcut signals, or test calibration against faults.

## Fix

Implement three lean, deterministic completeness layers: (1) 1:1 laws/criteria proof and executed-test verification in end_checks.zig, (2) mechanical shortcut detection (new TODO/FIXME/unimplemented stubs, skipped tests, weakened/removed assertions) in diff_lint.zig, and (3) a lightweight mutation calibration helper (1-3 surgical single-site mutations on changed logic to verify tests fail when logic breaks) plus anti-shortcut review/eval checklist.

## Where

- `server/src/subagent/end_checks.zig`
- `tools/diff_lint.zig`
- `server/src/agent/roles/reviewer.txt`
- `server/src/agent/roles/eval.txt`
