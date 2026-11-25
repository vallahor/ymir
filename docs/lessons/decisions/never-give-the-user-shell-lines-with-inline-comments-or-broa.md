# Never give the user shell lines with inline comments or broad pkill

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

The user pasted `pkill -TERM -f 'zig-out/bin/ymir-server --host'   # só o host Zig` in zsh and the whole desktop session ended (reboot at 12:26 on 2026-11-22).

## Cause

zsh has interactivecomments off by default, so `#`, `só`, `o`, `host`, `Zig` became extra pkill patterns; macOS pkill matches any pattern, and `o` matched loginwindow and WindowServer.

## Fix

Commands for the user: no inline `#` comments (explain in prose), no pkill/killall with -f patterns; stop a process by its pid (`kill PID`) or by an exact tool command (`ymir-server stop`-style). Check each pasted line in zsh semantics.
