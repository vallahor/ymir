# Opening an unconnected long session takes 2 s because the skill baseline reads every user message

- Created: 2026-12-22
- Updated: 2026-12-22
- Verified: `zig build hostlink_probe -- zig-out/bin/ymir-server open_history` and private copies of real sessions

## Symptom

A sidebar click on a long session with no runner shows its history after about 2 s the first time, and fast when it is opened again.

## Cause

The host reads the snapshot without a runner, but `skill_baseline` looks for `<skill name=` in each user message before the cut. The index gave the rows, not their text: SQLite then read the whole text of 7,290 messages (76 MB) from a cold file. That was 1,713 ms of a 1,923 ms subscribe on a 2.6 GB session. A warm file hides it, so a probe that writes its own data does not show it.

## Fix

The partial index `item_skill_message` holds only the messages that load a skill. The query must name it (`INDEXED BY`): SQLite prefers `item_kind_seq` and then reads each text again. A writer makes the index only in a file of at most 1,000 items, because it takes 7 s in the 2.6 GB file and the runner start would wait for it. A file with no index and more than 256 user messages gives its history without `x-ymir/skills`. The same cold open then takes about 0.2 to 0.3 s.

Measure an open on a new copy of a real file (cold), and time each part of the read.

## Where

- `server/src/session/session.zig`
- `shared/schema.zig`
- `tools/hostlink_probe.zig`
