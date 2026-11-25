# Global provider consent is an explicit grant

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Open question: global consent for provider plugins.

## Cause

Pinned text has per-root consent only; Zig policy change by the user.

## Fix

Allow an explicit user grant for a provider-only package, default disabled, bound to installed content, revoked on replacement. A mixed-role plugin gains no global tool or hook execution from it. Ordinary plugin consent stays per canonical worktree (08-plugins.md:115-125,142-150).
