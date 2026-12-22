# GUI parity: the reference GUI and the Zig GUI

This file maps each feature of the reference GUI to the Zig GUI, lists the wire methods that each
feature needs, and cuts the work into worker-sized slices. It is a plan, not a contract: the wire
contract stays [wire.md](wire.md) and [api/schema-v1.json](api/schema-v1.json).

- REF: the reference repository, outside this one (a worker's brief gives its folder). Reference
  paths below are relative to `REF/src` and leave out the file extension (for example
  `gui/app_sidebar:717` is the line of the main entry).
  The number in brackets is the file's line count.
- Zig paths are relative to this repository: `ui/app/`, `ui/gui/`, `ui/ymui/`, `ui/client/`.
- The reference GUI calls much of its data in-process (git, project.db, planner.db, skills,
  provider keys, files). The Zig GUI talks to the server only through the wire. A feature that
  needs data the wire does not give has a server gap `Gnn` (section 4).
- Wire: ✓ = the Zig server serves it today (`server/src/wire/methods.zig`); `Gnn` = a gap.
- Zig status: present, partial, missing, or excluded (a user decision: not cloned).
- Size: S = up to 1 h, M = 1 to 2 h, L = more than 2 h (a slice cuts it in parts).

## User decisions (2026-11-22)

These change the reference behaviour on purpose. The rows they touch say "user decision".

1. Clone everything the reference GUI has, except the git and jj part: no Git panel, no git
   tabs, no commits view, no pull requests, no jj views, no stage, no git status cards, no branch
   switch. Clone only the diff view: the diff, the diff selection and the diff highlight.
2. Settings opens as a centered modal over the dimmed app (superseded 2026-12-04,
   `settings-is-a-modal`). Use the same inset on every side. Cmd+, toggles it; Close, Esc
   or a click on the scrim dismisses it.
3. Tabs:
   - The only permanent tab is Main (the session's main agent).
   - A `+` button comes right after the Main tab. It opens a menu of what a new tab can show:
     the diff and the other views of the reference that are tab or pane content, except git and
     jj.
   - A worker tab does not show for each active worker. It shows only when the user clicks a
     worker (in the sidebar or a workers list). A tab can be pinned: a pinned worker tab stays;
     an unpinned one is a preview tab, and the next clicked worker replaces it.
   - Split view: each split has the same rules (`+` after its first tab, the same menu). The
     user can drag a worker tab, or any tab, into the split.
4. Prompt box footer: no workers profile chip ("Balanced ▾" goes). The access chip shows the mode
   only. When the sandbox is on, the mode and "sandbox" ("Full access · sandbox"); when it is off,
   the mode only ("Full access", never "no sandbox"). The same rule for each mode.

## 1. Feature table

### Layout, title bar and header

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F01 | Window layout | `gui/app_layout:87` build_ui [1181], `gui/app_spacing` [84] | Three cards: sidebar, center, right pane, with the theme's pane border and one spacing table. | none | present: `ui/app/layouts/shell/frame_layout.zig` cards_begin, card_begin, splitters (sidebar, center and right pane cards; a narrow frame hides the right pane first) | M |
| F02 | Title bar | `gui/app_titlebar` [59] | The content goes under a transparent title bar; the macOS window buttons float over the top strip; the strip drags the window. | none | present: `ui/gui/titlebar.zig` unify (full-size content view, transparent title bar without its title, the buttons moved to the strip's middle again on each window event, mouseDownCanMoveWindow follows SDL's hit test; off with YMIR_TITLEBAR=0); `ui/gui/window.zig` init, drag_hit, title_inset; `ui/app/layouts/shell/title_strip.zig` draw: the left pad takes the buttons' width (`Context.title_inset`), the empty parts are window drag boxes (`Context.window_drag`, `Extras.drag`), test "title strip: the title inset moves the breadcrumb past the buttons; the empty strip drags" in `ui/app/layouts/shell/crumb_menu_test.zig`. Open: a double-click on the strip does not zoom (as in the reference) | S |
| F03 | Pane toggles | `gui/app_tabs` [559], `gui/app_state` [452] | Top right: toggle the left sidebar (⌘B) and the right pane (⌘D); expand or restore the right pane; cycle the chat width (⌘\\). | none | partial: ⌘B and ⌘D in `ui/app/app.zig` command_of; expand and restore in `ui/app/layouts/shell/frame_layout.zig` panel_max_toggle; the chat width is a choice in `ui/app/pages/settings/SettingsPages.zig` draw_appearance_layout; ⌘\\ in `ui/app/app.zig` take_keys, test "app key: Cmd+\\ cycles the chat width and the column follows it" in `ui/app/layouts/overlays/popup_test.zig` | S |
| F04 | Breadcrumb | `gui/app_header:144` draw_header_menu [948] | Centred `project ▾ › session ▾ › Main ⋯`; each part opens a menu of the level under it (projects, sessions, workers). | `project/sessions` ✓, `subagents/list` ✓ | present: `ui/app/layouts/shell/title_strip.zig` draw, crumb_part (truncates overflowing labels with "…" via `sidebar.fit_text`); `ui/app/layouts/shell/crumb_menu.zig` draw_project, draw_workers, input (takes only menu keys so composer typing continues while open, test "worker breadcrumb: session title menu takes menu keys only and keeps composer typing") | M |
| F05 | Header `⋯` menu | `gui/app_header`, `gui/app_rebuild` [194] | Session actions: rename, fork, export, end; Rebuild & reload (⌘⇧R). | `session/update` ✓, `session/fork` ✓, `session/close` ✓ | present: the `⋯` of `ui/app/layouts/shell/title_strip.zig` draw opens the session rows of `ui/app/layouts/overlays/ctx_menu.zig` session_rows. Rebuild & reload (row and ⌘⇧R) is done: `ui/app/services/Rebuild.zig` keeps the steps and the notes, `ui/gui/rebuild_job.zig` runs `zig build` off the UI thread (decision `rebuild-and-reload-runs-zig-build.md`), a failure writes `<state>/build.log` and shows its first error, success saves the state and replaces the process (`ui/gui/main.zig` reload_in_place). Source folder: `YMIR_SRC`, else the build root that `build.zig` records (`gui_build_options.source_root`), with `build.zig` present. A click on a failed build's note opens `<state>/build.log` when it was written (`ui/app/services/Rebuild.zig` log_link, `ui/gui/main.zig` open_build_log), test "app rebuild: a click on a failed build's note asks to open build.log" in `ui/app/layouts/overlays/popup_test.zig`. Zig better: the texts say build.zig/zig, because the Zig build runs `zig build`, not build.sh | S |
| F06 | Stale host strip | `gui/app_host_restart:33` [153] | A strip when the host is of another build; a refusal when it is of another wire. | `initialize` ✓ | Stale strip and confirmed restart verified on macOS; incompatible-wire refusal not probed. | S |
| F07 | Live resize, display sync | `gui/app_live_resize` [36], `gui/app_display` [22] | The window redraws while the user drags its edge; frames wait for the display refresh. | none | present: `ui/gui/window.zig` LiveResize (an SDL event watch, registered for each wait of `ui/gui/main.zig` app_loop, draws a frame at the new size on a live resize expose, data1 = 1), take (resize events), the vsync choice in app_loop; test "SDL window event: a live resize expose draws a frame at the new size from the watch" in `ui/gui/cache_target_test.zig` (`zig build gui_cache_test -Dgui`). Before this the loop drew nothing while AppKit's resize loop ran inside SDL_WaitEvent. Not checked by eye: a real edge drag on a desktop window | S |

### Tabs and split (user decision 3)

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F08 | Center tab strip | `gui/app_tabs` [559], `gui/app_tab_order` [252] | User decision: Main is the only permanent tab; `+` right after it opens the view menu; ⌘W closes a tab; Ctrl+Tab and Ctrl+Shift+Tab walk the tabs; drag moves a tab. | none | present: the center strip in `ui/app/app.zig` run (`main_tab`, `center_plus`), order and drag in `ui/app/layouts/shell/tabs.zig` draw, move; ⌘W in `ui/app/app.zig` take_keys (close_key); Ctrl+Tab and Ctrl+Shift+Tab in `ui/app/app.zig` center_tab_step, test "keys: Control Tab steps the center tabs, Control Shift Tab steps back, both wrap" in `ui/app/layouts/shell/session_jump_test.zig` | M |
| F09 | Worker tab on click, pin | `gui/app_workers:465` open_worker [936] | User decision: a click on a worker opens its tab as a preview; the next click replaces it; pin keeps it. The reference opens a tab for each running worker. | `session/subscribe` ✓ on the worker's session | present: `ui/app/app.zig` open_worker, `ui/app/pages/chat/subagents/subagent_tabs.zig` (opened workers only; keeps `subagents/list` run names across empty `session/read` titles, test "worker objective: subagents/list name shows on tab at once and survives empty session/read"), `ui/app/pages/diff/diff_view.zig` worker_tab_caption (28-codepoint ellipsis), pin in `ui/app/layouts/shell/tabs.zig` pin | M |
| F10 | `+` view menu | `gui/app_surfaces` [278] | User decision: Diff, Files, Plan, Terminal, an image, /btw; no Git, no pull requests. The reference launcher has keys D F G P L A T. | per view | present: `ui/app/pages/diff/diff_view.zig` view_launcher (Diff, Files, Plan, Terminal, keys D F P T); no Git and no Pull requests item, test `ui/app/pages/source_control/pull_requests_test.zig` "Pull requests: the + launcher lists neither Git nor Pull requests; G and L pick nothing" | S |
| F11 | Split view | `gui/app_panel` [708] | User decision: the right pane is a split with the same tab rules; a tab dragged from one split to the other moves there. Expand or restore the split. User decision 2026-12-01 (zig-gui-tabs-dock-freely-like-imgui) and 2026-12-02: every tab and panel docks and floats like imgui, the chat and sidebar too, with named saved layouts. | none | present: `ui/app/layouts/shell/dock.zig` dock tree of all 9 panels (`sidebar`, shown as "Explorer" by user decision 2026-12-02, `chat`, `views`, `files`, `file`, `terminal`, `plan`, `worker`, `settings`); drag of any panel tab or the sidebar top edge shows six drop hints (join, four splits, New window) plus outer pane edge split zones and tab-strip join drops; every panel including `chat` floats in its own OS window (`ui/gui/float_windows.zig`) while keeping at least one panel in the main window, draws in the floating window, drags back to join or split, and docks home on close; every horizontal and vertical dock split divider is draggable (`ui/app/layouts/shell/frame_layout.zig` `dock_splitters`) and saves its ratio; custom-named saved layouts (`dock_save_named`, `state.Docks.names`) and numbered layouts save/load/delete/reset in ⌘K and persist through `ui/gui/state.zig` and `ui/gui/state_bridge.zig` (version 2; version 1 loads unchanged). `+` menu items (`Diff`, `Files`, `Plan`, `Terminal`) open their view as its own dock panel in the active pane via `dock_open` (a second click focuses the existing panel without a duplicate); `Save layout` in ⌘K opens `ui/app/layouts/shell/LayoutDialog.zig` (Enter saves via `dock_save_named`, Esc cancels, empty and duplicate names refused with a visible error), and `Load layout` / `Delete layout` run from ⌘K; each dock strip item is the app's tab (`diff_view.center_tab`: kind icon, label cut with "…", × at the tab insets) | L |
| F12 | Panel keeps its view | `gui/app_panel_keep` [247] | Back to a session, the right pane shows the view and scroll the user left. | none | present: `ui/app/app.zig` switch_session, find_session_panel_keep (`session_panel_keeps`); `ui/app/pages/diff/diff_view.zig` per-session panel state | S |

### Sidebar

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F13 | Sidebar top row | `gui/app_sidebar` [1259] | A Search field; icons: eye (show hidden sessions), folder (open a project, ⌘O), compose (new session, ⌘⇧N). | `session/create` ✓ (a new `root` registers) | present: `ui/app/layouts/sidebar/sidebar.zig` (Search field, eye, open folder, new session) | M |
| F14 | Pinned section | `gui/app_state` (pins), `gui/app_ctxmenu` | A "Pinned" group with a pin icon, its sessions and their age. | none (client state) | present: `ui/app/layouts/sidebar/sidebar.zig` (`pinned_head` line, `pinned` rows) | S |
| F15 | Project groups | `gui/app_project_list` [71], `gui/app_sidebar` | One collapsible group per project: name and branch (`ymir main`), its sessions, "Show 18 more"; hide a project. | `initialize` ✓, `project/sessions` ✓ (paged); branch: G01 | present: `ui/app/layouts/sidebar/sidebar.zig` add_project_group, toggle_collapsed (name and branch, "Show N more", fold); hide in `ui/app/layouts/overlays/ctx_menu.zig` project_rows | M |
| F16 | Session row | `gui/app_sidebar:717` draw_session | Status icon, title cut with "…", age (`1d`, `3m`), unread dot, busy spinner; the open row marked. | `project/sessions` ✓ (`status`, `last_active`) | present: `ui/app/layouts/sidebar/sidebar.zig` status_icon, elapsed_short, mark_unread (status, age, unread, busy) | S |
| F17 | Worker tree of a session | `gui/app_sidebar:828` draw_worker, `gui/app_sidebar_card` [214], `gui/app_worker_activity` [89], `gui/app_worker_repo_counts` [156] | The open row shows `^ 15` (worker count, collapse); under it: indent arrow, status square, name, age, a state line ("Running", "Done") in colour, `+N −M` in green and red. | `subagents/list` ✓, `subagent.updated` ✓; name, activity, line counts: G06 | present: `ui/app/layouts/sidebar/sidebar.zig` (nested worker rows with `fit_text` ellipsis and background `subagents/list` names; the indent stops at the fourth level, and the server starts no worker under the fourth), `ui/app/layouts/sidebar/sidebar_detail.zig` draw, format_detail (ellipsised status line, `+N −M`), `ui/app/pages/chat/subagents/subagent_activity.zig` | M |
| F18 | Sidebar menus | `gui/app_ctxmenu:123` [298], `gui/app_sidebar_actions` [105] | Right click on a session: clone, rename, mark unread, close, continue in another project, copy id, reveal, export as Markdown, pin. On a project: new session, copy path, pin, hide. | `session/fork` ✓, `session/update` ✓, `session/close` ✓; move: G15; trash: G14 | present: `ui/app/layouts/overlays/ctx_menu.zig` session_rows, project_rows; `ui/app/layouts/sidebar/sidebar_actions.zig` | M |
| F19 | Sidebar hover card | `gui/app_sidebar_detail` [90] | Hover a row: the session's or worker's detail. | `subagents/list` ✓ | present: `ui/app/layouts/sidebar/sidebar_card.zig` worker_view, oracle_view, draw; a click on a worker row hides its card until the pointer leaves the row | S |
| F20 | End session, trash | `gui/app_end_session:169` [229] | Stop turn, End session, Move to Trash of a busy session, with a confirm. | `turn/interrupt` ✓, `session/close` ✓; `session/end`: G13; trash: G14 | present: `ui/app/layouts/overlays/EndSession.zig` ask, draw (busy confirm, Move to Trash) Stop keeps the streamed text, completes the message and adds an info notice "Interrupted" (`server/src/runner/runner.zig` mark_interrupted, `agent/adapter:189`, `i18n/i18n:892`), with no toast (`ui/app/services/link.zig`); tests "runner: turn/interrupt keeps the streamed text and adds an Interrupted notice", headless `stop_marker.txt`. | S |
| F21 | Unseen divider | `gui/app_unseen` [114] | "New since 14:05 — 2 turns · 3 files changed · 1 failed" above the first item the user did not see. | snapshot ✓ | present: `ui/app/pages/chat/timeline/timeline_layout.zig` format_unseen_label, drawn by `ui/app/pages/chat/timeline/timeline_view.zig` format_timeline_unseen | S |

### Sessions

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F22 | Many open sessions | `gui/app_sessions:251` show_open [752], `gui/app_session_handle` [72] | Each opened session keeps running in the background; a switch is instant. ⌘⇧[ and ⌘⇧] go to the previous and next session. | `session/subscribe` ✓ (one per session) | partial: `ui/app/layouts/shell/session_jump.zig` binding (⌘⇧[, ⌘⇧], ⌘1–9); `ui/app/services/link.zig` keep_left: a session left for another one keeps its subscription while it is one of the `RELEASE_KEEP` (8) most recent views or a queue watches it, and apply_background moves its sidebar row with its turns (Running, idle, Failed on an exit) and its title; tests "many sessions: a session in the background stays subscribed; its row follows its turns" and "many sessions: a session pushed out of the eight most recent views lets its subscription go" in `ui/app/tests/open_sessions_test.zig` (real host). Open: a switch back still reads a full snapshot from the host, so it is not instant; a background session beyond the 8 most recent views is not followed (the reference keeps its agent and its status) | M |
| F23 | Big histories | `gui/app_hist` [300] | A long session opens at once; older items load on scroll. | `session/items` ✓, snapshot `history_cursor` ✓ | present: the server serves `session/items` (`server/src/wire/methods.zig`, `server/src/runner/runner.zig` session_items, `server/src/host/work.zig` serve_run_items, `server/src/session/session.zig` read_items); sessions and worker tabs open with the `auto` snapshot tail and load older pages at the top with bounded retry backoff (`ui/client/timeline.zig` prepend, `ui/app/services/link.zig` open_session, load_worker, older_items, `ui/app/pages/chat/timeline/timeline_view.zig` prepend_rows, note_older_failed); tests "runner: session/items serves the page before a cursor and refuses a bad limit or cursor" in `server/src/runner/runner_test.zig`, "host: session/items serves a worker run folder before a cursor" in `server/src/host/host_test.zig`, "timeline_view: the list asks for older items at its top and keeps its top row after them" in `ui/app/pages/chat/timeline/timeline_view_test.zig`, "worker timeline: the tab opens with the auto tail and loads older items at the top" and "link: failed older-page fetch retries on a timer with bounded backoff and a cap" in `ui/app/services/link_test.zig`, headless `history_window.txt` | M |
| F24 | Export, copy turn | `gui/app_session_export` [90], `gui/app_turn_md` [95] | Export a session as Markdown; copy one turn as Markdown. | snapshot ✓ | present: `ui/app/layouts/overlays/ctx_menu.zig` session_rows (Export as Markdown); `ui/app/pages/chat/timeline/timeline_view.zig` write_turn_markdown, message_footer (`copy_turn_md`) | S |
| F25 | /btw side chat | `gui/app_btw` [161] | /btw or ⌘N: a side chat in a copy of the session, in a tab. | `session/fork` ✓ (`side`) | partial: `ui/app/pages/chat/Btw.zig` (command, the side session of a session), `ui/app/services/link.zig` btw_open (`session/fork` side "btw", then the side session opens; ⌘N again shows it, no second copy) and submit ("/btw question" asks it there; with no session, "/btw starts after the session's first message"); ⌘N and ⌘⇧T in `ui/app/app.zig` take_keys; the /btw row of `ui/app/layouts/overlays/palette.zig`; tests "btw: Cmd+N forks a side session out of the list; Cmd+N and Cmd+Shift+T show it again" in `ui/app/pages/chat/btw_test.zig` (real host) and "btw: the command takes the question" in `ui/app/pages/chat/Btw.zig`. Open: the side session shows in Main, not in its own "/btw" tab; the sidebar does not mark its parent; no close of a side session; ⌘⇧T shows the side session of this run only (the host serves no route to the last side session) | M |
| F26 | Continue, continuation | `gui/app_continue:28` [81] | `-c` opens the last session; an extension command continues a run. | `x-ymir/continuation` ✓ | present: `ui/app/pages/chat/Continuation.zig` set_from_commands, draw; `ui/app/services/link.zig` perform_intent | S |
| F27 | Quit with live workers | `gui/app_quit:197` [278] | A dialog: Stop and save · Keep running · Cancel. | `subagents/list` ✓, `subagents/pause` ✓, `subagents/cancel` ✓ | present: `ui/app/layouts/overlays/QuitDialog.zig` request, draw (Stop and save, Keep running, Cancel) | S |
| F28 | Queue and drafts survive a quit | `gui/app_queue_keep` [123] | Queued prompts and the composer's images come back after a crash. | queue ✓ (durable `queue.updated`); drafts are client state | present: `ui/app/state/drafts.zig` (drafts in state.json), `ui/gui/draft_images.zig` save, load (queued text and images in ymir.db), `ui/gui/persistence.zig` | S |

### Timeline (center)

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F29 | Center column | `gui/app_center:108` draw_center_body [458] | The timeline, a "Scroll to end" pill over its bottom, the queue at its end, the composer card under it. | snapshot and events ✓ | present: `ui/app/pages/chat/timeline/timeline_view.zig` draw (Scroll to end pill, the working line), the queue in `ui/app/pages/chat/composer/queue.zig` draw | M |
| F30 | User bubble, message actions | `gui/app_msg_actions` [189] | A user message is a right-aligned rounded bubble. Hover: Copy link, Copy, Fork, time; Option shows every time. | `session/fork` ✓ (`before_item`) | partial: the bubble in `ui/app/pages/chat/timeline/timeline_view.zig` (`bubble_inner`, stepped folds), copy turn in message_footer. Missing: Copy link, Fork and the time on hover | M |
| F31 | Markdown | `gui/app_markdown` [1190], `gui/app_md_grow` [134] | Headings, bold, italic, numbered and bullet lists, inline code chips, links, tables, quotes, code blocks with a language icon and Copy and Wrap on hover, file chips. A streamed reply lays out only the changed block. | `x-ymir/highlight` ✓ | partial: `ui/ymui/markdown.zig` (headings, lists, fences, quotes, tables, inline code, bold, links), `ui/app/pages/chat/timeline/timeline_view.zig` draw_fence (Copy, Wrap, sideways scroll); up to 1024 inline spans per paragraph (test "markdown: a long paragraph with many bold and code spans renders each one"). Not checked: italic and the changed-block-only layout | L |
| F32 | Mermaid | `gui/app_mermaid` [119] | A mermaid fence draws as a diagram; a button shows its source. | none | partial: `ui/app/pages/chat/timeline/mermaid.zig` draw (flowcharts and sequence diagrams). Not found: the button that shows the source | L |
| F33 | Thinking row | `gui/app_thinking` [83] | "Thinking" while it thinks, "Thought for 12s" after, a one-line preview, open on click. | `reasoning` items ✓ | partial: the runner streams the model's thinking as a `reasoning` item (test "runner: the model's thinking streams as a reasoning item that completes first"); the row reads "Thinking" under 1s then ticks "Thinking for Ns" at 1 Hz from `app.wall_ms` while it runs, and "Thought" or "Thought for 12s" after, with the first sentence as its preview (`ui/app/pages/chat/timeline/timeline_view.zig` live_thought_ms, thought_seconds, thought_label, thinking_preview; tests "timeline reasoning: a running thought reads Thinking, a completed one Thought", "timeline reasoning: a running thought ticks Thinking for Ns at 1 Hz from app wall clock", "timeline reasoning: a completed thought reads Thought for its time until the answer", "timeline reasoning: the preview is the first sentence without its marks"). Missing: the brain icon and open on click | S |
| F34 | Working line | `gui/app_working:71` working_line [137], `gui/app_shimmer` [59] | "● Working for 0:14 · Thinking" or "Running `cargo test`" at the end, with a moving shine. | `turn.started` ✓, `status.updated` ✓ | present: `ui/app/pages/chat/timeline/timeline_view.zig` draw ("Working for …"), working_dot, shimmer_label | S |
| F35 | Show Work folds | `gui/app_timeline_cache` [263], `gui/app_compact_live` [140] | "Show Work · 2 tools · 0 retained calls · 0 running shown": the tool rows of a turn fold into one row; a click opens them. | items ✓ | present: the "Show Work" summary row of `ui/app/pages/chat/timeline/timeline_view.zig` sum_starts, a sentence with no internal counts: "Show Work · 1 tool · 1 failed" (tests "work caption: one finished command reads as a sentence, with no internal counts", "work caption: a running call is named once while it runs") | M |
| F36 | Tool rows | `gui/app_tools` [931], `term/term` [153] | An icon per tool kind, a verb in the tense of its state, `exit N` and ✗ on a failure; open: the output with its terminal colours in a box that scrolls. | tool call and command items ✓, `item.delta` ✓ | present: `ui/app/pages/chat/timeline/tool_row.zig` tool_icon, tool_verb, exit_code, parse_ansi_plain (icon, verb tense, exit, terminal colours); a refused shell call reads "Failed to run", and the model's "[ymir guide]" text does not show (`tool_row.without_guide`; tests "tool row: a refused shell call reads Failed to run, with its X", "tool output: the model's guide after the output does not show") | M |
| F37 | Tool groups | `gui/app_tool_groups` [188] | "Explored 2 files, ran 4 commands, 1 failed ›". | items ✓ | done as the reference draws it: the compact "Show Work · N tools · …" group row. At `a0301b53d` `compact_project_into` (`gui/app_compact_live:79`) clears the summary groups, so the "Explored …" sentence never draws. The counts of `tool_group_summary` feed the unseen divider (`tool_row.GroupSummary`, test "tool row: a group summary counts each read and edited file once", "timeline unseen: the divider counts each edited file once") | S |
| F38 | Script rows and nested calls | `gui/app_tools`, `gui/app_detail_state` [50] | "Script <first line> … ✗ +11 lines"; nested rows "• Lesson store <title>"; a native run shows its executed structure. | `x-ymir/nested` ✓ | partial: nested rows in `ui/app/pages/chat/timeline/timeline_view.zig` (`LineKind.nested`), the script text. Not checked: the native run structure | M |
| F39 | Live command output | `gui/app_tools` | A running bash shows its output as it comes. | `item.delta` ✓ | done: a folded running tool shows its last output line (`gui/app_layout:699-704`); a quiet one shows "No output for 3:12" or "No output yet" beside its clock (`gui/app_tools:621-633`, test "tool row: a quiet running tool says how long, or no output yet beside its clock") | S |
| F40 | Turn card | `gui/app_turn_card:71` [148] | At the end of a turn: "N changed files +A −D", Open diff, the folder tree of the changes. | `file_change` items ✓ | present: `ui/app/pages/chat/timeline/turn_card.zig` (N changed files, Open diff, folder tree) | S |
| F41 | Extra rows | `gui/app_extra_rows:58` [105] | A compaction, a branch summary or an extension message: one dim row that opens. | `compaction`, `x-ymir/custom` ✓ | partial: `ui/app/pages/chat/timeline/timeline_view.zig` add_row (`.compaction`, `x-ymir/custom` rows that open) | S |
| F42 | Notices | `gui/app_notices:19` [204] | Automatic notices, batched: one icon, header and body per message; the body shows 3 lines with "Show more" / "Show less". No dismiss. | `notice` items ✓ | done: a batch draws one header and body per message (`agent/auto_notice:13-30`, test "timeline: a batch of automatic messages draws one header and body per message"); the body cut to 3 lines with "Show more" / "Show less", header and body in Small faint (`gui/app_notices:55-86`, test "timeline notice: a long body shows 3 lines and Show more opens the rest"); the icon per kind (`gui/app_notices:33-43`, test "timeline notice: each message kind has its icon"); the nonce check (`agent/notice_nonce`, test "timeline notice: with a nonce an untagged head is quoted text"). Open: the header time stamp and the "Open worker" click on the sender (`gui/app_notices:44-65`) | S |
| F43 | Sideways scroll | `gui/app_hscroll` [75] | A wide code block or output scrolls sideways (wheel x, a thin bar on hover). | none | done: the wheel's x moves a hovered wide block in px, 40 per notch (`gui/app_hscroll:47-52`, `gui/app_input:10`, test "script card: one sideways notch over a wide output moves it 40 px"); the thumb takes a press and a drag moves the block to its ends (`gui/app_hscroll:24-37`, test "script card: a drag of the sideways bar's thumb reaches the end of a wide output"); a wide unwrapped output or code block keeps HBAR_H under its last line, and a code block shows its bar on hover (`gui/app_tools:715`, `gui/app_markdown:567` and 1048-1054, tests "script card: a wide output keeps room for its sideways bar under its last line" and "markdown code block: a wide block keeps room for its sideways bar and shows it"). Open: the bar measures the shown output lines, not all of them (`tool_out` o.cw) | S |
| F44 | Minimap rail | `gui/app_rail:53` [266] | A rail left of the message column: one strip per user message; hover shows a card; click jumps. | none | done: one 2 px strip per non-empty user message from 2 messages, centred in a box 12 px from the timeline's left, the strips of the messages in view lit, messages share strips on a short box (`gui/app_rail:64-78` and 146-171, `rail/rail`, tests "timeline rail: one strip per user message, centred at the timeline's left" and "timeline rail: messages share strips when the box is short"); the pointer widens its strip (fisheye) and shows a card with the prompt and up to 3 lines of the turn's last reply, as plain text (`gui/app_rail:82-89`, 220-271, `rail/preview`, tests "timeline rail: the strip under the pointer widens and shows its prompt and reply" and "timeline rail: plain flattens markdown to one line"); a click brings the message to the top (`gui/app_rail:91-95`, test "timeline rail: a click on the first strip brings the first prompt to the top"); Settings > Outline hides it. Open: the fades and the 0.3 s animated scroll (the rail jumps to its end state), the Previous turn / Next turn buttons, the 24 px offset under the view's top, hiding while a header or status menu is open, and diff refs and pastes as their labels in the card (`bubble_tokens`) | M |
| F45 | Agent exit, errors, retry | `gui/app_center:173` draw_ymir_exited | The agent ended: a row with the reason and Restart; an error line; an auto-retry row. | `status.updated` `x-ymir/exit` ✓; `status.updated` `retry` ✓ | partial: the strip above the composer with "The agent exited" and Restart (`gui/app_center:170-203`, test "center: an exited agent shows a strip with Restart above the composer"); condensed error notices with no kind word (test "timeline notice: an error notice shows its text in the danger color, with no kind word"); after the last retry the error shows once, on the failed answer (test "timeline notice: a failed answer after retries shows the error once"); the announced retry counts down on the working line, "Retrying in 0:02 (attempt 1 of 10)" (`gui/app_working:27-29`, `agent/api_events:328-330`, test "center: an announced retry counts down on the working line"). Missing: the warning notice "retry %d/%d: %s" with its Details (`agent/api_events:331-334`) | S |
| F46 | Plugin display rows | `lua_display/` (3 files), `gui/app_lua_display_test` | A plugin draws rows in the timeline. | `x-ymir/custom` ✓ (shape to confirm) | partial: the server sends a codemode script's `x-ymir/lua_display` (`server/src/syntax/lua_display_wire.zig`); the client checks it (`ui/client/lua_display.zig`) and the open input shows its text and colors (`ui/app/pages/chat/timeline/timeline_view.zig` lua_display_of); Copy keeps the script. Not found: plugin rows | M |

### Composer, prompt box and its menus

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F47 | Prompt box | `gui/app_history` [230], `ui/text_area` [527], `ui/edit` [481] | A rounded card with a focus border; Enter sends, Shift+Enter a new line; Up and Down walk the history; a draft per session; undo and redo. | `turn/start` ✓ | present: `ui/app/pages/chat/composer/composer.zig` (prompt card, undo, history), drafts per session in `ui/app/state/drafts.zig` and `ui/app/state/binding.zig` | M |
| F48 | Composer footer | `gui/app_attach:305` draw_attach_buttons, `gui/app_center` | User decision 4: paperclip; model chip "Claude Opus 5.5 · high ▾"; no profile chip; right: access chip "Full access ▾" with the sandbox off, "Full access · sandbox ▾" with it on (the same rule for each mode), mic, a round send button that is a stop button while a turn runs. | `settings/write` ✓, `turn/interrupt` ✓ | present: `ui/app/pages/chat/composer/prompt_footer.zig` draw (paperclip, model chip, access chip with the sandbox rule, mic, send or stop) | M |
| F49 | Model menu | `gui/app_header:203` draw_model_menu, `gui/app_thinking_levels` [200], `gui/app_provider_catalogs` [99] | Models grouped by provider, a thinking band, "no key" marks. | `model/list` ✓, `settings/write` ✓ | present: `ui/app/layouts/overlays/palette.zig` (models level, "no key"), `ui/app/layouts/status/thinking_levels.zig` model_menu_levels; the filter field takes a click and places the caret | M |
| F50 | Mode menu | `gui/app_security` [306], `gui/app_sandbox` [208] | Read-only, Ask, Auto, Full access; the sandbox on or off. | `settings/write` ✓ (`mode`, `sandbox`) | present: `ui/app/layouts/overlays/palette.zig` access level (the access popup above the chip), the sandbox in `ui/app/pages/chat/composer/prompt_footer.zig` draw | S |
| F51 | Profile chip | `gui/app_workers_cfg` [293] | User decision 4: not cloned. The reference shows the session's workers profile ("Balanced ▾"). The profiles stay in the Workers settings page (F108). | none | excluded | – |
| F52 | Field menu | `gui/app_field_menu` [59] | Right click on any text field: Cut, Copy, Paste, Select All. | none | present: `ui/app/layouts/overlays/field_menu.zig` draw, label (Cut, Copy, Paste, Select All) | S |
| F53 | Inline tokens | `gui/app_tokens:332` [516], `gui/app_context_tokens` [290] | Chips in the prompt: "a L3–9" for diff lines, "Pasted text · 200 lines" for a big paste; sent as a context block. | `turn/start` ✓ (the block goes in `input.text`) | partial: paste chips in `ui/app/pages/chat/composer/composer.zig` (tokens add_paste) and `ui/app/pages/chat/composer/mention.zig`. diff line tokens ("entry.zig L2 (old)") in `ui/app/pages/chat/composer/composer.zig` append_diff, test "diff selection: the prompt's diff chip draws its file icon in the pad, not blank room" | M |
| F54 | Queue and steer | `gui/app_queue:342` layout_queue [943] | Queued prompts at the end of the timeline; edit, cancel, clear; steer goes in at the next boundary. | `queue/list` ✓, `queue/cancel` ✓, `queue/clear` ✓, `turn/start` `mode` ✓ | present: `ui/app/pages/chat/composer/queue.zig` draw_pixel_local, draw_local_actions; `ui/app/pages/chat/composer/queue_link.zig` enqueue, submit, edit_local Esc ends a queue edit whatever has the focus and does not stop the run (`ui/app/app.zig` late_keys, `gui/app_center:272`), Enter saves it: headless `queue_edit_esc.txt`. | M |
| F55 | Held mail | `gui/app_held:15` [33] | Continue in the status row when mail for Main waited. | G08 | present: `ui/app/layouts/status/status.zig` held_button, `ui/app/layouts/status/status_more.zig` draw_held; `ui/app/app.zig` Intent `held_continue` | S |
| F56 | Trust | `gui/app_trust:15` [31] | Trust in the status row for an untrusted tree; its tooltip says what is not loaded. | `/ymir-trust` ✓; trust state: G27 | present: `ui/app/layouts/status/status.zig` trust_root, take_trust; `ui/app/layouts/status/status_more.zig` draw_trust | S |
| F57 | Grammar notice | `gui/app_grammars:100` [134] | The project's missing grammars, Install per language, progress. | `x-ymir/grammars/*` ✓ | present: `ui/app/layouts/overlays/grammar_card.zig` (a card, not a strip) | S |

### Mentions, slash menu and palette

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F58 | `@` files | `gui/app_mention:618` mention_draw [707] | A popup above the caret with the project's files; Up, Down, Enter, Tab, Esc. | `x-ymir/files/find` ✓ | present: `ui/app/pages/chat/composer/mention.zig` A dropped file inside the project becomes a relative `@path`; outside it stays absolute (`ui/app/pages/chat/composer/composer.zig` drop_mention, `attach/attach:131`); test "composer drop: a project file becomes a relative mention, another stays absolute". | S |
| F59 | `@` chips, kinds, symbols | `gui/app_mention_chips` [150], `gui/app_mention_nav` [107], `gui/prompt_mentions` [26] | A mention becomes a chip; kinds: file, folder, symbol, session; arrows step over chips. | symbols: G22 ✓ | present: `ui/app/pages/chat/composer/mention.zig` (chips, kinds, symbols; no session kind) | M |
| F60 | `/` menu | `gui/app_mention` | `/` opens the commands above the caret (/btw, /compact, /plan, the agent's commands). | `commands/list` ✓ | present: `ui/app/pages/chat/composer/slash_menu.zig` rows, draw (the menu above the caret); `ui/app/app.zig` menu_choice | S |
| F61 | `$` skills | `gui/app_mention` | `$` opens the skills. | `commands/list` ✓ (`skills`) | done: a `$name` token at the caret opens the skills in the composer menu (`ui/app/pages/chat/composer/slash_menu.zig` skill_token, Trigger `.skill`; rows: `ui/app/layouts/overlays/palette.zig` skill_trigger_rows); accept puts `/skill:NAME ` first and drops the token (skill_edit, `trigger/trigger:194`); `$20` is a price. `@path:$` still lists symbol kinds (`ui/app/pages/chat/composer/mention.zig`). Tests: `ui/app/pages/chat/composer/slash_menu.zig` "slash menu: $ and mid-prompt / skill token detection and negative cases", "slash menu: accepting a skill replaces only the active token and preserves text around it"; `ui/app/layouts/overlays/popup_test.zig` "app mention: $ skill picker works at column 0 and mid-prompt, preserving surrounding text", "app slash skill: mid-prompt / opens skills only and replaces only the token". Settings › Composer triggers (`trigger/trigger:31` defaults, `gui/app_settings:493`) drive the menus: the `files` rows start a mention (`ui/app/pages/chat/composer/mention.zig` next/active_at, the file row keeps the typed symbol), the `commands` and `skills` rows open the menu (`ui/app/pages/chat/composer/slash_menu.zig` slash_word/skill_token), an `off` row opens nothing. Tests: "app trigger: Settings > Composer triggers move the @, / and $ menus", "mention: the files rows of the trigger table start a mention", "slash menu: the commands and skills rows of the trigger table open the menu". Open: the server's mention records and the composer word keys, drops and pastes still use `@`; the `bash` row (`!` mode) is not used by the composer | S |
| F62 | ⌘K palette | `gui/app_palette:222` [532], `gui/main:817` run_action [1425] | "Search sessions (title or project) and actions": sessions, then actions with their keys: New session (⌘⇧N), New session in…, Open folder… (⌘O), Settings (⌘,), Settings pages, Model…, Mode, Thinking level, Toggle panels, Find in changes, Close tab, Plugins: Reload and Inspect. | `project/sessions` ✓, `x-ymir/plugin/*` ✓ | present: `ui/app/layouts/overlays/palette.zig` (SEARCH_HINT, sessions then actions); `ui/app/app.zig` dispatches Plugins: Reload / Inspect (`client_plugins.zig`), folder picker, and confirmation toasts for Copy session path, layout commands, and Compact context | M |

### Approvals, dialogs, ask, oracle

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F63 | Approval card | `gui/app_dialogs:282` draw_dialog [629] | A card above the status row: allow once, the session, the project, deny. | `request/approval` ✓, `request/respond` ✓ | present: `ui/app/layouts/overlays/card.zig` (style differs) | S |
| F64 | Dialogs | `gui/app_dialogs` | select, confirm, input, editor. | `request/dialog` ✓ | present: `ui/app/layouts/overlays/card.zig` | S |
| F65 | ask_user card | `gui/app_ask:277` [834], `gui/app_ask_refs` [334] | One question at a time over the composer: numbered options, "Other", header tabs, refs chips that jump to the quote. | `request/dialog` ✓ (title `ymir.ask_user `, `server/src/runner/ask_card.zig`) | present: `ui/app/pages/chat/ask/ask_card.zig` draw, draw_refs, draw_related (one question at a time, Other, refs chips; the Related button shows its icon and label, test "ask card: the Related button shows its label beside the Search icon"); `ui/app/pages/chat/ask/ask_refs.zig` | M |
| F66 | Worker bar | `gui/app_dialogs:217` draw_worker_bar | A worker's open request shows as a bar on Main. | worker session's `request.opened` ✓ | present: `ui/app/app.zig` draw_worker_bar | S |
| F67 | Oracle | `gui/app_oracle` [199] | A busy session's workers ask an oracle; its row and its end. | G09 (`x-ymir/oracle` event ✓) | partial: Oracle rows in `ui/app/layouts/sidebar/sidebar.zig` and `ui/app/layouts/sidebar/sidebar_card.zig` oracle_view; oracle notices in `ui/app/pages/chat/timeline/timeline_layout.zig` parse_automatic_notice. Not found: the oracle row and its end in the timeline | M |

### Diff (user decision 1: the only part of git that stays)

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F68 | Diff tab header | `gui/app_panel` [708], `gui/app_diff` [1248] | Tab "Diff ×"; header "Changes ▾" (the source: the session, a turn, uncommitted), "main → main ▾" (base, read only), "+238"; toolbar: refresh, collapse or expand all, unified or split, wrap, whitespace, tree. | session source: `file_change` ✓, `files/history` ✓; uncommitted and base: G01, G02 | done (`diff_view.zig` draw_toolbar; "Changed" label 5562922f; `diff_park.zig` sets `DiffView.stale` when the first Git answer back in a project differs from its kept view) | M |
| F69 | Diff file list | `gui/app_diff:838` draw_section, `gui/app_panel:591` draw_tree | File sections with an arrow, a file icon, the path (folder dim, name bright), Copy and Open, "+17"; stacked or split; the file tree beside. | as F68 | done (`diff_view.zig` draw_files, tree; gap rows say "N unmodified lines", 96b3d34b) | M |
| F70 | Diff highlight | `gui/app_diff_ts` [333] | Syntax colours on the added and context rows. | G03 | done (server tree-sitter spans, `VcsDiffFile.spans`; `diff_body.zig` code) | M |
| F71 | Diff selection to prompt | `gui/app_diff_sel` [326] | The number column picks lines; they go to the prompt as a token; a sent message shows them as chips with a hover card. | `turn/start` ✓ | done (line pick and Add to prompt; sent context chips and the diff hover card: `context_block.zig`, `timeline_view.zig` draw_ref_card; the prompt chip draws its file icon: `ui/app/pages/chat/composer/composer.zig` text_chip_draw) | M |
| F72 | Diff text select, copy | `gui/app_diff_text` [205] | Drag over code, double and triple click, ⌘C. | none | done (triple click 96801e06) | S |
| F73 | Diff find | `gui/app_diff_find` [188] | ⌘F in the diff: a bar, hits tinted, Enter and Shift+Enter, Esc. | none | done (`diff_find.zig`) | S |
| F74 | Worker diff | `gui/app_worker_diff` [168] | A worker's own edits in the diff. | the worker's `file_change` items ✓ | done (worker source context; a worker tab's recorded sources list its own timeline: `App.diff_timeline`; a narrow worker pane: two toolbar rows, "Worktree changes", the source details share the row) | S |
| F75 | Branch picker, commits source | `gui/app_branches` [314], `gui/app_commits` [437] | Excluded, user decision: switch, create branch, commit lists, cherry-pick. The base chip stays, read only. | none | excluded | – |

### Git and jj (excluded, user decision 1)

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F76 | Git panel and tabs | `gui/app_git_panel` [504], `gui/app_git_tabs` [1666], `gui/app_git` [448] | Status, Files, Branches, Commits, Stash, Fetch, Pull, Push, agent actions. | none | excluded | – |
| F77 | Stage, jj | `gui/app_stage` [607], `gui/app_jj` [124], `gui/app_worker_git` [129] | Stage hunks and lines; jj changes. | none | excluded | – |
| F78 | Pull requests, GitHub page | `gui/app_pr` [792] | The branch's pull request and the repo's list. | none | excluded | – |

### Workers and plans

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F79 | Worker view | `gui/app_workers:594` worker_view_enter [936], `gui/app_statusrow:86` draw_worker_status_row | A worker's timeline in its tab, "Runs on its own", its own status row. | `session/subscribe` ✓ | present: `ui/app/app.zig` open_worker, draw_worker_bar ("Runs on its own"), `worker_view`; a finished worker with no session reads its run folder by `session/subscribe` (`ui/app/services/link.zig` load_worker); ended workers stay cleaned up after a restart (`ui/app/app.zig` sweep_workers) | M |
| F80 | Worker actions | `gui/app_worker_model` [238], `gui/app_workers_dismiss_test` | Cancel, pause, resume, discard, dismiss, change model. | `workers/*` ✓, `settings/write` ✓; change model: no wire method | partial: Resume in the worker menu, which opens at the pointer and closes on Escape or an outside click (`ui/app/layouts/sidebar/sidebar.zig` draw_target_menu, `ui/app/services/link.zig` worker_resume); pause at quit (quit_pause_workers); Dismiss workers; discard in the cleanup panel (F83). The reference GUI has no worker cancel. Open: Change model… needs a wire method to set a worker's model and thinking (the reference calls the scheduler) | M |
| F81 | Worker refs and activity | `gui/app_worker_refs` [278], `gui/app_worker_poll` [314], `gui/app_activity` [108] | Worker chips in the timeline; what each worker does now. | G06 | present: `ui/app/pages/chat/subagents/subagent_activity.zig` worker_activity_text; worker refs in `ui/app/app.zig` draw_center (`worker_refs_buf`) | S |
| F82 | Agent cards | `gui/app_sidebar_card` (the hover card beside a sidebar row), shot `human_agent_cards-*` | Oracle, worker and supervisor cards. | `worker` items ✓ | done: `ui/app/layouts/sidebar/sidebar_card.zig` (test "real adapters"); open: the Oracle card gets no display title, description or usage from the session list | S |
| F83 | Cleanup panel | `gui/app_cleanup:220` [331] | Workers whose cleanup waits: Keep files, Retry cleanup, Discard changes. | `subagents/discard` ✓; keep and retry: G19 | present: `ui/app/layouts/overlays/CleanupDialog.zig` draw, act (Keep files, Retry cleanup, Discard changes) | M |
| F84 | Plan tab and /plan | `gui/app_plan` [349], `gui/app_plan_progress` [89] | The project's plans, their steps and who runs them; /plan shows the plan in the chat. | G07 | present: `ui/app/pages/plan/plan_view.zig` draw, parse_command, show_in_chat | M |
| F85 | Plan popup | `gui/app_plan_popup` [454] | A card with one row per step; a hover card with the rest. | G07 | present: `ui/app/layouts/overlays/plan_popup.zig` worker_plan_popup | M |

### Images, mic, find, files, terminal

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F86 | Attach images | `gui/app_attach` [314] | Paperclip, drop, paste: image chips above the text; queued rows keep their images. | `turn/start` `input.images` ✓ | present: `ui/app/services/Images.zig`, `ui/app/services/ImagePipeline.zig`; drop and paste in `ui/gui/window.zig` take, append_image_paste; queued images in `ui/gui/draft_images.zig` | M |
| F87 | Images in chat | `gui/app_images:612` [692], `gui/app_img_load` [178] | Right click an image: small under its line, or big in a tab (wheel zooms, drag pans). | image bytes: G05 | present: `ui/app/services/ImagePipeline.zig` (inline thumbnails, panel tabs), `ui/app/layouts/overlays/ImagePreview.zig` draw, draw_tabs, handle_viewport_input | M |
| F88 | Mic | `gui/app_mic` [371], `gui/app_settings_mic` [137] | Dictation with a local model; ⌘⇧D push to talk; level and partial text. | none (client side) | partial: the mic button in `ui/app/pages/chat/composer/prompt_footer.zig` draw. Missing: dictation | L |
| F89 | Find in timeline | `gui/app_find` [344] | ⌘F: a bar over the timeline; hits in messages and tool outputs. | none | present: `ui/app/pages/chat/timeline/timeline_find.zig` bar, keys; `ui/app/pages/chat/timeline/timeline_find_index.zig` | M |
| F90 | Files view | `gui/app_files` [859] | The project's tree (read only) and a tab per opened file. | G04, G05, G03 | present: `ui/app/pages/files/files_view.zig` draw_tree, draw_preview; `ui/app/pages/files/FileTree.zig` | M |
| F91 | Terminal | `gui/app_term` [461] | A login shell per tab. | G11 | present: `ui/app/pages/terminal/TerminalTabs.zig`, `ui/gui/TerminalRuntime.zig` (a shell per tab on a pty; `shared/pty.zig` filters xterm mode 1034) | L |

### Status row, usage and toasts

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F92 | Status row | `gui/app_statusrow:382` draw_status_row [734] | From a format string: spinner, context ring "13% · 132k/1M", "↑4.5k ↓1.1M", "$1.67", "…"; right: "wk" quota bar and "61%". | `session/stats` ✓, `stats.updated` ✓; quota: G10 | partial: `ui/app/layouts/status/status.zig` draw, draw_format (spinner, model, mode, context ring, tokens, cost), `ui/app/layouts/status/status_format.zig`. Quota: `ui/app/pages/usage/usage_view.zig` draw | M |
| F93 | Context popover | `gui/app_ctxmeter:49` [122] | Click the ring: tokens, cost, Compact. | `context/compact` ✓ | done: a click on the ring (`ui/app/layouts/status/status.zig` draw_ring_part) opens draw_context_popup above the status row: Context, Tokens in, Tokens out, Cache read / write, Cost, Compact (off during a run, tooltip "Wait until the run has finished") and Compress (not for child backends); a press outside closes it. Test: `ui/app/pages/chat/ctx_held_continue_test.zig` "ctx meter: popup shows Compress for ymir, hides for claude-code, and sends /compact" (reference `app_ctxmeter:49`) Esc closes it before a queue edit or a stop (`ui/app/app.zig` late_keys, `gui/app_center:279`); test "ctx meter: Esc closes the popup and keeps the draft". | S |
| F94 | `…` menu, payload | `gui/app_payload:44` [126] | The last request's segments in K tokens. | `x-ymir/payload` ✓ | partial: the Payload tab of `ui/app/layouts/status/status_more.zig` (Tab `payload`). Not checked: the segments drawn | S |
| F95 | Usage popup | `gui/app_usage:413` [524] | The plan's 5 h and weekly use, reset times. | G10 | present: `ui/app/pages/usage/usage_view.zig` draw_usage_popup, `ui/app/ProviderUsage.zig` | S |
| F96 | Skills dropdown | `gui/app_queue:576` draw_skills_popup | The skills in force; turn one on or off. | `commands/list` ✓; on or off: G16 | done: `ui/app/pages/chat/composer/skills_menu.zig` SkillsMenu: Remove on a loaded skill (`skills/set` off), Inject on every available skill (`skills/set` on; without it, Inject inserts `/skill:NAME `, `app_queue:882`), the hover card beside its menu with the switch and leave graces (draw_card, `app_queue:687`). Test: `ui/app/layouts/overlays/popup_test.zig` "status More: Inject shows without skills/set and inserts; a hovered skill shows its card". Palette "Skills…" stays available with zero skills and opens the anchored Skills popover (`ui/app/layouts/overlays/popup_test.zig` "palette Skills action opens Skills popover even with zero skills"). "Manage skills…" opens Settings › Skills | S |
| F97 | Spend alerts | `gui/app_spend_watch` [85] | A toast when a run loses its cache or a worker costs far more. | `subagent.updated` usage ✓ | partial: `ui/app/ProviderUsage.zig` (the weekly burn toast), `ui/app/state/spend_watch.zig` (the cost outlier toast, the open session's workers). Open: the cache loss toast (no per-answer cache data on the wire) | S |
| F98 | Toasts | `gui/app_toasts:167` [250] | A stack bottom right; errors with Copy and ✕; undo for a reversible action; Recent errors. | none | present: `ui/app/layouts/shell/toasts.zig` push, push_error, push_undo, draw, draw_recent_errors | S |
| F99 | Disk toast | `gui/app_disk` [200], `gui/app_scratch` [77] | "Only 19.5 GB left on the disk · See what takes it ×". | G18 | present: `ui/app/layouts/shell/toasts.zig` observe_disk | S |

### Settings (user decision 2, revised: modal)

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F100 | Settings screen | `gui/app_settings` [720], `gui/app_settings_nav` [535] | Centered modal over a dimmed workspace. Gear or ⌘, opens; ⌘,, Esc, Close or a scrim click dismisses. Nav at the left with "Search settings /"; rows: title, description, control, ↺ when not the default. | `settings/schema` ✓, `settings/read` ✓ (layers), `settings/write` ✓ | present: `ui/app/pages/settings/settings_window.zig` (nav, search, rows with ↺, Restore defaults confirm) | L |
| F101 | General | `gui/app_settings`, `gui/app_search` [153] | Agent (ymir or Claude Code), start folder, prefer codemode, streamed codemode, search tool. | settings ✓ | present: `ui/app/pages/settings/settings_index.zig`, `ui/app/pages/settings/SettingsPages.zig` `draw_general` (reference notes, e94e5e11); the "fff library" row is in `ui/app/pages/settings/settings_fff.zig` | S |
| F102 | Appearance | `gui/app_themes` [166], `gui/app_fonts` [151], `gui/app_spacing` | Theme, fonts and sizes, spacing, reduce motion, sync to display. | none (client) | partial: `ui/ymui/themes.zig`, `ui/gui/font.zig`, `ui/gui/settings.zig` | M |
| F103 | Chat, Status bar, Keyboard | `gui/app_settings`, `gui/app_state` | Chat options; the status row format; the list of keys. | none (client) | partial: Chat in `SettingsPages.zig` `draw_chat`; Keyboard in `settings_keyboard.zig`; Status bar in `status_format_setting.zig` (note, default field, fields list, inherit note: 185dc2ae; no preview, no click to insert a field, no project or model override fields) | S |
| F104 | Context | `gui/app_context_settings` [54] | When to summarize and how much to keep. | settings ✓ (`context`) | present: `settings_window.zig` `context_rows` (reference notes, a8fe3a44) | S |
| F105 | Models | `gui/app_settings_models` [155], `gui/app_model_prices` [105] | The start model (global, project), reopen on own model, fallback; refresh prices. | settings ✓, `model/list` ✓; prices: G24 | present: `settings_window.zig` `model_rows`, `reopen_row`, prices after the fallback row, tools rows; reference titles and notes, "Model for <folder>", the no-list warning, reopen as a client setting (test "settings models") | S |
| F106 | Providers | `gui/app_providers` [872] | Add a key, sign in (Claude subscription, others), remove. | G17 | partial: `ui/app/pages/settings/settings_providers.zig` | L |
| F107 | Security | `gui/app_security`, `gui/app_sandbox` | Mode, sandbox, sandbox network and bash per layer. | settings ✓ | present: schema rows with the reference titles, notes and labels; network and bash hide with the sandbox off (1e74409d); `SandboxView.zig` | S |
| F108 | Workers | `gui/app_settings_workers` [577], `gui/app_workers_cfg` | Profiles (role → model, fallback), accounts' use, role map. | G23, G10 | partial: `WorkerProfiles.zig`; each `T.` text of `gui/app_settings_workers` is in it; the scope rows carry their notes (gui/app_settings_workers:183-189, i18n/i18n:2453-2455; test "settings workers: profiles, rename, delete, scopes, route picker, route map, and limits"). Not checked: the layout pixel by pixel | M |
| F109 | Skills | `gui/app_skills` [276], `gui/app_skills_job` [442] | Install from a git link or a folder, check for updates, update, remove. | G16 | present: `InstallSkills.zig` `draw` follows `settings_skills_src` (gui/app_skills:204-276): each `T.` text matches i18n/i18n:1186-1220; add, cancel, update, update all, remove, group show and toggles; the jobs in `ui/gui/skills_job.zig` (tests "skills job: link parsing, slugs, frontmatter fields, and remove name validation", "skills job: local single and group install, reload, toggle, and remove", "skills job: Git add, check for updates, and update record new commit"). Note: Add is disabled while the field is empty (the reference ignores the click) | M |
| F110 | Plugins | `gui/app_settings_plugins` [51], `gui/app_plugin_runtime` [270], `gui/app_plugins` [50] | Installed plugins, each with a Sandbox switch; plugin commands. | `x-ymir/plugin/*` ✓; sandbox switch: G20 | partial: `ui/app/pages/settings/settings_plugins.zig` (not checked row by row) | S |
| F111 | Code checks | `gui/app_settings_checks` [44] | Checkers, formatters, language servers. | G21 | present: `ui/app/services/CodeChecks.zig` (texts match i18n/i18n:2092-2098; test "settings code checks: checkers, formatters, servers, missing note, toggles, errors"); a failed save is an error toast with `ck_failed`, as `set_err` (test "settings checks_io: a failed save is an error toast, not a page label") | S |
| F112 | GitHub | `gui/app_settings` | Excluded with the pull requests (user decision 1). | none | excluded | – |
| F113 | Projects | `gui/app_settings`, `gui/app_project_list` | Known projects: pin, hide, forget. | `initialize` ✓; forget: G26 | partial: `SettingsPages.zig` `draw_projects` (not checked) | S |
| F114 | Storage | `gui/app_storage` [139], `gui/app_disk` | What ymir keeps on disk; drop what it can rebuild; worktrees. | G18 | present: the Storage page (lane ST1) | M |
| F115 | Voice | `gui/app_settings_mic` | The local speech model and language. | none (client) | missing | S |
| F116 | Advanced, About | `gui/app_update` [75], `gui/app_settings` | Check for updates, recent errors; versions. | `initialize` ✓; update check: G24 | partial: Advanced rows match `page_advanced` (gui/app_settings:625-641, texts i18n/i18n:1729-1734, 2245-2257); About is `settings_about.zig` `draw_full` as `settings_about` (gui/app_settings_nav:504-527): build row, state folder with Show in Finder, licences as "name · licence", grammar sections (test "settings window: About shows the build, the state folder and the licenses"). Open: no client version (shows 0.1.0), no grammar licence list in the GUI; update check: G24 | S |

### Input, look and tools

| ID | Feature | Reference | The user sees and does | Wire | Zig | Size |
|---|---|---|---|---|---|---|
| F117 | Keys | `gui/app_state`, `gui/main` | ⌘K, ⌘,, ⌘B, ⌘D, ⌘\\, ⌘F, ⌘W, ⌘O, ⌘N, ⌘⇧N, ⌘⇧[, ⌘⇧], ⌘⇧R, ⌘⇧D, ⇧Esc, Ctrl+Tab. | none | partial: `ui/app/app.zig` take_keys, command_of (⌘B, ⌘D, ⌘W, ⌘O, ⌘⇧N, ⌘⇧E), late_keys (⇧Esc), terminal_shortcut (⌃\`), center_tab_step (⌃⇥, ⌃⇧⇥: `gui/app_tabs:442`, test "keys: Control Tab steps the center tabs, Control Shift Tab steps back, both wrap" in `ui/app/layouts/shell/session_jump_test.zig`); ⌘⇧R (Rebuild & reload) and ⌘\\ (`gui/app_input:273`: the next chat width, `state.next_width`; the timeline and the composer card take `state.column_width`, 736/1152/full, `gui/app_state:326`) in take_keys, test `ui/app/layouts/overlays/popup_test.zig` "app key: Cmd+\\ cycles the chat width and the column follows it"; ⌘K in `ui/app/layouts/overlays/palette.zig` shortcut, ⌘, in `ui/app/pages/settings/settings_window.zig` shortcut, ⌘F in `ui/app/pages/chat/timeline/timeline_find.zig` keys, ⌘1–9 and ⌘⇧[ ] in `ui/app/layouts/shell/session_jump.zig` binding; ⌘R (restart in place, refused while blocked, building or busy) in take_keys and `ui/app/services/Rebuild.zig` reload, test "app reload: Cmd+R restarts in place unless it cannot, a build runs or a session is busy" in `ui/app/layouts/overlays/popup_test.zig`. ⌘N and ⌘⇧T (the /btw side chat, F25) in take_keys, test "btw: Cmd+N forks a side session out of the list; Cmd+N and Cmd+Shift+T show it again" in `ui/app/pages/chat/btw_test.zig`. Open: ⌘⇧D (no dictation) In the timeline End and ⌘↓ go to the end and follow again (`ui/app/app.zig` command_of, `ui/app/pages/chat/timeline/timeline_view.zig` key); headless `timeline_end_keys.txt`. | M |
| F118 | Timeline selection | `gui/app_select` [593] | Drag over messages, double click a word, triple click a paragraph, ⌘C, Esc; right click: Copy, Cite. | none | present: `ui/app/pages/chat/timeline/timeline_selection.zig` (drag, word, paragraph, copy_selected); Copy and Cite in `ui/app/layouts/overlays/ctx_menu.zig` selection_rows A press in a long answer keeps the view in place, so a drag selects the dragged text and ⌘C copies only it; headless `select_answer_drag.txt`. | M |
| F119 | Popups and focus | `gui/app_popups` [146], `ui/input_layers` [288], `ui/menu` [76], `ui/tooltip` [47] | One registry of menus and modals, Esc rules, keyboard in menus, tooltips, the focus ring after Tab. | none | partial: `ui/ymui/layer.zig`, `ui/ymui/focus.zig` (focus ring after Tab), `ui/ymui/kit/tooltip.zig`; `ui/app/app.zig` shortcuts_blocked: a queue edit turns the session shortcuts off (`gui/app_popups_test:59`, test "popup registry: a queue edit turns the session shortcuts off until it ends" in `ui/app/pages/chat/composer/queue_test.zig`, ⌘F too: the timeline find and the Changes find stay closed in `ui/app/app.zig` run); the quit, cleanup and End session dialogs own the keys (`app.zig` run). Open: no one registry of popups (each popup keeps its own open flag and key route); the folder picker and Mention_Nav rows of POPUP_TAKES are not checked | S |
| F120 | Themes | `gui/app_themes`, `themes/` | Built-in themes and the user's theme files, reloaded on change. | none | present: `ui/app/pages/settings/WindowThemes.zig` reload (user theme files), `ui/ymui/themes.zig` | S |
| F121 | Fonts | `gui/app_fonts`, `ui/rich` [124], `ui/segment` [58] | System families, fallback for CJK and symbols, file-type icons. | none | partial: `ui/gui/font.zig`, `ui/gui/system_font.zig` (CoreText system faces and OS fallback, bundled fallback faces), file badges in `ui/gui/file_layers.zig` | M |
| F122 | Headless driver | `gui/app_headless` [1503], `gui/app_serve` [179], `gui/app_headless_host` [425] | A script plays the user and the agent and takes shots; `--serve` and `--ctl`. | none | partial: `--headless`, `--fixture`, `--capture` (`ui/gui/headless_run.zig`, `ui/gui/main.zig`). Missing: `--serve` and `--ctl` | L |
| F123 | Bench, frame checks | `gui/app_bench` [321], `gui/app_blit_check` [94], `gui/app_input` [386], `gui/app_audit` [110], `gui/app_tl_ring` [46] | Scroll bench, blit check, frame reasons (F1), centring audit, timeline ring log. | none | partial: `--metrics`, `ui/gui/frame_stats.zig`; probes `ui/gui/window_pacing_probe.zig`, `ui/gui/window_scroll_probe.zig` | M |
| F124 | Profiler | `gui/app_profiler:457` [1238] | A modal: the session's numbers, a strip of turns, a timeline with zoom and pan, plans on top. | G25 | partial: a Profiler tab in `ui/app/layouts/status/status_more.zig` (Tab `profiler`). Not checked: the modal content | L |
| F125 | Memory, wake | `gui/app_memory` [43], `gui/wake_sdl` [18] | Return freed memory; worker threads wake the loop. | none | partial: the host watch wake in `ui/gui/window.zig` (`wake_type`). Not found: the return of freed memory | S |
| F126 | CLI modes | `gui/app_cleanup_cli` [68], `gui/app_spend` [33] | `--cleanup`, `--spend`, `-p`. | none | not GUI: `ymir-server` and `ui/tui/oneshot.zig` | – |
| F127 | Nets panel | new (no reference; lesson 137) | Right-pane `+` launcher (`N`): list runs with state filters (`All`, `Active`, `Paused`, `Failed`, `Done`), Graph view (places, live tokens, transitions, open ops), History replay (`Prev`/`Next`/`Live`), controls (`Pause`, `Step`, `Resume`, `Stop`), Markdown editor with live validation, Revert, and digest-fenced Apply edit; live refresh on background progress. | `x-ymir/net/list`, `x-ymir/net/get`, `x-ymir/net/edit`, `x-ymir/net/control`, `x-ymir/net.updated` ✓ | removed (commit d566413d5; decision `nets-tab-removed-workers-show-net-state.md`): the Nets panel is gone; net-run workers show in the worker sidebar row and worker tab through `WorkerInfo.net` (`server/src/subagent/info.zig`), and the workers API (`start`, `worker`, `msg`, `wait`) is the model control path | – |

## 2. Visual targets

The reference has a headless mode. The shots below come from its current binary (REF
`build/ymir`, built 2026-11-22 12:28) in `--serve` mode, driven by `--ctl`:

```
env -i PATH=... HOME=/tmp/yg/home YMIR_STATE_DIR=/tmp/yg/state TZ=UTC \
  REF/build/ymir --serve 27791 --new /tmp/yg/repo
```

- A private HOME and state folder under `/tmp/yg`, no inherited `YMIR_*` variable. The agent is
  the scripted fake inside the app: no host socket, no provider, no tokens. `/tmp/yg` is deleted.
- The repo is a new git repository: two commits, branch `feat` checked out, an edit of
  `src/main` and a new `notes.txt`.
- The window is 1400×900 points at density 2 (2800×1800 pixels), the GPU renderer offscreen.
- The shots are in `.ymir/local/runs/yw_7d8d3e05bc02c5ac/ref-shots/` of the main checkout (not in
  git). I checked each by its size and the texts the app drew (`dump`), not by eye.
- Older shots of the reference suite (2026-11-09, 160 files) are in REF `build/headless-shots/`.

| File | Screen | Slice |
|---|---|---|
| `01-first-run.png` | No provider yet: "Set up a provider", the Diff pane of the uncommitted edit | 1 |
| `02-composer-typing.png` | Text in the prompt box, model and mode chips | 1, 6 |
| `03-turn-streaming.png` | A turn while the reply streams | 1 |
| `04-turn-done.png` | Main screen after a turn: sidebar, breadcrumb, bubble, markdown, table, status row, right pane Diff | 1 |
| `05-show-work.png` | Show Work open: Read and Listed rows | 1e |
| `06-slash-menu.png` | `/` menu: /btw, /compact, /plan | 3 |
| `07-palette.png` | ⌘K: actions with their keys | 4 |
| `08-settings.png` | Settings, General page | 5 |
| `09-settings-01-appearance.png` … `09-settings-18-about.png` | Each settings page: Appearance, Chat, Status bar, Keyboard, Context, Models, Providers, Security, Workers, Skills, Plugins, Code checks, GitHub, Projects, Storage, Voice, Advanced, About | 5, 27 |
| `10-launcher.png` | The right pane's `+` launcher | 9 |
| `11-git-panel.png`, `14-pull-requests.png` | Git panel, pull requests (excluded: user decision) | – |
| `12-files.png` | Files tree | 23 |
| `13-plan.png` | Plan tab with no plan | 24 |
| `15-terminal.png` | Terminal tab | 28 |
| `16-model-menu.png`, `17-thinking-menu.png`, `18-mode-menu.png` | The footer chips' menus | 2 |
| `19-session-menu.png` | Right click on a session row | 8 |
| `20-ellipsis-menu.png` | The status row's `…` menu | 20 |
| `21-find.png` | ⌘F in the timeline | 22 |
| `22-ask-card.png` | ask_user card | 18 |
| `23-approval-card.png` | A select dialog card | 18 |
| `24-worker-tab.png` | A delegated worker and its tab | 9, 11 |
| `25-worker-view.png` | The worker's view (opened by a click on its row) | 11 |
| `26-plan-cmd.png` | /plan in the chat | 24 |
| `27-narrow.png` | The window at 820×700 | 1a |
| `28-sidebar-hidden.png` | The sidebar hidden | 1a |

The user's screenshot of the live reference (message of 2026-11-22) is the target of slice 1.
Its elements map to these rows: title bar and breadcrumb F02 F04, pane toggles F03, sidebar top
row F13, Pinned F14, project groups F15, session rows F16, worker tree F17, gear F100, center tabs
F08 F09, markdown F31, user bubble F30, Show Work F35, Script rows F38, working line F34, status
row F92, prompt box F47 F48, right pane F11 F68 F69, toast F98 F99.

How to compare: the Zig GUI captures a fixture with `ymir --fixture F --capture X --size 1400x900
--scale 2` (`ui/gui/main.zig`). The two renderers and fonts differ, so a pixel diff against a
reference shot is no gate. Each slice adds (1) a test through the ymui testing renderer that
asserts the elements, their order and their alignment (`ui/ymui/testing.zig`), and (2) a Zig
golden capture in `ui/gui/testdata/` that `ui/gui/golden_test.zig` compares (`zig build test -Dgui`);
the reviewer puts that golden beside the reference shot.

## 3. Slices

Each slice is about 1 to 2 hours, has one deliverable and one check. "Check" is the acceptance:
`zig build test -Dgui -Dfilter=NAME` for the named test, plus the golden when the slice draws a
new screen. A slice that needs a server gap uses fixture data first; the live data comes when the
gap lands (its own slice in section 4).

### Slice 1: the first screen (parts 1a to 1g)

The user's screenshot and `04-turn-done.png`, from a fixture. The parts after 1a can run in
parallel. The fixture format (`ui/gui/testdata/app_fixture.json`: sessions and a snapshot as wire JSON) grows
with pinned sessions, projects with a branch, workers with name, state and line counts, stats
with tokens up and down and cost, a quota, a diff file list and a toast.

| Part | Deliverable | Reference | Zig | Needs | Check |
|---|---|---|---|---|---|
| 1a | Frame: three cards, title strip with the centred breadcrumb (`project › session › Main ⋯`), the two pane toggles, ⌘B and ⌘D, the narrow rules | F01 F02 F03 F04 (static), `gui/app_layout` | `ui/app/app.zig`, `ui/gui/window.zig`, `ui/gui/main.zig` (fixture format) | none | test "app frame: three cards, breadcrumb and toggles"; golden `app_frame_1400x900_s2.png` beside `04`, `27`, `28` (M) |
| 1b | Sidebar: Search field and its three icons, Pinned, project groups with branch and "Show N more", session rows with icon, ellipsis and age, the open row's worker tree (count, status square, name, age, coloured state line, `+N −M`), gear bottom left | F13 to F17, `gui/app_sidebar` | `ui/app/layouts/sidebar/sidebar.zig` | fixture; live: G01 (branch), G06 | test "sidebar: sections, rows and worker tree"; golden `sidebar_1400x900_s2.png` (M) |
| 1c | Center chrome: the tab strip (Main, `+`, a pinned worker tab with its square icon and ×), the right-aligned user bubble, the working line, the "Scroll to end" pill | F08 (static), F30, F34, F29 | `ui/app/pages/chat/timeline/timeline_view.zig`, new ui/app/layouts/shell/tabs.zig | none | test "center: tabs, bubble and working line" (M) |
| 1d | Markdown: numbered and bullet lists, bold and italic, inline code chips, tables, quotes, the code block header with its language | F31 | `ui/ymui/markdown.zig`, `ui/app/pages/chat/timeline/timeline_view.zig` | none | test "markdown: lists, chips, tables, quotes" (M) |
| 1e | Work folds and tool rows: the "Show Work · N tools · N retained calls · N running shown" row, a tool icon and verb per state, ✗ and `exit N`, "Script <first line> … +N lines", nested "•" rows | F35 F36 F38 | `ui/app/pages/chat/timeline/timeline_view.zig`, `ui/client/timeline.zig` | none | test "timeline: show work fold and script rows"; golden beside `05` (M) |
| 1f | Status row and prompt box: spinner, ring "13% · 132k/1M", "↑ ↓", cost, `…`, the "wk" quota bar; the rounded prompt card with the focus border and its footer chips (paperclip, model · thinking ▾, access chip: the mode, plus "· sandbox" only when the sandbox is on (user decision 4), mic, round send or stop) | F92 F47 F48 | `ui/app/layouts/status/status.zig`, `ui/app/pages/chat/composer/composer.zig` | fixture; live quota: G10 | test "status row and prompt footer"; golden beside `02` (M) |
| 1g | Right pane shell and toasts: tab "Diff ×", `+`, expand; "Changes ▾", "main → main ▾", "+238", the toolbar icons; file rows (arrow, file icon, dim folder, bright name, Copy, Open, `+N`); the toast stack with the disk toast | F11 (one pane), F68 F69 (static), F98 F99 | new ui/app/pages/diff/diff_view.zig, new ui/app/layouts/shell/toasts.zig | fixture | test "right pane: diff header, file rows and a toast"; golden of the whole first screen beside the user's screenshot and `04` (M) |

### Then, the rest of the first minute

| # | Slice | Reference | Zig | Needs first | Check | Size |
|---|---|---|---|---|---|---|
| 2 | Footer menus: model (providers, thinking band), access (mode and sandbox; no profile menu: user decision 4); breadcrumb menus | F49 F50 F04, `16` `18` | `ui/app/pages/chat/composer/composer.zig`, `ui/app/layouts/overlays/palette.zig` (lists) | none | test "footer menus write the setting" | M |
| 3 | Trigger popups above the caret: `/` commands, `$` skills, `@` files with the same look; `@` chips | F58 F60 F61, part of F59, `06` | `ui/app/layouts/overlays/palette.zig`, `ui/app/pages/chat/composer/mention.zig` | none | test "trigger popups: slash, dollar, at" | M |
| 4 | ⌘K palette: sessions by title or project, then the actions with their keys | F62, `07` | `ui/app/layouts/overlays/palette.zig` | none | test "command palette: sessions and actions" | M |
| 5a | Settings modal (revised user decision): nav with search, row kinds (switch, choice, number, text, ↺), Close, Esc, ⌘, | F100, `08` | new ui/app/settings_view.zig, `ui/app/pages/settings/schema.zig` | none | test modal insets, nav and rows; golden beside `08` | M |
| 5b | Settings pages from the schema: General, Context, Security, Models, Chat, Status bar, Keyboard | F101 F103 F104 F105 F107 | ui/app/settings_view.zig | G24 for prices (late) | test "settings pages list their keys" | M |
| 5c | Appearance: theme picker with preview, font sizes, spacing, reduce motion | F102 F120 | `ui/ymui/themes.zig`, `ui/gui/settings.zig` | none | test "appearance writes the display settings" | M |
| 6a | Typing: per-session drafts, history, field menu, big paste token, IME, undo | F47 F52 F53 (paste) | `ui/app/pages/chat/composer/composer.zig`, `ui/ymui/kit/text_field.zig` | none | test "composer: drafts, field menu, paste token" | M |
| 6b | Focus and selection: Tab order through the new panes, focus ring, timeline drag selection, double and triple click, ⌘C, Cite | F118 F119 | `ui/app/app.zig`, `ui/ymui/focus.zig` | none | test "timeline selection and copy" | M |

### Then, by dependency

| # | Slice | Reference | Zig | Needs first | Check | Size |
|---|---|---|---|---|---|---|
| 7 | Many open sessions: one subscription each, instant switch, ⌘⇧[ ⌘⇧], unread dots, unseen divider | F22 F21 | `ui/app/services/link.zig`, `ui/client/client.zig` | none | test "many sessions: a session in the background stays subscribed; its row follows its turns" (host fixture, `ui/app/tests/open_sessions_test.zig`) | M |
| 8 | Sidebar menus, end session, export, pin and hide | F18 F20 F24 F14 | `ui/app/layouts/sidebar/sidebar.zig` | G13 G14 G15 | test "session menu actions" | M |
| 9 | Center tabs model (user decision): Main permanent, `+` menu, worker preview tab on click, pin, ⌘W, Ctrl+Tab, drag reorder | F08 F09 F10, `24` | ui/app/layouts/shell/tabs.zig | none | test "tabs: preview, pin, close, order" | M |
| 10 | Split view (user decision): two splits with the same rules, drag a tab into the split, expand and restore | F11 F12 | ui/app/layouts/shell/tabs.zig, `ui/app/app.zig` | slice 9 | test "split: drag a tab across" | M |
| 11 | Worker view and actions: the worker's timeline in its tab, its status row, cancel, pause, resume, discard, change model; live worker tree | F79 F80 F81 F17 (live), `25` | `ui/app/services/link.zig`, `ui/app/layouts/sidebar/sidebar.zig` | G06 | test "worker tab subscribes and acts" | M |
| 12 | Diff of the session: sections from `file_change` items and `files/history`, stacked and split, tree, collapse, wrap, whitespace | F68 F69 F74 | ui/app/pages/diff/diff_view.zig | none | test "diff: session source, split and tree" | M |
| 13 | Diff of the tree: uncommitted and base sources, base chip read only | F68 | ui/app/pages/diff/diff_view.zig | G01 G02 | test "diff: uncommitted source" (host fixture) | M |
| 14 | Diff highlight, find, select and copy, sideways scroll | F70 F72 F73 F43 | ui/app/pages/diff/diff_view.zig | G03 | test "diff: spans, find, copy" | M |
| 15 | Diff selection to prompt: line pick, token, chips in a sent message, hover card | F71 F53 | ui/app/pages/diff/diff_view.zig, `ui/app/pages/chat/composer/composer.zig` | none | test "diff lines become a prompt token" | M |
| 16 | Turn card, tool groups, thinking row, extra rows, notices, agent exit | F40 F37 F33 F41 F42 F45 | `ui/app/pages/chat/timeline/timeline_view.zig` | none | test "timeline: turn card and groups" | M |
| 17 | Queue rows and steer; held mail Continue; trust button | F54 F55 F56 F28 | `ui/app/pages/chat/timeline/timeline_view.zig`, `ui/app/layouts/status/status.zig` | G08 G27 | test "queue rows edit and cancel" | M |
| 18 | ask_user card (questions, Other, refs chips), dialogs and approval restyle, worker bar | F63 to F66, `22` `23` | `ui/app/layouts/overlays/card.zig` | none | test "ask card: two questions and other" | M |
| 19 | Toasts: errors with Copy, undo, recent errors; spend and disk toasts | F98 F97 F99 | ui/app/layouts/shell/toasts.zig | G18 for the disk toast | test "toasts: stack, copy, undo" | S |
| 20 | Status row details: context popover with Compact, `…` menu with payload, usage popup, skills dropdown | F93 F94 F95 F96, `20` | `ui/app/layouts/status/status.zig` | G10 G16 | test "status popovers" | M |
| 21a | Attach images: paperclip, drop, paste, chips, queued images | F86 | `ui/app/pages/chat/composer/composer.zig`, `ui/gui/input.zig` | none | test "attach images go in turn/start" | M |
| 21b | Images in chat: inline and in a tab, zoom and pan | F87 | new ui/app/image_view.zig, `ui/gui/paint.zig` | G05 | test "image tab zooms" | M |
| 22 | Find in timeline | F89, `21` | `ui/app/pages/chat/timeline/timeline_view.zig` | none | test "find: hits and next" | M |
| 23 | Files view: tree and file tab with highlight | F90, `12` | new ui/app/pages/files/files_view.zig | G04 G05 G03 | test "files: tree and viewer" | M |
| 24 | Plan tab, /plan, plan popup | F84 F85, `13` `26` | new ui/app/pages/plan/plan_view.zig | G07 | test "plan view lists steps" | M |
| 25 | Oracle row and agent cards | F67 F82 | `ui/app/pages/chat/timeline/timeline_view.zig` | G09 | test "oracle row" | M |
| 26 | /btw side chat in a tab | F25 | ui/app/layouts/shell/tabs.zig | slice 9 | test "btw forks into a tab" | S |
| 27a | Providers page | F106 | ui/app/settings_view.zig | G17 | test "providers page adds a key" | M |
| 27b | Skills and Plugins pages, skills on or off | F109 F110 F96 | ui/app/settings_view.zig | G16 G20 | test "skills page" | M |
| 27c | Workers profiles, Code checks, Projects, Advanced, About | F108 F111 F113 F116 | ui/app/settings_view.zig | G21 G23 G24 G26 | test "settings: workers and checks pages" | M |
| 27d | Storage page and cleanup panel | F114 F83 | ui/app/settings_view.zig | G18 G19 | test "storage and cleanup" | M |
| 28a | Terminal model: a VT grid fed by pty output | F91 | new ui/app/terminal.zig | G11 | test "terminal grid from output" | M |
| 28b | Terminal tab: keys, resize, scrollback | F91, `15` | ui/app/terminal.zig | 28a | test "terminal tab writes keys" | M |
| 29 | Minimap rail | F44 | `ui/app/pages/chat/timeline/timeline_view.zig` | none | test "rail strips and jump" | M |
| 30 | Quit dialog, stale host strip, continuation, `-c` | F27 F06 F26 | `ui/app/app.zig`, `ui/gui/main.zig` | none | test "quit dialog with live workers" | S |
| 31 | Headless driver: a script of keys, clicks and waits against a host with the fake provider, with shots | F122 | `ui/gui/main.zig` | none | test "headless script runs and shoots" | L (2 parts) |
| 32 | Fonts: system families, CJK and symbol fallback | F121 | `ui/gui/font.zig` | none | test "font fallback draws CJK" | M |
| 33 | Mermaid diagrams | F32 | new ui/app/pages/chat/timeline/mermaid.zig | none | test "mermaid flowchart layout" | L (2 parts) |
| 34 | Plugin display rows | F46 | `ui/app/pages/chat/timeline/timeline_view.zig` | none (confirm the `x-ymir/custom` shape) | test "plugin rows draw" | M |
| 35 | Profiler modal | F124 | new ui/app/profiler.zig | G25 | test "profiler turns strip" | L (2 parts) |
| 36 | Mic: a local speech engine in a helper process, push to talk, Voice page | F88 F115 | new ui/gui/mic.zig | none | test "mic events fill the prompt" | L (2 parts) |
| 37 | Bench and frame checks: scroll bench, frame reasons, centring audit | F123 | `ui/gui/frame_stats.zig` | none | test "scroll bench counts frames" | M |

## 4. Server gaps

Every wire method or event that a feature above needs and the Zig server does not serve. "In the
table" means `server/src/wire/methods.zig` lists the method, but no process serves it (`.none`).
The git and jj views need none: they are excluded.

| Gap | Method or event | For | Size |
|---|---|---|---|
| G01 | `vcs/status` (in the table): kind, branch, base, changes, the branch list (read only) | F15 F68 | M |
| G02 | `vcs/diff` (in the table): the patch of a file or of all, against the work tree, HEAD or a base | F68 F69 | M |
| G03 | code spans (`x-ymir/highlight`) on `vcs/diff` and `fs/read` results (`fs/read`: `spans`) | F70 F90 | M |
| G04 | `fs/list` (in the table) | F90 | S |
| G05 | `fs/read` (in the table), with base64 for images | F87 F90 | S |
| G06 | Worker_Info: name or role, title, activity line, started time, lines added and removed | F17 F81 | S |
| G07 | `plan/read` (in the table) and a plan change event | F84 F85 | M |
| G08 | `inbox/list`, `inbox/release` (in the table) | F55 | S |
| G09 | `x-ymir/oracle` method (in the table; the event is served) | F67 | M |
| G10 | `x-ymir/usage` method (in the table): the plan's 5 h and weekly use and reset | F92 F95 F108 | M |
| G11 | `x-ymir/pty/open`, `x-ymir/pty/write`, `x-ymir/pty/resize` (in the table), `x-ymir/pty.output` | F91 | L |
| G12 | `session/items` (in the table): older items by page ✓ | F23 | M |
| G13 | `session/end` (in the table) | F20 | S |
| G14 | move a session to the trash (a new `x-ymir/session/trash`) | F18 F20 | S |
| G15 | continue a session in another project (`session/fork` with `root` or `project` of the target) | F18 | S |
| G16 | `skills/set` (in the table) and skill install, check, update, remove (new `x-ymir/skills/*`) | F96 F109 | M |
| G17 | providers: list, add a key, remove, sign in, status (new `x-ymir/providers/*`) | F106 | L |
| G18 | storage: disk free, sizes, worktrees, drop (new `x-ymir/storage/*`) | F99 F114 | M |
| G19 | a worker's cleanup choice: keep files, retry (new `x-ymir/subagents/cleanup`) | F83 | S |
| G20 | a plugin's sandbox switch (new `x-ymir/plugin/sandbox`) | F110 | S |
| G21 | code checks: read and write the checkers, formatters and language servers | F111 | S |
| G22 | symbol search for `@` (new `x-ymir/symbols/find`) ✓ | F59 | M |
| G23 | the workers profile: a setting key and the profile table | F108 | S |
| G24 | model prices refresh and the update check (new `x-ymir/prices/refresh`, `x-ymir/update/check`) | F105 F116 | S |
| G25 | profiler data: a run's turns and calls on a time line (new `x-ymir/profile`) | F124 | M |
| G26 | forget a project root (new `x-ymir/projects/forget`) | F113 | S |
| G27 | the session's trust state and what it did not load, in `session/read` | F56 | S |

Not gaps: the mic, the fonts, the themes and the client's own state (pins, hidden projects,
drafts, layout, tab order) stay in the client; the Zig GUI keeps them in its own state file.
