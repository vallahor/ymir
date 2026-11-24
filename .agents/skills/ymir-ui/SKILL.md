---
name: ymir-ui
description: >-
  Load only for changes to GUI pixels or TUI cells: drawing in ui/ymui, ui/gui, ui/app or
  ui/tui, or changes to what the gallery or captures draw. Do not load for server work
  or for wire or client logic that does not change drawing.
---

# Verify a drawing change

Run these steps in order for each drawing change. A passing test does not replace a capture.

## 1. Find the reference before you draw

- Find the same widget and state. Follow the caller to the widget, then to the spacing,
  size and theme tokens it uses. Note the source file, lines and token values.
- For GUI app screens, set `ref` to the repository path in
  `docs/parity/codemode-harness-policy.md:162`. Read the reference only with
  `git -C "$ref" show a0301b53d:<path>`. Do not check it out.
- For kit behavior and states, use `longbridge/gpui-kit` at `59d2accb`. For TUI drawing,
  use the matching TUI reference scene. Record a missing match. Use the nearest existing
  token if the reference has none. Do not guess a size.
- Apply the latest user decisions first. Keep scene-specific values in the lane brief.

## 2. Use the same geometry for layout and drawing

- Use reference tokens for padding, sibling gaps and theme colors. Measure the content
  that you draw to size its box. Do not use sibling gaps as box padding.
- For an editable field, derive the content box from the frame and the padding. Use the
  same text origin, line metrics and scroll offset for text, placeholder, caret and
  selection. Clip those marks to the content box. Draw the focus ring at the frame edge
  the reference uses, independently of the content clip.
- Keep the reference status or selection glyph when the state changes. Change its color,
  not its shape, unless the reference changes the glyph.

## 3. Capture the states that can fail

- Use Targino by default. Capture GUI at s1 (1x) and s2 (2x). For TUI, capture the cell
  grid at normal and narrow widths. Also check narrow GUI widths if layout can change.
- Capture the whole view and a crop of each changed region. Use short and long content
  and each applicable state, including hover, press, keyboard focus, disabled, loading
  and selected. Use the same content, state, viewport and scale in the reference capture.
- For fields, capture two stacked controls. Show the empty placeholder, then typed text
  with the caret visible at the start and end. Select text at the clip edges. Include
  horizontal overflow for a single line and vertical overflow for multiple lines.
  Move focus to the other field. Test every field height that the change affects.

## 4. Measure the capture

- Zoom in without smoothing. For each changed box, measure L/R/T/B from the drawn edges
  to the first and last ink. Use physical pixels from the PNG at s1 and s2, or TUI cells.
  Report all four numbers. Do not substitute layout values. For vertical label insets,
  measure cap top to baseline. Do not recenter each string by its descenders.
- Measure the same edges in the reference. For symmetric content, L and R must match,
  and T and B must match, within 1 physical px (exact in cells). For aligned content,
  compare with the reference. Do not count unused text width as trailing padding: use
  an overflow case to find the clip edge and verify the trailing inset.
- For fields, record the frame and content box edges (x0, y0, x1, y1). Measure the
  placeholder and typed text insets separately. Measure the caret x, top and bottom,
  the selection bounds and the focus ring offsets at each scale. Use a draw dump to locate
  an invisible clip edge, then confirm it with overflow in the capture.
- Check the failure list below. Add a test for each affected geometry rule. Assert on the
  rendered cells or draw geometry, not the layout input. Include a case that rejects the
  bad result, such as a zero inset or a caret that crosses the clip edge.

## 5. Compare and report before sending a capture

- Put candidate and reference captures side by side at each scale. Compare the whole
  view and the same state crops. Fix a mismatch and repeat the checks.
- In the report, give the reference file and line citations with the tokens, and the
  absolute paths to both captures at each scale. For each widget and state, give the
  measured and expected L/R/T/B and the result. For fields, include the frame and content
  edges, caret and selection bounds, and focus ring offsets. Include the side-by-side
  comparison. If a previous capture pair exists, report changed pixels and the largest
  channel difference with zero tolerance.
- Do not send a capture for review if a check fails or proof is missing. Report what
  blocks the check, including a missing reference capture, instead of claiming parity.
- Keep new captures pending. Never re-record a golden or baseline without user approval
  of that exact PNG. After approval, commit only the approved PNG bytes and verify with
  `cmp`. Do not edit `docs/parity/visual`.

## Look for these failures in the capture

- **Field text or caret on the frame (Name and Notes):** compare the border-to-text and
  border-to-placeholder distances with the reference. At line start, the caret must sit
  at the padded insertion point, not on the first glyph. Reject a caret or selection that
  leaves the content box or reaches the next field. Check that only the focused field
  has a caret and that its ring follows the reference frame without moving the text.
- **Missing or doubled insets:** measure pane text, row fills and card actions from the
  enclosing edge. Check both sides in the full view. Measure the top and trailing inset
  of a card action. Reject text that touches a border or a hint that touches its bar.
- **Uneven gaps or stretched controls:** measure between every pair of siblings, including
  a field and its counter, and a tag label and its Remove icon. Check the button or chip
  with both label lengths. Hover at its visible edge and beyond it to check the hit area.
- **Misaligned ink or lost icons:** compare text and icon center lines in the crop.
  Check that a long label clips or uses an ellipsis without hiding its trailing action.
- **Wrong state glyph or unreadable ink:** compare state crops for glyph changes. For a
  color change, report the actual ink-to-fill contrast: at least 4.5:1 for text or 3:1
  for large text and icons. Do not judge contrast from the theme token alone.

When the user rejects a capture, add or improve the check that would have found the error.
Keep the scene details in the lane brief.
