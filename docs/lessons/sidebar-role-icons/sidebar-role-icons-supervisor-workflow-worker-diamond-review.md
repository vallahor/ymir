# Sidebar role icons: supervisor workflow, worker diamond, reviewer eye, oracle glasses; activity line has a kind icon

- Created: 2026-12-04
- Updated: 2026-12-04
- Verified: not yet

## Symptom

Worker rows under a session show only a corner arrow; the activity line shows raw JSON such as {"command":"zig buil…

## Cause

User 2026-12-04: tree lines are harder; icons per role are simpler. Chosen from a rendered Lucide sheet.

## Fix

Lucide icons: supervisor = workflow, worker = diamond, reviewer = eye, oracle = glasses (replaces the corner_down_right arrow of lesson 129 and the old supervisor/oracle icons). The activity line under a worker shows an icon for the activity kind (hammer when building, and so on) and the command text, never raw tool JSON. Icon shape is fixed; status changes color only.
