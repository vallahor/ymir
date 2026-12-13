# Codemode rule: name the exact spot, write only what changes

- Created: 2026-12-11
- Updated: 2026-12-11
- Verified: not yet

## Symptom

The model copies long unique text (old, paths, ranges, wrappers) only to address a spot, and spends output tokens and time

## Cause

The tools asked for whole text where a short anchor, a default or an inferred value is certain

## Fix

User 2026-12-11: for every codemode helper, the model names the exact spot and writes only what changes; the tool infers the rest when the inference is certain (anchors after/before/between, defaults from the script, results that print themselves). Teach it as one principle in the prompt, the description intro and the guide, in their existing style; bench each change.
