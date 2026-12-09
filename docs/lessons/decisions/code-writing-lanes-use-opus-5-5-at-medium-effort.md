# Code-writing lanes use Opus 5.5 at medium effort

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

Main started build lanes on gpt-6.2-sol, hit its per-minute token limit, then moved them to sonnet.

## Cause

Main picked the build model without the user. The user rules that the model that writes code is anthropic/claude-opus-5-5 at medium effort.

## Fix

Start every code-writing lane on anthropic/claude-opus-5-5, effort medium. Reviews stay opus high; read-only lanes stay sonnet or haiku.

## Where

- `.ymir/local/runs/plan-1125/PLAN.md`
