# Leave the stray s_conformance session in live state

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

state_conformance ran the reference binary with an empty .git fixture; it resolved the ancestor ymir repo and wrote .ymir/local/sessions/s_conformance (2026-11-22 17:57-18:00).

## Cause

Fixture was not a real git root; only HOME/YMIR_STATE_DIR were private, not the resolved project root.

## Fix

User decision (a): keep sessions/s_conformance; do not stop the host or delete it (deletion cannot undo possible project.db startup writes). Before any rerun, the root guard runs before --trust, DB open and any RPC, and is proven with two throwaway dirs (fixture + fake real project): wrong cwd fails with no .ymir created there; right root writes only in the fixture. Never use the real project, even for the negative test.
