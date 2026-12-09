# Harness and codemode follow the reference, also over the design spec; only the implementation is better

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

Main held cases where spec 2.12 (B1-B10) names a Zig contract that differs from the reference: internal tools test_run and code_outline, the skill and decisions globals, the async/await refusal, golden rows 31, 35, 43, 58, the B2 prefix group.

## Cause

User, 2026-11-26: "va seguindo tudo de harness + codemode (lua engine) igual ao odin, apenas convertendo para uma versao melhor". Main reads it as the answer to lesson 79 for these two areas.

## Fix

In harness and codemode the reference at the pin wins over the spec: same behavior, texts, routes, nested items. Better means the Zig implementation only. Differences the user approved by name stay (codemode default, wait without for, parallel absent, cases 57-59, safer side, grammar set). Golden rows go to the reference file's bytes with main's grant. Other areas: a spec conflict is still held.
