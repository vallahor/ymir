# A Zig test is the reference test: same fixture, same expected string

- Created: 2026-11-27
- Updated: 2026-11-27
- Verified: not yet

## Symptom

User, 2026-11-26 21:28: "com o doc do design + os testes era pra ter chego no mesmo resultado ... deve ter feito os testes de forma errada apenas pra passar ... se o teste la espera x string, entao deveriamos retornar x string e nao uma string y que fosse parecida".

## Cause

Zig guide tests used an invented nested call `tests`; the reference tests (guide_test.odin:306,602,632) use test_run+bash+test_run. Ledger: guide tests verified 7, missing 32. Lanes wrote tests for their own code.

## Fix

A behavior the reference tests is proven only by that reference test written in Zig: same fixture, same expected strings byte for byte, with reference file:line. Write it before the fix. A test with an invented input or a similar string proves nothing. Never edit a reference expected string to pass. Ledger rows (missing, differs) are the work queue, ahead of text lanes; main keeps a slot on them.
