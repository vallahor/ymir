# Default strategies: quota during integration moves to Neon high; the host picks via the strategies skill; lane_merge may publish (D1 granted)

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

docs/design/default-strategies.md section 9 left three open points.

## Cause

User 2026-12-04 answers: 1. neon high; 2. o host faz a chamada; 3. ok.

## Fix

1) When the quota ends during an integration, the strategy moves to antigravity/gemini-4-neon at effort high (a new run with the WIP committed, never a cross-provider resume). 2) With a strategies skill set, the host makes the choosing model call itself (hidden from the caller, logged and costed in the strategy stats); the caller pays no extra round. 3) D1 granted: lane_merge publishes to main after main approves the exact merge SHA (fast checks in the warm integration clone, ff only if main still equals the recorded SHA), then the gate runs after.
