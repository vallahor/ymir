# Opening a folder always shows the start view, with its sessions and a new session option

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

G3: opening an empty folder while a session is open still made a session (reference app_palette_test.odin:15 makes one).

## Cause

User 2026-11-30: a project can have many sessions; a folder open must never make a session by itself.

## Fix

A folder open (or project click) always shows the start view, also when another session is open: list the project's sessions (open one) and offer Start chat / Start worktree for a new session with the model and access chips. No session/create and no runner until the user picks Start. Approved difference from the reference.
