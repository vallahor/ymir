# Durable nets: the user approved the N1 format and its twelve recommendations

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

N1 (yw_b3da3baa621d5432, tip 62330967) wrote docs/nets.md and 6 examples and listed 12 open decisions.

## Cause

User 2026-11-30: 'ok' to all recommendations.

## Fix

Nets in PROJECT/.ymir/nets/NAME.md; runs in the host, survive session end, stop on session delete; log in project.db; limits as in docs/nets.md; max 16 live runs per project; GUI token edits fenced by last seq; no new policy kind; crash-time command settles interrupted exit -1; no-data token is true; lenient parser, canonical store; request id on start{}, msg{}, ask_user first; no model-visible pointer before the N6 bench gain. Full list: N1 handoff yw_b3da3baa621d5432.
