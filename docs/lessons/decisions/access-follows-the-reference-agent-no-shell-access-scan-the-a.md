# Access follows the reference agent: no shell access scan, the access track is set aside

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

The access slice 1 lane (a shell scanner that finds the paths a command writes and denies protected ones) took 5 attempts and 3 reviews; each review found a new fail-open parser case (quotes, flag clusters, reader allow list).

## Cause

A static scan of shell text cannot be complete, and the reference agent has no access checks at all: it runs tools with full access.

## Fix

User decision 12-10: follow the reference agent. The access track (access-simple slices 1-6) is set aside; branch ymir/yw_5ff90676055233b0 (9bc5ba465) is kept unmerged. Removing the old policy and sandbox code stays a bloat cut with its own review.
