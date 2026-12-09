# The GUI asks the host whether paths exist through one read-only wire method

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

Ask chips, chat path links and image previews need md_exists (reference app_ask_refs.odin:125,132; app_markdown.odin:809,845; app_images.odin:166,235); the Zig GUI may talk only through the wire, which had no such call.

## Cause

User 2026-11-30 chose option (a) over payload flags or a local disk check.

## Fix

Add x-ymir/fs/exists: the GUI sends a bounded list of paths (project relative or absolute); the host resolves each inside the session project with the read policy and answers exists plus the absolute path; a denied or outside path answers not existing (no leak). The GUI caches answers per frame key and asks in batches.
