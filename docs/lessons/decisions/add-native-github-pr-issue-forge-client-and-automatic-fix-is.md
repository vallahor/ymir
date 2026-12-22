# Add native GitHub PR/Issue forge client and automatic fix{issue/pr} and code{fix='#N'} subagent targeting

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Models fall back to gh CLI or manual copy-paste to inspect issues/PRs and write boilerplate subagent briefs for fixing a GitHub issue or PR.

## Cause

User 2026-12-09 requested automatic issue/PR fixing ergonomics (code{fix='#N'}, fix{issue='N'}, fix{pr='N'}) and native GitHub PR/issue integration.

## Fix

Add a native Zig GitHub forge module (owner/repo detection from origin, vault/keychain/env token without context leakage, typed Issue/PR/Review/Checks fetch and actions) plus a typed ForgeRef parser and context builder so fix{issue='#123'}, fix{pr='#456'}, and code{fix='#123'} automatically hydrate issue/PR details, failing checks, review comments, lane name, and branch target into the subagent brief.

## Where

- `ui/app/pages/source_control/github.zig`
- `server/src/subagent/start_git.zig`
- `server/src/subagent/start_context.zig`
