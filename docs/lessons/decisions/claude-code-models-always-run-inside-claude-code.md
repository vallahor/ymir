# claude-code models always run inside Claude Code

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

With the claude-subscription plugin enabled, claude-code/<id> went to the plugin route (74c25364) and claude-code/sonnet failed with HTTP 404 model: sonnet.

## Cause

User 12-02: pick the option that is best, most practical and easiest to use. The reference always runs claude-code inside Claude Code (a0301b53d src/agent/claude.odin:13).

## Fix

claude-code/<id> always runs inside Claude Code, as the reference does. The direct subscription route is chosen only with claude-subscription/<id> models. Remove the reroute of 74c25364.
