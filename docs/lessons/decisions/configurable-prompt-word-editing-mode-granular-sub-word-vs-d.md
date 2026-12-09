# Configurable prompt word-editing mode: granular (sub-word) vs default (OS standard)

- Created: 2026-12-08
- Updated: 2026-12-08
- Verified: not yet

## Symptom

Cmd/Ctrl+Backspace/Delete and Left/Right did not split camelCase/snake_case in normal prompt text, and preferences differ between granular sub-word editing and OS-standard editing.

## Cause

User decision (2026-12-08, refining Lessons #23 and #24): provide a configurable setting (closed Zig enum) with two modes: granular (sub-word) and default (standard software behavior).

## Fix

Add a setting (closed Zig enum, e.g. prompt_editing / word_editing: granular | default): (1) granular mode: Cmd (macOS) / Ctrl (Linux/Windows) + Backspace/Delete/Left/Right steps by sub-word across all text (camelCase hump, HTTP|Server, snake_case parts where foo_bar| deletes bar -> _ -> foo, punctuation, spaces), and Alt + Backspace/Delete/Left/Right goes to line start/end; (2) default mode: standard OS software bindings (Alt/Ctrl = whole word, Cmd = line start/end, keeping code_word_target inside @mentions). Implement after server restart.

## Where

- `ui/ymui/kit/text_field.zig`
- `ui/ymui/text_edit.zig`
