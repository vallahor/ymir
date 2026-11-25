# Zig and reference ymir are one software: same names, contracts and state; no foreign-host refusal

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Workers added a separate state folder, a renamed host and a client refusal of the reference host.

## Cause

User 2026-11-22: same software in another language; same contracts; both read the state the same way.

## Fix

Keep ~/.ymir, .ymir/local, ymir-server. The Zig client attaches to any ymir host on the socket and must work with it; a failure against the reference host is a contract bug to fix, not a reason to refuse. To run the Zig host, stop the reference host.
