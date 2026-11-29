# external disk: archive finished folders only, through the guarded script

- Created: 2026-11-29
- Updated: 2026-11-29
- Verified: not yet

## Symptom

A bench folder symlinked to the USB HDD while runs wrote there: consent store CantOpen on the symlinked path and tool time 37 s vs 11 s.

## Cause

Live runs wrote through a link to a slow USB disk; the store refuses a symlinked path; the disk is slow for SQLite and builds.

## Fix

Use .ymir/local/runs/main-build-slots/archive-runs.sh DIR: it moves a folder only when the disk is mounted, no file changed in 60 min, lsof shows no open file and the file count matches; then one link. Never put live runs, builds, caches, worktrees or bench rows in progress on the HDD.
