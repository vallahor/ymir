# Product goal: ymir is an enhanced terminal agent; cut bloat with no gain

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

The codebase grew to about 1.17M server lines plus about 150k UI lines; subsystems such as policy, sandbox and trust slowed reviews and runs without user gain.

## Cause

Features were added without a product test of gain against cost.

## Fix

User decision 12-10: ymir is a minimal fast terminal coding agent (as easy to spawn from a terminal as the reference minimal agent, customizable) plus our harness and coordination (subagents, orchestrators, workflows), and much faster. Every subsystem must show a gain; the rest is slimmed, moved to an extension, or deleted. A bloat audit ranks the cuts.
