# UI rules are built in: shared components, default UI rules in ymir-ui, audit checklist on demand

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

The user keeps pointing out basic GUI mistakes (spacing, alignment, duplicated widgets).

## Cause

User 2026-12-05: the rules must be default; components exist to be reused (one markdown for chat and file view).

## Fix

ymir-ui SKILL.md holds the short default rules; references/audit.md holds the audit checklist, read only for an audit. ymir-ui loads only for a UI worker or while main edits UI, and is dropped right after. Write a component once and extend it; a style guide with examples shows spacing and usage.
