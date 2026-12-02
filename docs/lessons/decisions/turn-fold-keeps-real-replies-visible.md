# Turn fold keeps real assistant replies visible

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

A collapsed turn fold ("Show Work · <dur> ›") hides all assistant replies before the final one.
When the final reply is only a short sign-off or a settled empty reply, the real answer disappears
inside the fold.

## Cause

User decision 2026-12-02: adopt the turn fold reply retention rules as an approved
difference from the reference (`a0301b53d:src/agent/fold.odin`).

## Fix

Keep the reference turn fold for finished turns, and add a reply retention selector that keeps
visible: (1) the assistant reply before an answered question card (`ask_user`), (2) the reply a
mid-turn steer responded to (120+ bytes and not interim narration, or any reply after an
interactive pause), and (3) a substantial answer before a short sign-off when only housekeeping
tools ran in between. Drop a settled blank reply when the turn has a real reply; keep "(empty
response)" when a turn has only a blank reply.
