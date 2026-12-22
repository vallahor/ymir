# Targino muted text is #8d817e, not the Zed value

- Created: 2026-12-22
- Updated: 2026-12-22

## Symptom

The Targino muted text `#7e706c` (Zed `text.muted`) on the canvas `#121112` was 3.97:1. The rule is 4.5:1 (audit CHAT-12, SETTINGS-11; backlog #2573).

## Cause

The theme used the Zed value without a change.

## Fix

User decision 2026-12-22, from three captures of the same screen: option B, `#8d817e` (5.00:1 on the canvas). The GUI, the Titan design system and the TUI use the same value. Do not set it back to the Zed value.

## Where

- `ui/ymui/themes.zig` (`TARGINO`)
- `ui/app/components/ymir_ds.zig` (`targino_source`)
- `ui/tui/theme.zig` (`TARGINO`)
