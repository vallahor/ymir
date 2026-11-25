# Empty capabilities.methods means no method

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Client code that treats an empty method list as all methods.

## Cause

User 2026-11-22 (zig-port README decision 2, 01 3.1, af350025b): no backward compatibility.

## Fix

An empty or absent capabilities.methods: the host serves no method. The client calls only listed methods. No paths or tests for a host that does not list project/sessions.
