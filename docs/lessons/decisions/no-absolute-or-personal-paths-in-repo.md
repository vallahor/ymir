# No absolute or machine-specific paths in tracked files

- Created: 2026-12-24
- Updated: 2026-12-24

## Symptom

A tracked repo file referenced a user-specific local tool directory (`~/.pi/...`). Other contributors
and machines do not share personal tool paths or local filesystem paths.

## Fix

User decision 2026-12-24: never write absolute filesystem paths or machine/user-specific paths in
tracked repository files, skills, docs, tests, or audit reports. Use only repo-relative paths and
generic names; personal skill/tool preferences belong outside the repository in user config.

## Where

- `AGENTS.md`
