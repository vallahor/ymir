# Replay recorded task sessions on both binaries through a fake provider to find where results and times differ

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

The task bench gives Zig 17 calls against 12. The first request is the same. The tool results of the same scripts were never compared on the bench repository.

## Cause

User, 2026-11-26: 'rodar ymir odin e ymir zig num fake server pra fazer o trace ... ver a diferenca da resposta, tempo e etc ... pq nao estamos produzindo o mesmo output'.

## Fix

A replay lane is allowed: the fake provider answers with the recorded scripts of a bench session; both binaries run them on clones of the bench repository; per call compare the result text and the times. Each differing result is a work-list row with both outputs. Rerun after each fast-forward. This lifts the 'no replay lane' rule for this tool only.
