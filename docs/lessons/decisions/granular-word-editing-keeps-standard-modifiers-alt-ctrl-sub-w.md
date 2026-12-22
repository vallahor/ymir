# Granular word editing keeps Standard modifiers (Alt/Ctrl = sub-word, Cmd = line)

- Created: 2026-12-09
- Updated: 2026-12-09
- Verified: not yet

## Symptom

Granular mode inverted Alt/Option and Cmd, so Option+Backspace deleted the whole line instead of a sub-word on macOS.

## Cause

User correction (2026-12-08, refining Lesson 311): Granular deleted the whole line while Standard worked as expected; keep OS-consistent modifiers.

## Fix

In WORD_BINDINGS_GRANULAR (ui/ymui/kit/text_field.zig), map Alt and Ctrl + Backspace/Delete/Left/Right to .subword and Super (Cmd) to .line — matching Standard's modifiers and only changing .word to .subword. Update SettingsPages.zig description, settings_keyboard.zig keycaps, and tests.

## Where

- `ui/ymui/kit/text_field.zig`
- `ui/app/pages/settings/SettingsPages.zig`
- `ui/app/pages/settings/settings_keyboard.zig`
- `ui/ymui/text_input_test.zig`
- `ui/app/pages/settings/settings_window_test.zig`
