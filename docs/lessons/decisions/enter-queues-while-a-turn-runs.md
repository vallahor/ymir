# Enter queues while a turn runs

- Created: 2026-12-22
- Updated: 2026-12-23
- Verified: not yet

## Symptom

What does Enter do while a turn runs?

## Cause

The GUI queued the prompt and the TUI steered the turn.

## Fix

User decision 2026-12-22: Enter puts the prompt in the queue, in the GUI and the TUI. A
separate option sends the prompt directly as a steer.

User decision 2026-12-23 confirms the keys of the TUI. While a turn runs, Enter queues the
prompt and Alt+Enter sends it as a steer. With no turn, Enter starts a turn and Alt+Enter makes
a new line.
