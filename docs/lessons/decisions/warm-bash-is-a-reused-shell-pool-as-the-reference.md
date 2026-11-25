# Warm bash is a reused shell pool, as the reference

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

Zig started one sandboxed bash per call (50 calls, 50 processes). The reference lends one `bash -s` again per call. Main filed reuse as NOT APPLICABLE because Zig measured faster.

## Cause

Main ranked a speed number over the reference's mechanism. Reuse is model-visible: `line N` grows per call and `$$` stays.

## Fix

User, 2026-11-25: "EH PRA FAZER IGUAL A REFERENCIA". Build the pool of `src/harness/pool.odin` (a0301b53d): `bash --noprofile --norc -s`, POOL_MAX 6, POOL_WARM 2, a subshell per command, markers, lent only under the same sandbox profile, retire rules. A faster Zig-only design is not a reason to differ.
