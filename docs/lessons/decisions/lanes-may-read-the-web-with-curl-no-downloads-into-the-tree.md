# Lanes may read the web with curl; no downloads into the tree

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

Lane briefs said 'no web', so lanes skipped documentation and the main session claimed it could not read a public page, though curl works in codemode.

## Cause

The 'no web' rule was a brief habit, not a tool limit. User 2026-12-05: yes, lanes may use curl to read documentation.

## Fix

Brief base: read-only curl (or a downloaded copy under .ymir/local/runs/) is allowed for documentation, specs and issues. Nothing downloaded goes into the tree or a build step; no credentials or tokens in a request.
