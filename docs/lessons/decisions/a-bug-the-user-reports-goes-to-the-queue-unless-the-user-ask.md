# A bug the user reports goes to the queue unless the user asks for it now

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

Main started a lane at once for a sidebar bug the user reported (+3 more hides live workers), ahead of the queued work.

## Cause

Main treated a reported bug as urgent work by default.

## Fix

User 2026-12-06: focus on the queue. A new bug or idea the user reports is diagnosed briefly and added to the queue (store lanes_1205 queue and queue-1205.md); a lane starts at once only when the user asks for it now. The backlog is large and the user wants it finished fast.
