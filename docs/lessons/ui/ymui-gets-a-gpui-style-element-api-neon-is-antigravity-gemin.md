# ymui gets a gpui-style element API; neon is antigravity/gemini-4-neon

- Created: 2026-12-03
- Updated: 2026-12-03
- Verified: not yet

## Symptom

The user said the current ymui begin/end API makes simple screens take many rounds and come out wrong (2026-12-03, "NAO ESTA COMO PEDI").

## Cause

The begin/end API came from the Odin version, which has no methods; Zig has methods, so a chained builder is possible.

## Fix

Build a Zig element API like gpui-ce / gpui-kit (div().flex().gap().child(), Button.new(id).label().on_click(cx.listener(...)), cx.notify()) on the Clay layout and ymui Context, with the same or better frame time and per-frame arena allocation. Two lanes: UY1 core (yw_f0ead4c4d6b7f4c5), UY2 components (yw_1cc5b9bafc7cb6a7). The user also allows antigravity/gemini-4-neon ("neon") at medium and high for workers, besides claude-subscription/claude-opus-5-5; at most 6 workers.
