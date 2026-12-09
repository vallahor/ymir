# User requests and the lane queue live in the project db, not in agent memory

- Created: 2026-12-05
- Updated: 2026-12-05
- Verified: not yet

## Symptom

Requests the user made in sessions (fixes, lanes, the queue) got lost on folds and agent crashes; the queue lived in store() and resume notes. The earlier request to keep this in the db was itself lost.

## Cause

User 2026-12-05: 'eu ja tinha solicitado disso ser no db e ter um backlog de coisas solicitadas em sessoes, pq com o fold elas se perdem'. Lessons hold rules, not work items.

## Fix

A request backlog in project.db: one row per user request (text, session, at, state open|queued|in_lane|done|dropped, run, decision). Tools add/update rows; query{from="requests"} reads them; each fold summary and resume lists the open rows; the GUI shows them. The lane queue is these rows, never only store(). Decision files are mirrors of lessons rows (db is the source).
