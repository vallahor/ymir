# Targino diff colors are the Zed theme keys

- Created: 2026-12-01
- Updated: 2026-12-01
- Verified: not yet

## Symptom

User 12-01: the Zed diff colors of the same Targino theme look much better than the ymir Zig diff colors.

## Cause

ymir Targino mixed success #82af5f and danger #d98592 at 10 % over the panel fill; Zed uses the theme's own hunk keys (~/.config/zed/themes/targino.json lines 108-113 and 166-169).

## Fix

Targino diff fills = editor.diff_hunk.added.background #1a563f40 and deleted.background #9d264033 composited over #121112 (#14221d, #2e151b); bar, sign and line number = version_control.added #1a563f and version_control.deleted #9d2640 (Theme.diff_add_ink, diff_remove_ink). Other presets keep the 10 % mix. Supersedes the 10-14 % tint of the earlier diff color decision for Targino only.

## Where

- `ui/ymui/themes.zig`
