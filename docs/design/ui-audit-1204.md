# UI/UX and QA audit of the Zig GUI (2026-12-04)

Original audit base: `816a248f`. Continued on `272666f3` with draft `702568c2` merged. Standard: UI interaction guidelines, the `ymir-ui` skill and the ui-ux-guide skills
(action-legibility, contrast). Scope: the five user findings (F1 to F5), then the flows that the
headless runner reaches. App code is not changed here; each finding has a fix lane below.

Behavior that a decision in `docs/lessons/decisions/` records is not a finding; the decision is
named. Gaps already filed in `docs/design/gui-gaps-lanes.md` (G1 to G24) and the ymui phase 2 lanes
(`docs/design/ymui-phase2.md` Q8, L1 to L15) are referenced, not repeated.

## Reference standard

Interaction criteria below serve as UI standards. Use these as interaction standards, not a new ymir theme or a replacement for a decision.

| Interaction | Reference and acceptance rule |
|---|---|
| Settings | `routes/_chat.settings.tsx:120–135` uses a named modal with a visible Close. `components/AppRouteModal.tsx:18–38,42–60` focuses the surface; Esc or Close leaves. A press **and release** in the backdrop closes; dragging a selection out or clicking a nested popup is not backdrop dismissal. Keep edits when focus changes. |
| Density and spacing | `components/ui/menu.tsx:69,132`: 4 px around the list, rounded highlighted row, `gap-2`, `px-2`, `py-1` inside it. Do not confuse label padding with space outside the hover fill. `components/ui/popover.tsx:27–28,109–116` gives content popovers a larger default inset and a compact variant. |
| Focus, hover, contrast | `components/ui/menu.tsx:84,132` uses focus-within and a highlighted background separate from foreground. Test keyboard selection as well as pointer hover. For text use 4.5:1 against the actual fill (3:1 for large glyphs), not the fact that a token name sounds semantic. |
| Feedback and absence | `components/DiffPanel.tsx:945–947,1313–1332` distinguishes fetching from no commits, no net changes, and no patch. Do not show a made-up zero when a limit is absent. |

## Findings, ranked

Size: S = under 25 turns, M = 25 to 45, L = 45 to 60.

### Blocker

**F4. Waiting for a Git diff stops input and drawing in the window.**

- User impact: a click that needs a new Changes result can appear lost. The reported pause is about 2 s. Repro: open a session in a changed repo, show the right pane, choose Changes → Uncommitted, then try to type or scroll before the patch appears. This is not a claim about every file-row click: folding an already loaded hunk does not require this RPC.
- Why: showing the pane or refreshing sets `diff_pending` (`ui/app/app.zig:2799,2815,3909`); `take_intent` clears it and emits `.load_diff` (`:2406–2408`). After drawing, **on the frame thread**, `ui/gui/main.zig:1095–1100` performs the intent. `ui/app/services/link.zig:756–768` takes a synchronous `vcs/diff` path for Git sources; `ui/client/client.zig:398–416` sends, then loops in `read_line(deadline)` until the matching reply. Notifications wait in a queue; there is no opportunity for another frame. Parsing and installing the files also precede the next frame (`link.zig:780–800`). All recorded edits / Last run are different: they derive patches locally (`:758,805–829`).
- Measured part: private repo on macOS, empty HEAD, 30 untracked one-line `.zig` files, fake backend, resident release runner `release-6c1bf670`. After `session/read` warmed the runner, timed from writing a `vcs/diff` line (`against: HEAD`) to reading its complete success reply (6,910 bytes): **67.6, 48.0, 39.4 ms**. This measures runner service plus local pipe/read overhead, not SDL events, host transit or total click latency. It identifies time spent *waiting* even on a small patch; it does not reproduce two seconds or prove which stage caused that user's long tail.
- Work before reply: `server/src/runner/runner.zig:6288–6317,6342–6351` runs `diff-index --patch -M` for this request. The 2,000 ms is a **timeout per subprocess**, not a measured delay. Then `:6376–6396` lists and reads untracked files; `:6403–6414` parses metadata and optionally attaches syntax spans before reply. Do not optimize the highlighter on the basis of this trace alone.
- Standard: `DiffPanel.tsx:468,611,1313–1332` separates pending, refreshing, empty and ready. Feedback must precede a slow operation. `audit_changes_menu` walks the picker; the scripted link calls `load_scripted_diff` (`ui/gui/headless_run.zig:1226,2214`), **not** the production socket. A timeout on `wait` in a script is not a frame measurement.
- Fix: send an identified request and return to drawing. Keep prior content visible with a loading label; accept only the current session/source/generation's reply. Coalesce refreshes. U5 must test a deliberately slow reply plus an unrelated input during that wait. U6 profiles Git, untracked reads, parse, spans and serialization separately on a large repo before changing server work. Size L + M.

### Major

**F1. Menus have almost no inset: the hover fill touches the card border.**

- User sees: in the Changes source menu (and every `ymui.menu`), the hovered row's fill runs to
  the rounded card edge; the menu looks cramped next to the target spacing.
- Repro: `audit_changes_menu` opens the actual picker, hovers Changes, captures `build/headless-shots/audit_changes-s{1,2}.png`, switches to All recorded edits and dismisses. `audit_menu_inset` exercises a **different implementation**, the session context menu. Neither test asserts a fill boundary.
- Cause: `ui/app/pages/diff/diff_view.zig:2823,2869` delegates source/base to `ymui.menu`; `ui/ymui/menu.zig:253,512,637` measures and draws `.xs` padding around grow-width rows. `.xs` is 2 logical px, not zero (`metrics.zig:269`); the user describes the *appearance* of no margin. The kit select also uses `.xs` on the list (`kit/select.zig:708`), not just on its text.

- Standard: `apps/web/src/components/ui/menu.tsx:69` `p-1` (4 px popup inset) and `:63`
  `min-w-[min(10rem,...)]`; ymir-ui skill section 2: "one token for equal side insets".
- Fix: menu card padding `.sm` (4 px) in `menu.zig:253` and `:512`, the same in the select popup;
  check that the child anchor at `menu.zig:549` still lines up. Add a frame test in
  `ui/ymui/menu_test.zig` that the first row's rect is 4 px inside the card at s1 and s2. Q8 L7
  (Menu moves to `kit/Menu.zig`) must keep the inset: put the 4 px rule in its acceptance.
- Size: S. Lane U1.

**F2. The Settings title sits under the traffic lights.**

- User sees: with the sidebar hidden on macOS in a unified, non-fullscreen window, the Settings breadcrumb occupies the same top-left region as the traffic lights. With the sidebar shown it has a different origin; do not add a second lights-width inset in that case.
- Repro: `audit_settings_escape` hides the sidebar, opens Providers, captures `audit_settings-s{1,2}.png`, then leaves with Esc. Native lights themselves are not drawn headless. Repeat in a normal macOS window, then fullscreen as the negative control.
- Cause: `ui/app/pages/settings/settings_window.zig:77–84` only uses `.px(.md)` within its own header. The normal title strip reserves `max(title_pad_left, ctx.title_inset)` (`ui/app/layouts/shell/title_strip.zig:91–96`); `ui/gui/window.zig:323–327` derives it from the actual right edge of the lights, or zero in fullscreen.

- Standard: `_chat.settings.tsx` (settings in `AppRouteModal`, never under the window
  controls); macOS HIG: content clears the window controls.
- Fix: a leading spacer of `@max(md, ctx.title_inset)` in the header row, as `title_strip.zig:96`.
- Size: S. Lane U2.

**F2b. Settings is hard to leave: the user asks for a modal that closes on an outside click.**

- User sees: Settings replaces the work area, not an overlay. There is no backdrop to click. Esc, Close and a click on a visible sidebar session already exit; the keyboard exit is not advertised by the Close label.
- Repro and cause: `audit_settings_escape`, `settings_leave`; `ui/app/app.zig:2957–2992` renders the sidebar and Settings instead of the normal center, and `settings_window.zig:94–96` labels the action only “Close”.

- Conflict: decision `zig-gui-no-git-jj-views-full-window-settings-main-tab-click-t.md` records
  full-window Settings. The modal is the modal form (`AppRouteModal.tsx:11`: Esc, Close or a backdrop
  press leaves; `dialog.tsx` backdrop).
- Recommendation: keep the decision until the user rules again; it is a layout rule, not a bug.
  Now: fix F2 (title inset), show "Esc" as a key hint beside Close, and make Close the first item
  of the header's tab order. Ask the user one question with two captures: (a) full window as now,
  (b) a centered modal (standard modal size, backdrop dims the app, outside click and Esc close). If the user
  picks (b), record a new decision that supersedes the old one, then U2 builds it on Q8 L8
  `kit/Dialog.zig`.
- Size: S now; M for the modal. Lane U2 (Astra high for modal design; the user rules).

**F3a. "Under pace" in the usage popover is near invisible.**

- User sees: the pace label under a quota bar is dark green on the dark popover.
- Repro: `audit_usage_pace` (fails today: `color #14221d, want #82af5f`, line 10; SKIP
  `audit: F3a`).
- Cause: `ui/app/pages/usage/usage_view.zig:397` `.under => .diff_add`. `diff_add` is a diff line
  background token (`ui/ymui/themes.zig:571` `#14221d` in Targino), not a text color. Measured ink
  `#14221d` (`dump-color`); the card uses `.surface` (`usage_view.zig:260`), `#121112` (`themes.zig:553`). WCAG sRGB relative luminance gives **1.15:1** for these tokens, not 4.5:1. This is not a measurement of antialiased glyph edges.
- Standard and fix: use a text role with at least 4.5:1 on the card; `.under => .success` (`themes.zig:566`, `#82af5f`). Keep “Under pace”: color must not carry the meaning alone. Test ahead/on-pace/stale and light themes too.

- Size: S. Lane U3.

**F3b. A weekly-only plan (Ultra) shows a "5-hour limit" row.**

- User sees: "5-hour limit 0% used" with no reset, on a plan that has only a weekly limit.
- Repro: `audit_usage_weekly_only` (fails today: `"5-hour limit" drawn 1 times, want none`,
  line 10; SKIP `audit: F3b`). Its data is a `5h` window at 0 % with no `resets_at_ms`.
- Cause: the server keeps any window with a numeric utilization:
  `server/src/providers/public_usage.zig:192-195` (the `five_hour` block) and `:163-170` (a
  `limits[]` entry of kind `session`). The GUI draws every row it gets
  (`ui/app/pages/usage/usage_view.zig:302-307`).
- Boundary: `public_usage.zig:193–195,386` already omits absent/null `five_hour`. The GUI iterates `snapshot.rows()` (`usage_view.zig:227`), it does not invent a quota. The fixture injects a **post-normalization** row. It proves the display symptom for this input, not that an Ultra account sends it. An idle but entitled account can also have 0% and no reset.
- Standard and fix: absence is not 0%. Obtain a **redacted** weekly-only response and its normalized snapshot; compare with an entitled idle plan. Normalize by the provider's actual entitlement/window semantics, never by plan name or zero alone. Add paired provider fixtures and drive the GUI with their normalized outputs. A server-only fix cannot make a test that injects the old wire row turn green; replace that input with the verified producer output when the contract is settled.

- Size: S. Lane U4.

**F5. Tool Output highlighting is inconsistent.**

- User sees: the same source file is colored in a `read` row, plain in a `grep`, `bash cat` or
  codemode output row, and ANSI-colored when the command printed escapes. A large read
  turns plain without a note.
- Repro: in a session with a grammar for Zig, read a short `.zig` file, then print the same bytes with `bash cat` and no SGR escapes. Expand both Output bodies. Repeat with a failed tool and with an unknown extension. `tool_output` exercises ANSI but is skipped at line 16; it is not a reproducer for server-generated spans. Not checked live in this run.

- Cause: `server/src/syntax/highlight.zig:861` `HighlightTool = enum { codemode, read, write, edit }`:
  only these get spans (`:888-914`: codemode `args.code`, read `output`, write/edit
  `result.patch`). Other tools fall to the client's ANSI parser
  (`ui/app/pages/chat/timeline/tool_row.zig:870` `parse_ansi_plain_opts`): colors only when the program sent SGR codes.
  The per-item budget (`highlight.zig:885`, `INPUT_BYTES_MAX` and span cap at `:25–48`) drops spans
  on large output with no notice.
- By decision: a language with no grammar is plain
  (`highlight-is-always-tree-sitter-no-grammar-means-no-colour.md`); a failed tool's body is
  danger text (`a-failed-tool-s-output-body-is-danger-text-not-danger.md`). Those parts are not
  findings.
- Standard: action-legibility — users should not need to know the tool protocol to distinguish Code, Patch and terminal Output. Uniformity does **not** mean coloring arbitrary logs as Zig.
- Fix: derive a display kind from the structured field. Render declared source with the same path/grammar/spans as a read; render typed patches as patches; use SGR/plain for opaque stdout without guessing a language. Label code vs command output, and distinguish unsupported grammar from budget exhaustion (not a blanket “over 256 KB” for any missing spans). Keep failure emphasis. Test identical source in two typed rows and raw stdout with and without SGR.

- Size: M. Lane U7 (Astra high: a rule across server and client).

### Minor: test coverage that can conceal a regression

| ID | Repro and impact | Cause, standard, next check | Size / owner |
|---|---|---|---|
| M1 | `sidebar_menus` and `wave2_menus` SKIP reasons point to missing menu rows. Both now reach later actions. | Named rerun: `sidebar_menus.txt:39` received no `set_session_name`; `wave2_menus.txt:34` could not find End session. Do **not** remove skips or add sleeps. Update the first-failure reasons, isolate scripted session naming and replace the coordinate locator with the intended open row. Reliability: a quarantine must describe today's failure. | S / U8 |
| M2 | No fill assertion in `audit_changes_menu`; `themes_targino_source.txt:15` cannot check a pixel. | `ui/gui/headless.zig:363–374` marks `expect-fill` unsupported. Text bounds and `expect-color` do not test the card-to-fill gap. Use a painted pixel assertion at both densities. | M / U8 |
| M3 | `audit_settings_escape` cannot catch a native traffic-light overlap. | Native inset comes from `window.zig:323`; without an inset the header cannot fail the same way. Add a nonzero-inset rendered frame test, retaining the zero-inset and sidebar-shown controls. | S / U2 |
| M4 | `diff_files`, `diff_select` and `diff_copy` fail before selecting a patch. | `ui/gui/headless_run.zig:1226–1268`: the main project needs a patch; worker snapshots and recorded patches have other paths. Supply the matching project fixture, not a fake paint. `worker_diff_source`, `worker_diff_header` and `diff_fold` already test working diff paths. | M / existing gui-gaps lane 6 |

### What the screenshots measure

Targino, 1400 × 900 logical pixels, same picker and hover state. These are headless renderer captures, not approved baselines. PNGs are in `<repo>/.ymir/local/tmp/yw_3980430027d4d890/` while retained; the two positive scripts regenerate the pairs.

| Capture | Rendered evidence (physical pixels, origin top left) |
|---|---|
| `audit_changes-s1.png` (1400 × 900) | At y=105 the card spans x=864…1037 inclusive; selected fill spans 866…1035. At x=1000 the top frame starts at y=94, fill at 96. On left, top and right there are **2 px to the outside edge, only 1 px of exposed card inside the border**. |
| `audit_changes-s2.png` (2800 × 1800) | At y=210 the card spans x=1728…2075, fill 1732…2071. At x=2000 the frame starts at y=188, fill at 192: **4 physical px to the outside edge, only 2 px inside the border**. The fill does not literally cross the frame. The shortfall versus a 4-logical-px inner gutter is visible at both densities. |
| `audit_settings-s1.png`, `audit_settings-s2.png` | With sidebar hidden, the first Settings glyph ink starts at x=9 and x=17 respectively (scan first 65 logical px of header, red channel > 0x45). This establishes the small leading space, **not** the number of covered pixels on native macOS. |

### Menu and popover inset sweep (source, not a visual pass)

| Family | Outer inset and disposition (paths in `ui/app/` unless stated) |
|---|---|
| Shared menus / submenus | Changes/base, image actions and footer: `diff_view.zig:2823,2869`, `ImagePreview.zig:58`, `prompt_footer.zig:159`. Same `.xs` root; fix the primitive once. |
| Separate small-inset lists | Session/project/selection/file/tab context actions `ctx_menu.zig:628`; font/profile selectors `FontSettings.zig:329`, `WorkerProfiles.zig:894`; settings select `settings_controls.zig:454`; kit select `ui/ymui/kit/select.zig:708`. Include these implementations in U1. |
| Lists already spaced | Breadcrumbs `crumb_menu.zig:255,366`, edit field `field_menu.zig:111`, skills `skills_menu.zig:441,881`, worker menu / view launcher `diff_view.zig:1150,1491`, file context `files_view.zig:606`, sidebar target/session `sidebar.zig:2666,3273`, access `palette.zig:1514`: `.sm`. No evidence to increase them again. |
| Content and compound popovers | File finder / plan / usage `.md` (`files_view.zig:491`, `plan_popup.zig:842`, `usage_view.zig:253`); model `.toolbar_pad`, command palette outer `.none` (`palette.zig:1457,1815`); context `.row_gap` / More and plugins `.tab_gap` (`status.zig:1104`, `status_more.zig:383,483`). Do not apply list padding to search headers, scroll containers, inline find, tooltips, or content cards without checking their inner row. Slash/mention/grammar and rail/worker cards not measured separately. |

## Features checked

“Works” is limited to the named interaction, not the whole feature. A SKIP is neither a pass nor proof of a production bug. Fixture baseline: `yw_bec052e82f0ba1bf/headless.log` in the run folder. See validation below for the continued checkout.

| Feature | State | Evidence and boundary |
|---|---|---|
| Start / sessions | Works: empty prompt and session switching. First-ever no-provider setup not testable with the ordinary scripted session. | `fixture_sessions`, `reopen_sessions`, `first_run` SKIP (missing setup CTA). No live first-install check. |
| Session actions | Works: open, context menu, Rename. Open-session naming not testable by this script. | `audit_menu_inset`, `sidebar_menus` reaches line 39; M1. |
| Chat / tools / timeline | Works: compose, turn, search, inline diff fold. Broken: progress update and selection/edge scroll (G4–G6); tool readability F5. | `gui_compose`, `gui_turn`, `timeline_find`, `diff_fold`; `bash_progress`, `select_units`, `wrap_lines`. Existing gui-gaps lane 2. |
| Diff | Works: source switching, worker worktree, recorded edits. Broken: live UI waits for Git reply. | `audit_changes_menu`, `worker_diff_source`, `worker_diff_header`; F1/F4, M4. |
| Files / terminal | Works: file tree, terminal echo/close. Broken or incomplete: Files launcher (G13); terminal double-click clipboard empty in script. | `files_tree`, `surfaces`, `terminal_echo`, `terminal_close`, `terminal_select:12`. Native clipboard not checked. |
| Workers / planner | Works: worker state, cleanup, plan empty state. Broken: tab overflow and popup dismiss/history (G21–G23). Plan summary/detail with real sessions not testable in planner fixture. | `worker_states`, `workers_cleanup_modal`, `plan_none`; `tabs_scroll`, `worker_plan_popup_close`, `plan_running`. Click-to-open tabs are by decision. |
| Settings navigation | Works: `audit_settings_routes` selects **General, Appearance, Chat, Keyboard, Providers, Models, Security, Workers, Code checks, Skills, Plugins, Voice, Context, Projects, Status bar, GitHub, Storage, Advanced, About** and Close. | The duplicate label is the active title + rail label (`settings_window.zig:77–83`); route smoke, not an edit/save/auth test for every control. `audit_settings_escape` also checks Esc. F2 native chrome not testable headless. |
| Settings values | Works: budget, quota, thinking, key bindings, model selection/search. Providers, installed plugins and worktree discovery not testable in the scripted link. | `settings_budget`, `settings_quota`, `settings_thinking`, `settings_keys`, `settings_models`, `search_settings`; G14–G16 are harness gaps, not proof of stuck production loading. |
| Palette / menus | Works: palette search for a Settings action, footer/menu interactions. Broken coverage: unfiltered Actions / context menus. | `settings_pages`, `field_menu`, `palette_actions` SKIP; F1, M1. Skills stays its own popup by decision. |
| Usage | Works: show meter / open details. Broken: under-pace ink, unwanted synthetic window; actual Ultra response not testable offline. | `usage`, `usage_429`, `audit_usage_pace`, `audit_usage_weekly_only`; F3a/b. |
| /btw / queue | Works: queue scroll/edit; live fork and persisted queue not testable by scripted link. | `queue_scroll`, `queue_edit_esc`, `queue_keep`; `btw`, `btw_mode` G10/G11, verify queue isolation G12 **after** fixture fork. |
| Images | Works: composer panel/token; persisted image session not testable without fixture. | `image_panel_composer`, `image_token`, `images` SKIP. Native picker/pasteboard not checked. |
| Keyboard / accessibility | Works: Esc and keyboard palette; `tab_stops`, `a11y_motion`. Native screen-reader announcements, native controls and voice input not tested. | No WCAG conformance claim. F3a is a specific text contrast failure. |

## Fix lanes

One owner per file **within this queue**. “High” means `openai-chatgpt/gpt-6.2-astra` at high effort. Listed paths are proposed ownership, not edits in the audit.

| Rank | Lane / findings | Owned files | Exit check | Size |
|---|---|---|---|---|
| 1 | U5 Decouple diff reply from frame, **High** (latency) / F4 | `ui/app/services/link.zig`, `ui/client/client.zig`, new diff-pending state and tests, `ui/gui/main.zig` | With 2 s delayed reply, input receives a frame within 50 ms; switch session/source while pending, ignore old reply. | L |
| 2 | U6 Profile runner diff, **High** (latency) / F4 | `server/src/runner/runner.zig`, `server/src/runner/untracked.zig` if indicated | Compare cold/warm Git, read, span, encode times; optimize only a measured stage; retain patch and span correctness. U6 may change when the runner requests spans, **not** the shared highlighter. | M |
| 3 | U3 Restore usage contrast / F3a | `ui/app/pages/usage/usage_view.zig`, `audit_usage_pace.txt` | Current red assertion turns green, ≥4.5:1 on actual fills across themes. | S |
| 4 | U4 Honor window entitlement / F3b | `server/src/providers/public_usage.zig`, weekly-only fixture and `audit_usage_weekly_only.txt` | Weekly-only absent; idle entitled window preserved. Confirm producer (including subscription plugin if applicable) before assigning a parser fix. | S after payload |
| 5 | U2 Settings safe area and exit / F2, F2b, M3, **High** (modal design) | `ui/app/pages/settings/settings_window.zig`, `settings_window_test.zig`, settings route scripts | Nonzero inset with sidebar closed, no double inset when open, Esc/Close. User rules on backdrop before modal work; if approved, use Q8 L8 Dialog and test dirty fields, focus, Escape and genuine outside click. | S now / M conditional |
| 6 | U1 List inset / F1, **High** (shared layout rule) | `ui/ymui/menu.zig`, `menu_test.zig`, `kit/select.zig`; `ui/app/{ctx_menu,FontSettings,WorkerProfiles,settings_controls}.zig`, `audit_changes_menu.txt` | Render and hit-test first/last/nested rows at s1/s2. Compare edge-to-fill to agreed token. Do not change already padded popovers. Carry acceptance into Q8 L7. | M |
| 7 | U7 Explicit output presentation / F5, **High** (field contract) | `server/src/syntax/highlight.zig`, `ui/app/pages/chat/timeline/tool_row.zig`, new presentation tests/doc | Paired known-language read/source, patch, stdout ± ANSI, failed output, unknown grammar and budget-cut tests. | M |
| 8 | U8 Trustworthy headless evidence / M1, M2 | `ui/gui/headless.zig`, `ui/gui/headless_run.zig`, `sidebar_menus.txt`, `wave2_menus.txt` | Pixel assertion on painted fill; naming and End-session scripts reach final assertions. | M |

Integrator alone updates `SKIP` when a named red test is genuinely fixed. Sequence U5 and U8 with gui-gaps lane 6 (scripted link and fixtures); M4 remains there. Sequence U1 with gui-gaps lane 4 (`ctx_menu.zig`) and Q8 L7. Do not assign a second owner to `highlight.zig`. No modal implementation until the user supersedes the full-window decision.

## U6 runner diff profile

**Git dominated both the first diff and a repeat.** The runner now starts `ls-files` and the
tracked patch read together. It still consumes the tracked patch first and appends untracked files
in Git's order. A failed tracked read cancels the listing; neither child outlives the request.
There is no new cache. Each call reads the current index and working tree.

Median wall time in ms on an Apple M4, macOS 27.2.1, Git 2.56.1. Each column is a separate
median, including the total (not a sum of medians).

| Stage | First, before | First, after | Warm, before | Warm, after |
|---|---:|---:|---:|---:|
| Git: patch and list, including spawn, drain and join | 260.45 | 241.73 | 260.36 | 227.49 |
| Untracked file reads and added-patch construction | 0.14 | 0.15 | 0.11 | 0.11 |
| UTF-8 check and file metadata parse | 0.09 | 0.08 | 0.09 | 0.09 |
| Request and attach syntax spans | 36.49 | 36.82 | 0.19 | 0.18 |
| Encode success reply into runner output writer | 0.99 | 1.00 | 0.86 | 0.82 |
| **Git start to encoded reply** | **298.15** | **279.80** | **261.61** | **228.65** |

Before: warm tracked and listing medians were 242.26 and 17.36 ms. After: the listing wait
*remaining* after the tracked read was under 0.01 ms. That is not its execution time. Warm Git
ranges were 221–492 ms before and 208–326 ms after; first reads took 234–546 and 223–306 ms.
The warm route median fell by 33 ms (13%) on this workload; the ranges overlap. No claim about
network, click-to-frame latency or the reported two-second stall. The highlighter was left alone:
its existing cache already makes a repeat cheap.

**Method.** Both runners built with Zig 0.17.1, `zig build -j2 -Doptimize=ReleaseFast`, from
`e5f24b3d6` with temporary `.awake` timestamps around the production `vcs_diff` stages. The
after arm also included the Git overlap. One stderr record was written **after** encoding; no
profiler or timing output ships. Each batch used a fresh scratch clone, detached at `9fa4b53e5`.
Restore the worktree only (not the index) from `e5f24b3d6`: all 26 changed `ui/app/*.zig`
files and the first four added `ui/*.zig` paths in `git diff --diff-filter=A --name-only` order.
Ignore `/.ymir/` in the scratch repo. The result was 26 modified and four untracked Zig files.

Start `ymir-server --run` with the clone as root and cwd, a private home and state, session `s_u6`
and the fake backend. Send `session/read`, then eight identical `vcs/diff` requests against HEAD.
Order: before/after, after/before, before/after. “First” is the first diff in each new runner
and checkout (three samples per arm), **not** a purged OS page cache. “Warm” is requests 2–8
(21 per arm). Git itself starts fresh processes every time. All 48 success lines matched byte for
byte: 103,419 patch bytes, 30 file entries, 17,435 spans, 313,211 bytes including newline.
Reply SHA-256: `a5208045fd0416d9c1a56f6b027cf09725cc9f78bf7d1a2c034d49630e060a23`.
Raw timings, input paths, driver and binary hashes: `.ymir/local/runs/yw_05ffbc854ed89fe4/`.

**Odin comparison (source, not binary timings).** At `a0301b53d` the API declaration has only a
patch string (`src/api/methods.odin:524–531`); the desktop Changes path runs a local Git worker
(`src/gui/app_git.odin:273`, `src/git/worker.odin:10–11`). It is not a benchmark of this RPC.

| Odin technique | Zig state | Measured gain in Zig |
|---|---|---|
| Start independent Git children together [1] | Overlap patch and list | Warm Git −32.87 ms |
| Probe untracked data for NUL before the full read [2] | Full bounded read | Not changed |
| Parse patch; separate numstat for counts past cap [2] | Parse the retained patch | Not changed |
| Color on a worker; reuse checked lines [3] | Return patch-relative spans | Not changed |
| Patch-only API result; no span encoding there | Encode files and spans too | Not changed |

[1] `src/git/run.odin:15–49` and `src/git/state.odin:94–114`. The latter overlaps `--numstat`
and `--check`; the Changes reader itself runs patch, counts and listing sequentially. The
private status index in `odin-compression-perf-gaps.md` addresses a different post-command walk.

[2] `src/git/info.odin:183–205,300–359`. [3] `src/gui/app_diff_ts.odin:14–25,152–184`.
Deferring or omitting Zig spans like a local GUI would change the reply, not just its latency.

## Validation

The named form is `zig build headless -j2 -Dgui -- audit_changes_menu` (SKIP does not apply to an explicit name). `audit_settings_escape`, `audit_settings_routes`, `audit_menu_inset`, `audit_changes_menu` are positive coverage. `audit_usage_pace` and `audit_usage_weekly_only` are quarantined at their specific assertions (`audit: F3a`, `audit: F3b`). The latter reproduces an unconfirmed wire shape, not a production entitlement test. The menu fixture adds only a script name to `tools/gate/headless_fixture.zig`; no product behavior changed.

| Check | Result |
|---|---|
| `zig build check -j2 -Dgui`; `zig fmt --check tools/gate/headless_fixture.zig` | Exit 0 each. |
| Six audit scripts, explicitly named, three observations each | Four positive flows passed; both usage tests exited 1 on their intended line 10 on each run. The first round also ran two existing quarantined menu scripts (M1). |
| `zig build headless -j2 -Dgui` | **Exit 1: 163 passed, 1 failed, 141 skipped.** `audit_settings_routes.txt:7` did not yet draw the second “Appearance” label immediately after the click. All other unskipped scripts passed, including `themes_diff` and `sidebar_layout_followup`, which had failed in the predecessor's run. |
| After correcting the navigation check and pinning capture densities (`6100b5a6`) | The route test now waits for the active title rather than weakening the assertion. The three affected scripts ran alone in sequence three times; **3 passed, 0 failed each time**. The full suite was not rerun: a zero-failure suite on the corrected commit remains for integration. |

Not checked: live click-to-present p95 or a trace of the user's two-second stall; native traffic-light bounds, VoiceOver, live entitlement payload, and production read/command comparison. No theme or Settings layout decision was changed.
