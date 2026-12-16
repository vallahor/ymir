# Gate dynamic response budgets and adaptive fold Option C behind A/B benchmarks before adopting

- Created: 2026-12-16
- Updated: 2026-12-16
- Verified: not yet

## Symptom

Raising inline response caps (64-128 KB code, 32-64 KB raw) or deferring fold (Option C) directly without A/B testing risks bloating context or hurting latency/cost without proven model gains.

## Cause

Model behavior under larger tool budgets and deferred folds depends on real task dynamics (correctness > speed > tokens) and cannot be assumed from theory alone.

## Fix

- Rule (user decision 2026-12-16): do not blindly ship dynamic remaining_before_fold budgets or adaptive fold Option C as permanent defaults without empirical A/B runs.
- Design candidate policies as toggleable/comparable variants, pick the strongest candidates after multi-model probes, and benchmark them with vs without on real tasks before locking the default.

## Where

- `server/src/codemode/context_budget.zig`
- `server/src/agent/fold.zig`
- `server/src/agent/agent.zig`
