# The prompt head uses the reference text; the two test-source sentences are removed

- Created: 2026-11-28
- Updated: 2026-11-28
- Verified: not yet

## Symptom

Zig main ee418b21 had two extra prompt sentences (commit c3f290cf): bench 19-22 calls, US$ 0.78-0.79, 173-214 s. The same binary with the reference prompt text: 12 calls, US$ 0.553, 129 s (run zig-refp-r1, 2026-11-28 00:40).

## Cause

The sentences about the source of each expected value made the model read and search more before its first edit. Prompt text changes model behavior with the codemode harness more than tool output does.

## Fix

User 2026-11-28 ~00:50: 'sim' - remove both sentences; PROMPT_HEAD equals a0301b53d prompt.odin. Prompt fine tuning comes later, after the server is 100% and optimized, measured with the same-task bench.

## Where

- `server/src/agent/prompt.zig`
- `.ymir/local/runs/task-bench-v2/more-refprompt.sh`
