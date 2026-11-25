# Default routes and user decisions are checked before each brief and each bench

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

fff (the default search backend, a user decision) was never loaded by any gate, bench or probe; search timings measured the third backend; the item sat in the backlog as not essential.

## Cause

Main worked from its fold summary, which kept a subset of the decisions. Tests skip without YMIR_FFF_LIB and the 18 gate skips were never identified. Benches ran a reduced environment.

## Fix

Read docs/lessons/decisions titles before a brief or ruling. Benches and the gate run the shipped configuration and name the backend. A skip for a missing component is a gate gap. Only the user approves a difference.
