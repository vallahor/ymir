# Opening an unconnected long session takes 2 s because the skill baseline reads every user message

- Created: 2026-12-22
- Updated: 2026-12-22
- Verified: `zig build test_server -Dfilter="session: "` and cold opens of generated files

## Symptom

A sidebar click on a long session with no runner shows its history after about 2 s the first time, and fast when it is opened again.

## Cause

The host reads the snapshot without a runner, but `skill_baseline` looks for `<skill name=` in each user message before the cut. The index gave the rows, not their text: SQLite then read the whole text of 7,290 messages (76 MB) from a cold file. That was 1,713 ms of a 1,923 ms subscribe on a 2.6 GB session. A warm file hides it: on a generated file (7,333 messages, 76 MB) the open takes about 1,100 ms cold and 200 ms warm. The custom items (`x-ymir/custom`) had the same fault.

It is not a regression of the pooled snapshot read (0c55541e5): Debug builds of its parent and of `main` take 1.0 to 1.1 s and 1.1 to 1.2 s for the same open. The query has read each text since the first commit of the session module (574b09900): its SQL alone takes 1.2 to 1.6 s cold, and that of `main` 1.2 to 1.4 s. Commits before the Zig 0.18 port of 2026-12-16 do not build with the present Zig, so no older host was timed.

## Fix

The partial index `item_skill_message` holds only the messages that load a skill. The query must name it (`INDEXED BY`): SQLite prefers `item_kind_seq` and then reads each text again. Before a read, `skill_read` gets the count and the `octet_length` of the items from the row headers. Over 256 items or 4 MB in one source, the history opens without `x-ymir/skills`. When SQLite cannot use the index, the user messages are read in the same limits. The generated cold open then takes 145 to 185 ms.

A writer makes the index only in a file of at most 1,000 items whose user messages are in these limits: for 990 messages of 1 MB, the index delayed the first turn by 1.3 s.

Measure an open on a new clone of the file (`cp -c`: no page is in the file cache), and time each part of the read. In a test, use no clock: `limit_value_bytes` makes the open fail when a statement reads a long text.

## Where

- `server/src/session/session.zig`
- `shared/schema.zig`
- `server/src/session/session_test.zig`
