# Use claude-code/opus (medium) instead of claude-subscription/claude-opus-5-5 (HTTP 403 OAuth)

- Created: 2026-12-07
- Updated: 2026-12-07
- Verified: not yet

## Symptom

claude-subscription/claude-opus-5-5 failed with HTTP 403: OAuth authentication is currently not allowed for this organization.

## Cause

Direct OAuth via claude-subscription is blocked; user's Claude Code subscription runs through the claude-code backend (claude-code/opus).

## Fix

Under lesson #303 (Astra paused), use model claude-code/opus at effort medium for Claude Code subscription lanes/reviews, and antigravity/gemini-4-neon at effort medium or high.
