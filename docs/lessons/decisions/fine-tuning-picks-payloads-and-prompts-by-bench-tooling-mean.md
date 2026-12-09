# Fine-tuning picks payloads and prompts by bench; tooling means rich structured tool results

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Briefs used 'fine-tuning' and 'tooling' loosely.

## Cause

No recorded meaning.

## Fix

User 2026-12-06: fine-tuning = find the best payloads and prompts (role prompts, verb contracts, tool descriptions, strategy scripts) for workflow and orchestrator by bench: turns, tokens, wall time, result. Tooling = what tools return: structured, rich results with next-step hints, so the model needs fewer calls (earlier tuning: older checkout docs/design tool-results, model-results, codemode-audit, prefetch). Remove nets first; make every deterministic workflow point host-side (prefetched calls, handoffs, review input, reports, cleanup).
