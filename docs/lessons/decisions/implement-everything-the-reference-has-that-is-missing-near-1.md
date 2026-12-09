# Implement everything the reference has that is missing; near 1:1, in idiomatic Zig

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

Zig lanes kept their own mechanisms (in-process refs, bash-only tests, other golden rows) and main queued ideas beyond the reference while reference behavior was still missing.

## Cause

User 2026-11-26: 'praticamente tudo que existe la ja foi testado varias vezes ... foi o que melhor funcionou. entao implemente tudo que estiver faltando. vamos ver coisas diferentes e melhorar apenas quando conseguir chegar no mesmo nivel'; port 'quase 1:1' with the zig skill.

## Fix

The work queue is every reference behavior (pin a0301b53d) that Zig lacks: ledger rows missing/differs, golden rows, tools, helpers, hints, routes. A lane reads the reference function and follows it near 1:1 (same steps, order, host calls, limits, texts), written as idiomatic Zig 0.17.1 under the zig-lang skill, not a transliteration. No redesign, no improvement and no fine tuning until the bench is at the reference's level. Approved differences stay.
