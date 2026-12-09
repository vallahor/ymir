# The aim is lower cost and time: fewer calls with richer answers; the server is never the bottleneck

- Created: 2026-11-26
- Updated: 2026-11-26
- Verified: not yet

## Symptom

Main measured cost per run but had no rule for the trade between bytes per call and the number of calls.

## Cause

User, 2026-11-26: each call sends the whole context again, so some more tokens in one answer are paid back by fewer calls. The server must answer fast enough that the model is the only wait.

## Fix

Order: 1) the server is not the bottleneck (tests integrated in the call, streaming, speculative runs). 2) then shape the model's answer: put more task-relevant context in each result and take thinking away from the model. Mechanisms that exist for this: Lua `resume` (the model sends a patch and the run goes on from the stop point), streamed scripts. Judge a change by total cost and wall per task, not by bytes per call.
