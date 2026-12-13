# Remove old/new from single-file edit{} and resume{}; use positional lines/line only (keep find/with for bulk replace)

- Created: 2026-12-12
- Updated: 2026-12-12
- Verified: not yet

## Symptom

Keeping old/new alongside positional lines/line in single-file edit{} and resume{} caused models to ignore lines/line (0% adoption in bi-W) or fall back to old/new when resume_run hit an error.

## Cause

Dual syntax in docs/errors and resume{old, new} kept models anchored to old/new string matching instead of line-addressed edits.

## Fix

User 2026-12-12: remove old/new completely from single-file edit{} and resume{} (use positional lines={a,b} / line=N with replace/before/after, plus resume{code=...}). Keep find/with and steps={{find, with}} only for multi-file bulk replace (replace_all). Also fix resume_run to preserve runner.helper_tools.

## Where

- `server/src/codemode/unified_edit.zig`
- `server/src/codemode/resume.zig`
- `server/src/codemode/codemode.zig`
- `server/src/codemode/description.zig`
