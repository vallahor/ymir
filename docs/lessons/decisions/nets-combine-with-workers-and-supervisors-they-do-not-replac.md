# Workers are nets: one actor for judgment steps and deterministic glue

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

Coordination (lane, review, gate, merge; fan-out; retries) waits on a supervisor model waking at the right time; a shell sleep stalled one for 20 min.

## Cause

Workers and supervisors carry both judgment and the deterministic glue; nets are used only by hand.

## Fix

User 2026-12-02, corrected 2026-12-06: workers are nets; there are no nets outside workers. A worker's strategy (a net) is the deterministic glue (waits, chains, fan-out, retries, watchers); its judgment steps are model turns. Supervisor and oracle are worker roles. start{kind} picks the default strategy of the kind; start{net_strategy=NAME} or start{net=TEXT} overrides; plugins override by name, enforced in payload and policy. Order: measure, design doc, one lane after batch 1202. Open: how built-in strategies ship (no embedded Lua rule).
