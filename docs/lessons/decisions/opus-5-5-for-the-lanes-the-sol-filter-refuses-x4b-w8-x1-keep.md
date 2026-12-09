# Opus 5.5 for the lanes the Sol filter refuses (X4b, W8); X1 keeps the Zig order

- Created: 2026-11-27
- Updated: 2026-11-27
- Verified: not yet

## Symptom

The Sol provider refused the X4b brief twice ("flagged for possible cybersecurity risk"). X1: the reference returns the [in ...] navigation lines in an order that changes between runs; Zig's order is stable.

## Cause

A provider content filter on process-control / crash wording; no fixed reference order exists to copy for X1.

## Fix

User, 2026-11-27: "opus para X4b e W8, X1 fica o Zig". X4b and W8 (and their independent reviews, if Sol refuses them) run on claude-subscription/claude-opus-5-5 high; every other new worker stays on gpt-6.2-sol. X1 is an approved difference: Zig keeps its stable [in ...] order; the replay counts calls that differ only in that order apart.
