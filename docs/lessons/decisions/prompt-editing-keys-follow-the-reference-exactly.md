# Prompt editing keys follow the reference exactly

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Which delete/move unit each key uses in the prompt.

## Cause

User 2026-11-22: follow what the reference does (supersedes the earlier sub-word note).

## Fix

Copy reference src/ui/text_area.odin:266-345: Alt = word, Cmd = line start/end; inside an @mention both use code_word_target (Camel|Case, snake parts, HTTP|Server); chips go whole; Ctrl+K to paragraph end. One key table.
