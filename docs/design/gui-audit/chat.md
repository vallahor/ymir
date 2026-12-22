# GUI audit: chat and start page

Scope: `ui/app/pages/chat/**` and `ui/app/pages/start/**` at commit `014356a3e`. This audit finds and
proves faults. It does not correct them.

## Method and limits

- All runs used the fake server: `zig build headless -Dui=both -- <script names>`.
- `proved` means that a run on the fake server showed the fault. `unverified` gives the probe that settles it.
- All px values are at scale s1 (1 physical px for each logical px). They come from the text and icon
  rectangles of `dump`. No s2 value was measured.
- **The tools of this run could not open a PNG.** No capture was looked at. Color, clip, shadow and
  alignment faults that only an eye sees can be missing. Evidence is a script line or a `dump` rectangle.
- The five user skills (ux-designer, web-interface-guidelines, exploratory-testing, visual-testing,
  accessibility-testing) were readable.

## Findings

| Id | Severity | Type | State |
|---|---|---|---|
| CHAT-01 | broken | function | proved |
| CHAT-02 | broken | layout | proved |
| CHAT-03 | broken | function | proved |
| CHAT-04 | broken | a11y | proved |
| CHAT-05 | wrong | a11y | proved |
| CHAT-06 | wrong | function | proved |
| CHAT-07 | polish | consistency | proved |
| CHAT-08 | polish | spacing | proved |
| CHAT-09 | broken | function | proved |
| CHAT-10 | broken | function | proved on the fake server; the host order is unverified |
| CHAT-11 | wrong | spacing | proved (dump) |
| CHAT-12 | wrong | a11y | computed from tokens; pixels unverified |
| CHAT-13 | polish | layout | proved (dump) |
| CHAT-14 | polish | a11y | unverified (source only) |
| CHAT-15 | broken | function | unverified (probable fake-server gap) |

### CHAT-01: a mermaid block in a reply stops the app

- User sees: the app closes when a reply with a mermaid block is drawn.
- Script: `uxa_chat_mermaid`. A reply that has only the mermaid block also stops the app.
- Evidence: signal 6, `reached unreachable code` at `ui/ymui/elements.zig:1481` (`window_now`).
- Source: `draw_mermaid_block` calls `file_icon(fence_icon("mermaid"))` at
  `ui/app/pages/chat/timeline/timeline_view.zig:11818`. `file_icon` (11512) makes a `kit.Icon.file` widget,
  and a widget needs a current window. This draw path has none.
- `md_mermaid` passes because it draws the file preview, which is a different path.

### CHAT-02: Submit answers is outside the ask card

- User sees: at 1000 x 800 with the right panel open, a click on "Submit answers" does nothing. The ask stays open.
- Script: `uxa_chat_ask_narrow` fails at line 19. `uxa_chat_ask_wide` has the same steps at 1400 x 900 and passes.
- Evidence: the label is at x = 548 to 650. The last icon in the card ends at x = 542. Expected right
  edge: 542 or less. Actual: 650, which is 108 px too far.
- Source: `draw_footer`, `ui/app/pages/chat/ask/ask_card.zig:1739`. The row does not wrap or shrink.
- Correction: let the row wrap, with `Space.sm` between lines and the card inset `Space.lg`.

### CHAT-03: the start page opens without focus

- User sees: after New session, typed text goes nowhere until the user clicks the prompt.
- Script: `uxa_chat_home_focus` fails at line 10. `uxa_chat_home_start` clicks first, and its text is drawn.
- Source: `open_home_hub` sets `focus_draft` (`ui/app/app.zig:7856`) and `start_view.zig:616` reads it, so
  focus is intended. The code that takes the focus away was not found.

### CHAT-04: Escape from the More menu keeps the keys

- User sees: after More and Escape, typed text is lost. A second Escape or a click on the prompt is necessary.
- Script: `uxa_chat_more_focus` fails at line 13.
- Source: `take_input` gives focus to the opener (`ui/app/layouts/status/status_more.zig:196`), and the
  composer gives up focus while `more.focused` is true (`ui/app/app.zig:7016`).
- Comparison: the model, access and attach menus all give the keys back. `uxa_chat_focus_returns`
  covers the model menu and find.

### CHAT-05: Tab does not reach the prompt footer

- User sees: attach, model, access and mic have no keyboard focus from an empty prompt.
- Script: `uxa_chat_tab_order` presses Tab and Enter 8 times. The model menu does not open.
- Source: `command_of` maps plain Tab to `.switch_pane` (`ui/app/app.zig:9142`).
- The command palette also lists models, so that function has a different keyboard route.

### CHAT-06: a Markdown image leaves a stray "!"

- User sees: `Before ![alt text](x.png)` becomes `Before !` and then a link `alt text`.
- Script: `uxa_chat_image_alt` fails at line 12. Dump: `284 150 50 22 "Before !"`, `334 150 44 22 "alt text"`.
- Source: the inline parser of the timeline reads the image as a link. The exact line was not found.
  `timeline_rail.zig:643` does handle `![`, so the two disagree.

### CHAT-07: one error is drawn two times in full

- User sees: the full error in the timeline and in a notice. The sidebar row adds a cut third copy.
- Script: `uxa_chat_error_twice` fails at line 13. Dump: x = 284, y = 182 and x = 1016, y = 854.
- Correction: show the notice only when the failed session is not in view.

### CHAT-08: sent and queued prompts have different right edges

- User sees: the bubble moves to the left when a queued prompt becomes a sent prompt.
- Script: `uxa_chat_bubble_edges` fails at line 13.
- Expected difference: 0 px. Actual: 17 px at s1. The same text is at x = 802 when sent and x = 819 when queued.
- Source: both bubbles use `.px(.lg)` and a thin border (`timeline_view.zig:9495`, `queue.zig:760`). Thus the
  two columns differ, not the insets. Use one column (`PageColumn`) for both; do not add a token.

### CHAT-09: Enter does not start the chat

- User sees: the placeholder says "Enter to start chat", but Enter does nothing. "Start chat" works with a click.
- Script: `uxa_chat_home_enter` fails at line 13. `uxa_chat_home_start` passes.
- Source: `take_keys` maps plain Enter to a pane command while `app.focus` is not the composer
  (`ui/app/app.zig:9007`, `9147`). The field has `.enter(.submit)` (`start_view.zig:610`) but does not get the key.
  In a scratch run, Shift+Enter closed the start page, because `command_of` ignores keys with modifiers.
  This cause is read from the source and was not tested with a correction.

### CHAT-10: a queued prompt disappears when the agent exits

- User sees: the queued prompt is in neither the queue nor the prompt box, so the text looks lost.
- Script: `uxa_chat_exit_queue` fails at line 10. `qa_agent_exit` also stops on this, at line 29, with a
  session from the sidebar. Its `SKIP` line gives an older reason (line 21).
- Source: `exited` in `ui/app/pages/chat/composer/queue_link.zig` is written to move the rows to the prompt box.
- Limit: the fake server chooses the order of the queue and exit events. Probe: record the event order of
  the real host for an exit with a queue, and play it in the script.

### CHAT-11: the reply footer does not obey A8

- Rule A8: Copy, then the time, with 8 px between them.
- Evidence (dump, 1400 x 900, pointer on the reply): Copy is at x = 286 to 300, a Layers icon at 313 to 327,
  the time at 337. Expected gap from Copy to time: 8 px (`Space.md`). Actual: 37 px, with an icon between them.
- The Copy icon is 14 px, which is correct. No script asserts this rule.
- Correction: put Layers after the time, or get a new user decision.

### CHAT-12: muted text has low contrast in Targino

- `.muted` `#7e706c` on the background `#121112` is 3.98:1. P6 requires 4.5:1 for text.
- `.faint` `#5d595d` on the same background is 2.7:1. P6 requires 3:1 for icons.
- Used by queued prompt text (`queue.zig:795`), footer status text (`prompt_footer.zig:250`) and the ask
  step dots (`ask_card.zig:1082`).
- Source: `ui/ymui/themes.zig:615`, `629`. A1 fixes the theme, so a new value needs a user decision (E4).
- Probe: sample the drawn pixels on each actual fill at s1 and s2.

### CHAT-13: the queue hint is cut to a fragment

- At 1000 x 800, "Enter queues · ⌘Enter steers" starts at x = 409 and needs 164 px. The label "Auto" starts at
  x = 432, so at most 23 px stay visible. At 420 x 700 the hint also runs under "Auto" (315 against 290).
- D9 requires `…` and a tooltip. Source: `prompt_footer.zig:257` clips with no ellipsis.
- Correction: hide the hint when it does not fit.

### CHAT-14: ask controls depend on color or a bare glyph

- The step dots of the ask card differ only by color (`ask_card.zig:1083`), against D6. They do have a tooltip.
- The rank buttons have only the labels "↑" and "↓" (`ask_card.zig:1599`, `1604`), against D7.
- Probe: send a rank question and read the accessible names.

### CHAT-15: the first prompt of the start page is not sent

- After "Start chat" with text, the fake server got no prompt in 5 s, and the text was not drawn.
- Control: a prompt typed later in that new session also did not arrive. Thus this is probably a gap of the fake server.
- Probe: make the fake server accept a second new session, then run `agent-expect prompt` after "Start chat".

## Fake-server gaps

- A session made from the start page gets no prompts (CHAT-15).
- The exit text "The agent exited with code 0: " with an empty end comes from `ui/gui/headless_agent.zig:904`.
  `ymir_exit_text` in the app does not make that text.
- `breadcrumb`, `btw_tabs`, `footers`, `images`, `out_links`, `script_error`, `skills` and `tool_output` failed
  when run by name. All are in `SKIP` already. They are not new findings.
- `subagent_link` (line 15) and `subagent_limits` (line 8) also failed, as `SKIP` says (class `product-defect`).

## Hand-drawn pieces

Paths are below `ui/app/pages/`.

| Piece | Source | Replacement |
|---|---|---|
| Glyph as text plus icon | `chat/timeline/timeline_view.zig:10930`, `11518` | `kit.Icon`; it needs a form that works with no current window (CHAT-01) |
| Round footer buttons | `chat/composer/prompt_footer.zig:321` | Titan `IconButton` |
| Voice cancel "×" as text | `chat/composer/prompt_footer.zig:270` | Titan `IconButton` with the close icon |
| Model and access chips | `chat/composer/prompt_footer.zig:328` | Titan `Button` with a menu; the kit lacks a chip that shrinks |
| Ask filter field | `chat/ask/ask_card.zig:1124` | Titan `TextField`; confirm that it has a lead icon |
| Ask "related" button | `chat/ask/ask_card.zig:1236` | Titan `Button` with icon and label |
| Ask step dots | `chat/ask/ask_card.zig:1083` | No step indicator was found in the kit |
| Queued bubble (dashed) | `chat/composer/queue.zig:746` | One app `Bubble` component with a `queued` variant |
| Sent bubble | `chat/timeline/timeline_view.zig:9495` | The same `Bubble` component |
| Mermaid, heatmap, plot | `chat/timeline/mermaid.zig:679`, `rich_block_view.zig:498`, `695` | Keep `Canvas`; this is correct for diagrams |

Raw `N * scale` values in place of tokens (D1):

| Source | Values | Token |
|---|---|---|
| `chat/Continuation.zig:119`, `120`, `129`, `181` | 8, 4, 12, 12 | `md`, `sm`, `lg`, `lg` |
| `chat/composer/skills_menu.zig:875` to `877` | 4, 8, 12 | `sm`, `md`, `lg` |
| `chat/composer/slash_menu.zig:253`, `282` | row 26 | A named row token; A9 uses 28 for the palette |
| `chat/composer/slash_menu.zig:252`, `286` | width 280 to 560 | A named popup width token |
| `chat/composer/prompt_footer.zig:82` to `88` | 264, 40 | Named chip width tokens |
| `chat/composer/queue.zig:815` to `826` | 6, 24, 12, 16, 4 | `ControlSize` and `Space`; 6 has no token |
| `chat/timeline/timeline_rail.zig:133` to `151`, `313` to `335` | 2, 4, 8, 12, 20 | `xs`, `sm`, `md`, `lg`; the text line for 20 |
| `start/start_view.zig:438` | 48, 280 | `PageColumn` |

## New scripts

- Pass: `uxa_chat_ask_wide`, `uxa_chat_focus_returns`, `uxa_chat_home_start`, `uxa_chat_narrow_busy`
  (`audit-frame` at 1000 and 420 px), `uxa_chat_states` (`audit-frame` and `audit-hover-sweep`).
- Fail today, in `SKIP` with the finding id: `uxa_chat_mermaid` (01), `uxa_chat_ask_narrow` (02),
  `uxa_chat_home_focus` (03), `uxa_chat_more_focus` (04), `uxa_chat_tab_order` (05), `uxa_chat_image_alt` (06),
  `uxa_chat_error_twice` (07), `uxa_chat_bubble_edges` (08), `uxa_chat_home_enter` (09), `uxa_chat_exit_queue` (10).
- `audit-frame` passes at 1000 px while the queue hint is cut (CHAT-13), so it does not find that fault.

## Test gaps

| User goal | Steps | Expected result |
|---|---|---|
| Send the first prompt from the start page | New session, type, Start chat | The agent gets the text one time |
| Answer an ask with the keyboard only | Two questions at 1000 px, arrows, Enter | The answer is sent and the prompt has focus |
| Order a rank question | Move an option up and down | The order changes and each button has a name |
| Read a reply footer | Point at a reply and at a user message | A8 order, 8 px gap, 14 px icon |
| Stop a turn while a draft exists | Type a draft during a turn | A visible control or a hint stops the turn |
| Start in a worktree | Start worktree, empty name, bad name, create | An error stays in the form and the draft stays |

## Not checked

- PNG captures by eye, scale s2, pixel contrast, other themes and the TUI.
- Real host behavior, real voice input, native screen readers and file drop.
- The footer of a user message: the pointer step of the scratch run did not show it.
- Start page: worktree creation errors, and the loading and error states of its lists.
- Subagent tabs and links: the scripts for them fail at the base commit.
- Unit and server tests, which the brief excludes.
