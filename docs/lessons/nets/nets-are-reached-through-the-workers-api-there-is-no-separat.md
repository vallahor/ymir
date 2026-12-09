# Nets are reached through the workers API; there is no separate net{} helper for the model

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

Lane NS was briefed to put contract('net') into codemode.

## Cause

User 2026-12-04: 'nets{} no codemode eh usado atraves dos workers, lembra?' (lesson 176: one API for actors and nets).

## Fix

start{net=md|net_strategy=name} starts a net as a worker under the caller (workers are nets; there are no nets outside workers, user 2026-12-06); worker{id=net_<run>} shows status and cancels; msg{to=net_<run>,place} and wait{} work as for workers; the end notice reaches the parent. docs/workers.md covers both. The nets skill goes away.
