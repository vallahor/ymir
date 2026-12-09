# Untrusted workspace notice uses the reference text, and the UI needs a clickable Trust action

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

CPP aligned UNTRUSTED_NOTICE to a0301b53d workspace_trust.odin:52 ('Trust on the session card, the /ymir-trust command or ymir --trust DIR').

## Cause

User 2026-12-05 approved the text and asked for something clickable on screen, more intuitive.

## Fix

Ship the reference text. Add a visible Trust action (session card or banner) when the tree is not trusted.
