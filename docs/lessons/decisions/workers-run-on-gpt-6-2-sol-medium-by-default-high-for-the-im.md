# Workers run on gpt-6.2-sol: medium by default, high for the important ones

- Created: 2026-11-27
- Updated: 2026-11-27
- Verified: not yet

## Symptom

User 2026-11-26 22:50: "todos os proximos workers vao ser gpt sol 6.2 medium e os mais importantes no sol 6.2 high". Workers ran on claude-subscription/claude-opus-5-5 (weekly quota 87 % used).

## Cause

The user chose the worker model. No measured comparison of Sol 6.2 and Opus 5.5 on this project exists.

## Fix

Every NEW worker: model openai-chatgpt/gpt-6.2-sol, effort medium. Important ones (integrator, policy/security/process-control fixes, reviews, analysis): effort high. Running Opus workers finish on Opus; a resume of an ended Opus worker also moves to Sol. On a GPT quota error: tell the user, then the recorded fallback (Opus 5.5). AGENTS.md still names gpt-6.2-astra for critical reviews: the user's newer order wins until he says otherwise.
