# UI/UX and QA audit of the Zig GUI (2026-12-04)

Base: main `816a248f`. Standard: UI interaction guidelines, the `ymir-ui` skill and the ui-ux-guide skills
(action-legibility, contrast). Scope: the five user findings (F1 to F5), then the flows that the
headless runner reaches. App code is not changed here; each finding has a fix lane below.

Behavior that a decision in `docs/lessons/decisions/` records is not a finding; the decision is
named. Gaps already filed in `docs/design/gui-gaps-lanes.md` (G1 to G24) and the ymui phase 2 lanes
(`docs/design/ymui-phase2.md` Q8, L1 to L15) are referenced, not repeated.

## Findings, ranked

Size: S = under 25 turns, M = 25 to 45, L = 45 to 60.

### Blocker

**F4. A click that loads a diff freezes the window (about 2 s).**

- User sees: a click on the Changes source, a file row, the right panel toggle or a session
  switch stops all drawing until the diff arrives. During a run, each edit event can stall again.
- Repro: not testable headless (the scripted host answers `vcs/diff` at once,
  `ui/gui/headless_run.zig:2214`; `diff_files`, `diff_copy`, `diff_select` are already in SKIP:
  "does not draw a.txt"). Live repro: open a session in a repo with about 30 changed files, open
  the right panel, switch Changes / Uncommitted; the frame stops for the reply time.
- Cause:
  - `ui/app/link.zig:764`: `load_diff` calls `client.call(arena, .@"vcs/diff", ...)`, a blocking
    request.
  - `ui/gui/main.zig:898` and `:1098`: `connection.perform(app, arena, ...)` runs after each frame
    on the UI thread, so no frame draws while the call waits.
  - `server/src/runner/runner.zig:6346`: `git diff-index --patch -M` (timeout 2000 ms, `:6343`),
    then `ls-files --others` (`:6379`) and a read of each untracked file (`:6389`), then
    tree-sitter spans for every file of the diff (`:6404`, `highlight.zig:1042`
    `attach_diff_highlights`) before the reply. Nothing is cached between requests.
  - Triggers: `ui/app/app.zig:2103` (view switch), `:2799` (panel shown), `:3871` (worker tab
    change), `:6338` (open source); `ui/app/link.zig:405` (open session), `:2800` (each live
    event with a patch while the recorded source is shown).
- Standard: loads diffs with a query in the background and keeps the panel interactive with a
  loading state (react-query in `apps/web`); ui-ux-guide: no input stalls over 100 ms.
- Fix: (1) client: make `vcs/diff` a pending request whose reply the link applies on a later
  frame, with the existing Refresh spinner (`screens_test.zig:2340` already tests the spinner
  state); drop a stale reply by request id. (2) server: answer the patch first and send the
  highlight spans in a second message, or highlight only the files on screen; coalesce reloads
  from `link.zig:2800` to one per 250 ms. Measure the click-to-frame time before and after
  (ReleaseFast).
- Size: L (client) + M (server). Lanes U5, U6.

### Major

**F1. Menus have almost no inset: the hover fill touches the card border.**

- User sees: in the Changes source menu (and every `ymui.menu`), the hovered row's fill runs to
  the rounded card edge; the menu looks cramped next to the target spacing.
- Repro: `audit_menu_inset` (passes: coverage that the session context menu opens and its rows
  hover; the pixel inset needs `expect-fill`, which the runner does not serve, see U8). Live: open
  the diff panel, click "Changes".
- Cause: `ui/ymui/menu.zig:512` `.padding = .xs` and `:253`
  `box_padding(&ctx.metrics, .xs, .thin)`: `.xs` is 2 px (`ui/ymui/metrics.zig:269`, base table
  index 1). Rows are `.width = .grow` (`menu.zig:637`) with `.radius = .round` 6 px
  (`ui/ymui/style.zig:326`) inside a `.card` 8 px radius (`menu.zig:515`). `ui/ymui/kit/select.zig:902`
  uses the same row look. Callers: `ui/app/diff_view.zig:2823` (source menu), `:2834`
  (`base_menu`), the sidebar and context menus.
- Standard: `apps/web/src/components/ui/menu.tsx:69` `p-1` (4 px popup inset) and `:63`
  `min-w-[min(10rem,...)]`; ymir-ui skill section 2: "one token for equal side insets".
- Fix: menu card padding `.sm` (4 px) in `menu.zig:253` and `:512`, the same in the select popup;
  check that the child anchor at `menu.zig:549` still lines up. Add a frame test in
  `ui/ymui/menu_test.zig` that the first row's rect is 4 px inside the card at s1 and s2. Q8 L7
  (Menu moves to `kit/Menu.zig`) must keep the inset: put the 4 px rule in its acceptance.
- Size: S. Lane U1.

**F2. The Settings title sits under the traffic lights.**

- User sees: on macOS, "Settings > PAGE" starts at 8 px, under the red/yellow/green buttons.
- Repro: not testable headless: the headless renderer has no `title_inset`
  (`ui/ymui/renderer.zig:113` reads it only when the renderer declares it; `ui/gui/window.zig:323`
  is the native one). Live: open Settings (`cmd+,`) on macOS.
- Cause: `ui/app/settings_window.zig:78-79`: the header row uses `.px(.md)` and ignores
  `ctx.title_inset`. The main strip does it right: `ui/app/title_strip.zig:96`
  `@max(sizes.title_pad_left, ctx.title_inset)`.
- Standard: `_chat.settings.tsx` (settings in `AppRouteModal`, never under the window
  controls); macOS HIG: content clears the window controls.
- Fix: a leading spacer of `@max(md, ctx.title_inset)` in the header row, as `title_strip.zig:96`.
- Size: S. Lane U2.

**F2b. Settings is hard to leave: the user asks for a modal that closes on an outside click.**

- User sees: Settings fills the window; the only visible way out is the Close button at the right
  end of the header.
- Repro: `audit_settings_escape` (passes: Escape already leaves Settings). The outside click has
  no target, because there is no outside.
- Conflict: decision `zig-gui-no-git-jj-views-full-window-settings-main-tab-click-t.md` records
  full-window Settings. The modal is the modal form (`AppRouteModal.tsx:11`: Esc, Close or a backdrop
  press leaves; `dialog.tsx` backdrop).
- Recommendation: keep the decision until the user rules again; it is a layout rule, not a bug.
  Now: fix F2 (title inset), show "Esc" as a key hint beside Close, and make Close the first item
  of the header's tab order. Ask the user one question with two captures: (a) full window as now,
  (b) a centered modal (standard modal size, backdrop dims the app, outside click and Esc close). If the user
  picks (b), record a new decision that supersedes the old one, then lane U2b builds it on Q8 L8
  `kit/Dialog.zig`.
- Size: S now; M for the modal. Lane U2 (Astra high for the modal ruling).

**F3a. "Under pace" in the usage popover is near invisible.**

- User sees: the pace label under a quota bar is dark green on the dark popover.
- Repro: `audit_usage_pace` (fails today: `color #14221d, want #82af5f`, line 10; SKIP
  `audit: F3a`).
- Cause: `ui/app/usage_view.zig:397` `.under => .diff_add`. `diff_add` is a diff line
  background token (`ui/ymui/themes.zig:571` `#14221d` in Targino), not a text color. Measured ink
  `#14221d` (`dump-color`) on a dark raised fill: close to 1:1 (the fill hex was not measured;
  the runner has no `expect-fill`, M2).
- Standard: ymir-ui skill section 2: text at least 4.5:1 against the composited fill; usage
  text uses foreground tokens only.
- Fix: `.under => .success` (`.on_pace` stays `.faint_text`, `.ahead` stays `.warning`); the script
  then passes with the theme's success ink (update its expected hex to the Targino token if it
  differs from `#82af5f`). Add the same check for `.ahead` with a data file over pace.
- Size: S. Lane U3.

**F3b. A weekly-only plan (Ultra) shows a "5-hour limit" row.**

- User sees: "5-hour limit 0% used" with no reset, on a plan that has only a weekly limit.
- Repro: `audit_usage_weekly_only` (fails today: `"5-hour limit" drawn 1 times, want none`,
  line 10; SKIP `audit: F3b`). Its data is a `5h` window at 0 % with no `resets_at_ms`.
- Cause: the server keeps any window with a numeric utilization:
  `server/src/providers/public_usage.zig:192-195` (the `five_hour` block) and `:163-170` (a
  `limits[]` entry of kind `session`). The GUI draws every row it gets
  (`ui/app/usage_view.zig:302-307`).
- needs-validation: the raw `/api/oauth/usage` body of an Ultra account. Probe: save the body from
  a weekly-only account; expect `five_hour` to be `{"utilization":0,"resets_at":null}` or absent.
- Fix: skip a session window that has 0 % and no reset (an idle window that never started); keep
  it when it has a reset time. Server test in `public_usage.zig` with both bodies; the headless
  script then passes.
- Size: S. Lane U4.

**F5. Tool Output highlighting is inconsistent.**

- User sees: the same source file is colored in a `read` row, plain in a `grep`, `bash cat` or
  codemode output row, and ANSI-colored when the command printed escapes. A large read
  turns plain without a note.
- Repro: `tool_output` (in SKIP already, line 16) shows ANSI output; no script for the read vs
  grep difference (the scripted host sends no highlight spans; see U8).
- Cause: `server/src/syntax/highlight.zig:861` `HighlightTool = enum { codemode, read, write, edit }`:
  only these get spans (`:888-914`: codemode `args.code`, read `output`, write/edit
  `result.patch`). Other tools fall to the client's ANSI parser
  (`ui/app/tool_row.zig:870` `parse_ansi_plain_opts`): colors only when the program sent SGR codes.
  The per-item budget (`highlight.zig:885`, `SOURCE_BYTES_MAX = 256 << 10` at `:187`) drops spans
  on large output with no notice.
- By decision: a language with no grammar is plain
  (`highlight-is-always-tree-sitter-no-grammar-means-no-colour.md`); a failed tool's body is
  danger text (`a-failed-tool-s-output-body-is-danger-text-not-danger.md`). Those parts are not
  findings.
- Standard: renders tool output as one monospace block with one rule per kind (code blocks are
  highlighted by language, command output is plain terminal text); action-legibility: the same
  content looks the same.
- Fix: one written rule per output kind, applied in one place: source content (read, write, edit,
  codemode code) gets tree-sitter; command output (bash, codemode output, grep) gets ANSI only, with
  the same palette map for SGR colors as the theme's terminal colors; a budget cut shows a faint
  "no highlight: over 256 KB" line. Write the rule in `docs/` and test each kind.
- Size: M. Lane U7 (Astra high: a rule across server and client).

### Minor

**M1. `sidebar_menus` and `wave2_menus` are skipped for "does not draw Rename" but the menu draws.**
`audit_menu_inset` opens the same session context menu (`rclick "alpha two"`, `wait "=Rename"`) and
passes. The SKIP lines are stale or the scripts miss a `wait` after `rclick`
(`sidebar_menus.txt:6-7` uses `expect`). Fix: add the wait, rerun, drop the SKIP lines. Size S.
Lane U8.

**M2. The headless runner cannot measure insets or fills.** `expect-fill` is listed under "the
reference runner's commands that this GUI does not serve" (`ui/gui/headless.zig:438-448`);
`themes_targino_source` is skipped for it. F1 and other inset findings have no automatic check.
Fix: serve `expect-fill X Y #hex` from the last frame's draw list. Size M. Lane U8.

**M3. Headless has no window-control inset.** F2 cannot be scripted because the headless renderer
has no `title_inset`. Fix: a `title-inset N` script command that sets it. Size S. Lane U8.

**M4. Diff file rows are not drawn by the scripted host** (`diff_files`, `diff_copy`,
`diff_select`, `panel_keep_worker` in SKIP: "does not draw a.txt / a01.txt"). The whole diff panel
has no headless coverage, so F4 and F1 in the diff panel cannot be scripted. Owner: gui-gaps lane 6
(owns `headless_run.zig` and `tools/gate/headless_fixture.zig`).

## Features checked

From the headless runs on this base (passing scripts and SKIP reasons) and source reading.
"works" means a passing script covers it; "broken" means a script fails for a product fault.

| Feature | State | Evidence |
|---|---|---|
| Start screen, empty session | works (partial) | many scripts wait "Send a prompt to start"; `first_run` broken: no provider notice (SKIP) |
| Sidebar sessions, rename, unread | works | `audit_menu_inset` opens the menu; `sidebar_menus` SKIP stale (M1) |
| Chat timeline, tool rows | works (partial) | `tool_output`, `code_blocks`, `wrap_lines` broken (SKIP); gui-gaps G4 to G7 |
| Tool output highlight | broken | F5 |
| Diff panel, source menu | not testable headless | M4; F1 and F4 by source |
| Files view | broken (partial) | `files_view`: no line pick (SKIP); gui-gaps G13 |
| Terminal | broken (partial) | `terminal_select`: double click copies nothing (SKIP) |
| Workers sidebar and tabs | works (partial) | many worker scripts in SKIP; gui-gaps G18 to G23 |
| Planner / plan popup | broken (partial) | `plan_running`, `plan_tab`, `worker_plan_*` (SKIP); gui-gaps G21 to G23 |
| Settings open and leave | works | `audit_settings_escape`, `settings_leave`, `settings_quota` |
| Settings title position | broken | F2 (not testable headless, M3) |
| Settings pages (Workers, Plugins, Providers) | works (partial) | `settings_plugins`, `providers` in SKIP: gui-gaps G14 to G16 |
| Command palette | broken (partial) | `palette_actions`: no Actions section (SKIP) |
| Menus and popovers | works, inset wrong | F1 |
| Usage meter and popover | works, two faults | `usage` passes; F3a, F3b |
| /btw | broken | `btw`, `btw_mode`, `btw_tabs` (SKIP); gui-gaps G10, G11 |
| Prompt queue | not testable headless | `queue_keep`: needs host state (SKIP) |
| Images | not testable headless | `images`: no fixture builder (SKIP) |
| Mic | not testable headless | `mic*` (SKIP) |
| Native window controls, real latency | not testable headless | F2, F4 |

## Fix lanes

One owner per file. Ranked by user value. Lanes marked **Astra high** need
`openai-chatgpt/gpt-6.2-astra` at high effort for design and review.

| Rank | Lane | Findings | Owned files | Proof | Size |
|---|---|---|---|---|---|
| 1 | U5 Async diff load (**Astra high**: latency) | F4 client | `ui/app/link.zig` (load_diff and its intent), `ui/gui/main.zig` (perform), `ui/client/` diff request state | click-to-frame under 50 ms with a 2 s scripted reply; stale reply dropped test; ReleaseFast measurement | L |
| 2 | U6 Diff server cost (**Astra high**: latency) | F4 server | `server/src/runner/runner.zig` (`vcs_diff`), `server/src/syntax/highlight.zig` (`attach_diff_highlights` only) | reply time on a 30-file repo before and after; patch arrives before spans | M |
| 3 | U3 Usage pace color | F3a | `ui/app/usage_view.zig` | `audit_usage_pace` red then green; SKIP line removed | S |
| 4 | U4 Weekly-only plans | F3b | `server/src/providers/public_usage.zig` | server test with an idle 5h body; `audit_usage_weekly_only` green | S |
| 5 | U1 Menu inset | F1 | `ui/ymui/menu.zig`, `ui/ymui/menu_test.zig`, `ui/ymui/kit/select.zig` | frame test: row 4 px inside the card at s1 and s2, seen red first; capture pair at s1/s2 | S |
| 6 | U2 Settings header and leave (**Astra high**: settings modal, layout rule) | F2, F2b | `ui/app/settings_window.zig` | native capture: title clears the lights; user ruling on modal vs full window recorded as a decision | S (+M for a modal) |
| 7 | U7 Output highlight rule (**Astra high**: rule across server and client) | F5 | `server/src/syntax/highlight.zig` (except `attach_diff_highlights`), `ui/app/tool_row.zig`, a rule doc | a test per output kind; budget-cut notice test | M |
| 8 | U8 Headless measurement | M1, M2, M3 | `ui/gui/headless.zig`, `ui/gui/testdata/headless/sidebar_menus.txt`, `wave2_menus.txt`, `SKIP` (via the integrator) | `expect-fill` and `title-inset` commands with tests; `sidebar_menus` green | M |

Order and handoffs:

- U5 owns `ui/app/link.zig`; gui-gaps lane 6 also owns it. Run U5 after lane 6 merges, or move the
  `load_diff` part to lane 6.
- U6 and U7 share `highlight.zig`: U6 owns only `attach_diff_highlights` and `diff_file_spans`;
  U7 owns the rest. Run them one after the other if both edit near `:1042`.
- U1 runs before ymphase Q8 L7 (Menu move); L7 keeps the 4 px inset in its acceptance.
- U2b (a modal) waits for the user ruling and for Q8 L8 `kit/Dialog.zig`.
- M4 stays with gui-gaps lane 6.

## Scripts added

| Script | State | SKIP |
|---|---|---|
| `audit_menu_inset` | passes (coverage: the session context menu opens and hovers) | none |
| `audit_settings_escape` | passes (coverage: Escape leaves Settings) | none |
| `audit_usage_pace` | fails: `color #14221d, want #82af5f` | `audit: F3a` |
| `audit_usage_weekly_only` | fails: `"5-hour limit" drawn 1 times, want none` | `audit: F3b` |

`audit_menu_inset` runs on the `sidebar_menus` fixture (one line in
`tools/gate/headless_fixture.zig` USES).
