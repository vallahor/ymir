# UI principles for ymir, mapped to ymui (2026-12-05)

Worker `yw_2f6d08e417846218`, base `b5e6220d7`. This file lists the principles that the sources
give and maps each one to our terms. The sources describe HTML and CSS. Our GUI is Zig: ymui
elements on Clay, kit components in `ui/ymui/kit`, drawn to Metal. A test reads the rendered
command rects and tags. Only the principle is kept; the HTML mechanics are not.

Mark: **D** = default rule, always loaded with the `ymir-ui` skill (section 6 of `SKILL.md`).
**A** = audit-only, in `.agents/skills/ymir-ui/references/audit.md`.

## Sources

Web (read-only `curl`, copies in the run folder `web/`):

| Id | Source | URL |
|---|---|---|
| IMP | impeccable `SKILL.md` and its reference files (audit, layout, typeset, colorize, polish, critique-rubric, craft-floor, animate, harden, clarify, foundations, critique, distill, operate) | `https://raw.githubusercontent.com/pbakaus/impeccable/main/.claude/skills/impeccable/SKILL.md` and `.../impeccable/reference/<name>.md` |
| SHD | shadcn `SKILL.md`, `design-system-page.md`, `rules/composition.md` | `https://raw.githubusercontent.com/shadcn-ui/ui/main/skills/shadcn/SKILL.md` (same folder for the two others) |
| EMIL | emil-design-eng | `https://agenticskills.io/skills/emil-design-eng` |

The user's pi skills (read-only copies in `.ymir/local/runs/ui-skills-pi/` of the main checkout):

| Id | Skill | Files read |
|---|---|---|
| UXP | `ui-ux/ui-ux-pro-max` | `references/quick-reference.md`, `references/pro-rules.md` (part) |
| UXD | `ui-ux/ux-designer` | `SKILL.md` (parts) |
| WIG | `ui-ux/web-interface-guidelines` | `SKILL.md` |
| ACT | `ui-ux/action-legibility` | `SKILL.md` |
| VIS | `qa/visual-testing` | `SKILL.md` |
| EXP | `qa/exploratory-testing` | `SKILL.md` (part) |
| A11 | `qa/accessibility-testing` | `SKILL.md` (part) |

Not read, and not used: `ui-ux/frontend-design`, and `qa/` test-reliability, ai-qa-review,
performance-testing, bug-reproduction, unit-testing, test-strategy, selector-drift-recovery.
The web copies of ui-ux-pro-max and gstack are not used and not cited (correction #9891).

## Our terms

| Term | Where | Values (logical px at scale 1; cells in the TUI) |
|---|---|---|
| Spacing scale | `ui/ymui/metrics.zig:12` `Space`, values at `:279` | none 0, xs 2, sm 4, md 8, lg 12, xl 16, xxl 24, xxxl 32 |
| Named spacing | same enum | tab_gap 3, toolbar_pad 6, row_gap 10, text_pad 6, label_gap 9, field_side_pad 6, section_pad 24, menu_row_gap 2, menu_hover_inset 4 |
| Control height | `metrics.zig:44` `ControlSize` | compact 18, default 22, medium 28, large 32 |
| Radius | `metrics.zig:60` `Radius`, values at `:296` | checkbox 3, chip 4, field 4, inner 5, round 6, group 7, card 8, bubble 10, pill 16 |
| Border | `metrics.zig:57` `BorderKind` | thin 1, focus 2, hairline 1 device px |
| Type roles | `metrics.zig:74` `TextRole` | ui, small, medium, bold, mono, h1, h2, h3 |
| Line | `Metrics.line` | 20 |
| Color | `ui/ymui/command.zig:26` `ColorToken`; looks in `ui/ymui/style.zig` | per theme; Targino is the default (A1) |
| Chat rhythm | `metrics.zig:163` `ChatSpacing`, `ui/app/spacing.zig` | message 8, footer 14, reply 4, run 8, tool_row 2, notice 3, queue 12 |
| Page | `kit/page_column.zig`, `kit/settings_row.zig:27` | column 720 wide at most |
| Modal | `metrics.zig:311` `modal_max` | 960 x 720 |
| Component | `ui/ymui/kit/*.zig`, listed in `docs/ymui-kit.md` | one implementation for each widget |
| Evidence | `ymui.testing` frame record, headless scripts, Targino captures | rects, tags, pixels |

## Principles

### Spacing scale and rhythm

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| Use a documented scale, not one-off values. A 4-unit base gives the middle steps. | IMP layout.md:49; UXP `spacing-scale` | Every inset and gap is a `Space` token. A raw number in screen code is a fault. A value that the scale does not have becomes a named `Space` token with its reason. | D1 |
| Tight intervals inside a group, generous intervals between groups. | IMP layout.md:19-20, 47-48 | Gap inside a group: `xs` to `md`. Gap between groups: `lg` or more. The gap between groups is always larger than the gap inside them. | D2 |
| Group by proximity before you add a container. | IMP layout.md:47 | No `Card` or border only to separate items. Use a `SectionHeader` or a larger gap. A card inside a card is a fault. | A |
| One inset on equal sides; one gap between siblings. | ymir-ui P1 (already a rule) | `.p(token)` and `.gap(token)` on the parent. No per-child margin. | D1 |
| The squint test: the primary element, the secondary element and the groups stay visible when detail is blurred. | IMP layout.md:18, 63 | Look at the s1 capture at 25 % size. Name the first, second and third thing you see. | A |

### Alignment

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| Align to the grid and the spacing scale; fix optical alignment too. | IMP polish.md:59 | Rows of one list share their columns: the lead icon, the title, the trailing control each have one x. A trailing control has the same right edge in every row. | D3 |
| A repeated structure must be equivalent in every instance. | IMP layout.md:21 | A row closes before the next row opens. A row never opens inside the control slot of another row. | D4 |
| A child item shows its parent by one indent, not by a new layout. | UXD (hierarchy); IMP layout.md:19 | A dependent row is a sibling under its parent, indented by one token (`xl`). Its control keeps the column of the other controls. | D4 |
| Icon and label centers agree. | ymir-ui M4 | Within half a physical pixel. | (M4) |

### Type scale and hierarchy

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| A fixed role scale; the same role is identical on every screen. | IMP typeset.md:8, 20; UXP `font-scale` | Text uses a `TextRole`. No font size in screen code. | D5 |
| Few roles; size, weight, space and tone together make the hierarchy. | IMP typeset.md:42; UXP `weight-hierarchy`, `visual-hierarchy` | At most 3 roles in one view. Title: `ui` in `text`. Secondary: `small` in `muted`. Section: `SectionHeader`. | D5 |
| Prose stays in a 45 to 75 character measure. | IMP typeset.md:21, 47 | A page of rows or prose goes in `PageColumn` (720 px). A description wraps by words. | D5 |
| Stress the text: long headings, long words, narrow width. | IMP typeset.md:22; IMP harden.md:8-9 | Test a short and a long label (P2). A cut label has `…` and a tooltip with the full text. | D9 |

### Density

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| Density fits the frequency of use and the complexity of the decision. | IMP layout.md:22, 67 | Lists and menus that the user scans: 28 px rows (`ControlSize.medium`), `menu_row_gap`. Settings rows: 36 px minimum. Do not mix two densities in one list. | A |
| Targets are large enough and do not touch. | UXP `touch-target-size`, `touch-spacing`; A11 (WCAG 2.5.8) | Desktop: the hit box of a control is at least 22 px high (`ControlSize.default`), 24 px where the layout has the room. Two hit boxes do not overlap. Hit-test the edge (P2). | A |

### Color and contrast

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| Text 4.5:1; large text and UI components 3:1. | IMP audit.md:14; UXP `color-contrast`; WIG | P6 of the skill. Measure ink on the composited fill. | (P6) |
| Semantic tokens only; no raw color; a theme change remaps roles. | SHD SKILL.md:27, 39; IMP colorize.md:49 | Color is a `ColorToken` or a `StyleId` look. No hex in screen code. | D1 |
| A token has one job. | IMP colorize.md:46; audit 1204 F3a | A fill token (`diff_add`, `selection`, `hover`) is never a text color. | D6 |
| Color is never the only carrier of meaning. | IMP colorize.md:19; UXP `visual-hierarchy` | A state also has text, an icon or a shape. | D6 |
| Dark surfaces: design elevation, do not invert. | IMP colorize.md:48; UXP `elevation-consistent` | Elevation is page, surface, raised, modal (kit-spec section 6). No ad hoc shadow. | A |

### States

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| Every control has default, hover, focus, active, disabled, loading, error and success behavior. | IMP polish.md:73 | A kit control has them from its `StyleId` look. A hand-drawn control must give rest, hover, press, keyboard focus and disabled (M2 lists the captures). | D7 |
| Keyboard focus is visible; tab order is logical; every control has a name. | IMP polish.md:74; A11; WIG | Focus ring after Tab only, `BorderKind.focus`. Each control has an `accessible_label`. A `Toggle` with an empty text takes the title of its row. | D7 |
| The state of the system is visible. | ACT (review order) | Selected, on/off, busy and failed show in the row, not only in a tooltip. | D7 |

### Empty, loading and error states; hard data

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| Missing loading, empty, error, success and permission states rank second, after broken tasks. | IMP polish.md:41-42 | Each list and page draws four cases: loading, empty, error, full. | D8 |
| Empty says what to do next; absence is not zero. | UXP; audit 1204 standard row 4 | `EmptyState` with one action. Never a made-up `0`. | D8 |
| Loading keeps the layout; a wait longer than 1 s shows progress. | UXP `progressive-loading` | The frame of the content stays. `Spinner` or shimmer; no jump when the data arrives. | D8 |
| Harden against real data: very long, very short, none. | IMP harden.md:1-13 | Test the longest value and the empty value of each row (P2). | D9 |

### Motion

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| 100 to 150 ms for feedback, 150 to 300 ms for a state change, 300 to 500 ms for an overlay. | IMP animate.md:56-58 | Kit-spec section 6: hover fade by `animation.anim_step`, 120 ms for popups and collapsibles. No new duration without a token. | A |
| Hover motion never moves a neighbor or the pointer target. | IMP animate.md:65 | A hover or a focus ring never changes a layout box (P4). | D7 |
| Do not animate what the user does many times, or from the keyboard. Motion needs a purpose. | EMIL | No motion on keyboard selection, typing, tab switch, palette open by key. | A |
| Reduced motion keeps the state change and drops the travel. | IMP animate.md:81; IMP audit.md:15 | `reduce_motion` turns each animation into a step. Test both. | A |

### Actions

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| Each action is named by its outcome. | ACT | "Restore defaults", not "Reset"; "Close (Esc)". | D10 |
| One primary action in a view, the only filled one; secondary actions do not compete. | ACT | One `Button` variant `primary` in a dialog or page. Destructive: `danger`, with a confirm when it loses data. | D10 |
| An icon alone must pass the cover test. | ACT | `IconButton` always has a tooltip and an accessible label. | D10 |
| A dialog has a title; a modal has a clear exit. | SHD SKILL.md:56; audit 1204 row 1 | `Dialog` with a title or a header; Esc, Close and an outside press leave. | A |

### Consistency and component reuse

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| Compose from the components; do not reinvent. | SHD SKILL.md:25 | K3: use the kit. A second use of a hand-drawn piece makes a kit component (K4). | D11 |
| Use a variant of the component before a custom style. | SHD SKILL.md:26, 35 | Change the look by an option of the kit component. Never override its colors or its type at the call site. | D11 |
| Forms use the form components. | SHD SKILL.md:45 | A settings page is `PageColumn` + `SectionHeader` + `SettingsRow` + a kit control. | D11 |
| Promote a reusable value to a token; no abstraction for one exception. | IMP polish.md:83 | A new token needs 2 uses. A new kit component needs 2 uses (K4). | D11 |
| The same thing looks the same in every place. | UXP `consistency`, `icon-style-consistent` | One renderer for markdown, one select, one menu, one toast. See `kit-gaps.md`. | A |

### QA checks

| Principle | Source | In our terms | Mark |
|---|---|---|---|
| A control that works can still draw wrong; compare the picture with an approved baseline. | VIS SKILL.md:21 | M1 to M10 and V1 to V4 of the skill. | (M, V) |
| Fix the viewports and the states before the run; freeze what changes between runs. | VIS SKILL.md:48, 51 | M2 gives the set. Scripted data, fixed clock. | (M2) |
| Test the rendered result, not the inputs. | ymir-ui P7 | A frame test asserts rects: equal right edges (D3), child below parent (D4). | D12 |
| Explore with a charter: one area, one question, a time box. | EXP SKILL.md:28-36 | The audit walks one screen at a time with the checklist. | A |
| Report as `file:line - problem → fix`. | ACT; WIG SKILL.md:40-42 | The audit format. | A |
| Score what is measurable; separate the code audit from the design critique. | IMP audit.md:1-9 | Severity by user impact; a finding names the rule it breaks. | A |
