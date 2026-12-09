# Workflow optimization hierarchy: correctness > time > tokens

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Chasing raw wall-time or token reduction produces fast first passes that fail checks or review and require 2-3 rework loops, costing more total wall time and tokens.

## Cause

Optimizing single-turn speed/tokens without guarding first-pass correctness (check/review pass rate) trades away end-to-end reliability.

## Fix

User rule (2026-12-06): strictly rank correctness > time > tokens in workflow/SURFACE design and bench fine-tuning. A 170s first-pass 100% solution beats a 120s pass needing 3 iterations. Minimize time and tokens only without regressing first-pass correctness.

## Where

- `.ymir/local/runs/yw_bc392494bd2dacbc/surface-design.md`
