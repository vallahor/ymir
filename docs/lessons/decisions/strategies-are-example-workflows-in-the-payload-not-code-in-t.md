# Strategies are example workflows in the payload, not code in the binary; verbs do the deterministic steps

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Plans to ship native strategy templates and a strategy store added code for something the model can read as text.

## Cause

Strategies were treated as executable assets; at the subagent-verb level of abstraction the host already knows most steps.

## Fix

User 2026-12-06 (replaces 'default strategies ship native in the binary' and the template store of the same day): simple, intermediate, advanced and custom strategies are short codemode examples in the contract/help payload. The code effort goes into the verbs: start, journal and ledger rows in the db, wait/resume, typed result saved, residue record, cleanup after accept, parent mail, all without model calls. Measure the examples and the result summaries with bench v4.
