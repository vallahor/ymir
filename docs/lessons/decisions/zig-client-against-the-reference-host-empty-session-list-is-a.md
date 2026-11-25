# Zig client against the reference host: empty session list is a known limit

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

The Zig client shows no sessions on the reference host, which does not serve project/sessions.

## Cause

User 2026-11-22 chose B (zig-port 01-server-api.md 3.1, ddca8110c): a disk-scan fallback ties the client to the disk layout and dies with the Zig host.

## Fix

Client uses the wire only: call project/sessions only when capabilities.methods lists it; otherwise an empty list. No project.db fallback. A real need is fixed in the reference host.
