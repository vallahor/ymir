# Add minimal universal Ymir Glossary, Routing (When X -> use Y), and Guardrails to PROMPT_HEAD

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Models lacked a shared vocabulary for Ymir primitives (qid, lane, check vs run, help/recipe, continue) and saw a dense prose wall instead of positive routing triggers and clear guardrails.

## Cause

System prompt evolved piecemeal across paragraphs with legacy tools.scout/tools.* references.

## Fix

Install a compact (~300 token), project-agnostic Ymir Glossary + Routing (When X -> use Y) + Guardrails block in PROMPT_HEAD (prefix-cached) and expose it via help('glossary') and help('rules').

## Where

- `server/src/agent/prompt.zig`
- `server/src/codemode/capability_search.zig`
