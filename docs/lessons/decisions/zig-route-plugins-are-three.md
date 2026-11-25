# Zig route plugins are three

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Open question: two or three provider route plugins.

## Cause

Reference commit 0e4e8ee60 includes ChatGPT.

## Fix

Route plugins: claude-subscription, openai-chatgpt, openai-codex. The official claude child backend stays built in, not a fourth plugin (06-providers.md:23-35, 08-plugins.md:378-396).
