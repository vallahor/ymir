# The live tool description is not the reference

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Main claimed the Refactor example must be after="^#include " from its own tool description.

## Cause

The running host is older than the pin; reference a0301b53d has after="^[#]include " (commit 65c4b63f8).

## Fix

For byte-equal model-visible text, read the pinned source (git show a0301b53d:src/agent_core/codemode.odin), never the description shown in the session.
