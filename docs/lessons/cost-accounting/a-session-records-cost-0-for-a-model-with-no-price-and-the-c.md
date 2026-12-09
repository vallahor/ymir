# A session records cost 0 for a model with no price, and the compaction call has no recorded usage

- Created: 2026-11-30
- Updated: 2026-11-30
- Verified: not yet

## Symptom

galfo session s_c517239e8f3253e5 (2026-11-29, Zig GUI host): every assistant usage has cost 0 and costAccounting unknown=1; the console shows 9,292,191 input and 155,690 output tokens ($7.56) while the session records 9,152,628 and 152,207.

## Cause

No price for anthropic/claude-opus-5-5 in the price lookup; the threshold compaction call (tokens_before 180180, tokens_after 20945) is not written with its usage.

## Fix

Open: lane S10. Add the model price (check the reference price table first) and record the compaction call usage and cost in the session, if the reference does; the GUI then shows the real session cost.
