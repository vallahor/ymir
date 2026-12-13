# Agents talk through one simple primitive, local or remote

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

Talking between sessions and runs takes many verbs, db writes and a 26k-line coordination file; a remote ymir instance cannot be a peer in a simple way.

## Cause

Coordination grew per feature (mail, wait, subagent verbs, plans, handoff) with no single address and message form.

## Fix

User decision 12-10: a master agent on the user's machine coordinates many agents (for example 10 in the cloud, each with subagents and orchestrators), and the user can talk to any of them. One address form for any agent, one message primitive (send, reply, stream, cancel), the same from codemode and the wire, a remote instance attached with one command. Native speed is the edge: codemode + harness + coordination.
