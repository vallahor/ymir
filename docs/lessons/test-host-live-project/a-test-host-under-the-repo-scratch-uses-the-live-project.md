# A test host under the repo scratch uses the live project

- Created: 2026-11-23
- Updated: 2026-11-23
- Verified: not yet

## Symptom

start{} fails with 'unknown request start' for every caller; dev-* binaries appear in the live .ymir/local/bin

## Cause

Host-spawning tests put fixtures under the run scratch /Users/vallahor/projects/ymir/.ymir/local/tmp/<run>; paths.project_root walks up to the repo .git, so the Zig test host uses the live .ymir/local and answers live requests; orphan hosts (ppid 1) outlive the tests

## Fix

Kill orphan .zig-cache/o/*ymir-server processes with ppid 1; run tests with TMPDIR inside the worktree; fixtures must make their own .git boundary and end their children on teardown

## Where

- `server/src/workers/requests.zig`
- `server/src/platform/paths.zig`
