# Build and release steps are Zig in build.zig, not Lua scripts

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

Main asked lane WR to add Windows targets to tools/release.lua and run it from a zig build step.

## Cause

User 12-02 (strong): all the code must be Zig, not Lua; Zig has a build system, do not make another one. A release must come from zig build alone on a fresh machine.

## Fix

Release, packaging and other build chores are build.zig steps or small Zig programs that build.zig compiles and runs (b.addExecutable + addRunArtifact). No new tools/*.lua for build or release. This supersedes the AGENTS.md line that project scripts are Lua for these chores; existing tools/*.lua move to Zig in a later lane.
