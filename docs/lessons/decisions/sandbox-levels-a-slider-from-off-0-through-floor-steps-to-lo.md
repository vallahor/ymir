# Sandbox levels: a slider from off (0) through floor steps to locked; default stays standard

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

Design yw_51781fd2 (design.md) proposed levels off/open/standard/guarded/locked with a fixed floor, and asked 6 questions.

## Cause

User 2026-11-29: off = 0 removes every lock, floor too; slider; left of floor removes the floor locks one by one; default = today (standard); project choice in the local settings file; third-party skills/plugins/MCP capped at guarded with a card; native plugins after an explicit acknowledgement.

## Fix

Slider: 0 off, then floor steps, open, standard (default), guarded, locked. Main ruled on 6 ('o que for melhor'): new refusal texts and features the reference lacks are approved; the prompt-bar chip keeps the 2026-11-22 rule: 'sandbox' at standard, 'sandbox · <level>' at other levels, nothing when off. Policy/sandbox slices get an independent review.

## Where

- `.ymir/local/runs/yw_51781fd2610c5531/design.md`
