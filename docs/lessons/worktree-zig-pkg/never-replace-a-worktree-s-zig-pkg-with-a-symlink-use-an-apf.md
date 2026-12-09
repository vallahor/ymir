# Never replace a worktree's zig-pkg with a symlink; use an APFS clone (cp -cR) instead

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

After zig-pkg in lane worktrees became a link to the main checkout's zig-pkg, every zig build failed: uucode_generate FileNotFound.

## Cause

The uucode run step does cd zig-pkg/<pkg> && ./../../.zig-cache/o/...; ../../ resolves through the link into the main checkout's .zig-cache.

## Fix

To save disk, give a worktree an APFS clone: rm the folder, then cp -cR <main>/zig-pkg <worktree>/zig-pkg (copy-on-write, near zero space). Never symlink zig-pkg.
