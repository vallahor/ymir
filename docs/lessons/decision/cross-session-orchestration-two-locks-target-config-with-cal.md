# Cross-session orchestration: two locks, target config with caller cap, app-only notice, SSH remote, sibling reads open

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

XS design asked five questions about cross-session and cross-project control (design-xs.md section 10).

## Cause

User decision 2026-12-05: a model may orchestrate other sessions and projects freely, each with its own workers, as in pi.

## Fix

Two keys: cross_read (open|locked) and cross_drive (open|ask|locked), default open. A started or messaged session runs under its own project config, capped by the caller's narrower mode. A consult of another session gives an app event only, no notice in that main's context. Remote: SSH bridge only, no TLS or tokens. Workers of one session read each other's conversations by default; the session lock closes it.

## Where

- `.ymir/local/runs/yw_9830df2827d9e5c1/design-xs.md`
