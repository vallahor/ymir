# Bench findings: features are used only when taught; reads cost most

- Created: 2026-12-11
- Updated: 2026-12-11
- Verified: not yet

## Symptom

New codemode forms (anchors, bare print, Lua slips) showed no gain in bench: the model did not use them; runs vary 10-26 calls

## Cause

Forms were only listed in the description; the largest waste is split and repeated reads, not edits

## Fix

Teach each new form in the Combos example, the prompt rule, a guide note at the moment it applies and the miss hint; tune reads first (whole reads, no re-reads, one script); decide arms on 3 interleaved runs. Notes and ideas: .ymir/local/runs/reports-1211/codemode-bench-notes.md
