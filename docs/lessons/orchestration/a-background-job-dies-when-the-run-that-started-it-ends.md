# A background job dies when the run that started it ends

- Created: 2026-12-06
- Updated: 2026-12-06
- Verified: not yet

## Symptom

TOOLING started the TR-7 bench v4 as jobs b1/b2 and then ended its turn; 12-06 the build stopped at arm-new, no bench process ran and bench-tr7.md stayed 'Results: pending'.

## Cause

Background bash jobs belong to the run; when an orchestrator ends (done), its jobs stop with it. Main also lost the hours it assumed the bench was running.

## Fix

A long bench or build must run where the owner stays alive: main runs it as its own job, or the orchestrator waits on it (wait <= 115 s per call) before done{}. Before reporting 'bench running', check the process or the output file grows.
