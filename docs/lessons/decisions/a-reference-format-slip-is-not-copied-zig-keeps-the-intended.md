# Copy what the reference does right; where it is wrong, missing or malformed, Zig keeps its correct version

- Created: 2026-11-27
- Updated: 2026-11-27
- Verified: not yet

## Symptom

The live reference prints `tools.read%!(MISSING CLOSE BRACE)ath=...` in a scout `docs` follow-up refusal; Zig prints `tools.read{path=...}`. Main had ordered Zig to copy the reference bytes under the byte-for-byte decisions.

## Cause

The reference text comes from an Odin fmt artifact (a brace in a format string), not from a chosen text. The byte-for-byte rule targets validated texts, not formatter errors.

## Fix

User, 2026-11-27 ("nesses casos de erro, o zig vence e segue a versao do zig"): where a reference output is a formatter or similar error artifact (`%!(MISSING ...)`, `%!(EXTRA ...)`, `%!(BAD ...)`), Zig keeps its intended text. Record each case as an approved difference in the ledger and the handoff. All other texts still follow the reference byte for byte.

## Update (user, 2026-11-27, later the same evening)

"eh pra copiar TUDO QUE ESTA CERTO, o que esta errado, faltando e mal formatado, seguir com zig."
The rule is wider than formatter artifacts: Zig copies every correct reference behavior and text byte for byte. Where the reference output is wrong (a bug, a wrong value, a wrong path or count), missing (a field, a line, a note the text itself announces) or malformed (broken format, unbalanced braces, garbled text), Zig keeps its own correct version. Each such case is recorded as an approved difference with the input, both outputs and the reason "reference wrong/missing/malformed (lesson 96)". Main decides a doubtful case with the reference source line in hand; a difference of taste or wording is not "wrong" and follows the reference.
