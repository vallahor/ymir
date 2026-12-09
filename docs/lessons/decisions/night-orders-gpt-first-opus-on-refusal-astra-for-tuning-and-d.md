# Night orders: GPT first, Opus on refusal, Astra for tuning and decisions, keep a better Zig behavior

- Created: 2026-11-27
- Updated: 2026-11-27
- Verified: not yet

## Symptom

User went to sleep and asked main to continue parity of calls, wall and cost without him.

## Cause

Claude quota is near 10 %; Sol refuses some briefs; some Zig behaviors are better than the reference (W13).

## Fix

Default Sol (medium; high for important). On a GPT refusal use Opus 5.5 with the same effort. Fine tuning and complex decisions: gpt-6.2-astra high; last resort fable 5.2 high. Keep a Zig behavior only when it is better than the reference (judged with both outputs); else follow the reference. After 1:1 parity and a bench equal or better (3 runs per side): profiling (threads etc.) with Astra high.
