# Server is 100% only with the reference optimizations ported

- Created: 2026-11-25
- Updated: 2026-11-25
- Verified: not yet

## Symptom

Zig server passed parity and speed rows but lacked reference caches (definitions cache, per-script file cache and others).

## Cause

The port tracked input/output parity and four bench rows; it never inventoried the reference's execution and memory optimizations.

## Fix

User ruling 2026-11-25: search everything the reference does to optimize, implement each in Zig, keep I/O byte-equal. The server is not 100% until this part of the port is complete. Inventory: reference-optimizations.md from the audit run.
