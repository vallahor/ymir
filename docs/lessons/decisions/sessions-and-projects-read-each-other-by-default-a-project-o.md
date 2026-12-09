# Sessions and projects read each other by default; a project or session can lock its reads; sessions can drive other sessions and projects

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

A session reads only its own tree (db{} and query{} refuse other sessions and other projects); it cannot ask another session's context, message its main, read the replies, or start ymir in another project.

## Cause

User 2026-12-05: cross-session and cross-project reads are important; the default is open, and the person configures a lock per project or session.

## Fix

Default open: any session reads any session and project (read-only); settings lock a project or session. A session can open an oracle/btw on another session, message its main and read the answers, and start ymir in another project to orchestrate it. Same actor API as workers: direct structures on one machine, JSON RPC when remote. Credentials never readable; writes stay under the target's policy. Needs independent review. Extends lesson 176.
