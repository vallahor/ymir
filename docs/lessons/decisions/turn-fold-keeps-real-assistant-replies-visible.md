# Turn fold keeps real assistant replies visible

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

Collapsed turn fold hides real assistant replies before a question, mid-turn steer, or short sign-off.

## Cause

User decision 2026-12-02: adopt turn fold reply retention rules as an approved difference from a0301b53d.

## Fix

Retain replies before answered ask_user cards, mid-turn steers, and short sign-offs separated only by housekeeping tools; drop settled blank replies when a real reply exists.

## Where

- `docs/lessons/decisions/turn-fold-keeps-real-replies-visible.md`
