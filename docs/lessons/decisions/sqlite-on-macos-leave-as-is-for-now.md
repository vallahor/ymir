# SQLite on macOS: leave as is for now

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

macOS links the system SQLite and the server refuses versions below 3.51.0, so macOS 15 and older cannot run ymir-server.

## Cause

release-legal added a startup version check; only Linux and Windows bundle the 3.51.0 amalgamation.

## Fix

User decision 2026-11-22: option C, leave as is, rethink later. Options on file: A bundle the amalgamation on macOS too (+1.5 MB), B lower the minimum to the features we use.
