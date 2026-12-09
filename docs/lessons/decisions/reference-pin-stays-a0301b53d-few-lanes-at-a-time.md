# Reference pin stays a0301b53d; few lanes at a time

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

The reference working tree moved to 8b680c496; many parallel lanes load the MacBook.

## Cause

User 2026-12-02: pin 'o que for melhor'; 'nao ficar abrindo muitas lanes pq se nao vai carregar muito o macbook'; the rest 'o que for melhor'.

## Fix

Stay on a0301b53d until the port is integrated (tests, ledger and parity use it). Run at most 2 lanes plus the integrator at a time. Main may ff-merge into main after a green gate (user: the rest as main judges best).
