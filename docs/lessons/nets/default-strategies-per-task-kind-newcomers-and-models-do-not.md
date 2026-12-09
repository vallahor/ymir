# Default strategies per task kind: newcomers and models do not choose one

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

Strategies exist only as something to pick by name; a newcomer or a model must know nets to get orchestration.

## Cause

User 2026-12-04: 'a questao eh ter estrategias default pra determinadas tasks ... assim new comers nao precisam se preocupar com isso e nem os modelos. as estrategias sao orquestracao de modelos, entao elas podem ficar sofisticadas ou ser simples pra ter algo done.'

## Fix

Each task kind (code change, bug fix, review, investigation, design, docs, integration/merge, ...) has a baked default strategy that orchestrates models (which model and effort per step, checks, review, retries, quota fallback, cleanup). start{} with no strategy picks the default of the task kind; net_strategy=name or net=md overrides. Workers are nets: the strategy is the worker's (user 2026-12-06). Strategies range from simple (one worker + checks, done) to sophisticated (lane + review + gate + merge).
