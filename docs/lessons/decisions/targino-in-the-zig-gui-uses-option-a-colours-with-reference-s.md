# Targino in the Zig GUI uses Option A colours with reference-style tabs

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

Lane TZ proposed three Targino palettes (A: the user's Zed targino.json values, B: Zed-Ladder, C: Velvet Lift) and prototyped B (126d2268).

## Cause

User 12-02: the A versions look best, but in the A capture the tabs and the background outside the splits were not good.

## Fix

Use Option A hex values (runs/yw_64d4171356ec3a91/theme-study.md section 4.2) with the role wiring. Tabs keep the current look: flat strip, active tab marked by an outline in the thin divider colour (the line under the Diff panel header), open towards the content; the background between and around split panes must not show as a different band.

## Where

- `.ymir/local/runs/yw_64d4171356ec3a91/theme-study.md`
