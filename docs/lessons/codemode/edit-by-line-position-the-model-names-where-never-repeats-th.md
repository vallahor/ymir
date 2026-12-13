# Edit by line position: the model names where, never repeats the text

- Created: 2026-12-12
- Updated: 2026-12-12
- Verified: not yet

## Symptom

The model copies old text it already read only to address the edit spot

## Cause

Edits were addressed by text search, so the model had to repeat the lines it had just read

## Fix

User 2026-12-11: once the model has the line numbers from a read, edit{lines={a,b}, replace|append|prepend} patches by position (byte range of the read file, applied from the end to the start), never by text search; guards: the lines were shown and the file is unchanged since that read. The output tokens go only to the new text.
