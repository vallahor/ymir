# Default strategies can be replaced per project or session, or guided by a strategies skill

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

Baked defaults alone force every team to accept ymir's choice or pick a strategy per call.

## Cause

User 2026-12-04: 'pode ser feito o replacement de estrategias default, pro modelo nao ter que ficar pensando nisso. pode ser por projeto ou por sessao ou apontar para skill de estrategias pro modelo saber como decidir'.

## Fix

A project or session sets its own default per task kind (settings mapping kind -> strategy); session > project > baked. Or it points to a strategies skill that guides the model's choice. start{} without strategy= resolves through that chain and shows the model one line with the chosen strategy.
