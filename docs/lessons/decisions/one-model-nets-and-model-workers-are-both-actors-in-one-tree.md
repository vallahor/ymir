# One model: a worker is a model run or a net run, in one tree

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

The nets study listed risks of combining nets and workers: ordering, deadlock, double ownership, recovery, and child loss on parent failure.

## Cause

It treated nets and workers as two systems to bridge; each already solves the other's risks.

## Fix

User 2026-12-03: integrate so these risks cannot arise. Every worker (a model run or a net run) has one address, inbox, owner and store, under one scheduler and policy. Nets give actors durable state, declared restarts, replayable logs; actors give nets inboxes, supervision, slots, spawning nets. Run end and token settle in one transaction; one owner field; parent failure follows the group strategy; net check refuses a wait with no timeout. Extends lessons 173, 174.
