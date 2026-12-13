# The agent mesh grows from the existing actor model; the rest of ymir keeps only the essential

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

A mesh design could start a new message primitive next to the actor tree that already exists.

## Cause

The brief asked for a simple primitive without naming the actor model as its base.

## Fix

User 12-10: part of the mesh exists: the actor model (one actor tree, made for distributed systems) is the base; make it more capable (remote nodes, transport, addressing, supervision across machines) and faster. Everything else: remove bloat, keep only what ymir needs to work.
