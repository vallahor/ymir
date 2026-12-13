# ymir TUI: the folder it opens in is the session project; old sessions can be reopened

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

The TUI did not tie the session to the folder where the user starts it, and old sessions were not easy to reopen.

## Cause

The TUI was a thin client with no project and session flow of its own.

## Fix

User 2026-12-10: `ymir` in a folder starts a session for that project (the folder is the project root, like the reference agents). The user can reopen old sessions of that project: a resume picker (/resume and a CLI flag) and a flag to continue the last one. Sessions stay in the server store; the TUI only picks them through the wire.
