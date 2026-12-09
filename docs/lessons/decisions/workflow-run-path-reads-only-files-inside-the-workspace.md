# workflow.run path= reads only files inside the workspace

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

W2 added workflow.run{path=}; it read any path the read tool would, also outside the workspace.

## Cause

A durable program that runs on its own is more sensitive than a read; the user chose the stricter rule (2026-12-06).

## Fix

workflow.run{path=} accepts only a path inside the workspace (after symlink resolution); any other path is refused with a clear text. The read tool keeps its own rule. A test pins the refusal; independent policy review before merge.
