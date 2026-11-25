# The Zig client never attaches to the reference host; Zig uses its own folders until the cut-over

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

zig-out/bin/ymir attached to the running reference host on ~/.ymir/run/host/server.sock and listed the reference's project sessions from .ymir/local.

## Cause

Both implementations share the default global state ~/.ymir and the project folder .ymir/local.

## Fix

User decision 2026-11-22 (strong): the Zig ymir must use the Zig server only. Until the cut-over the Zig build uses its own global state folder and its own project-local folder (one constant each), and the client refuses a host that is not this Zig build.
