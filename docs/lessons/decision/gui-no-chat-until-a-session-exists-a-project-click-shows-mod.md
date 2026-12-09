# GUI: no chat until a session exists; a project click shows model pick and Start chat / Start worktree

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

A project click and the start screen always show a chat with a composer, which needs a host and runner for each project at once.

## Cause

User 2026-11-30: wants no host started per project until the user starts something.

## Fix

A project click shows a start view: a model picker and the actions Start chat and Start worktree, with no composer. The start screen has no prompt composer. A composer shows only in an existing session (a click on a session) or after Start. The runner starts on Start. A difference from the reference approved by the user.
