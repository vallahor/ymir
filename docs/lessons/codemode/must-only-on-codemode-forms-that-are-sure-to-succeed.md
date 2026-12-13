# MUST only on codemode forms that are sure to succeed

- Created: 2026-12-12
- Updated: 2026-12-12
- Verified: not yet

## Symptom

Arm Z (MUST on checks) ran tests 4 times: post 189 s, wall 280 s, while model time and output were the lowest

## Cause

A booster on a rule with a judgment call (when to check or test) makes the model repeat costly work

## Fix

User decision 2026-12-11: put MUST (and other boosters) only on codemode call forms that return a 100% sure result with a minimal chance of a model error and a large gain: whole reads in one script, edit{lines=} after a read (no long old to match), edits={} lists. Never on checks, tests or other judgment rules. Bench each booster.
