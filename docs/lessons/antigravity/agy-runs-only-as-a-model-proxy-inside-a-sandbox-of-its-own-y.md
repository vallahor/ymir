# agy runs only as a model proxy inside a sandbox of its own; ymir runs every tool

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

AGP review: agy started with --dangerously-skip-permissions; only agy honouring tools: [] stops a native read/write/run before it happens.

## Cause

User 2026-12-04: agy is only a proxy and ymir executes everything; the model could still ask agy to run something and ymir would lose control; check whether sandboxing agy is worth it. Main chose the option easiest to control.

## Fix

Defence in depth: (1) agy always runs under an OS sandbox profile of its own: read/write only its own state folders, read its install and system libs, network open; no project folder, no ymir state or secrets (codemode runs in ymir). No OS sandbox: refuse to start agy with a clear reason. (2) The first native agy tool stops the child (done, ecdb80c7a). (3) Remove --dangerously-skip-permissions once a real trace shows agy asks over ACP; ymir then denies every tool except codemode before it runs. A tool_call with no name is disallowed.
