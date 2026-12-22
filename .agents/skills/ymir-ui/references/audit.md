# UI audit: method and checklist

Read this file only for an audit of the GUI or the TUI. An audit finds faults and writes fix
lanes. It does not change product code.

## Method

1. Scope. Name the base commit, the screens and the theme (Targino, A1). One screen at a time:
   one area, one question, a time box.
2. Not findings. Read the titles in `docs/lessons/decisions/`. Behavior that a decision records
   is not a finding: name the decision. A gap that `docs/design/gui-gaps-lanes.md`,
   `docs/design/ymui-phase2.md` or an earlier audit in `docs/design/` already has is referenced by
   its id, not repeated. Say which earlier findings are fixed.
3. Source pass. For each screen read its draw code and list: each row and its columns, each
   action, each state, each raw number, each hand-drawn widget. Use the scans below.
4. Rendered pass. Run the screen (`zig build headless -Dgui` with a script, or a screen test)
   at s1 and s2, at a wide and a narrow width. Read rects by tag. A finding from source only
   says "source trace, not rendered".
5. Data pass. For each list and page: loading, empty, error, full, the longest value, the
   shortest value.
6. Keyboard pass. Tab through the screen: order, visible ring, Esc, Enter, no trap.
7. Scale and time pass. Find each limit of the screen (`_MAX`, a page size, a fixed array) and run
   the screen with more items than the limit. Run it with a slow host and with a cold start.
   A fixture smaller than the limit proves nothing: name the limit and the count in the report.
8. Write each finding (format below). Rank by user impact. Group the fixes into lanes of one
   topic, 25 to 60 turns, with an exit check that is a test on rendered rects.

## Scans

Run them from the repo root. A hit is a place to read, not yet a finding.

| Rule | Scan |
|---|---|
| D1 raw numbers | `grep -rnE '\.fixed = [0-9]|[0-9]+ \* scale' ui/app --include='*.zig'` |
| D3, D4 rows | In each file with `SettingsRow`: a `SettingsRow.new` between a `defer SettingsRow.end` and the end of its scope is a row inside a row. |
| D7 names | `grep -rn 'Toggle.draw(ctx, @src(), ""' ui/app` and each `IconButton` with no tooltip |
| D11 old calls | `zig build ui_lint`; `grep -rnE 'list_item\(|segmented\(|box_begin\(' ui/app` |
| D11 copies | A kit component with 0 uses in `ui/app` (count as in `docs/ymui-kit.md`) while a screen draws the same widget by hand |
| D6 tokens | A fill token (`diff_add`, `diff_del`, `selection`, `hover`) as a `.color` or `.text_color` |

## Checklist

Layout
- [ ] Every inset and gap is a `Space` token (D1). Equal sides use one token (P1).
- [ ] The gap between groups is larger than the gap inside a group (D2).
- [ ] No card in a card; no border that only replaces a gap.
- [ ] Rows of one list share the x of the icon, the title and the control (D3).
- [ ] No row opens in the control slot of another row (D4). Child rows indent by one token.
- [ ] Squint test on the s1 capture at 25 %: the first, the second and the third thing are the
      ones the task needs.
- [ ] A glyph in a badge or a button, also one that shows only on hover, has its center within half
      a physical pixel (M4), at zoom 1 and 1.25 and at density 1 and 2.
- [ ] One density in one list: 28 px rows for menus and lists, 36 px minimum for settings rows.

Text
- [ ] Roles only, at most 3 in a view (D5). The same role is the same on every screen.
- [ ] Prose and rows sit in a `PageColumn` (720 px).
- [ ] The longest and the shortest value: wraps or cuts with `…` and a tooltip (D9).
- [ ] One word for one thing; the same capital letters and punctuation in every label.

Color
- [ ] Ink on the composited fill: 4.5:1 for text, 3:1 for large text and icons (P6), in every
      state, in Targino and one light theme.
- [ ] A fill token is not a text color (D6). A state is not shown by color alone.
- [ ] Elevation is page, surface, raised or modal. No ad hoc shadow.

States
- [ ] Each control: rest, hover, press, keyboard focus, disabled; selected, loading and error
      where applicable (D7, M2).
- [ ] The ring shows after Tab only and moves nothing (P4).
- [ ] Each control has an accessible label (D7).
- [ ] The hit box is at least 22 px high, 24 px where there is room. Hit boxes do not overlap.
      Hit-test the edge (P2).
- [ ] On, off, selected, busy and failed show in the row itself.

Data
- [ ] Loading, empty, error and full exist for each list and page (D8).
- [ ] Empty names the next action. An error names what failed and what to do.
- [ ] No made-up 0 for an absent value.
- [ ] Loading keeps the frame; nothing jumps when the data arrives.

Scale and time
- [ ] Each list, search and picker: tested with more items than its limit. Every item can be
      reached by scroll and by search. A page size is never a cap for the user.
- [ ] What the user marked (pinned, selected, open, a draft) stays when newer items arrive, when
      it is older than the first page, and after a restart.
- [ ] Each open, switch, search and send: time from the action to the first content, cold and
      warm, with a small and a large item. Over 100 ms has feedback; over 1 s is a finding.
- [ ] A late reply, no reply and a lost connection: a clear state, a way out, no lost input.

Actions
- [ ] List every action of the screen. Each one is named by its outcome (D10).
- [ ] One primary action. Secondary actions do not compete. Destructive: `danger` and a confirm.
- [ ] Cover the icons: can you still say what each action does?
- [ ] A modal has a title, Esc, Close and an outside press. A surface that the user can resize
      saves its size and has an action that restores the default size.

Motion
- [ ] Feedback 100 to 150 ms; a popup or a collapsible 120 ms; nothing longer than 300 ms
      without a reason.
- [ ] No motion on a keyboard action or on an action that the user repeats many times.
- [ ] `reduce_motion` gives a step and keeps the state change.

Reuse
- [ ] No widget drawn by hand when the kit has it (K3).
- [ ] No second implementation of a kit widget in `ui/app` (D11). List each copy with its users.
- [ ] Each kit component has a gallery entry and a row in `docs/ymui-kit.md` (K4).

Evidence
- [ ] Each fault has a frame test that fails today, or the audit says why it cannot (D12, P7).
- [ ] Captures: Targino, s1 and s2, the viewport named (M1, M2).
- [ ] Each "not checked" is in the report.

## Finding format

```text
<ID> <severity>: <what the user sees>.
- Where: <file:line> (<source trace | rendered: script or test name>)
- Rule: <D3 | P6 | A11 | decision file>
- Fix: <the change, with the token or the kit component>
- Check: <the rect assertion or the script that turns green>
- Size / lane: <S | M | L> / <lane id>
```

Severity:

- Blocker: a task cannot be done, or data is lost.
- Major: the layout is broken (overlap, a control at a different place in each row, text that
  cannot be read), a state is missing, or a control has no name.
- Minor: a raw number, a small misalignment (1 to 3 px), a duplicate widget with the same look.
- Note: a suggestion; it does not need a lane.

Size: S = under 25 turns, M = 25 to 45, L = 45 to 60.

## Sources of the checklist

The principles and their sources (impeccable, shadcn, emil-design-eng, and the user's ui-ux and
qa skills) are in `principles.md` of run `yw_2f6d08e417846218`, and in short in
`docs/ymui-style-guide.md`.
