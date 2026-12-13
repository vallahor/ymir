# ymir with no arguments opens the TUI; with arguments it is a CLI

- Created: 2026-12-10
- Updated: 2026-12-10
- Verified: not yet

## Symptom

Lesson 367 split the binaries (GUI is ymir-gui, TUI is ymir) without saying how ymir behaves with arguments.

## Cause

User 2026-12-10: like the terminal agent the user named, calling ymir in a terminal opens the TUI; passing arguments makes it a CLI.

## Fix

ymir (no args) starts or attaches to ymir-server and opens the TUI. ymir <args> runs as a CLI (one prompt, subcommands such as vault, attach) and exits; no TUI. ymir-gui is the desktop client. All talk to the server only through the wire.
