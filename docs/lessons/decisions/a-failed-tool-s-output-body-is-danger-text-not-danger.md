# A failed tool's output body is danger_text, not danger

- Created: 2026-12-02
- Updated: 2026-12-02
- Verified: not yet

## Symptom

The body of a failed tool call's output was drawn in full `danger` red. In Targino and in the
other themes the whole block was too bright, and the real error marks did not stand out.

## Cause

`draw_output_content` and `draw_line` in `ui/app/pages/chat/timeline/timeline_view.zig` took `.danger` for every
plain line of a failed call. The reference does the same (`src/gui/app_tools.odin:750` at
`a0301b53d`).

## Fix

User decision 2026-12-02 (lane DG), a difference from the reference: a derived color token
`danger_text` is muted text with 40 % danger (`themes.DANGER_TEXT_PERCENT`), made the way
`diff_remove` is made (`themes.mix`). Each RGB theme gets it in `themes.theme`; theme files get it
in `WindowThemes`; a terminal theme keeps `danger`, because a mix has no ANSI index. Only the
failed output body uses it. The X icon, the "exit N" label and the error-line marks keep `danger`.

## Where

- `ui/ymui/themes.zig`: `DANGER_TEXT_PERCENT`, `danger_text`, `theme`.
- `ui/ymui/command.zig`: `ColorToken.danger_text`.
- `ui/app/pages/chat/timeline/timeline_view.zig`: `draw_output_content`, `draw_line`.
- Tests: `themes: each theme has a danger_text of muted with danger, apart from danger`,
  `tool output: a failed call's body is danger_text, its X and exit mark stay danger`.
