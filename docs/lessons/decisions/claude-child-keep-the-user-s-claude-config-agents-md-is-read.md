# Claude child: keep the user's Claude config; AGENTS.md is read by Claude Code itself

- Created: 2026-11-22
- Updated: 2026-11-22
- Verified: not yet

## Symptom

Does the claude child read AGENTS.md? Does ymir add Co-Authored-By?

## Cause

Claude Code 2.1.329 loads AGENTS.md where CLAUDE.md would load when the project has no CLAUDE.md (default). Attribution is a per-user Claude setting.

## Fix

User decision 2026-11-22: do not inject AGENTS.md. Respect the user's Claude attribution config; a ymir setting may override it, default inherit.
