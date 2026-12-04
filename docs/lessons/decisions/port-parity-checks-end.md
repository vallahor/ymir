# The port is done; parity checks end

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

Every gate ran the codemode parity against the Odin reference binary (66 of 120 minutes), the
reference-test checker and ledger, and lanes wrote reference markers and probed both binaries.

## Cause

These checks served the port from Odin (a0301b53d) to Zig. The last gate (147f99b2) had
codemode parity at 0 unapproved differences (results 94 same and 1 known, registry 551 same and 9
known, each search backend all same) and the ledger at 1238 verified, 0 missing.

## Fix

User decision 2026-12-03 ("se ja estamos 100% entao nao precisamos ficar rodando isso, era apenas
para o port de odin pra zig"):

- The gate drops the `parity` and `reference_tests` steps. It keeps fmt, test, conformance (the
  Lua script corpus against its .expected files), doc_check and headless.
- No parity ledger updates, no reference-binary probes, no `reference:` or `no reference test:`
  marker on new tests, no "reference test first" rule.
- The tests that came from the reference stay as regression tests. Their expected strings are the
  contract; a change to one is deliberate and named in the report.
- Open questions that asked for a difference from the reference are no longer approvals: the
  current Zig behavior stays unless the user asks for a change.
- The two-binary tools (codemode_parity, codemode_cases, parity_ledger, reference_tests,
  payload_parity, replay_trace, state_conformance, the Odin/Zig bench) are no longer run; their
  removal is a later cleanup.
- The Odin app stays a source of drawing values only where a brief or the ymir-ui skill names it;
  it is not a test.
