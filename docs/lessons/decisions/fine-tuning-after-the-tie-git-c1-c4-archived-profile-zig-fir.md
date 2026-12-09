# Fine tuning after the tie; git C1-C4 archived; profile Zig first

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

Zig 666c4924 task bench median 234 s / 16 calls; reference recorded median 157 s / 18. Open: git launch savings C1-C4, fine-tuning candidates F1-F5.

## Cause

User 2026-11-26: 'fine tuning depois de empatar'; C1-C4: 'se isso existir no odin, entao faca. se for apenas hipotese, arquive'; 'talvez um profiling ... e depois o fine tuning'; 'siga o que for melhor e mais rapido'.

## Fix

Order: (1) parity and server fixes until the Zig bench ties the reference; (2) profile the Zig server for what it can do better; (3) then fine tuning F1-F5. C1-C4 are ARCHIVED: the reference starts the same 13 git commands per call, so they are a hypothesis beyond it (at most 2.4 s per run). Main picks the fastest route without asking.
