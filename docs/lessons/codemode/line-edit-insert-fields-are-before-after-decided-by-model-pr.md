# Line edit insert fields are before/after, decided by model probe

- Created: 2026-12-12
- Updated: 2026-12-12
- Verified: not yet

## Symptom

Choice between before/after and prepend/append for inserting at a line

## Cause

prepend/append reads as the start or end of the line text or of the file

## Fix

Probe 2026-12-11: opus and neon both guessed before=/after= in 8 of 8 insert cases unprompted. Use edit{line=N|lines={a,b}, before|after|replace}; no prepend/append; accept line=N,last=M as a range (opus guess). Ask the models with an unnamed probe before naming a model-facing field.
