# The Zig ymir uses the ymir names: ~/.ymir, .ymir/local, server name ymir-server

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

A worker moved the Zig state to ~/.ymir-zig and .ymir/local-zig and named the host ymir-server-zig.

## Cause

User decision 2026-11-22 (strong): it must be only 'ymir'. Supersedes the separate-folder part of the earlier no-attach decision.

## Fix

Keep ~/.ymir (Windows: the reference's folder), .ymir/local and server_info name ymir-server. Tell the Zig host from the reference by an x-ymir/version field or the version string, not by the name or folder. While the reference host runs on ~/.ymir, the Zig client refuses it with a clear line; test with YMIR_STATE_DIR.
