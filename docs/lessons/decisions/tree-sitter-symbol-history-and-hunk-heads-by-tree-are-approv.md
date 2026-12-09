# Tree-sitter: symbol history and hunk heads by tree are approved additions

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

The tree-sitter inventory (yw_bd2cf942) ranked B (git history of one symbol: git log -L from the tree range, blame{symbol}) and A (hunk head names the real enclosing definition; names= matches it). Both change model-visible text; the reference has neither.

## Cause

User, 2026-11-29, on 'aprova B e A?': 'segue o que for melhor'. Main ruled: build B and A (high value, low cost); D (test failure frames by tree) restores parity and needs no approval. E-I stay unbuilt (low value); C conflicts with a rejected edit-result lesson.

## Fix

Build lanes after gate 4l: D first (parity), then B, then A. Each lane writes the new texts in its handoff and shows before/after bytes; tool description changes go with a codemode_parity run. No other tree-sitter model-visible change without a new user approval.

## Where

- `.ymir/local/runs/yw_bd2cf9420b535d0f/inventory.md`
