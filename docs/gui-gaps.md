# GUI feature inventory

**Snapshot:** Zig `58c93c15e` + Phase 2C; reference `a0301b53d`. This is a source audit, not a screenshot score or a claim that
the GUI ran every flow. Paths in the Reference column belong to the reference baseline or Zig design/source targets;
paths in the Evidence column belong to this repository. A design or `ui/` path marks a Zig-native feature that
extends the initial baseline.

**How to read a row:** `done` means the named behavior has an implementation in this revision. `partial` means a
subset, a fixture-only path or a visible control without its full effect. `missing` means no implementation of the
named action at that entry point (including historical rows intentionally removed from scope, noted in Evidence);
the cited Zig line is the nearest control, dispatcher or surface. Read a status with its feature name: having a
keyboard command does not implement the corresponding context-menu action. Size is the size of the change or existing
feature **after** its dependency is available: S is a local change, M spans a screen or a wire interaction, L needs a
new subsystem. A dependency is not a claim that the server lacks that method.

Counted scope: application screens and actions, then the shared mechanisms on which they depend. The target is the
Zig host. Git and jj views (including PRs), the Balanced chip and slash entries other than `/compact`, `/btw` and
`/plan` are not required parity targets, though implemented Zig-native worktree, quick-switcher, and renderer features
are inventoried below. Diff display and selection remain in scope. Where a decision changes navigation, judge the
chosen behavior (Main plus a launcher, preview/pinned subagents, splits, Settings window), not the old navigation.

## Inventory counts

| Area | Done | Partial | Missing | Total |
|---|---:|---:|---:|---:|
| Window, sidebar and sessions | 162 | 2 | 2 | 166 |
| Composer, menus and dialogs | 200 | 4 | 5 | 209 |
| Timeline, workers and split views | 281 | 4 | 5 | 290 |
| Status, notifications and diagnostics | 80 | 2 | 0 | 82 |
| Settings | 205 | 1 | 13 | 219 |
| Shared UI and renderer | 55 | 2 | 4 | 61 |
| **Total** | **983** | **15** | **29** | **1027** |

These are counts of individual behaviors, not a percentage of engineering effort. Sixteen of the 29 `missing` rows
are historical GUI shell-line and sandbox controls intentionally removed from scope.

## Findings to act on first

- **Recent parity milestones landed (Phase 2A–2C and `main`):** Session Profiler & Audit modal (`ui/app/pages/profiler/profiler_view.zig`),
  More → Payload and More → Profiler (`ui/app/layouts/status/status_more.zig`), sidebar `side_search` click-to-open, full tab context menu
  and right `panel_strip` overflow scroll (`ui/app/pages/diff/diff_view.zig`), per-message Copy link / Fork here / Option-all timestamps /
  full-date tooltips / inline Mermaid diagrams / task-list checkboxes / bottom fade and live queued-count tooltip
  (`ui/app/pages/chat/timeline/timeline_view.zig`, `ui/ymui/titan/content/markdown.zig`), `@` mention directory-prefix browsing, caret anchoring,
  pointer click, and session-ID completion (`ui/app/pages/chat/composer/mention.zig`), source viewer indent guides and matching-identifier
  highlights (`ui/app/pages/files/files_view.zig`), palette action rows (`ui/app/layouts/overlays/palette.zig`), F1/F2/F5 developer hotkeys (`ui/app/app.zig`),
  live `statvfs` disk polling (`ui/app/layouts/status/status.zig`), cross-platform font fallback (`ui/gui/system_font.zig`), and native
  accessibility bridges (`ui/gui/a11y_platform.zig`).
- **Intentional scope removals since `10cd629`:** GUI `!` / `!!` shell lines were removed in `bfe7b1fd0` (interactive
  commands now run in `TerminalTabs.zig`), user-facing OS sandbox labels/settings and plugin-sandbox switches were
  removed in `e5ff8d110`, and the server-side workspace trust store was removed in `80ced5ea4`. Their historical rows
  remain listed with explicit removal notes rather than being counted as regressions.
- **Oracle tab and client-side lifecycle remain open:** Oracle status renders in the sidebar child row, while dedicated
  Oracle center-tab slots (select/close) and client-side Oracle spawn/retry/retire loops remain unimplemented.
- **Composer, palette, and timeline edge cases still open:** `@` mention session-transcript attachment, command-palette
  filesystem path Tab completion, deep-link jump to a specific entry ID, dedicated branch-summary and activated-pack
  timeline cards, incremental streaming active-message layout, and inline status-notice `×` dismiss remain open.
- **Host notifications and diagnostic instrumentation still open:** native OS notification banner dispatch in system
  mode, automatic background release-check toasts, once-per-edit malformed external settings banner, post-layout hover
  re-evaluation, full Unicode break tables, interactive headless serve, ink-centering audit, and timeline diagnostic
  ring remain open.
## Window, sidebar and sessions

### Window, title bar and header

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Three cards and narrow layout | `src/gui/app_layout.odin:87` | done | `ui/app/layouts/shell/frame_layout.zig:263` Fits panel visibility to viewport; cards share frame metrics, borders, and dock tree placement (`ui/app/layouts/shell/frame_layout.zig:326`). | M | layout metrics |
| Drag left divider | `src/gui/app_layout.odin:307` | done | `ui/app/layouts/shell/frame_layout.zig:141` `Panels.splitters` drags the left divider via `ymui.drag.source` and clamps/persists sidebar width. | S | splitter state |
| Drag right divider | `src/gui/app_layout.odin:319` | done | `ui/app/layouts/shell/frame_layout.zig:141` `Panels.splitters` drags the right divider (`dock_splitters` at `ui/app/layouts/shell/frame_layout.zig:419` resizes nested dock splits). | S | splitter state |
| Draw under native title bar | `src/gui/app_titlebar.odin:23` | done | `ui/gui/titlebar.zig:86` `titlebar.unify` configures macOS `FULL_SIZE_CONTENT_VIEW` and hidden titlebar (`ui/gui/window.zig:330`). | S | native window setup |
| Inset for native buttons | `src/gui/app_titlebar.odin:33` | done | `ui/gui/titlebar.zig:108` `titlebar.lights_end` measures traffic-light bounds and insets the title strip (`ui/gui/window.zig:362`). | S | native title bar |
| Drag window by unoccupied strip | `src/gui/app_titlebar.odin:51` | done | `ui/gui/window.zig:332` `SDL_SetWindowHitTest` delegates to `drag_hit` using `title_strip.Drag` empty-strip IDs (`ui/app/layouts/shell/title_strip.zig:45`). | S | SDL hit test |
| Redraw during native live resize | `src/gui/app_live_resize.odin:25` | done | `ui/gui/window.zig:2495` Registers `SDL_AddEventWatch` live-resize callback so frames redraw during native tracking. | M | window event watch |
| Display sync | `src/gui/app_display.odin:9` | done | `ui/gui/window.zig:428` `set_vsync` applies the persisted Vertical sync setting from Settings > Advanced (`ui/app/pages/settings/SettingsPages.zig:806`). | S | display settings |
| Toggle left pane | `src/gui/app_layout.odin:255` | done | `ui/app/layouts/shell/title_strip.zig:58` Left toggle button returns `.toggle` action for left panel. | S | panel state |
| Toggle right pane | `src/gui/app_layout.odin:255` | done | `ui/app/layouts/shell/title_strip.zig:58` Right toggle button returns `.toggle` action for right panel. | S | panel state |
| Project and session breadcrumb | `src/gui/app_header.odin:693` | done | `ui/app/layouts/shell/title_strip.zig:106` Draws clickable project and session crumbs that open `crumb_menu.Menu` (`ui/app/layouts/shell/crumb_menu.zig:214`). | S | breadcrumb selection |
| Empty session title | `src/gui/app_header.odin:643` | done | `ui/app/app.zig:1792` Resolves local rename, sidebar title, first-message crumb fallback, then `New session`. | S | session title |
| Worker or Main breadcrumb | `src/gui/app_header.odin:701` | done | `ui/app/layouts/shell/title_strip.zig:141` Shows active subagent/Main crumb and opens `crumb_menu.draw_subagents` (`ui/app/layouts/shell/crumb_menu.zig:239`). | S | worker selection |
| Project menu: switch active/recent session | `src/gui/app_header.odin:483` | done | `ui/app/layouts/shell/crumb_menu.zig:214` Lists active and recent project sessions with pointer and keyboard selection. | M | project/sessions and live registry |
| Project menu: new session, including empty list | `src/gui/app_header.odin:489` | done | `ui/app/layouts/shell/crumb_menu.zig:134` Always includes `.new_session` row in the project breadcrumb menu. | S | session/create |
| Session or worker menu: return to Main | `src/gui/app_header.odin:568` | done | `ui/app/layouts/shell/crumb_menu.zig:239` Lists Main as the first selectable owner row. | S | worker menu |
| Session or worker menu: open worker | `src/gui/app_header.odin:592` | done | `ui/app/layouts/shell/crumb_menu.zig:239` Lists session subagents with status marks and selects them on pick. | S | worker roster |
| Session or worker menu: open fork parent | `src/gui/app_header.odin:576` | done | `ui/app/layouts/shell/crumb_menu.zig:337` Shows fork parent row (`crumb_parent`) and switches to parent session. | S | fork lineage |
| Session or worker menu: no workers | `src/gui/app_header.odin:580` | done | `ui/app/layouts/shell/crumb_menu.zig:330` Renders non-selectable `No subagents` empty-state notice. | S | worker menu |
| Toggle session ⋯ menu | `src/gui/app_header.odin:716` | done | `ui/app/layouts/shell/title_strip.zig:164` Opens the shared session action menu card (`ui/app/layouts/sidebar/sidebar.zig:5209`). | S | session menu |
| Stale-host warning | `src/gui/app_host_restart.odin:33` | done | `ui/app/layouts/shell/HostStatus.zig:42` Draws a persistent actionable stale-host strip when the host runs an older build. | S | host build identity |
| Restart stale host and reopen | `src/gui/app_host_restart.odin:114` | done | `ui/app/layouts/shell/HostStatus.zig:108` Two-click confirmed `host_restart` button emits `.restart` to restart the stale host. | M | host lifecycle |

### Window and tab shortcuts

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Ctrl+Tab: next tab | `src/gui/app_input.odin:242` | done | `ui/app/app.zig:8210` Control+Tab steps forward through center tabs via `center_tab_step(.next)`. | S | tab order |
| Ctrl+Shift+Tab: previous tab | `src/gui/app_input.odin:242` | done | `ui/app/app.zig:8210` Control+Shift+Tab steps backward via `center_tab_step(.previous)`. | S | tab order |
| Shift+Esc: maximize/restore split | `src/gui/app_input.odin:248` | done | `ui/app/layouts/shell/frame_layout.zig:234` Toggles maximized split layout when the right pane is visible. | S | panel state |
| Cmd+O: project palette | `src/gui/app_input.odin:266` | partial | `ui/app/app.zig:8088` `Cmd+O` opens the native folder picker directly (`folder_picker_requested`); `Cmd+P` Quick Switcher (`ui/app/layouts/overlays/quick_switcher.zig:204`) provides keyboard project switching. | S | project palette |
| Cmd+B: sidebar | `src/gui/app_input.odin:268` | done | `ui/app/app.zig:8398` `command_of` toggles the left sidebar on `Cmd+B` without repeat. | S | global key routing |
| Cmd+D: right pane | `src/gui/app_input.odin:270` | done | `ui/app/app.zig:8399` `command_of` toggles the right pane on `Cmd+D` without repeat. | S | global key routing |
| Cmd+F: find in focused surface | `src/gui/app_input.odin:272` | done | `ui/app/pages/chat/timeline/timeline_find.zig:201` Routes `Cmd+F` to timeline, diff (`ui/app/pages/diff/diff_find.zig:46`), document (`ui/app/pages/files/files_view.zig:600`), and terminal (`ui/app/pages/terminal/TerminalTabs.zig:386`) search. | S | find routing |
| Cmd+backslash: cycle chat width | `src/gui/app_input.odin:273` | done | `ui/app/app.zig:8155` `Cmd+\` cycles `chat_width` via `state_file.next_width`. | S | chat width setting |
| Cmd+Shift+[: previous session | `src/gui/app_input.odin:277` | done | `ui/app/layouts/shell/session_jump.zig:46` Maps `Cmd+Shift+[` to previous visible session (`ui/app/app.zig:8248`). | S | session order |
| Cmd+Shift+]: next session | `src/gui/app_input.odin:281` | done | `ui/app/layouts/shell/session_jump.zig:46` Maps `Cmd+Shift+]` to next visible session (`ui/app/app.zig:8248`). | S | session order |
| Cmd+comma: settings | `src/gui/app_input.odin:283` | done | `ui/app/app.zig:8095` `SettingsWindow.shortcut` (`ui/app/pages/settings/settings_window.zig:317`) toggles Settings on `Cmd+,`. | S | settings navigation |
| Cmd+R: reload | `src/gui/app_input.odin:286` | done | `ui/app/app.zig:8147` `Cmd+R` invokes `app.rebuild.reload` (`ui/app/services/Rebuild.zig:98`). | S | reload integration |
| Cmd+Shift+R: rebuild and reload | `src/gui/app_input.odin:286` | done | `ui/app/app.zig:8140` `Cmd+Shift+R` starts `app.rebuild.start` (`ui/app/services/Rebuild.zig:82`). | S | relaunch integration |
| Cmd+Shift+N: new session | `src/gui/app_input.odin:289` | done | `ui/app/app.zig:8183` `Cmd+Shift+N` creates a new session and focuses the composer. | S | session/create |
| Cmd+N: new /btw | `src/gui/app_input.odin:290` | done | `ui/app/app.zig:8190` `Cmd+N` opens a `/btw` side chat for the current session. | S | side sessions |
| Cmd+Shift+T: reopen /btw | `src/gui/app_input.odin:291` | done | `ui/app/app.zig:8197` `Cmd+Shift+T` reopens the last closed `/btw` side chat. | S | side sessions |
| Cmd+Shift+E: Files | `src/gui/app_input.odin:292` | done | `ui/app/app.zig:8122` `Cmd+Shift+E` opens the Files surface in the right pane. | S | Files surface |
| Ctrl+grave: Terminal | `src/gui/app_input.odin:293` | done | `ui/app/app.zig:7603` `terminal_shortcut` toggles or opens a Terminal tab on `Ctrl+\``. | S | terminal surface |
| Cmd+W: context-sensitive close | `src/gui/app_input.odin:294` | done | `ui/app/app.zig:8111` `close_key` (`ui/app/app.zig:2339`) closes the active overlay, modal, tab, or surface. | S | tab focus |
| Cmd+1–9: sidebar session jump | `src/gui/app_input.odin:295` | done | `ui/app/layouts/shell/session_jump.zig:46` Maps `Cmd+1`–`9` to numbered sidebar sessions (`ui/app/app.zig:8248`). | S | visible row order |
| F2: toggle painter cache | `src/gui/app_input.odin:297` | done | `ui/app/app.zig:8922` `F2` toggles `app.debug_stats.cache_enabled`, calls `ctx.set_cache_bypass(!app.debug_stats.cache_enabled)`, and surfaces `[cache off]` in `frame_layout.draw_debug`. | S | renderer control |
| F5: hot-reload restart | `src/gui/app_input.odin:298` | done | `ui/app/app.zig:8929` `F5` triggers `app.rebuild.reload` with busy guard outside terminal focus, matching `Cmd+R`. | S | relaunch integration |
| Guard reload while work is in progress | `src/gui/app_rebuild.odin:71` | done | `ui/app/services/Rebuild.zig:98` Checks `app.reload_busy()` and defers reload with `TEXT_BUSY` while turns or subagents run. | S | relaunch and activity state |
| Report build progress or failure | `src/gui/app_rebuild.odin:125` | done | `ui/app/services/Rebuild.zig:132` Reports building, failed first error, and clickable `<state>/build.log` notice (`ui/app/services/Rebuild.zig:178`). | M | development build job |

### Sidebar — toolbar, groups and rows

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Search button | `src/gui/app_sidebar.odin:1086` | done | `ui/app/layouts/sidebar/sidebar.zig:3033` `side_search` opens `app.open_quick_switcher(ctx)` on `hit.fired()`. | S | palette routing |
| Active-only eye | `src/gui/app_sidebar.odin:1103` | done | `ui/app/layouts/sidebar/sidebar.zig:3030` Toggles active-only filter and persists `side_active_only` / `side_filter`; right-click opens sort and status filter chips (`ui/app/layouts/sidebar/sidebar.zig:2863`). | S | client preferences |
| Open project folder | `src/gui/app_sidebar.odin:1107` | done | `ui/app/layouts/sidebar/sidebar.zig:3049` `side_open_folder` sets `app.folder_picker_requested = true` to open the native folder dialog. | M | folder picker and project switch |
| Create current-project session | `src/gui/app_sidebar.odin:1109` | done | `ui/app/layouts/sidebar/sidebar.zig:3058` Opens Home Hub draft composer in pixel GUI or emits `.create` in cell mode. | S | session/create |
| Settings gear | `src/gui/app_sidebar.odin:1126` | done | `ui/app/layouts/sidebar/sidebar.zig:3099` Footer gear button opens the Settings window (`ui/app/app.zig:7014`). | S | settings navigation |
| Pinned section | `src/gui/app_sidebar.odin:1222` | done | `ui/app/layouts/sidebar/sidebar.zig:1668` Live pin/unpin state persisted across launches with Pinned section at top of sidebar. | S | saved pins |
| Project groups and branch | `src/gui/app_sidebar.odin:989` | done | `ui/app/layouts/sidebar/sidebar.zig:3465` Multi-project live groups with Git branch, `ProjectPathIndex` O(1) path lookup (`ui/app/layouts/sidebar/sidebar.zig:34`), and Alt-hold branch/worktree peek (`ui/app/layouts/sidebar/sidebar.zig:3859`). | M | project catalog and branch metadata |
| Fold project | `src/gui/app_sidebar.odin:1006` | done | `ui/app/layouts/sidebar/sidebar.zig:3465` Toggles project group fold and keeps the current session visible. | S | local layout |
| Folded group status/count | `src/gui/app_sidebar.odin:1000` | done | `ui/app/layouts/sidebar/sidebar.zig:3465` Draws urgency mark for hidden activity and session count. | S | session summaries |
| Drag project before another or to end | `src/gui/app_sidebar.odin:704` | done | `ui/app/layouts/sidebar/sidebar.zig:2060` `side_drag` reorders project groups with `DRAG_PX` threshold, insertion indicator, and persisted order. | M | project ordering |
| No Project group | `src/gui/app_sidebar.odin:1015` | done | `ui/app/layouts/sidebar/sidebar.zig:3554` `draw_loose` renders a foldable No Project group for non-Git/loose folders. | S | ungrouped sessions |
| Show more | `src/gui/app_sidebar.odin:1041` | done | `ui/app/layouts/sidebar/sidebar.zig:5403` `draw_more` reveals additional session rows and clickable `+N more` subagent pagination without the old 64-subagent cap. | S | session pagination |
| Show less | `src/gui/app_sidebar.odin:1046` | done | `ui/app/layouts/sidebar/sidebar.zig:5403` Resets expanded project group back to `PROJECT_ROWS`. | S | local layout |
| Select session | `src/gui/app_sidebar.odin:730` | done | `ui/app/layouts/sidebar/sidebar.zig:3666` Selects and opens session via warm cache or async subscribe and focuses composer. | S | session/subscribe |
| Open-row highlight | `src/gui/app_sidebar.odin:724` | done | `ui/app/layouts/sidebar/sidebar.zig:3666` Highlights the active session and transfers active highlight to the viewed subagent child row. | S | worker tree |
| Status glyph and reason | `src/gui/app_sidebar.odin:746` | done | `ui/app/layouts/sidebar/sidebar.zig:293` Draws status glyph, optional reason line (`REASON_H`), and live `Waiting on you` section (`ui/app/layouts/sidebar/sidebar.zig:2347`). | S | session status |
| Clipped session title | `src/gui/app_sidebar.odin:762` | done | `ui/app/layouts/sidebar/sidebar.zig:3666` Fits title at a codepoint boundary with ellipsis. | S | text metrics |
| Session age | `src/gui/app_sidebar.odin:789` | done | `ui/app/layouts/sidebar/sidebar.zig:3666` Formats live relative age from host timestamps. | S | live clock |
| Unread indication | `src/gui/app_sidebar.odin:762` | done | `ui/app/layouts/sidebar/sidebar.zig:284` Maintains live unread dots across background events and clears on view. | S | per-session read state |
| Held-command number hint | `src/gui/app_sidebar.odin:783` | done | `ui/app/layouts/sidebar/sidebar.zig:3833` Shows `1`–`9` jump numbers in the age slot while `Cmd` is held (`app.side.cmd_held`). | S | modifier state |
| Session hover details | `src/gui/app_sidebar.odin:757` | done | `ui/app/layouts/sidebar/sidebar.zig:3666` Shows deferred tooltip/hover details for clipped titles and non-idle status. | S | row tooltip |
| Worker count/fold | `src/gui/app_sidebar.odin:768` | done | `ui/app/layouts/sidebar/sidebar.zig:3666` Session rows show subagent count, fold chevron, and clickable `+N more` expansion. | S | worker tree |
| Nested worker rows | `src/gui/app_sidebar.odin:855` | done | `ui/app/layouts/sidebar/sidebar.zig:4397` `draw_child` renders nested subagent rows up to depth 3 with aligned tree connectors (`draw_tree_lines` at `ui/app/layouts/sidebar/sidebar.zig:4287`). | M | worker hierarchy |
| Worker state and line counts | `src/gui/app_sidebar.odin:876` | done | `ui/app/layouts/sidebar/sidebar.zig:4397` Shows colored subagent state/detail line and `SubagentDiff` additions/deletions across live transitions. | S | worker metadata |
| Select worker from tree | `src/gui/app_sidebar.odin:842` | done | `ui/app/layouts/sidebar/sidebar.zig:4397` Clicking a subagent child opens its view directly, including under another owner session. | M | worker tree and owner switch |
| Worker hover card | `src/gui/app_sidebar.odin:1248` | done | `ui/app/layouts/sidebar/sidebar.zig:2672` `draw_subagent_card` shows deferred hover card with objective, status, associations, and metrics. | S | worker tree |
| Side-chat child row | `src/gui/app_sidebar.odin:920` | done | `ui/app/layouts/sidebar/sidebar.zig:4755` `draw_btw` renders selectable `/btw` child rows under their owner session. | M | side-session model |
| Oracle child row | `src/gui/app_sidebar.odin:919` | done | `ui/app/layouts/sidebar/sidebar.zig:4822` Renders Oracle child row with waiting indicator, hover card (`draw_oracle_card` at `ui/app/layouts/sidebar/sidebar.zig:2737`), and target menu. | M | side-session model |
| Navigate visible sessions with the keyboard | `src/gui/app_sidebar.odin:730` | done | `ui/app/app.zig:8349` Up and Down select visible sessions; Enter opens and focuses composer. | S | visible session order |
| Sidebar sort, status filter chips and Alt branch peek | `ui/app/layouts/sidebar/sidebar.zig:2863` | done | `ui/app/layouts/sidebar/sidebar.zig:2863` 1-click Sort (`updated`/`attention`/`manual`) and Status (`All`/`Run`/`Wait`/`Unread`) filter chips, O(1) `ProjectPathIndex` (`ui/app/layouts/sidebar/sidebar.zig:34`), and Alt-hold inline branch/worktree badges (`ui/app/layouts/sidebar/sidebar.zig:3859`). | M | sidebar state |
| Git worktree lifecycle management | `ui/app/pages/source_control/git_panel.zig:41` | done | `ui/app/pages/source_control/git_panel.zig:41` Creates, switches, lists, and removes Git worktrees via host RPCs (`ui/app/services/link.zig:397`) from Git panel and Home Hub (`ui/app/pages/start/start_view.zig:147`). | M | host worktree RPCs |

### Sidebar context menus

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Session: copy ID | `src/gui/app_ctxmenu.odin:257` | done | `ui/app/layouts/overlays/ctx_menu.zig:340` Copies exact session ID to clipboard (`session_copy_id`). | S | clipboard |
| Session: pin/unpin (also hover button) | `src/gui/app_ctxmenu.odin:258` | done | `ui/app/layouts/overlays/ctx_menu.zig:342` Menu and hover pin button toggle persisted session pin. | S | saved pins |
| Session: clone current | `src/gui/app_ctxmenu.odin:259` | done | `ui/app/layouts/overlays/ctx_menu.zig:303` Forks the session into a new copy when clone is allowed. | M | session/fork |
| Session: continue in another project | `src/gui/app_ctxmenu.odin:260` | done | `ui/app/layouts/overlays/ctx_menu.zig:339` Opens destination chooser and forks session into chosen project. | M | project picker and fork |
| Session: rename inline | `src/gui/app_ctxmenu.odin:263` | done | `ui/app/layouts/sidebar/sidebar.zig:1176` `rename_start` opens inline edit field with Enter commit and Escape/outside cancel. | S | session/update |
| Session: mark noncurrent unread | `src/gui/app_ctxmenu.odin:264` | done | `ui/app/layouts/overlays/ctx_menu.zig:315` Marks a non-current session unread (`session_mark_unread`). | S | read markers |
| Session: reveal file | `src/gui/app_ctxmenu.odin:265` | done | `ui/app/layouts/overlays/ctx_menu.zig:341` Reveals session file in Finder (`ui/gui/file_reveal.zig`). | S | platform reveal |
| Session: export Markdown | `src/gui/app_ctxmenu.odin:267` | done | `ui/app/layouts/overlays/ctx_menu.zig:77` Exports session transcript as Markdown (`export_session`). | M | session snapshot and file output |
| Session: rebuild and reload | `src/gui/app_ctxmenu.odin:269` | done | `ui/app/layouts/overlays/ctx_menu.zig:79` Triggers `rebuild_reload` action from session menu. | M | build/relaunch integration |
| Session: dismiss listed workers | `src/gui/app_ctxmenu.odin:271` | done | `ui/app/layouts/overlays/ctx_menu.zig:319` Dismisses listed subagents from sidebar and closes their tabs (`session_dismiss_subagents`). | S | worker roster |
| Session: hide noncurrent | `src/gui/app_ctxmenu.odin:272` | done | `ui/app/layouts/overlays/ctx_menu.zig:346` Hides a non-current session with undo toast (`session_hide`). | S | saved visibility |
| Session: move to trash | `src/gui/app_ctxmenu.odin:273` | done | `ui/app/layouts/overlays/ctx_menu.zig:352` Moves session file to Trash with busy confirmation (`ui/app/layouts/overlays/EndSession.zig:128`) and undo toast. | M | trash and busy state |
| Session: end | `src/gui/app_ctxmenu.odin:274` | done | `ui/app/layouts/overlays/ctx_menu.zig:331` Ends session agent with `EndSession` busy confirmation (`ui/app/layouts/overlays/EndSession.zig:128`). | M | session end |
| Project: open pending worktree cleanup | `src/gui/app_ctxmenu.odin:277` | done | `ui/app/layouts/overlays/ctx_menu.zig:396` Opens `CleanupDialog` for the project's awaiting-cleanup subagents. | M | cleanup queue |
| Project: copy path | `src/gui/app_ctxmenu.odin:279` | done | `ui/app/layouts/overlays/ctx_menu.zig:371` Copies project folder path to clipboard (`project_copy_path`). | S | project root and clipboard |
| Project: pin/unpin (also hover button) | `src/gui/app_ctxmenu.odin:280` | done | `ui/app/layouts/overlays/ctx_menu.zig:372` Menu and hover button toggle persisted project pin (`project_pin`). | S | saved ordering |
| Project: hide noncurrent | `src/gui/app_ctxmenu.odin:281` | done | `ui/app/layouts/overlays/ctx_menu.zig:376` Hides a non-current project with undo toast (`project_hide`). | S | saved visibility |
| Worker/oracle: copy target ID | `src/gui/app_ctxmenu.odin:151` | done | `ui/app/layouts/overlays/ctx_menu.zig:458` Copies exact subagent or Oracle target ID (`ui/app/layouts/sidebar/sidebar_actions.zig:233`). | S | target identity and clipboard |
| Worker/oracle: cite in owner draft | `src/gui/app_ctxmenu.odin:152` | done | `ui/app/layouts/overlays/ctx_menu.zig:462` Inserts visible reference into owner draft with disabled reason tooltips (`ui/app/layouts/sidebar/sidebar_actions.zig:221`). | S | owner draft |
| Worker/oracle: ask | `src/gui/app_ctxmenu.odin:153` | done | `ui/app/layouts/overlays/ctx_menu.zig:468` Prepares an editable request in Main for the target (`ui/app/layouts/sidebar/sidebar_actions.zig:221`). | M | owner session |
| Worker: change model | `src/gui/app_ctxmenu.odin:154` | done | `ui/app/layouts/overlays/ctx_menu.zig:474` Opens subagent-scoped model picker (`target_model`). | S | worker model action |
| Worker: resume paused worker | `src/gui/app_ctxmenu.odin:155` | done | `ui/app/layouts/overlays/ctx_menu.zig:477` Shows conditional `Resume` row for paused subagents (`target_resume`). | S | worker resume |
| Session: close open session | `src/gui/app_ctxmenu.odin:270` | done | `ui/app/layouts/overlays/ctx_menu.zig:327` Closes open session agent with undo toast (`session_close`). | S | open-session registry |
| Session: stop running turn | `src/gui/app_ctxmenu.odin:275` | done | `ui/app/layouts/overlays/ctx_menu.zig:323` Interrupts a running turn directly from the session row (`session_stop_turn`). | S | turn/interrupt |
| Project: reveal hidden sessions | `src/gui/app_ctxmenu.odin:276` | done | `ui/app/layouts/overlays/ctx_menu.zig:386` Shows conditional `show_hidden_sessions` row to unhide hidden sessions. | S | saved visibility |
| Project: new session here (also hover button) | `src/gui/app_ctxmenu.odin:278` | done | `ui/app/layouts/overlays/ctx_menu.zig:365` Header menu and hover button start a new session in that project (`project_new_session`). | S | project-targeted create |

### Session switch, startup and empty states

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Keep background sessions live in UI | `src/gui/app_sessions.odin:590` | done | `ui/app/services/link.zig:232` Maintains background session/subagent state and feeds live events into `warm_sessions.Pool` (`ui/app/state/warm_sessions.zig:234`). | M | multi-session subscriptions |
| Instant switch to already-open session | `src/gui/app_sessions.odin:251` | done | `ui/app/state/warm_sessions.zig:107` 12-session / 32 MiB warm LRU cache (`ui/app/services/link.zig:1026`) swaps cached timelines immediately with silent delta sync. | M | session view cache |
| Unseen activity divider on return | `src/gui/app_unseen.odin:88` | done | `ui/app/pages/chat/timeline/timeline_layout.zig:659` Draws `unseen_divider` (`New since ...`) above items received while away (`ui/app/pages/chat/timeline/timeline_layout.zig:1188`). | M | per-session event sequence |
| Large history initial open | `src/gui/app_hist.odin:195` | done | `ui/app/services/link.zig:38` Decodes session snapshots off the UI thread via `SnapshotJob` (`ui/app/services/SnapshotJob.zig`) and holds previous view briefly during cold switches (`ui/app/state/warm_sessions.zig:304`). | M | bounded initial snapshot |
| First run: configure provider | `src/gui/app_layout.odin:1007` | done | `ui/app/pages/start/start_view.zig:387` Empty/first-run Home Hub provides `setup_provider` action opening Settings > Providers. | S | provider settings |
| Empty session: continue last | `src/gui/app_layout.odin:1026` | done | `ui/app/pages/start/start_view.zig:29` Home Hub lists recent sessions grouped by day (`DayGroup` at `ui/app/pages/start/start_view.zig:70`) for 1-click resume. | S | project/sessions |
| Empty session: choose recent | `src/gui/app_layout.odin:1039` | done | `ui/app/pages/start/start_view.zig:399` Two-column Home Hub (`TWO_COL_MIN_WIDTH = 860`) combines project/worktree draft composer with searchable recent sessions. | S | project/sessions |
| Start with -c | `src/gui/main.odin:215` | done | `ui/gui/main.zig:224` Parses `-c` / `--continue` (`ui/gui/startup.zig:14`) to reopen the current project's latest session. | S | last-session selection |
| Reconnect after a lost link | `docs/design/zig-port/14-tui.md:407` | done | `ui/app/services/link.zig:1273` Retries host connection on async slots, resumes subscriptions, and falls back to read-only WAL observation when locked (`ui/gui/HostConnection.zig`). | M | wire reconnect and replay |
| Async link RPC pool (`async_slots`) | `ui/app/services/link.zig:1273` | done | `ui/app/services/link.zig:1273` Moves interactive host RPCs (`vcs/diff`, Git ops, session open/create, subagent queries) onto non-blocking `Client.async_slots` with warm session cache (`ui/app/state/warm_sessions.zig:107`). | L | async client transport |
| Read-only SQLite WAL observation and direct stdio fallback | `ui/gui/HostConnection.zig:1` | done | `ui/gui/HostConnection.zig:1` Lists sessions from read-only SQLite WAL, passively observes locked sessions with Fork takeover, and supports direct stdio runner spawns (`ui/client/ephemeral.zig`). | L | local store |

### Session lifecycle, recovery and quit

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Confirm end or busy trash | `src/gui/app_end_session.odin:224` | done | `ui/app/layouts/overlays/EndSession.zig:128` Modal confirmation explains why a busy session cannot end/trash silently and handles lock-wait retries. | M | session ownership and lifecycle |
| Cancel end or trash (default Enter) | `src/gui/app_end_session.odin:223` | done | `ui/app/layouts/overlays/EndSession.zig:146` Defaults to safe cancel in `EndSession.draw`. | S | end confirmation |
| Pending continuation status | `src/gui/app_continue.odin:35` | done | `ui/app/pages/chat/Continuation.zig:111` Displays pending scheduled continuation notice with label and prompt. | S | continuation state |
| Edit continuation message | `src/gui/app_continue.odin:38` | done | `ui/app/pages/chat/Continuation.zig:18` Exposes `.edit_message` continuation operation. | S | continuation command |
| Edit continuation time | `src/gui/app_continue.odin:38` | done | `ui/app/pages/chat/Continuation.zig:18` Exposes `.edit_time` continuation operation. | S | continuation command |
| Cancel continuation | `src/gui/app_continue.odin:38` | done | `ui/app/pages/chat/Continuation.zig:18` Exposes `.cancel` continuation operation. | S | continuation command |
| Recover queued prompts | `src/gui/app_queue_keep.odin:118` | done | `ui/app/pages/chat/composer/queue_link.zig:299` `recover_parked` and `queue.zig` rehydrate editable queued rows and attached images across sessions/disconnects. | M | queue snapshot and attachments |
| Recover per-session composer draft | `src/gui/app_queue_keep.odin:93` | done | `ui/gui/persistence.zig:104` Persists per-session drafts in SQLite state store (`ui/app/state/drafts.zig:71`) and restores them on relaunch. | M | draft storage |
| Recover composer images | `src/gui/app_queue_keep.odin:122` | done | `ui/gui/draft_images.zig:15` Persists and reloads stashed composer image attachments per draft key (`ui/gui/draft_images.zig:74`). | M | attachment persistence |
| Save local UI changes and retry failed saves | `src/gui/app_state.odin:142` | done | `ui/gui/persistence.zig:148` Persists client UI state, drafts, pins, and layouts with `save_on_exit` flush (`ui/gui/persistence.zig:187`). | M | client state store |

### Quit dialog

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Prompt when quitting with live workers | `src/gui/app_quit.odin:94` | done | `ui/app/layouts/overlays/QuitDialog.zig:249` Census counts live subagents and estimates cache-write cost (`quit_cost`) before quitting. | M | live worker roster |
| Stop and save | `src/gui/app_quit.odin:274` | done | `ui/app/layouts/overlays/QuitDialog.zig:299` `begin_stop` pauses live subagents with bounded timeout (`QUIT_STOP_MAX_MS`) before closing. | M | worker pause and save |
| Keep running | `src/gui/app_quit.odin:275` | done | `ui/app/layouts/overlays/QuitDialog.zig:331` Explicit Keep running button exits GUI while leaving host subagents running. | S | quit dialog |
| Cancel quit | `src/gui/app_quit.odin:276` | done | `ui/app/layouts/overlays/QuitDialog.zig:331` Cancel button / Escape retracts the window-close request. | S | quit dialog |
| Remember quit choice | `src/gui/app_quit.odin:260` | done | `ui/app/layouts/overlays/QuitDialog.zig:331` Remember checkbox persists stop/keep quit preference in client settings. | S | client preferences |

### Center strip and worker previews

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Permanent Main, including empty roster | `src/gui/app_tabs.odin:346` | done | `ui/app/pages/diff/diff_view.zig:1060` Always draws Main in `main_strip`; selecting it returns from subagent or `/btw` view. | S | local tabs |
| Open center + menu | `src/gui/app_surfaces.odin:230` | done | `ui/app/pages/diff/diff_view.zig:1060` Places center launcher after Main in `main_strip`. | S | launcher |
| Worker preview | `src/gui/app_workers.odin:465` | done | `ui/app/pages/chat/subagents/subagent_tabs.zig:2250` Reuses the unpinned preview slot or focuses an already open subagent tab. | S | worker roster |
| Pin/unpin preview | `src/gui/app_tab_order.odin:244` | done | `ui/app/pages/diff/diff_view.zig:1045` Context menu toggles `Pin tab` / `Unpin tab` on subagent tabs. | S | worker tab state |
| Select open worker | `src/gui/app_tabs.odin:390` | done | `ui/app/pages/diff/diff_view.zig:1060` Clicking a subagent tab switches active view without duplicating slots. | S | tab state |
| Close worker × | `src/gui/app_tabs.odin:386` | done | `ui/app/pages/chat/subagents/subagent_tabs.zig:2312` Closes subagent tab slot and returns to Main when closing the active tab. | S | tab state |
| Worker tab label and hover | `src/gui/app_tabs.odin:375` | done | `ui/app/pages/diff/diff_view.zig:1632` Uses derived display title/objective, role icon, and status color in tabs and hover details. | S | worker metadata |
| Restore tabs on roster refresh | `src/gui/app_tab_order.odin:100` | done | `ui/app/state/session_views.zig:52` Keeps per-session subagent tabs, pins, and `tabs.zig` order across refreshes and switches. | M | session tab store |
| Select Oracle tab | `src/gui/app_tabs.odin:355` | missing | `ui/app/pages/diff/diff_view.zig:1060` Center strip lists Main, `/btw`, and subagents; Oracle lives in the sidebar child row (`ui/app/layouts/sidebar/sidebar.zig:4822`), not a center tab. | S | oracle session |
| Close Oracle tab | `src/gui/app_tabs.odin:353` | missing | `ui/app/pages/diff/diff_view.zig:1060` No Oracle tab slot to close. | S | oracle session |
| Select /btw tab | `src/gui/app_tabs.odin:363` | done | `ui/app/pages/diff/diff_view.zig:1072` `main_strip` renders and selects the `/btw` tab for the active session. | S | side session |
| Close /btw tab | `src/gui/app_tabs.odin:361` | done | `ui/app/pages/diff/diff_view.zig:1077` Closes `/btw` tab and records it for `Cmd+Shift+T` reopen (`ui/app/pages/chat/Btw.zig:28`). | S | side session |

### Both tab strips: overflow and ordering

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Scroll overflowing tabs with wheel | `src/gui/app_tabs.odin:179` | done | `ui/app/pages/diff/diff_view.zig:1541` `StripScroll` (`ui/app/layouts/shell/tabs.zig:164`) scrolls both center `main_strip` and right `panel_strip` (`ui/app/pages/diff/diff_view.zig:2083`) with wheel. | S | strip viewport |
| Previous clipped tab arrow | `src/gui/app_tabs.odin:167` | done | `ui/app/pages/diff/diff_view.zig:1591` Both center `main_strip` and right `panel_strip` (`ui/app/pages/diff/diff_view.zig:2135`) show leading `.chevron_left` overflow button. | S | strip viewport |
| Next clipped tab arrow | `src/gui/app_tabs.odin:161` | done | `ui/app/pages/diff/diff_view.zig:1712` Both center `main_strip` and right `panel_strip` (`ui/app/pages/diff/diff_view.zig:2276`) show trailing `.chevron_right` overflow button. | S | strip viewport |
| Reveal newly active tab | `src/gui/app_tabs.odin:117` | done | `ui/app/pages/diff/diff_view.zig:1529` `StripScroll.reveal` brings newly active tabs into view in both center `main_strip` and right `panel_strip` (`ui/app/pages/diff/diff_view.zig:2070`). | S | strip viewport |
| Drag reorder within strip | `src/gui/app_tab_order.odin:122` | done | `ui/app/app.zig:5381` Dock tabs drag via `.drag = .both` (`ui/app/app.zig:5660`) and `tabs.zig:79` manages pinned/unpinned tab order. | M | ordered strip state |
| Menu: move to start | `src/gui/app_tab_order.odin:246` | done | `ui/app/pages/diff/diff_view.zig:1366` `tab_move_start` row in `tab_context_menu` moves tab to start of strip. | S | ordered strip state |
| Menu: move to end | `src/gui/app_tab_order.odin:247` | done | `ui/app/pages/diff/diff_view.zig:1373` `tab_move_end` row in `tab_context_menu` moves tab to end of strip. | S | ordered strip state |
| Menu: close tab | `src/gui/app_tab_order.odin:248` | done | `ui/app/pages/diff/diff_view.zig:1383` `tab_close` row in `tab_context_menu` closes the clicked tab. | S | tab menu |
| Menu: close other tabs | `src/gui/app_tab_order.odin:249` | done | `ui/app/pages/diff/diff_view.zig:1390` `tab_close_others` row in `tab_context_menu` closes all other tabs in the strip. | S | tab menu |
| Menu: close tabs to right | `src/gui/app_tab_order.odin:250` | done | `ui/app/pages/diff/diff_view.zig:1397` `tab_close_right` row in `tab_context_menu` closes tabs to the right. | S | tab menu |
| Menu: pin right-pane tab | `src/gui/app_tab_order.odin:244` | done | `ui/app/pages/diff/diff_view.zig:2166` Right `panel_strip` tabs expose right-click `tab_context_menu` with Pin/Unpin and bulk close actions. | S | shared tab model |

### Split and launcher

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open right + menu | `src/gui/app_panel.odin:118` | done | `ui/app/pages/diff/diff_view.zig:1508` Right `+` opens `view_launcher`. | S | launcher |
| Dismiss launcher | `src/gui/app_surfaces.odin:237` | done | `ui/app/pages/diff/diff_view.zig:1648` Outside press and Escape close `view_launcher`. | S | popup routing |
| Open Diff (D/Enter) | `src/gui/app_surfaces.odin:205` | done | `ui/app/pages/diff/diff_view.zig:1655` Launcher and `launcher_key` (`ui/app/app.zig:7468`) open Diff in the target pane. | S | split destination |
| Open Files (F) | `src/gui/app_surfaces.odin:208` | done | `ui/app/pages/diff/diff_view.zig:1660` Launcher and `F` key open Files in the right/dock pane. | M | Files surface |
| Open Plan (A) | `src/gui/app_surfaces.odin:207` | done | `ui/app/pages/diff/diff_view.zig:1665` Launcher and `A` key open Plan surface. | M | Plan surface |
| Open Terminal (T) | `src/gui/app_surfaces.odin:209` | done | `ui/app/pages/diff/diff_view.zig:1669` Launcher and `T` key spawn and select a Terminal tab. | M | terminal lifecycle |
| Open image tab | `src/gui/app_panel.odin:108` | partial | `ui/app/layouts/overlays/ImagePreview.zig:167` Image preview tabs open from timeline/context menu (`ui/app/layouts/overlays/ctx_menu.zig:438`), while the `+` launcher Image entry stays disabled (`ui/app/pages/diff/diff_view.zig:1611`). | M | image source |
| Open /btw from + | `src/gui/app_tabs.odin:359` | done | `ui/app/pages/diff/diff_view.zig:1671` Center `+` launcher enables `/btw` when a session is open and starts a side chat. | M | side fork |
| Select alternate right tab | `src/gui/app_panel.odin:101` | done | `ui/app/pages/diff/diff_view.zig:1416` `panel_strip` switches across Diff/Git/Files/Plan/Pulls, open file tab, and Terminal tabs. | M | shared strip state |
| Close right tab | `src/gui/app_panel.odin:86` | done | `ui/app/pages/diff/diff_view.zig:1462` Independently closes open file tabs, terminal tabs, dock panels (`ui/app/app.zig:5396`), or hides the views pane. | S | shared strip state |
| Move tab between splits | `src/gui/app_tab_order.odin:122` | done | `ui/app/app.zig:5660` Dragging a dock tab moves or splits it across dock leaves (`ui/app/layouts/shell/dock.zig:453`, `ui/app/layouts/shell/dock.zig:470`) with drop-zone previews (`ui/app/layouts/shell/frame_layout.zig:585`). | L | shared tab model |
| Expand split | `src/gui/app_panel.odin:129` | done | `ui/app/layouts/shell/frame_layout.zig:234` Maximize button / `Shift+Esc` sets `panel_maxed`. | S | panel state |
| Restore split | `src/gui/app_panel.odin:134` | done | `ui/app/pages/diff/diff_view.zig:1510` Restore layout button / `Shift+Esc` / Escape clears `panel_maxed`. | S | panel state |
| Return to prior session’s pane | `src/gui/app_panel_keep.odin:143` | done | `ui/app/state/session_views.zig:32` Retains per-session view state and restores tabs/scroll on return. | M | per-session pane state |

## Composer, menus and dialogs

### Composer — prompt and inline context

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Focus border and rounded prompt | `src/gui/app_center.odin:330` | done | `ui/app/pages/chat/composer/composer.zig:515` Draws rounded composer card with focus-dependent outline. | S | text input |
| Send nonblank text with Enter | `src/gui/app_center.odin:339` | done | `ui/app/services/link.zig:1273` Ignores blank input; creates session if needed and sends via async slot. | S | turn/start |
| Shift+Enter newline | `src/gui/app_center.odin:339` | done | `ui/app/pages/chat/composer/composer.zig:515` Multiline composer inserts newline on Shift+Enter or Alt+Enter. | S | text input |
| Choose Cmd+Enter instead of Enter to send | `src/gui/app_center.odin:339` | done | `ui/app/pages/settings/settings_keyboard.zig:16` `SendKey` setting (`enter` vs `cmd_enter`, configured in `ui/app/pages/settings/SettingsPages.zig:429`) controls submit vs newline bindings. | S | keyboard settings |
| Browse sent prompts with Up and Down | `src/gui/app_history.odin:178` | done | `ui/app/pages/chat/composer/composer.zig:515` Unused Up/Down walk prompt recall history (`ui/app/pages/chat/composer/recall.zig`). | S | session history |
| Escape from recall | `src/gui/app_history.odin:173` | done | `ui/app/pages/chat/composer/composer.zig:577` Restores draft without sending the recalled prompt. | S | history cursor |
| Switch sessions with draft and caret | `src/gui/app_history.odin:115` | done | `ui/app/pages/chat/composer/composer.zig:533` Restores keyed draft, caret, and per-draft undo history across switches (`ui/app/pages/chat/composer/composer.zig:57`). | S | session identity |
| Undo and redo | `src/gui/app_mention.odin:535` | done | `ui/app/pages/chat/composer/composer.zig:57` Input undo/redo stack now survives draft switches and programmatic mention/Tab-indent edits (`ui/app/pages/chat/composer/composer.zig:252`). | S | text editor |
| IME composition | `src/gui/app_history.odin:171` | done | `ui/ymui/context.zig:485` Tracks IME `composition_bytes` from SDL text editing (`ui/gui/input.zig`) inside the shared text editor (`ui/ymui/text_edit.zig`). | S | SDL text input |
| Keep text after refused send | `src/gui/app_center.odin:356` | done | `ui/app/services/link.zig:1273` Keeps composer text and reports notice on remote refusal. | S | turn/start |
| Turn large paste into a chip | `src/gui/app_attach.odin:227` | done | `ui/app/pages/chat/composer/composer.zig:439` Stores large paste and inserts bounded chip token. | S | paste hook |
| Send pasted text as numbered context | `src/gui/app_context_tokens.odin:40` | done | `ui/app/pages/chat/composer/mention.zig:443` Expands numbered paste context references on send. | S | turn/start |
| Add selected diff lines as context | `src/gui/app_tokens.odin:134` | done | `ui/app/pages/chat/composer/composer.zig:779` `tokens.add_diff` inserts selected diff file/line range tokens into composer drafts. | M | diff selection |
| Restore sent context chips and hover detail | `src/gui/app_context_tokens.odin:259` | done | `ui/app/pages/chat/composer/mention_chips.zig:236` `bubble_user_tokens` and `timeline_view.zig:8743` render sent diff/paste/mention chips with hover preview cards. | M | timeline context parser |
| Indent and outdent Markdown lists with Tab | `ui/app/pages/chat/composer/composer.zig:1632` | done | `ui/app/pages/chat/composer/composer.zig:1632` `indent_list_lines` indents/outdents bullet and numbered list lines on Tab/Shift+Tab in the composer (`ui/app/app.zig:8278`). | S | text editor |
| Persist draft undo history across session switches | `ui/app/pages/chat/composer/composer.zig:57` | done | `ui/app/pages/chat/composer/composer.zig:57` Retains per-draft undo/redo stacks across session switches and restores them with draft text and caret (`ui/app/pages/chat/composer/composer.zig:252`). | S | composer drafts |

### Composer — shell lines

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Tag a shell line before sending | `docs/design/zig-port/14-tui.md:417` | missing | `ui/app/pages/chat/composer/composer.zig:1` Intentionally removed in `bfe7b1fd0` (`!` / `!!` shell lines removed from GUI). | S | composer and command identity |
| Run a shell line | `docs/design/zig-port/14-tui.md:420` | missing | `ui/app/pages/chat/composer/composer.zig:1` Intentionally removed in `bfe7b1fd0`; interactive commands use the Terminal tab (`ui/app/pages/terminal/TerminalTabs.zig:508`). | S | composer and command identity |
| Treat pasted ! text as a prompt | `docs/design/zig-port/14-tui.md:416` | done | `ui/app/pages/chat/composer/composer.zig:1` With GUI shell-line prefix routing removed in `bfe7b1fd0`, pasted `!` text always sends as an ordinary prompt. | S | composer and command identity |
| Interrupt the running command | `docs/design/zig-port/14-tui.md:423` | partial | `ui/app/app.zig:8076` Escape interrupts running turns/commands; no global Ctrl+C interrupt outside Terminal. | S | composer and command identity |

### Composer footer — actions and pickers

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Model and thinking label | `src/gui/app_header.odin:767` | done | `ui/app/pages/chat/composer/prompt_footer.zig:83` Shows model and thinking level; click opens the model/thinking picker. | S | model and thinking state |
| Access label and sandbox suffix | `src/gui/app_header.odin:797` | done | `ui/app/pages/chat/composer/prompt_footer.zig:83` Renders access mode label and opens access picker; user-facing sandbox suffix was intentionally removed in `e5ff8d110`. | S | mode and sandbox state |
| Send button | `src/gui/app_center.odin:420` | done | `ui/app/pages/chat/composer/prompt_footer.zig:21` `Submission` states render Send, Queue, Edit-save, and Stop buttons with state-specific tooltips (`ui/app/pages/chat/composer/prompt_footer.zig:27`). | S | queue state |
| Stop an active turn | `src/gui/app_center.odin:409` | done | `ui/app/pages/chat/composer/prompt_footer.zig:92` Tracks `stopping` latch while interrupt is in flight. | S | turn/interrupt |
| Queue/edit hint | `src/gui/app_center.odin:384` | done | `ui/app/pages/chat/composer/prompt_footer.zig:208` Displays recall, queue, and edit hints in the footer spacer. | S | queue editor |
| Choose model | `src/gui/app_header.odin:203` | done | `ui/app/layouts/overlays/palette.zig:970` Marks current model and applies chosen or typed `provider/id`. | S | model/list, settings/write |
| Group models by provider | `src/gui/app_header.odin:377` | done | `ui/app/layouts/overlays/palette.zig:1148` `model_rows` sorts and groups models by provider with provider labels. | S | provider metadata |
| No-key marks and missing models | `src/gui/app_header.odin:203` | done | `ui/app/layouts/overlays/palette.zig:1165` Shows provider auth state, missing-list hints, and typed `provider/id` fallback. | S | provider credentials metadata |
| Set thinking in model menu | `src/gui/app_thinking_levels.odin:37` | done | `ui/app/layouts/overlays/palette.zig:472` Model picker includes the thinking column alongside model selection. | M | model capability levels |
| Set access mode | `src/gui/app_security.odin:131` | done | `ui/app/layouts/overlays/palette.zig:989` Enumerates `MODE_NAMES` with descriptions, current mark, and settings write. | S | settings/write |
| Toggle sandbox | `src/gui/app_sandbox.odin:76` | missing | `ui/app/layouts/overlays/palette.zig:989` User-facing sandbox toggle was intentionally removed from GUI/TUI in `e5ff8d110`. | S | settings schema/write |
| Picker keyboard navigation | `src/gui/app_header.odin:144` | done | `ui/app/layouts/overlays/palette.zig:1234` Supports Up/Down wrap, Home/End jumps (`ui/app/layouts/overlays/palette.zig:1315`), Enter select, and Esc back. | S | picker keys |
| Choose a footer row by pointer | `src/gui/app_header.odin:203` | done | `ui/app/layouts/overlays/palette.zig:970` Pointer click selects any footer picker row and closes the menu. | S | footer palette |

### Field edit popup

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Cut selection | `src/gui/app_field_menu.odin:24` | done | `ui/app/layouts/overlays/field_menu.zig:21` Field edit menu provides selection-gated Cut. | S | field context menu |
| Copy selection | `src/gui/app_field_menu.odin:25` | done | `ui/app/layouts/overlays/field_menu.zig:22` Field edit menu provides selection-gated Copy. | S | field context menu |
| Paste clipboard | `src/gui/app_field_menu.odin:26` | done | `ui/app/layouts/overlays/field_menu.zig:23` Field edit menu provides Paste. | S | field context menu |
| Select All | `src/gui/app_field_menu.odin:27` | done | `ui/app/layouts/overlays/field_menu.zig:24` Field edit menu provides Select All. | S | field context menu |
| Attach files… | `src/gui/app_field_menu.odin:29` | done | `ui/app/layouts/overlays/field_menu.zig:25` Prompt context menu opens the file attachment picker. | S | file picker |
| Insert file (@) | `src/gui/app_field_menu.odin:30` | done | `ui/app/layouts/overlays/field_menu.zig:26` Inserts `@` at caret to trigger file mention lookup. | S | field context menu |
| Dictate | `src/gui/app_field_menu.odin:31` | done | `ui/app/layouts/overlays/field_menu.zig:27` Triggers local voice dictation from the prompt context menu. | S | mic service |
| Clear prompt | `src/gui/app_field_menu.odin:46` | done | `ui/app/layouts/overlays/field_menu.zig:28` Clears composer text as a single undoable edit. | S | field context menu |

### Queue and steer

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Queue a follow-up during a turn | `src/gui/app_center.odin:350` | done | `ui/app/pages/chat/composer/queue_link.zig:97` Sends follow-up during an active turn and records host-queued row. | S | turn/start |
| Steer typed text at next boundary (Cmd+Enter or Cmd+click) | `src/gui/app_center.odin:353` | done | `ui/app/pages/chat/composer/queue_link.zig:102` Sends `.steer` mode on `Cmd+Enter` or `Cmd+click` (`ui/app/pages/chat/composer/prompt_footer.zig:19`). | M | turn/start mode |
| List queued prompts and pending steers | `src/gui/app_queue.odin:342` | done | `ui/app/pages/chat/composer/queue.zig:567` Renders actionable queued follow-ups and pending steer bubbles above the composer. | M | queue/list |
| Collapse or show all queued rows | `src/gui/app_queue.odin:443` | done | `ui/app/pages/chat/composer/queue.zig:567` Supports collapsed queue summary and independent bounded scroll (`QUEUE_MAX_SHARE`). | S | queue rows |
| Expand or collapse long queued text | `src/gui/app_queue.odin:335` | done | `ui/app/pages/chat/composer/queue.zig:80` Per-row `folded` state collapses/expands long queued bubbles (`QUEUE_BUBBLE_LINES = 6`). | S | queue rows |
| Edit pending prompt; stash current draft | `src/gui/app_queue.odin:170` | done | `ui/app/pages/chat/composer/queue.zig:33` `Editor` stashes current draft and opens a queued prompt for editing (`ui/app/pages/chat/composer/composer.zig:552`). | M | queue rows |
| Save edited prompt | `src/gui/app_queue.odin:219` | done | `ui/app/pages/chat/composer/queue.zig:567` Submitting in edit mode updates the queued row in place. | M | queue mutation |
| Cancel edit and restore old draft | `src/gui/app_queue.odin:185` | done | `ui/app/pages/chat/composer/queue.zig:31` `.cancel_edit` / Escape restores the stashed draft and scroll position (`box_edit_scroll`). | S | queue editor |
| Remove one queued prompt | `src/gui/app_queue.odin:422` | done | `ui/app/pages/chat/composer/queue.zig:31` `.remove` cancels a single queued item via `queue/cancel`. | S | queue/cancel |
| Send selected row now | `src/gui/app_queue.odin:245` | done | `ui/app/pages/chat/composer/queue.zig:31` `.send` promotes/steers a selected queued row immediately. | M | queue row identity |
| Steer first queued prompt (⌘⇧Enter on empty) | `src/gui/app_queue.odin:323` | done | `ui/app/app.zig:6573` `queue_keys` promotes the first queued row on `Cmd+Shift+Enter` when prompt is empty. | S | queue actions |
| Edit newest queued prompt (Alt+Up) | `src/gui/app_queue.odin:326` | done | `ui/app/app.zig:6573` `queue_keys` opens the newest queued row for editing on `Alt+Up`. | S | queue actions |
| Pull pending steer for editing | `src/gui/app_queue.odin:393` | done | `ui/app/pages/chat/composer/queue.zig:286` `pull_begin` withdraws an undelivered steer into the editor (`Editor.steer`). | M | pending steer identity |
| Return pending steer to queue | `src/gui/app_queue.odin:397` | done | `ui/app/pages/chat/composer/queue.zig:31` `.back` returns an undelivered steer back to the follow-up queue. | M | queue mutation |
| Stop and clear pending messages back into draft | `src/gui/app_queue.odin:253` | done | `ui/app/pages/chat/composer/queue_link.zig:299` Stop + clear withdraws queued/steered texts and images back into the draft. | M | queue/clear |
| Recover queued drafts on agent exit | `src/gui/app_queue.odin:275` | done | `ui/app/pages/chat/composer/queue_link.zig:299` `recover_parked` preserves queued drafts into `q.recovered` on exit or disconnect. | M | queue snapshot |

### Composer status strip

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Continue held Main mail | `src/gui/app_held.odin:29` | done | `ui/app/app.zig:4416` Draws held-mail status control and dispatches `.held_continue` release intent. | S | held mail state and release |
| Trust current working tree | `src/gui/app_trust.odin:27` | partial | `ui/app/app.zig:6534` Client retains `app.status.untrusted` strip and `.trust` dispatch, though server-side workspace trust store was removed in `80ced5ea4`. | S | trust state and command |
| Offer missing grammars | `src/gui/app_grammars.odin:100` | done | `ui/app/layouts/overlays/grammar_card.zig:1` Automatic missing-grammar notice appears above the prompt. | S | grammar census |
| Install selected languages | `src/gui/app_grammars.odin:127` | done | `ui/app/layouts/overlays/grammar_card.zig:1` Installs selected language grammars via keyboard or pointer. | S | grammars/install |
| Dismiss for now | `src/gui/app_grammars.odin:123` | done | `ui/app/layouts/overlays/grammar_card.zig:1` Dismisses grammar notice without installing. | S | grammar offer state |
| Track grammar progress and refusal | `src/gui/app_grammars.odin:49` | done | `ui/app/layouts/overlays/grammar_card.zig:1` Tracks per-language progress, completion, and refusal state. | S | grammar events |

### Attachments

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Choose multiple files; cancel/error returns to composer | `src/gui/app_attach.odin:267` | done | `ui/app/pages/chat/composer/prompt_footer.zig:195` Enabled paperclip opens attach menu and native multi-file picker (`ui/app/pages/chat/composer/composer.zig:376`). | M | SDL file picker |
| Drop a file or local URI | `src/gui/app_attach.odin:169` | done | `ui/app/pages/chat/composer/composer.zig:178` Consumes SDL file drops, attaching images as chips and other files as `@mentions`. | M | drop dispatch |
| Insert non-image or directory as @mention | `src/gui/app_attach.odin:203` | done | `ui/app/pages/chat/composer/composer.zig:470` `drop_mention` converts picked or dropped non-image paths/directories into `@path` mentions at caret. | S | file intake |
| Paste clipboard image without text | `src/gui/app_attach.odin:238` | done | `ui/app/pages/chat/composer/composer.zig:184` Reads clipboard PNG/JPEG via `ui/gui/paste_image.zig` and inserts an image chip. | M | clipboard image intake |
| Reject excessive count, individual/total bytes or unreadable file | `src/gui/app_attach.odin:175` | done | `ui/app/services/Images.zig:19` Enforces `COUNT_MAX = 8`, `PROMPT_BYTES_MAX = 2 MiB`, `READ_BYTES_MAX = 40 MiB`, PNG decode pixel cap, and reports refusal notices. | S | attachment store |
| Insert or delete image chips in text order | `src/gui/app_tokens.odin:195` | done | `ui/app/services/Images.zig:201` Owns image bytes, inserts ordered chips, and tracks active tokens via `take_chips_for` (`ui/app/pages/chat/composer/composer.zig:335`). | M | image token store |
| Send ordered image payload | `src/gui/app_attach.odin:154` | done | `ui/app/pages/chat/composer/composer.zig:322` `take_sent` attaches ordered image payloads to `turn/start`. | M | attachment encoding |
| Restore draft images on session switch | `src/gui/app_history.odin:122` | done | `ui/gui/draft_images.zig:15` Stashes and restores composer image chips across session switches and restarts. | M | draft attachment store |
| Keep image thumbnails with queued rows and edits | `src/gui/app_queue.odin:456` | done | `ui/app/pages/chat/composer/queue.zig:35` `Thumbs` renders queued-row image thumbnails (`QUEUE_THUMB_H = 96`) and preserves attachments through edits. | M | queue and image stores |
| Recover images on rejected steer | `src/gui/app_attach.odin:142` | done | `ui/app/pages/chat/composer/queue.zig:45` `Steered` retains image chips for accepted/rejected steers so withdrawal restores them. | S | steer attachment ownership |

### Dictation

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Start and stop local dictation | `src/gui/app_mic.odin:143` | done | `ui/app/pages/chat/composer/prompt_footer.zig:20` Mic control drives `Voice` states (`idle`, `permission`, `recording`, `decoding`) through `ui/gui/Microphone.zig:123`. | L | local speech helper |
| Push to talk (⌘⇧D); tap to toggle | `src/gui/app_mic.odin:80` | done | `ui/gui/Microphone.zig:123` Supports `Cmd+Shift+D` push-to-talk hold and tap-to-toggle (`ui/app/layouts/overlays/ctx_menu.zig:99`). | M | capture state |
| Cancel by × or Escape | `src/gui/app_center.odin:403` | done | `ui/gui/Microphone.zig:123` Active recording cancels via cancel control or Escape. | S | capture state |
| Show loading, level meter and recording status | `src/gui/app_mic.odin:254` | done | `ui/app/pages/chat/composer/prompt_footer.zig:20` Displays permission, recording, audio level, and transcribing states. | S | helper events |
| Show partial transcript | `src/gui/app_mic.odin:257` | done | `ui/gui/Microphone.zig:123` Streams partial speech recognition output while recording (`ui/gui/apple_speech.zig:172`, `ui/gui/sherpa.zig:44`). | M | partial speech events |
| Insert final transcript once at target caret | `src/gui/app_mic.odin:280` | done | `ui/gui/Microphone.zig:152` Inserts final transcript at target caret and cancels safely if destination changes. | M | field focus and helper events |
| Report missing engine/model or helper failure | `src/gui/app_mic.odin:159` | done | `ui/gui/apple_speech.zig:160` Probes engine availability, permissions (`ui/gui/mic_permission.zig`), and reports failures. | M | speech service |
| Select dictation model and language | `src/gui/app_settings_mic.odin:94` | done | `ui/app/pages/settings/SettingsPages.zig:198` Settings > Voice selects local speech engine/model and language (`ui/gui/apple_speech.zig:24`). | M | local model discovery |

### Mention picker

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Find project files at @ | `src/gui/app_mention.odin:452` | done | `ui/app/pages/chat/composer/mention.zig:381` Queries `files/find` for the active session and populates mention matches. | S | files/find |
| Browse home, absolute or parent directory prefixes | `src/gui/app_mention.odin:389` | done | `ui/app/pages/chat/composer/mention.zig:2040` Handles `@~/`, `@/`, and `@../` filesystem directory-prefix browsing in `@` mentions. | M | server directory listing |
| Complete a quoted file path | `src/gui/app_mention.odin:522` | done | `ui/app/pages/chat/composer/mention.zig:482` `file_edit` replaces path, quoting spaces as an undoable edit. | S | mention parser |
| Navigate with Up/Down, accept with Enter/Tab, dismiss with Esc | `src/gui/app_mention.odin:540` | done | `ui/app/app.zig:6981` `mention_keys` handles arrows, Enter/Tab accept, and Escape dismiss. | S | composer focus |
| Place popup at caret and flip if clipped | `src/gui/app_mention.odin:634` | done | `ui/app/app.zig:7367` `app.mention.caret_origin(ctx)` anchors the mention popup at caret coordinates and flips when clipped. | S | caret geometry |
| Hover and click a file result | `src/gui/app_mention.odin:658` | done | `ui/app/pages/chat/composer/mention.zig:1634` `pointer_row` supports hover highlight and pointer click-to-accept on mention popup rows. | S | row hit testing |
| Choose structural kind | `src/gui/app_mention.odin:248` | done | `ui/app/pages/chat/composer/mention.zig:263` Filters structural kinds (`$fn`, `$type`, etc.) and reports missing path or no match. | S | kind vocabulary |
| Complete symbol or bind a folder result to its file | `src/gui/app_mention.odin:534` | done | `ui/app/pages/chat/composer/mention.zig:482` Replaces path and selector together; also completes `#` issues/PRs (`ui/app/pages/source_control/issue_pr_search.zig`) and subagent IDs (`ui/app/pages/chat/composer/mention.zig:499`). | S | symbols/find |
| Loading, incomplete and unavailable symbol lookup | `src/gui/app_mention.odin:319` | done | `ui/app/pages/chat/composer/mention.zig:263` Distinguishes searching, no match, partial, and unavailable symbol lookups. | S | lookup status |
| Complete a session ID/prefix | `src/gui/app_mention.odin:491` | done | `ui/app/pages/chat/composer/mention.zig:969` `SessionRoster` and `session_matches` (`ui/app/pages/chat/composer/mention.zig:1553`) complete cross-project session IDs and prefixes. | M | session index |
| Attach session transcript or report export failure | `src/gui/app_mention.odin:526` | missing | `ui/app/pages/chat/composer/mention.zig:499` No session-transcript attach row in the `@` mention menu. | M | transcript export |

### Sent mention chips

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Select a whole mention in the editor | `src/gui/app_mention.odin:204` | done | `ui/app/pages/chat/composer/mention.zig:350` `word_scope` selects mention-aware code/path spans. | S | text input |
| Step across atomic context chips | `src/gui/app_tokens.odin:306` | done | `ui/app/pages/chat/composer/mention.zig:18` Caret skips padded token spans and deletes them atomically. | S | text input |
| Render sent file/symbol chip with resolution state | `src/gui/app_mention_chips.odin:70` | done | `ui/app/pages/chat/composer/mention_chips.zig:257` `bubble_mention_tokens` renders resolved, deferred, and failed mention chips in timeline bubbles. | M | mention records |
| Inspect failure reason or included snapshot | `src/gui/app_mention_chips.odin:95` | done | `ui/app/pages/chat/composer/mention_chips.zig:360` Displays failure reason tooltip and included source snapshot preview. | M | resolution metadata |
| Jump to unique definition | `src/gui/app_mention_nav.odin:58` | done | `ui/app/pages/chat/composer/mention_chips.zig:936` Clicking a resolved chip jumps directly to its file and line. | M | definition resolver |
| Choose among definitions; dismiss with Esc/outside click | `src/gui/app_mention_nav.odin:72` | done | `ui/app/pages/chat/composer/mention_chips.zig:876` `NavChooser` lists multiple definitions with keyboard/pointer pick and Esc/outside dismiss. | M | destination list |
| Reject stale, missing or unavailable destination | `src/gui/app_mention_nav.odin:55` | done | `ui/app/pages/chat/composer/mention_chips.zig:29` Reports failed/missing destinations cleanly when lookup is stale or unavailable. | S | definition resolver |

### Slash popup

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open and filter slash completions | `src/gui/app_mention.odin:338` | done | `ui/app/pages/chat/composer/slash_menu.zig:75` Filters `/compact`, `/btw`, `/plan`, host commands, and mid-prompt `/` or `$` skills. | S | commands/list |
| Navigate slash results | `src/gui/app_mention.odin:540` | done | `ui/app/pages/chat/composer/slash_menu.zig:126` Arrows wrap, Escape closes, and Enter/Tab complete without submitting. | S | menu key handling |
| Choose slash row with mouse | `src/gui/app_mention.odin:658` | done | `ui/app/pages/chat/composer/slash_menu.zig:295` Pointer hover highlights rows and click chooses the row. | S | row interaction |
| /compact | `src/gui/app_ctxmeter.odin:115` | done | `ui/app/layouts/overlays/palette.zig:110` Builtin `/compact` row dispatches local compaction (`ui/app/app.zig:4416`). | M | compaction operation |
| /btw | `src/gui/app_btw.odin:47` | done | `ui/app/pages/chat/Btw.zig:84` Intercepts `/btw` locally, forks/opens side chat tab, and supports return (`ui/app/pages/chat/Btw.zig:94`). | M | side-session lifecycle |
| /plan [number] | `src/gui/app_plan.odin:320` | done | `ui/app/pages/plan/plan_view.zig:3` Intercepts `/plan [id]` locally to show current or numbered plan Markdown. | M | project plan snapshot |

### Skills popup

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Trigger skill completion with $ | `src/gui/app_mention.odin:360` | done | `ui/app/pages/chat/composer/slash_menu.zig:47` Recognizes mid-prompt `$` and `/` skill triggers at caret. | S | skills catalog |
| Open Skills and list loaded entries | `src/gui/app_queue.odin:633` | done | `ui/app/pages/chat/composer/skills_menu.zig:332` Lists loaded session skills or explicit empty state (`LOADED_NONE_TEXT`). | S | commands/list skill state |
| Open Available submenu | `src/gui/app_queue.odin:643` | done | `ui/app/pages/chat/composer/skills_menu.zig:37` Opens Available submenu with `SKILL_SUB_GRACE_MS = 400` hover corridor. | S | submenu interaction |
| Navigate menus by keyboard | `src/gui/app_queue.odin:589` | done | `ui/app/pages/chat/composer/skills_menu.zig:332` Supports Up/Down/Home/End, Right/Enter submenu, and Left/Esc back. | S | menu focus |
| See skill description and path on hover | `src/gui/app_queue.odin:832` | done | `ui/app/pages/chat/composer/skills_menu.zig:878` `draw_skill_card` displays skill description and path hover card with grace timers. | S | skill metadata |
| Insert skill invocation at prompt start | `src/gui/app_queue.odin:298` | done | `ui/app/pages/chat/composer/skills_menu.zig:670` Inserts `/skill:NAME` as one undoable edit when chosen for insertion. | S | composer edits |
| Load available skill without a new prompt | `src/gui/app_queue.odin:882` | done | `ui/app/pages/chat/composer/skills_menu.zig:51` Loads available skill into the active session via `skills/set` on (`ui/app/pages/chat/composer/skills_menu.zig:671`). | M | skill context control |
| Remove loaded skill from context | `src/gui/app_queue.odin:904` | done | `ui/app/pages/chat/composer/skills_menu.zig:49` Removes loaded skill via `skills/set` off (`REMOVE_TEXT` button). | M | skill context control |
| Manage skills… | `src/gui/app_queue.odin:801` | done | `ui/app/pages/chat/composer/skills_menu.zig:48` Opens Settings directly to the Skills page (`ui/app/layouts/overlays/InstallSkills.zig:305`). | M | settings routing |
| Dismiss by pressing outside | `src/gui/app_queue.odin:627` | done | `ui/app/pages/chat/composer/skills_menu.zig:161` `draw_anchored` dismisses on outside click and Escape (`ui/app/app.zig:4431`). | S | Popup hit testing |

### Command palette — navigation

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open ⌘K | `src/gui/app_palette.odin:149` | done | `ui/app/layouts/overlays/palette.zig:479` `Cmd+K` opens the Command Palette (`ui/app/app.zig:8169`); `Cmd+P` opens the Quick Switcher (`ui/app/layouts/overlays/quick_switcher.zig:204`). | M | global key map |
| Recent sessions | `src/gui/app_palette.odin:298` | done | `ui/app/layouts/overlays/quick_switcher.zig:1` Quick Switcher (`Cmd+P`) and Command Palette (`Cmd+K`) list recent sessions across projects. | M | session/project index |
| Search session title or project | `src/gui/app_palette.odin:303` | done | `ui/app/layouts/overlays/palette.zig:94` Searches sessions by title or project in both Command Palette and Quick Switcher (`ui/app/layouts/overlays/quick_switcher.zig:35`). | M | session/project index |
| Resolve session link, UUID or unique prefix and jump to entry | `src/gui/app_palette.odin:285` | partial | `ui/app/layouts/overlays/quick_switcher.zig:1` Matches session titles, IDs, and projects; deep link jump to a specific entry ID is not yet wired. | M | session/project index |
| Open matching worker transcript | `src/gui/app_palette.odin:324` | done | `ui/app/layouts/overlays/quick_switcher.zig:1` Matches and opens active subagent views alongside sessions. | M | session/project index |
| Open matching project file | `src/gui/app_palette.odin:385` | done | `ui/app/layouts/overlays/quick_switcher.zig:37` Queries `x-ymir/files/find` to open matching workspace files (`ui/app/app.zig:7230`). | M | session/project index |
| Rank and highlight matches | `src/gui/app_palette.odin:480` | done | `ui/app/layouts/overlays/palette.zig:1180` Fuzzy ranks and highlights matched character spans across sessions, files, and actions. | S | result groups |
| Navigate, activate and dismiss modal | `src/gui/app_palette.odin:413` | done | `ui/app/layouts/overlays/palette.zig:1234` Supports arrows, Home/End, Enter activation, Esc dismissal, and focus return (`ui/app/layouts/overlays/quick_switcher.zig:191`). | S | ⌘K modal |
| Hover, wheel, backdrop and × | `src/gui/app_palette.odin:440` | done | `ui/app/layouts/overlays/palette.zig:1529` Modal overlay supports hover selection, wheel scroll, backdrop dismiss, and close. | S | ⌘K modal |
| Empty results and Enter | `src/gui/app_palette.odin:497` | done | `ui/app/layouts/overlays/palette.zig:1180` Shows explicit empty state and ignores Enter when zero rows match. | S | session search |
| Folder path Tab completion | `src/gui/app_palette.odin:432` | missing | `ui/app/layouts/overlays/palette.zig:1234` No interactive filesystem path Tab completion inside the command palette. | M | folder picker |
| Unified Quick Switcher (`Cmd+P`) | `ui/app/layouts/overlays/quick_switcher.zig:191` | done | `ui/app/layouts/overlays/quick_switcher.zig:204` Keyboard-driven `Cmd+P` switcher unifies sessions, projects, active Git worktrees, workspace files, and palette actions behind category tabs and fuzzy ranking. | M | palette and file index |

### Command palette — actions

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| New session (⌘⇧N) | `src/gui/app_palette.odin:341` | done | `ui/app/layouts/overlays/palette.zig:1021` `New session` command row (`⌘⇧N`). | S | command action registry |
| New session in… | `src/gui/app_palette.odin:342` | done | `ui/app/layouts/overlays/palette.zig:1028` `New session in…` command row. | S | command action registry |
| Open folder… (⌘O); resume newest or create | `src/gui/app_palette.odin:343` | done | `ui/app/layouts/overlays/quick_switcher.zig:2` `+ Open folder…` in Quick Switcher (`Cmd+P`) and `Cmd+O` (`ui/app/app.zig:8088`). | S | command action registry |
| Settings (⌘,) | `src/gui/app_palette.odin:344` | done | `ui/app/layouts/overlays/palette.zig:1034` `Settings` command row (`⌘,`). | S | command action registry |
| Toggle sidebar (⌘B) | `src/gui/app_palette.odin:345` | done | `ui/app/layouts/overlays/palette.zig:1040` `Toggle left panel` command row (`⌘B`). | S | command action registry |
| Toggle right panel (⌘D) | `src/gui/app_palette.odin:346` | done | `ui/app/layouts/overlays/palette.zig:1088` `Toggle Diff panel` command row (`⌘D`). | S | command action registry |
| Maximize panel (⇧Esc) | `src/gui/app_palette.odin:347` | done | `ui/app/layouts/overlays/palette.zig:1105` Listed as a command palette row alongside `Shift+Esc` shortcut. | S | command action registry |
| Close tab (⌘W) | `src/gui/app_palette.odin:348` | done | `ui/app/layouts/overlays/palette.zig:1114` Listed as a command palette row alongside `Cmd+W` shortcut. | S | command action registry |
| Previous session (⌘⇧[) | `src/gui/app_palette.odin:349` | done | `ui/app/layouts/overlays/palette.zig:1123` Listed as a command palette row alongside `Cmd+Shift+[` shortcut. | S | command action registry |
| Next session (⌘⇧]) | `src/gui/app_palette.odin:350` | done | `ui/app/layouts/overlays/palette.zig:1132` Listed as a command palette row alongside `Cmd+Shift+]` shortcut. | S | command action registry |
| Find in changes (⌘F) | `src/gui/app_palette.odin:351` | done | `ui/app/layouts/overlays/palette.zig:1141` Listed as a command palette row alongside `Cmd+F` in Diff. | S | command action registry |
| Cycle width (⌘\) | `src/gui/app_palette.odin:352` | done | `ui/app/layouts/overlays/palette.zig:1150` Listed as a command palette row alongside `Cmd+\` shortcut. | S | command action registry |
| Rebuild (⌘⇧R) | `src/gui/app_palette.odin:353` | done | `ui/app/layouts/overlays/palette.zig:1159` Listed as a command palette row alongside `Cmd+Shift+R` and session menu rebuild. | S | command action registry |
| Plugins: Reload | `src/gui/app_palette.odin:355` | done | `ui/app/layouts/overlays/palette.zig:1048` `Plugins: Reload` command row (`PluginCommandHook.reload`). | S | command action registry |
| Plugins: Inspect and copy diagnostics | `src/gui/app_palette.odin:355` | done | `ui/app/layouts/overlays/palette.zig:1056` `Plugins: Inspect` command row (`PluginCommandHook.inspect`). | S | command action registry |
| Invoke named plugin command | `src/gui/app_palette.odin:357` | done | `ui/app/layouts/overlays/palette.zig:1063` Populates and invokes `palette.plugin_commands` (`PluginCommandHook.invoke`). | S | command action registry |
| Set access mode | `src/gui/app_palette.odin:360` | done | `ui/app/layouts/overlays/palette.zig:1118` Lists per-mode `Mode: ...` command rows in the command palette. | S | command action registry |
| Open model chooser | `src/gui/app_palette.odin:361` | done | `ui/app/layouts/overlays/palette.zig:1103` `Model…` command row opens the models picker directly. | S | command action registry |
| Set thinking level | `src/gui/app_palette.odin:362` | done | `ui/app/layouts/overlays/palette.zig:1106` Lists per-level `Thinking level` command rows for supported levels. | S | command action registry |
| Open Skills with keyboard focus | `src/gui/app_palette.odin:363` | done | `ui/app/layouts/overlays/palette.zig:1074` `Skills…` command row opens the Skills popup with focus. | S | command action registry |
| Manage skills | `src/gui/app_palette.odin:364` | done | `ui/app/layouts/overlays/palette.zig:1078` `Manage skills…` command row opens Settings > Skills. | S | command action registry |
| Toggle Changes panel | `src/gui/app_palette.odin:364` | done | `ui/app/layouts/overlays/palette.zig:1088` `Toggle Diff panel` command row (`toggle_changes`). | S | command action registry |
| Compact now | `src/gui/app_palette.odin:364` | done | `ui/app/layouts/overlays/palette.zig:1101` `Compact context` command row (`.compact`). | S | command action registry |
| Open Files (⌘⇧E) | `src/gui/app_palette.odin:365` | done | `ui/app/layouts/overlays/palette.zig:1168` Listed as a command palette row alongside `Cmd+Shift+E` and `+` launcher. | S | command action registry |
| Open Terminal (Ctrl+grave) | `src/gui/app_palette.odin:365` | done | `ui/app/layouts/overlays/palette.zig:1177` Listed as a command palette row alongside `Ctrl+\`` and `+` launcher. | S | command action registry |
| Copy session file path | `src/gui/app_palette.odin:366` | done | `ui/app/layouts/overlays/palette.zig:1094` `Copy session path` command row (`.copy_session_path`). | S | command action registry |

### Command palette — Settings page actions

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Settings: General | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` (`ui/app/layouts/overlays/palette.zig:2286`) opening Settings > General. | S | settings page routing |
| Settings: Appearance | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Appearance. | S | settings page routing |
| Settings: Chat | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Chat. | S | settings page routing |
| Settings: Keyboard | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Keyboard. | S | settings page routing |
| Settings: Providers | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Providers. | S | settings page routing |
| Settings: Models | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Models. | S | settings page routing |
| Settings: Security | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Security. | S | settings page routing |
| Settings: Workers | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Subagents (`ui/app/pages/settings/settings_index.zig:54`). | S | settings page routing |
| Settings: Code Checks | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Code checks. | S | settings page routing |
| Settings: Skills | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Skills. | S | settings page routing |
| Settings: Plugins | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Plugins. | S | settings page routing |
| Settings: Voice | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Voice. | S | settings page routing |
| Settings: Context | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Context. | S | settings page routing |
| Settings: Projects | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Projects. | S | settings page routing |
| Settings: Status Bar | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Status bar. | S | settings page routing |
| Settings: Storage | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Storage. | S | settings page routing |
| Settings: Advanced | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1131` Generated by `PAGE_LABELS` opening Settings > Advanced. | S | settings page routing |
| Settings: About | `src/gui/app_palette.odin:367` | done | `ui/app/layouts/overlays/palette.zig:1236` Listed as `Settings: About` in command palette and reachable from Settings rail (`ui/app/pages/settings/settings_about.zig:163`). | S | settings page routing |

### Approval card

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Present oldest outstanding request | `src/gui/app_dialogs.odin:296` | done | `ui/app/layouts/overlays/card.zig:270` Presents the oldest open approval/request card cleanly above the composer. | S | request events |
| Allow once | `src/gui/app_dialogs.odin:472` | done | `ui/app/layouts/overlays/card.zig:270` Y or Allow once sends `.once` when offered. | S | request/respond |
| Allow for session | `src/gui/app_dialogs.odin:413` | done | `ui/app/layouts/overlays/card.zig:270` S or Allow for session sends `.session` when offered. | S | request/respond |
| Allow for project | `src/gui/app_dialogs.odin:413` | done | `ui/app/layouts/overlays/card.zig:270` P or Allow for project sends `.project` when offered. | S | request/respond |
| Deny | `src/gui/app_dialogs.odin:475` | done | `ui/app/layouts/overlays/card.zig:270` N or Deny sends `.deny`. | S | request/respond |
| Cancel with Escape | `src/gui/app_dialogs.odin:501` | done | `ui/app/layouts/overlays/card.zig:270` Sends cancel where offered or deny/cancelled. | S | offered decisions |
| Arm card without taking an in-flight keystroke | `src/gui/app_dialogs.odin:333` | done | `ui/app/layouts/overlays/card.zig:120` `note_typing` and `DIALOG_TYPING_GUARD_MS = 1500` (`ui/app/layouts/overlays/dialogs.zig:19`) require arming after recent typing. | S | focus ownership |
| Show long command and scroll details | `src/gui/app_dialogs.odin:405` | done | `ui/app/layouts/overlays/card.zig:87` `code_scroll` and `title_scroll` scroll long commands (`DIALOG_CODE_LINES = 10` at `ui/app/layouts/overlays/dialogs.zig:18`) with overflow advance (`ui/app/layouts/overlays/dialogs.zig:288`). | S | card layout |
| Handle expired/already-answered request | `src/gui/app_dialogs.odin:286` | done | `ui/app/layouts/overlays/card.zig:144` Syncs open request state, clears answered cards, and tracks pending cancellations (`ui/app/layouts/overlays/dialogs.zig:22`). | S | request lifecycle |

### General dialogs

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Select option by number, arrows/Enter or click | `src/gui/app_dialogs.odin:321` | done | `ui/app/layouts/overlays/card.zig:270` Numbers 1–9, arrow navigation, Enter, and pointer clicks share the reply path. | S | request/respond |
| Confirm or decline | `src/gui/app_dialogs.odin:471` | done | `ui/app/layouts/overlays/card.zig:270` Yes/No click or Y/N replies with a Boolean. | S | request/respond |
| Enter single-line answer | `src/gui/app_dialogs.odin:443` | done | `ui/app/layouts/overlays/card.zig:487` Single-line input has Enter submit plus explicit `Submit` and `Cancel` buttons. | S | text input |
| Edit multiline answer | `src/gui/app_dialogs.odin:480` | done | `ui/app/layouts/overlays/card.zig:240` Multiline `.editor` inserts newline on Enter and submits on `Cmd+Enter` (`Submit ⌘Enter` at `ui/app/layouts/overlays/card.zig:481`). | S | editor key map |
| Cancel via visible × or button | `src/gui/app_dialogs.odin:386` | done | `ui/app/layouts/overlays/card.zig:502` Renders visible `Cancel  Esc` (`dlg_cancel`) button. | S | card controls |
| Keep modal keys from composer | `src/gui/app_dialogs.odin:328` | done | `ui/app/layouts/overlays/card.zig:131` Captures and swallows remaining key/paste events while armed. | S | modal focus |
| Route input to the topmost prompt | `src/gui/app_popups.odin:99` | done | `ui/app/app.zig:4008` Enforces explicit input priority across dialogs, modals, quick switcher, palette, and menus. | M | modal arbitration |
| Choose popup presentation | `src/gui/app_dialogs.odin:296` | partial | `ui/app/app.zig:4286` Renders layered popups in GUI and inline boxes in TUI; no GUI toggle to force flow mode. | S | display preferences |

### Structured ask — questions and answers

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Show structured question in composer area | `src/gui/app_ask.odin:277` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Decodes and renders structured `ask_user` questionnaires in the composer area. | M | ask payload decoder |
| Choose numbered single answer | `src/gui/app_ask.odin:172` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Numbered options select draft answers and advance with Next/Enter. | S | ask draft state |
| Toggle multiple choices with Space or click | `src/gui/app_ask.odin:129` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Supports multi-select checkboxes toggled by Space or click. | M | ask draft state |
| Rank options with buttons or Alt+arrows | `src/gui/app_ask.odin:496` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Supports rank-order questions with buttons and Alt+arrow reorder. | M | rank question |
| Adjust numeric answer with arrows | `src/gui/app_ask.odin:119` | done | `ui/app/pages/chat/ask/ask_card.zig:194` Supports numeric step answers with keyboard arrows and validation. | S | number question |
| Filter many choices | `src/gui/app_ask.odin:435` | done | `ui/app/pages/chat/ask/ask_card.zig:180` Shows filter field for long option lists and recomputes `shown` (`ui/app/pages/chat/ask/ask_card.zig:264`). | S | option filter |
| Enter Other answer; Tab between card and field | `src/gui/app_ask.odin:105` | done | `ui/app/pages/chat/ask/ask_card.zig:176` Multiline growing Other field tabs cleanly with option choices. | M | mixed question controls |
| Attach file to Other | `src/gui/app_ask.odin:212` | done | `ui/app/pages/chat/ask/ask_card.zig:5` Accepts dropped/picked file paths into the Other answer. | M | attachment intake |
| Paste image into Other | `src/gui/app_ask.odin:226` | done | `ui/app/pages/chat/ask/ask_card.zig:147` Inserts numbered pasted image tokens into Other and expands to `@path` on submit. | M | attachment intake |
| Navigate question tabs; skip conditional questions | `src/gui/app_ask.odin:367` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Question tabs navigate visible questions and skip unmet conditionals. | M | question visibility model |
| Previous or Next while retaining answers | `src/gui/app_ask.odin:573` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Retains per-question draft answers across Previous/Next navigation. | M | ask draft state |
| Validate then submit all answers | `src/gui/app_ask.odin:185` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Validates required questions before submitting the aggregate structured reply. | M | structured reply |

### Structured ask — detail and references

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Render why/recommendation | `src/gui/app_ask.odin:421` | done | `ui/app/pages/chat/ask/ask_card.zig:4` Renders rationale text and `Recommended` option badges. | S | question metadata |
| Preview selected option | `src/gui/app_ask.odin:542` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Renders preview detail keyed to the highlighted option. | S | option metadata |
| Let the agent decide | `src/gui/app_ask.odin:578` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Supports delegated agent-choice option when offered. | S | structured reply |
| Remember a keyed answer | `src/gui/app_ask.odin:584` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Supports `remember` checkbox/flag for keyed answers. | S | keyed answers |
| Jump to quoted conversation text | `src/gui/app_ask_refs.odin:196` | done | `ui/app/pages/chat/ask/ask_refs.zig:130` `quote_find` resolves quoted text to its timeline row for 1-click jump. | M | transcript search |
| Preview and open referenced file at line | `src/gui/app_ask_refs.odin:199` | done | `ui/app/pages/chat/ask/ask_card.zig:91` Shows `ASK_EXCERPT_LINES` file excerpt and opens referenced file at line. | M | file viewer |
| Open referenced image | `src/gui/app_ask_refs.odin:203` | done | `ui/app/pages/chat/ask/ask_card.zig:716` Displays referenced image chip and opens it in preview. | M | image viewer |
| Browse related transcript hits | `src/gui/app_ask_refs.odin:255` | done | `ui/app/pages/chat/ask/ask_refs.zig:226` `related` extracts terms and lists clickable related transcript hits. | M | transcript index |
| Show option-specific reference chips | `src/gui/app_ask_refs.odin:319` | done | `ui/app/pages/chat/ask/ask_card.zig:4` Renders nested option-level reference chips on option rows. | S | reference chip renderer |

## Timeline, workers and split views

### Timeline — center and message actions

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Center column | `src/gui/app_center.odin:152` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5489` Draws timeline column with configurable chat width above composer and status. | S | none |
| Scroll to end | `src/gui/app_center.odin:211` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5489` Tail-follow pill jumps to bottom and resumes follow. | S | none |
| Queued-count tooltip | `src/gui/app_center.odin:225` | done | `ui/app/pages/chat/timeline/timeline_view.zig:7836` Scroll-to-end pill shows `· N queued` and `scroll_to_end_tooltip` (`Jump to bottom (N queued)`) wired from live queue count (`ui/app/app.zig:6739`). | S | queue count |
| Fade near bottom | `src/gui/app_center.odin:155` | done | `ui/app/pages/chat/timeline/timeline_view.zig:7230` `draw_bottom_fade` (`ui/app/pages/chat/timeline/timeline_view.zig:7850`) renders distance-scaled gradient fade over the timeline tail when scrolled above bottom. | S | viewport |
| Queue at transcript end | `src/gui/app_center.odin:15` | done | `ui/app/pages/chat/composer/queue.zig:567` Draws pending follow-up and steer bubbles between timeline end and composer. | M | queue model |
| Empty center | `src/gui/app_center.odin:188` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5465` Distinguishes first-run/Home Hub (`ui/app/pages/start/start_view.zig:399`), starting agent (`ui/app/app.zig:2208`), and empty open session. | S | session state |
| User bubble | `src/gui/app_msg_actions.odin:45` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5489` Paints user messages in rounded bubbles with stepped fold for long prompts (`ui/app/pages/chat/timeline/timeline_view.zig:330`). | S | none |
| Copy message | `src/gui/app_msg_actions.odin:82` | done | `ui/app/pages/chat/timeline/timeline_view.zig:8683` `message_footer` provides Copy button on both user and assistant messages. | S | clipboard |
| Copy link | `src/gui/app_msg_actions.odin:78` | done | `ui/app/pages/chat/timeline/timeline_view.zig:9672` `copy_link` button in `message_footer` copies session/entry permalink. | S | entry permalink |
| Copy turn Markdown | `src/gui/app_msg_actions.odin:84` | done | `ui/app/pages/chat/timeline/timeline_view.zig:8696` `copy_turn_md` copies the complete turn as Markdown on the last assistant message. | S | turn serialization |
| Fork here | `src/gui/app_msg_actions.odin:87` | done | `ui/app/pages/chat/timeline/timeline_view.zig:9686` `fork_here` button in `message_footer` dispatches `Intent.fork_session` with `before_item` (`ui/app/app.zig:787`). | M | session fork intent |
| Message time / hold Option | `src/gui/app_msg_actions.odin:101` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5754` Converts timestamps to local HH:MM and reveals all message timestamps while holding Option (`alt_held_since_ms`). | S | timestamps |
| Copied feedback | `src/gui/app_msg_actions.odin:65` | done | `ui/app/pages/chat/timeline/timeline_view.zig:8688` `ymui.Clipboard.draw` shows timed check and `Copied` feedback. | S | per-action feedback |
| Full timestamp tooltip | `src/gui/app_msg_actions.odin:95` | done | `ui/app/pages/chat/timeline/timeline_view.zig:9726` `format_full_timestamp` (`ui/app/pages/chat/timeline/timeline_view.zig:9738`) shows full date/time tooltip on timestamp hover. | S | timestamp formatting |
| Stable timeline scroll anchoring | `ui/app/pages/chat/timeline/timeline_view.zig:533` | done | `ui/app/pages/chat/timeline/timeline_view.zig:533` `ScrollAnchor` anchors viewport by stable row key and line offset across evicted state, lazy settle, session switches, and hard resets (`ui/app/pages/chat/timeline/timeline_view.zig:753`). | M | timeline layout |
| Continuous pixel scrolling in timeline | `ui/app/pages/chat/timeline/timeline_view.zig:209` | done | `ui/app/pages/chat/timeline/timeline_view.zig:209` Tracks sub-row pixel offsets (`ui/app/pages/chat/timeline/timeline_view.zig:790`) for smooth pixel-level wheel scrolling across timeline and worker views. | M | scroll hints |

### Timeline — Markdown

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Headings | `src/gui/app_markdown.odin:445` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5346` Renders headings with heading roles and inline code support. | S | none |
| Paragraphs | `src/gui/app_markdown.odin:443` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5346` Wraps inline runs across paragraphs. | S | none |
| Bullet lists | `src/gui/app_markdown.odin:449` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5346` Draws list markers and wrapped items. | S | none |
| Numbered lists | `src/gui/app_markdown.odin:449` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5346` Formats numbered ordinals cleanly. | S | none |
| Quotes | `src/gui/app_markdown.odin:471` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5346` Draws quote rule beside wrapped inline text. | S | none |
| Horizontal rule | `src/gui/app_markdown.odin:478` | done | `ui/client/markdown.zig:65` Parses standalone horizontal rules and renders `.rule` rows (`ui/app/pages/chat/timeline/timeline_view.zig:3955`). | S | block parser |
| Tables | `src/gui/app_markdown.odin:481` | done | `ui/app/pages/chat/timeline/timeline_view.zig:8009` Renders grid tables with shared column widths, escaped/code-span pipes, and text selection runs. | M | none |
| Inline code | `src/gui/app_markdown.odin:871` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5346` Renders padded monospace inline-code chips. | S | none |
| Open hyperlink | `src/gui/app_markdown.odin:869` | done | `ui/app/pages/chat/timeline/timeline_view.zig:1121` `take_web_url` opens clicked hyperlinks in the system browser. | S | link hit testing and platform opener |
| Fenced code header | `src/gui/app_markdown.odin:495` | done | `ui/app/pages/chat/timeline/timeline_view.zig:4969` Displays language label and file icon on fenced code blocks. | S | language icon |
| Copy fence | `src/gui/app_markdown.odin:1094` | done | `ui/app/pages/chat/timeline/timeline_view.zig:8683` Copies fenced source bytes via `ymui.Clipboard` with timed Copied check. | S | copy feedback |
| Wrap fence | `src/gui/app_markdown.odin:1089` | done | `ui/app/pages/chat/timeline/timeline_view.zig:550` Tracks per-block wrap override and relayouts on toggle. | S | none |
| Run shell fence | `src/gui/app_markdown.odin:1067` | done | `ui/app/pages/chat/timeline/timeline_view.zig:1151` `take_run` launches shell fence commands in a Terminal tab. | M | terminal tab |
| Streamed layout | `src/gui/app_md_grow.odin:86` | partial | `ui/app/pages/chat/timeline/timeline_view.zig:5489` Caches unchanged rows and uses `turn_fold` incremental updates; a streaming reply still remeasures its active message. | M | block cache |
| Diagram | `src/gui/app_mermaid.odin:37` | done | `ui/app/pages/chat/timeline/timeline_view.zig:7000` Inline timeline Mermaid fences render via `draw_mermaid_block` (`ui/app/pages/chat/timeline/mermaid.zig:1`) in addition to `MarkdownPreview.zig:159`. | L | diagram renderer |
| Show source / diagram | `src/gui/app_markdown.odin:1073` | done | `ui/app/pages/chat/timeline/timeline_view.zig:7000` Inline Mermaid blocks and `MarkdownPreview.zig:79` toggle between rendered diagram and source code. | S | diagram renderer |
| Bold | `src/gui/app_markdown.odin:792` | done | `ui/app/pages/chat/timeline/timeline_view.zig:4970` Renders bold inline runs. | S | none |
| Italic | `src/gui/app_markdown.odin:794` | done | `ui/app/pages/chat/timeline/timeline_view.zig:4950` Renders italic inline runs. | S | none |
| Strikethrough | `src/gui/app_markdown.odin:866` | done | `ui/app/pages/chat/timeline/timeline_view.zig:4950` Parses and renders `.strike` inline spans. | S | inline parser |
| Task-list items | `src/gui/app_markdown.odin:456` | done | `ui/ymui/titan/content/markdown.zig:357` Renders `- [ ]` and `- [x]` Markdown task-list items as `task_box` checkboxes (`ui/ymui/titan/content/markdown.zig:509`). | S | list parser |
| Local links to images | `src/gui/app_markdown.odin:1119` | done | `ui/app/pages/chat/timeline/timeline_view.zig:850` Routes local image links to `ImagePreview` (`ui/app/layouts/overlays/ImagePreview.zig:56`). | S | image viewer |
| File chip with line target | `src/gui/app_markdown.odin:1133` | done | `ui/app/pages/chat/timeline/timeline_view.zig:1129` `take_source` opens the file in Files/Diff, reveals the pane, and jumps to the target line. | M | file/diff navigation |

### Timeline — reasoning, working and tools

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Thinking / Thought for | `src/gui/app_thinking.odin:30` | done | `ui/app/pages/chat/timeline/timeline_view.zig:9447` Displays live `Thinking` and ended `Thought for Ns` duration. | S | reasoning times |
| Thought preview | `src/gui/app_thinking.odin:42` | done | `ui/app/pages/chat/timeline/timeline_view.zig:9447` Shows plain summary preview for collapsed reasoning blocks. | S | preview formatter |
| Expand thought | `src/gui/app_thinking.odin:21` | done | `ui/app/pages/chat/timeline/timeline_view.zig:4570` Clicking a reasoning row expands its muted Markdown body. | S | reasoning disclosure |
| Elapsed working line | `src/gui/app_working.odin:71` | done | `ui/app/pages/chat/timeline/timeline_view.zig:6553` Formats live elapsed duration and current activity suffix. | S | activity state |
| Working shimmer | `src/gui/app_working.odin:71` | done | `ui/app/tests/screens_test.zig:1191` Active running tool verbs shimmer via `.custom.shimmer` and respect reduced motion (`ui/ymui/shimmer.zig`). | S | paint animation |
| Show Work counts | `src/gui/app_compact_live.odin:75` | done | `ui/app/pages/chat/timeline/turn_fold.zig:65` Counts tools, retained calls, duration, and failures via incremental `turn_fold`. | M | none |
| Click Show / Hide Work | `src/gui/app_compact_live.odin:125` | done | `ui/app/pages/chat/timeline/timeline_view.zig:340` Toggles folded work groups and refreshes visible rows. | S | none |
| Tool icons | `src/gui/app_tools.odin:139` | done | `ui/app/pages/chat/timeline/tool_row.zig:1` Maps tool verbs and operations to dedicated icons. | S | tool taxonomy |
| State-sensitive verbs | `src/gui/app_tools.odin:359` | done | `ui/app/pages/chat/timeline/tool_row.zig:1` Adapts tool verbs across running, done, and failed states. | S | tool taxonomy |
| Failed exit | `src/gui/app_tools.odin:73` | done | `ui/app/pages/chat/timeline/tool_row.zig:1` Displays nonzero exit codes in error styling on command and tool rows. | S | tool result |
| Open output | `src/gui/app_tools.odin:457` | done | `ui/app/pages/chat/timeline/timeline_view.zig:4570` Click/keyboard expands tool details and output. | S | row disclosure |
| Colored output | `src/gui/app_tools.odin:705` | done | `ui/app/pages/chat/timeline/timeline_view.zig:3375` Renders highlighted/colored tool output lines. | M | terminal spans |
| Scroll output independently | `src/gui/app_tools.odin:740` | done | `ui/app/pages/chat/timeline/timeline_view.zig:604` `output_scrolls` tracks per-tool inner scroll offsets and chains wheel at ends (`ui/ymui/kit/ScrollArea.zig:102`). | M | nested scrolling |
| Empty output | `src/gui/app_tools.odin:729` | done | `ui/app/pages/chat/timeline/timeline_view.zig:3375` Shows explicit empty-output state when a tool returns no output. | S | output state |
| Output Copy button | `src/gui/app_tools.odin:907` | done | `ui/app/pages/chat/timeline/timeline_view.zig:315` Draws Copy button under expanded tool output. | S | clipboard |
| Show all / less | `src/gui/app_tools.odin:912` | done | `ui/app/pages/chat/timeline/timeline_view.zig:1215` Draws Show all / Show less control under long tool outputs. | S | output viewport |
| Wrap output | `src/gui/app_tools.odin:920` | done | `ui/app/pages/chat/timeline/timeline_view.zig:550` Draws per-tool Wrap toggle (`output_wrap`). | S | output layout |
| Silent tool indicator | `src/gui/app_tools.odin:621` | done | `ui/app/pages/chat/timeline/timeline_view.zig:9615` Formats elapsed silence indicator (`silent_text`) while a tool runs quietly. | S | activity times |
| Output links | `src/gui/app_tools.odin:837` | partial | `ui/app/pages/chat/timeline/timeline_view.zig:1129` Source/URL links resolve in Markdown bodies; arbitrary raw tool-output URLs do not all parse into interactive links. | S | output hit testing |
| Exploration summary | `src/gui/app_tool_groups.odin:83` | done | `ui/app/pages/chat/timeline/turn_fold.zig:65` Summarizes explored files, commands, duration, and failures in folded work headers. | M | grouped activity |
| Expand exploration group | `src/gui/app_tool_groups.odin:132` | done | `ui/app/pages/chat/timeline/turn_fold.zig:65` Unfolds collapsed work/exploration groups on click. | S | grouped activity |
| Hidden script lines | `src/gui/app_tools.odin:520` | done | `ui/app/pages/chat/timeline/timeline_view.zig:328` Reports remaining hidden script lines when collapsed. | S | none |
| Script source | `src/gui/app_tools.odin:645` | done | `ui/app/pages/chat/timeline/timeline_view.zig:328` Renders syntax-highlighted script source lines. | S | none |
| Show executed / script | `src/gui/app_tools.odin:652` | done | `ui/app/pages/chat/timeline/timeline_view.zig:328` `input_executed` (`ui/app/pages/chat/timeline/timeline_view.zig:552`) switches between native codemode script and executed form. | M | execution structure |
| Nested call rows | `src/gui/app_tools.odin:457` | done | `ui/app/pages/chat/timeline/tool_row.zig:1` Indents nested codemode calls with descriptors, icons, and expandable outputs. | S | nested descriptors |
| Running output | `src/gui/app_tools.odin:636` | done | `ui/app/pages/chat/timeline/timeline_view.zig:178` Streams live running output tail lines while tool executes. | S | live row state |
| Show inline edits under the tool | `src/gui/app_tools.odin:436` | done | `ui/app/pages/chat/timeline/timeline_view.zig:2099` Renders inline additions/removals directly under file-edit tools with whole-diff toggle. | M | file-change item |

### Timeline — turn summary and extra rows

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Changed files and totals | `src/gui/app_turn_card.odin:93` | done | `ui/app/pages/chat/timeline/turn_card.zig:84` End-of-turn `turn_card` rolls up changed files and `+/-` totals. | M | per-turn file rollup |
| Fold card | `src/gui/app_turn_card.odin:86` | done | `ui/app/pages/chat/timeline/timeline_view.zig:3100` Toggles turn-summary card disclosure (`card_fold`). | S | turn card |
| Open turn diff | `src/gui/app_turn_card.odin:95` | done | `ui/app/pages/chat/timeline/timeline_view.zig:1086` `take_open_diff` opens the turn-scoped diff in the Diff pane. | M | turn diff source |
| Fold directory | `src/gui/app_turn_card.odin:105` | done | `ui/app/pages/chat/timeline/timeline_view.zig:1104` Per-directory fold state in turn cards (`turn_card.key`). | M | per-turn tree |
| Open changed file | `src/gui/app_turn_card.odin:107` | done | `ui/app/pages/chat/timeline/timeline_view.zig:1086` Clicking a changed file jumps directly to that file in Diff. | S | turn diff source |
| Compaction summary | `src/gui/app_extra_rows.odin:64` | done | `ui/app/pages/chat/timeline/timeline_view.zig:3265` Renders compaction reduction summary and expandable details. | S | compaction metadata |
| Branch summary | `src/gui/app_extra_rows.odin:66` | missing | `ui/app/pages/chat/timeline/timeline_view.zig:3265` No dedicated branch-summary item presentation. | S | branch-summary row |
| Extension message | `src/gui/app_extra_rows.odin:68` | done | `ui/app/pages/chat/timeline/timeline_view.zig:3265` Renders `x-ymir/custom` extension messages with expandable Markdown body. | S | custom row |
| Automatic notices | `src/gui/app_notices.odin:19` | done | `ui/app/pages/chat/timeline/timeline_view.zig:4028` Formats automatic multi-part notices with disclosure. | S | notice grouping |
| Show more / less | `src/gui/app_notices.odin:78` | done | `ui/app/pages/chat/timeline/timeline_view.zig:9394` Draws `Show more` / `Show less` under long notice bodies. | S | notice state |
| Open referenced worker | `src/gui/app_notices.odin:62` | done | `ui/app/pages/chat/timeline/timeline_view.zig:1129` Clicking a subagent reference opens its tab. | S | worker target |
| Worker completion notice | `src/gui/app_notices.odin:165` | done | `ui/app/pages/chat/timeline/timeline_view.zig:4028` Differentiates finished, failed, and cancelled subagent completion notices. | S | worker result |
| Expand activated pack | `src/gui/app_notices.odin:196` | partial | `ui/app/pages/chat/timeline/timeline_view.zig:4028` Shows notice rows with Show more/less; no dedicated activated-pack card. | S | activation metadata |
| Horizontal wheel | `src/gui/app_hscroll.odin:46` | done | `ui/app/pages/chat/timeline/timeline_view.zig:5489` Horizontal wheel scrolls wide code and table blocks. | S | none |
| Hover scrollbar | `src/gui/app_hscroll.odin:16` | done | `ui/ymui/kit/ScrollArea.zig:102` Draws proportional hover scrollbar with draggable thumb and timeline drag capture. | S | scroll affordance |
| Message rail | `src/gui/app_rail.odin:53` | done | `ui/app/pages/chat/timeline/timeline_rail.zig:112` Draws per-user-message navigation strips along the timeline margin. | M | message positions |
| Hover rail card | `src/gui/app_rail.odin:222` | done | `ui/app/pages/chat/timeline/timeline_rail.zig:112` Shows prompt preview card (`PREVIEW_BYTES = 1500`) on strip hover. | S | rail hit testing |
| Jump from rail | `src/gui/app_rail.odin:184` | done | `ui/app/pages/chat/timeline/timeline_rail.zig:112` Clicking a rail strip jumps to that user message (`timeline_view.goto_row`). | S | rail hit testing |
| Lasting exit reason | `src/gui/app_center.odin:173` | done | `ui/app/layouts/shell/HostStatus.zig:76` Displays persistent host/agent failure or exit status strip above composer. | S | agent lifecycle |
| Restart / New session button | `src/gui/app_center.odin:185` | done | `ui/app/layouts/shell/HostStatus.zig:108` Exposes Retry / Restart / Fork recovery buttons (`HostStatus.Action` at `ui/app/layouts/shell/HostStatus.zig:20`). | S | restart intent |
| Error line | `src/gui/app_statusrow.odin:420` | done | `ui/app/layouts/status/status.zig:903` Renders error/warning notice banner above composer (`ui/app/pages/chat/timeline/timeline_view.zig:8660` also adds Retry button on failed turns). | S | error model |
| Plugin render rows | `src/gui/app_tools.odin:680` | done | `ui/app/pages/chat/timeline/rich_block_view.zig:1` Decodes and renders structured `rich_block` display items (`ui/app/pages/chat/timeline/timeline_view.zig:382`) with error fallback. | M | plugin display model |
| Finished-turn Show Work | `src/gui/app_markdown.odin:1168` | done | `ui/app/pages/chat/timeline/timeline_view.zig:340` Renders finished-turn `Show Work · <dur>` header with tool/failure summary (`ui/app/pages/chat/timeline/turn_fold.zig:65`). | M | turn aggregation |
| Automatic retry wait | `src/gui/app_working.odin:29` | done | `ui/app/pages/chat/timeline/timeline_view.zig:6553` Counts down `retry_until_ms` for provider retry waits. | S | retry status |
| Dismiss error / extension warning | `src/gui/app_statusrow.odin:443` | partial | `ui/app/layouts/shell/toasts.zig:692` Toasts dismiss via `×`; inline status notices clear on next event or action without a dedicated inline `×`. | S | banner state |

### Timeline — text selection

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Drag across text and rows | `src/gui/app_select.odin:454` | done | `ui/app/pages/chat/timeline/timeline_selection.zig:158` Drags character-accurate selection across runs, tables, and rows. | S | text hit testing |
| Scroll at the edge during selection | `src/gui/app_select.odin:462` | done | `ui/app/pages/chat/timeline/timeline_selection.zig:131` Pointer capture autoscrolls timeline when dragging past viewport edges. | S | selection range |
| Double-click a word | `src/gui/app_select.odin:442` | done | `ui/app/pages/chat/timeline/timeline_selection.zig:309` `word_bounds` selects word on double-click. | S | text hit testing |
| Triple-click a paragraph | `src/gui/app_select.odin:443` | done | `ui/app/pages/chat/timeline/timeline_selection.zig:158` Triple-click selects the full paragraph range. | S | text hit testing |
| Copy a text range | `src/gui/app_select.odin:479` | done | `ui/app/pages/chat/timeline/timeline_selection.zig:372` `copy_selected` copies the selected plain or Markdown range on `Cmd+C`. | S | selection range |
| Escape clears the range | `src/gui/app_select.odin:475` | done | `ui/app/pages/chat/timeline/timeline_selection.zig:298` `clear` clears active selection on Escape. | S | selection range |
| Open selection context menu | `src/gui/app_select.odin:471` | done | `ui/app/layouts/overlays/ctx_menu.zig:269` `open_selection` opens right-click Copy/Cite context menu over selected text. | S | selection range |
| Cite selected text in a draft | `src/gui/app_select.odin:435` | done | `ui/app/pages/chat/timeline/timeline_selection.zig:471` `cite_fits` checks length and inserts quoted citation chip (`ui/app/pages/chat/timeline/timeline_view.zig:1175`). | S | selection range and composer tokens |
| Return to citation source | `src/gui/app_select.odin:568` | done | `ui/app/pages/chat/timeline/timeline_view.zig:906` Clicking a citation chip jumps back to the source timeline row. | S | message range identity |

### Timeline — find

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Cmd+F | `src/gui/app_find.odin:45` | done | `ui/app/pages/chat/timeline/timeline_find.zig:196` Opens scoped timeline search bar on `Cmd+F`. | M | timeline search |
| Match message and tool output | `src/gui/app_find.odin:55` | done | `ui/app/pages/chat/timeline/timeline_find_index.zig:1` Case-folded hit index scans both messages and tool outputs. | M | searchable text |
| Tint matching spans | `src/gui/app_find.odin:257` | done | `ui/app/pages/chat/timeline/timeline_find.zig:36` Highlights current and secondary match spans. | S | hit index |
| Reveal hidden result | `src/gui/app_find.odin:210` | done | `ui/app/pages/chat/timeline/timeline_find.zig:349` `unfold` and `reveal` (`ui/app/pages/chat/timeline/timeline_find.zig:369`) open collapsed rows and scroll to the matched line. | M | hit index |
| Count / no results | `src/gui/app_diff_find.odin:160` | done | `ui/app/pages/chat/timeline/timeline_find.zig:268` Displays `current/total`, capped count, or `No results`. | S | hit index |
| Previous / Shift+Enter | `src/gui/app_diff_find.odin:180` | done | `ui/app/pages/chat/timeline/timeline_find.zig:196` Steps backward through matches on Previous or `Shift+Enter`. | S | hit index |
| Next / Enter | `src/gui/app_diff_find.odin:181` | done | `ui/app/pages/chat/timeline/timeline_find.zig:196` Steps forward through matches on Next or `Enter`. | S | hit index |
| × / Esc | `src/gui/app_diff_find.odin:182` | done | `ui/app/pages/chat/timeline/timeline_find.zig:251` Dismisses timeline find bar on `×` or Escape. | S | search field |

### Worker — tab and empty states

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Read-only worker | `src/gui/app_center.odin:125` | done | `ui/app/app.zig:4548` Draws read-only subagent view with `draw_subagent_bar` instead of Main's composer. | S | none |
| Worker transcript | `src/gui/app_workers.odin:594` | done | `ui/app/app.zig:565` Renders full subagent transcript in `app.subagent_view` with `WorkflowOpeningBlock` (`ui/app/pages/chat/timeline/workflow_opening.zig`). | M | worker subscription |
| Worker footer | `src/gui/app_statusrow.odin:86` | done | `ui/app/app.zig:4899` Displays subagent title, model, state, live activity, and metrics in `draw_subagent_bar`. | M | worker stats |
| Worker unavailable | `src/gui/app_workers.odin:343` | done | `ui/app/pages/chat/subagents/subagent_activity.zig:1` Formats unavailable/removed subagent empty state. | S | worker model |
| Queued / held | `src/gui/app_workers.odin:345` | done | `ui/app/app.zig:549` Displays queued/concurrency-limit explanation for waiting subagents. | S | scheduler limits |
| Loading | `src/gui/app_workers.odin:356` | done | `ui/app/pages/chat/subagents/subagent_tabs.zig:1` Tracks and renders pending transcript loading state. | S | worker transcript |
| Starting | `src/gui/app_workers.odin:358` | done | `ui/app/pages/chat/subagents/subagent_tabs.zig:1` Distinguishes starting-before-transcript state. | S | worker transcript |
| Read error | `src/gui/app_workers.odin:360` | done | `ui/app/pages/chat/subagents/subagent_tabs.zig:1` Displays transcript read error and reason. | S | worker transcript |
| Empty session | `src/gui/app_workers.odin:362` | done | `ui/app/pages/chat/subagents/subagent_tabs.zig:1` Displays empty subagent conversation guidance. | S | worker transcript |
| Missing transcript | `src/gui/app_workers.odin:364` | done | `ui/app/pages/chat/subagents/subagent_tabs.zig:1` Displays missing-history state when transcript file is absent. | S | worker transcript |

### Worker — actions, references and agent cards

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Copy worker ID / Oracle session | `src/gui/app_ctxmenu.odin:151` | done | `ui/app/layouts/overlays/ctx_menu.zig:458` Copies exact subagent or Oracle ID (`ui/app/layouts/sidebar/sidebar_actions.zig:233`). | S | clipboard |
| Cite worker | `src/gui/app_ctxmenu.odin:152` | done | `ui/app/layouts/overlays/ctx_menu.zig:462` Inserts visible subagent reference into Main's draft with disabled-draft tooltips. | S | composer reference |
| Ask worker | `src/gui/app_ctxmenu.odin:153` | done | `ui/app/layouts/overlays/ctx_menu.zig:468` Prepares editable message request in Main with unavailable tooltips. | M | worker messaging |
| Change model | `src/gui/app_worker_model.odin:53` | done | `ui/app/layouts/overlays/ctx_menu.zig:474` Opens subagent-scoped model picker (`palette.SubagentPick` at `ui/app/layouts/overlays/palette.zig:157`). | M | worker settings |
| Change thinking level | `src/gui/app_worker_model.odin:106` | done | `ui/app/layouts/overlays/palette.zig:472` Subagent model picker includes thinking level selection. | S | worker settings |
| Apply change | `src/gui/app_worker_model.odin:163` | done | `ui/app/layouts/overlays/palette.zig:157` Submits `subagents/set_model` for the selected subagent. | S | worker settings |
| Apply failed | `src/gui/app_worker_model.odin:219` | done | `ui/app/services/link.zig:1273` Surfaces scheduler/RPC error when `subagents/set_model` is refused. | S | worker settings |
| Resume paused worker | `src/gui/app_worker_model.odin:177` | done | `ui/app/layouts/overlays/ctx_menu.zig:477` Resumes paused subagent directly from row menu. | S | resume intent |
| Dismiss worker | `src/gui/app_workers.odin:748` | done | `ui/app/pages/chat/subagents/subagent_tabs.zig:564` `Dismissals` tracks dismissed subagent runs so they stay hidden from the sidebar. | S | dismissal model |
| Dismiss all workers | `src/gui/app_workers.odin:756` | done | `ui/app/layouts/overlays/ctx_menu.zig:319` `session_dismiss_subagents` dismisses all listed subagents for the owner session. | S | dismissal model |
| Worker chips | `src/gui/app_worker_refs.odin:231` | done | `ui/app/pages/chat/composer/mention.zig:499` Recognizes and styles resolved subagent ID chips in prompts and timeline. | M | worker reference resolver |
| Hover worker reference | `src/gui/app_worker_refs.odin:249` | done | `ui/app/layouts/sidebar/sidebar.zig:2672` Displays subagent objective/status tooltip card on hover. | S | worker reference resolver |
| Click worker reference | `src/gui/app_worker_refs.odin:255` | done | `ui/app/pages/chat/timeline/timeline_view.zig:1129` Clicking a subagent chip opens its subagent tab. | S | worker reference resolver |
| Current activity | `src/gui/app_worker_activity.odin:55` | done | `ui/app/app.zig:4877` `subagent_activity.subagent_now` shows phase-specific running tool, elapsed timer, retry, or approval. | M | activity events |
| Worker card | `src/gui/app_sidebar_card.odin:20` | done | `ui/app/layouts/sidebar/sidebar.zig:2672` `draw_subagent_card` shows objective, progress, associations (`ui/app/layouts/sidebar/card_associations.zig`), result, and stats. | M | worker metadata |
| Oracle card | `src/gui/app_sidebar_card.odin:57` | done | `ui/app/layouts/sidebar/sidebar.zig:2737` `draw_oracle_card` shows resident Oracle status, waiting detail, and fallback text. | M | Oracle session model |
| Supervisor card | `src/gui/app_worker_metadata.odin:12` | done | `ui/app/pages/chat/subagents/subagent_activity.zig:1` Maps subagent roles/specialties (`subagent_role_icon`) to dedicated icons and card details. | S | role metadata |
| Needs-you card | `src/gui/app_sidebar_card.odin:47` | done | `ui/app/layouts/sidebar/sidebar.zig:2657` `draw_need_you_card` displays cleanup/approval reason and opens cleanup or waiting item on click. | S | cleanup model |

### Worker request bar and oracle

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Back to Main from read-only worker bar | `src/gui/app_dialogs.odin:226` | done | `ui/app/app.zig:4779` `Back to main` button in `draw_subagent_bar` closes unpinned preview and returns to Main. | S | worker view ownership |
| Answer Main's pending request from worker view | `src/gui/app_dialogs.odin:236` | done | `ui/app/app.zig:4780` `Answer in session` button appears when Main has an open dialog and returns to Main to answer. | M | cross-session request projection |
| Start background oracle for busy parent's worker calls | `src/gui/app_oracle.odin:131` | missing | `ui/app/services/link.zig:1273` Oracle lifecycle runs server-side or is not spawned client-side from `link.zig`; sidebar renders Oracle status when reported. | L | oracle event and fork |
| Validate imported seed/source/generation | `src/gui/app_oracle.odin:79` | missing | `ui/app/services/link.zig:1273` No client-side oracle seed/generation acknowledgment loop. | M | oracle lifecycle |
| Retry rejected, dead or timed-out child and report exhaustion | `src/gui/app_oracle.odin:102` | missing | `ui/app/services/link.zig:1273` No client-side oracle startup retry/exhaustion loop. | M | oracle lifecycle |
| Retire idle oracle or cancel when parent switches/ends | `src/gui/app_oracle.odin:165` | missing | `ui/app/services/link.zig:1273` No client-side idle oracle retirement loop. | M | oracle lifecycle |

### Side conversation and worker plan shortcuts

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| /btw before first saved session | `src/gui/app_btw.odin:55` | done | `ui/app/pages/chat/Btw.zig:21` Reports `TEXT_FIRST` (`/btw starts after the session's first message`) before the first saved message. | S | side-session lifecycle |
| Return from /btw | `src/gui/app_btw.odin:80` | done | `ui/app/pages/chat/Btw.zig:94` `parent_of` switches back to the parent session from `/btw`. | S | side-session lifecycle |
| Left / Right | `src/gui/app_plan_popup.odin:354` | done | `ui/app/layouts/overlays/plan_popup.zig:38` Supports Left/Right keyboard stepping between plans in the subagent plan popup. | S | worker plan popup |
| Popup × | `src/gui/app_plan_popup.odin:377` | done | `ui/app/layouts/overlays/plan_popup.zig:38` Provides close button and Escape dismissal on the plan popup. | S | worker plan popup |
| Reveal active step | `src/gui/app_plan_popup.odin:392` | done | `ui/app/layouts/overlays/plan_popup.zig:1012` Resets scroll per plan and centers the assigned/active step (`active_y - view.height / 3`). | S | worker plan model |

### Cleanup

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open waiting worker | `src/gui/app_cleanup.odin:130` | done | `ui/app/layouts/overlays/CleanupDialog.zig:238` Opens cleanup detail modal for an awaiting-cleanup subagent. | S | worker cleanup intent and preview |
| Open project-wide waiting list | `src/gui/app_cleanup.odin:155` | done | `ui/app/layouts/overlays/CleanupDialog.zig:251` Opens project-wide cleanup dialog listing all awaiting subagents. | S | worker cleanup intent and preview |
| Keep files / Enter | `src/gui/app_cleanup.odin:320` | done | `ui/app/layouts/overlays/CleanupDialog.zig:30` `.keep` / Enter preserves worktree files and resolves cleanup. | S | worker cleanup intent and preview |
| Retry cleanup | `src/gui/app_cleanup.odin:321` | done | `ui/app/layouts/overlays/CleanupDialog.zig:31` `.retry` retries automated cleanup. | S | worker cleanup intent and preview |
| Request discard | `src/gui/app_cleanup.odin:322` | done | `ui/app/layouts/overlays/CleanupDialog.zig:32` `.discard` enters two-step discard confirmation and requests dry-run preview. | S | worker cleanup intent and preview |
| Reading preview | `src/gui/app_cleanup.odin:251` | done | `ui/app/layouts/overlays/CleanupDialog.zig:493` Shows loading state while reading discard preview. | S | worker cleanup intent and preview |
| Preview failed | `src/gui/app_cleanup.odin:252` | done | `ui/app/layouts/overlays/CleanupDialog.zig:493` Displays preview error reason and keeps confirmation disabled. | S | worker cleanup intent and preview |
| Nothing to discard | `src/gui/app_cleanup.odin:253` | done | `ui/app/layouts/overlays/CleanupDialog.zig:493` Displays empty discard-preview state. | S | worker cleanup intent and preview |
| Preview discarded trees | `src/gui/app_cleanup.odin:255` | done | `ui/app/layouts/overlays/CleanupDialog.zig:44` Lists `DiscardTree` paths, branches, and artefacts to be removed. | S | worker cleanup intent and preview |
| Cancel confirmation / Enter | `src/gui/app_cleanup.odin:314` | done | `ui/app/layouts/overlays/CleanupDialog.zig:493` Defaults to safe Cancel in discard confirmation. | S | worker cleanup intent and preview |
| Confirm discard | `src/gui/app_cleanup.odin:315` | done | `ui/app/layouts/overlays/CleanupDialog.zig:493` Enables destructive confirmation only once preview is ready. | S | worker cleanup intent and preview |
| Working | `src/gui/app_cleanup.odin:265` | done | `ui/app/layouts/overlays/CleanupDialog.zig:493` Displays busy/working state while cleanup RPC executes. | S | worker cleanup intent and preview |
| Dismiss outside while idle | `src/gui/app_cleanup.odin:272` | done | `ui/app/layouts/overlays/CleanupDialog.zig:493` Allows outside-click dismissal only while idle. | S | worker cleanup intent and preview |
| Retry all | `src/gui/app_cleanup.odin:329` | done | `ui/app/layouts/overlays/CleanupDialog.zig:493` Project-wide batch Retry all action. | S | worker cleanup intent and preview |
| Keep all / Enter | `src/gui/app_cleanup.odin:330` | done | `ui/app/layouts/overlays/CleanupDialog.zig:493` Project-wide batch Keep all / Enter action. | S | worker cleanup intent and preview |
| Resolution feedback | `src/gui/app_cleanup.odin:201` | done | `ui/app/layouts/overlays/CleanupDialog.zig:493` Reports per-subagent success or failure feedback. | S | worker cleanup intent and preview |

### Plans — tab and chat

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| No plan | `src/gui/app_plan.odin:230` | done | `ui/app/pages/plan/plan_view.zig:34` Displays `TEXT_NONE` and `TEXT_NONE_BODY` when no plan exists. | S | plan read model |
| Copy Markdown | `src/gui/app_plan.odin:241` | done | `ui/app/pages/plan/plan_view.zig:38` Copies plan Markdown with timed `Copied` feedback. | S | plan read model |
| Export Markdown | `src/gui/app_plan.odin:245` | done | `ui/app/pages/plan/plan_view.zig:40` Exports plan Markdown and displays `Saved to ...` path notice. | S | plan read model |
| Export failed | `src/gui/app_plan.odin:247` | done | `ui/app/pages/plan/plan_view.zig:42` Displays `TEXT_EXPORT_FAILED` error notice on export failure. | S | plan read model |
| Progress and state | `src/gui/app_plan.odin:260` | done | `ui/app/pages/plan/plan_view.zig:906` Draws plan state badge and step completion counts. | M | plan read model |
| Progress guidance | `src/gui/app_plan.odin:270` | done | `ui/app/pages/plan/plan_view.zig:906` Renders plan guidance and optional summary. | S | plan read model |
| Step list | `src/gui/app_plan.odin:272` | done | `ui/app/pages/plan/plan_view.zig:906` Lists plan steps with status icons, criteria, and assignee labels. | S | plan read model |
| Select another project plan | `src/gui/app_plan.odin:292` | done | `ui/app/pages/plan/plan_view.zig:43` Lists other project plans and switches/refreshes on selection. | S | plan read model |
| Unknown plan / no open plan | `src/gui/app_plan.odin:118` | done | `ui/app/pages/plan/plan_view.zig:44` Reports `TEXT_NO_OPEN` or unknown plan ID on `/plan [number]`. | S | plan read model |

### Plans — worker popup

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open worker plan popup | `src/gui/app_plan_popup.odin:296` | done | `ui/app/app.zig:4829` `subagent_planner` button toggles the subagent plan popup (`ui/app/layouts/overlays/plan_popup.zig`). | S | worker plan model |
| Step hover details | `src/gui/app_plan_popup.odin:136` | done | `ui/app/layouts/overlays/plan_popup.zig:21` Shows expanded step criteria/details on hover. | S | worker plan model |
| Loading / unavailable | `src/gui/app_plan_popup.odin:168` | done | `ui/app/layouts/overlays/plan_popup.zig:21` Renders loading and unavailable-plan notices. | S | worker plan model |
| No own plan | `src/gui/app_plan_popup.odin:186` | done | `ui/app/layouts/overlays/plan_popup.zig:38` Displays `TEXT_NO_OWN_PLAN` with fallback to task/report (`PLAN_TASK_PICK`). | S | worker plan model |
| Previous plan | `src/gui/app_plan_popup.odin:347` | done | `ui/app/layouts/overlays/plan_popup.zig:39` Steps to previous plan with `TEXT_OLDEST` boundary indicator. | S | worker plan model |
| Next plan | `src/gui/app_plan_popup.odin:348` | done | `ui/app/layouts/overlays/plan_popup.zig:40` Steps to next plan with `TEXT_NEWEST` boundary indicator. | S | worker plan model |
| Dismiss outside | `src/gui/app_plan_popup.odin:326` | done | `ui/app/layouts/overlays/plan_popup.zig:21` Dismisses popup on outside press or Escape. | S | worker plan model |

### Diff — header and file sections

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| All session changes | `src/gui/app_diff.odin:394` | done | `ui/app/pages/diff/diff_view.zig:94` Source picker selects all recorded session changes. | M | session edits |
| Last turn | `src/gui/app_diff.odin:398` | done | `ui/app/pages/diff/diff_view.zig:942` Source picker selects last turn's recorded changes. | S | turn index |
| Pick turn by prompt | `src/gui/app_diff.odin:414` | done | `ui/app/pages/diff/diff_view.zig:942` Source picker offers per-turn prompt selection. | M | turn index |
| Uncommitted source | `src/gui/app_diff.odin:395` | done | `ui/app/pages/diff/diff_view.zig:85` Selects live worktree uncommitted diff via async `vcs/diff` (`ui/app/services/link.zig:1987`). | M | working-tree patch |
| Read-only base picker | `src/gui/app_diff.odin:525` | done | `ui/app/pages/diff/diff_view.zig:942` Selects base ref (Auto / HEAD / branch) for diff comparison. | M | branch names |
| Narrow header | `src/gui/app_panel.odin:364` | done | `ui/app/pages/diff/diff_view.zig:942` Adapts toolbar layout and uses compact `vs` label at narrow widths. | S | branch labels |
| Stale / refreshing indicator | `src/gui/app_panel.odin:386` | done | `ui/app/pages/diff/diff_view.zig:942` Shows refreshing spinner and stale-diff indicator. | S | refresh state |
| Refresh | `src/gui/app_panel.odin:387` | done | `ui/app/pages/diff/diff_view.zig:942` Refresh button dispatches live `vcs/diff` reload. | M | patch retrieval |
| Collapse / expand all | `src/gui/app_panel.odin:397` | done | `ui/app/pages/diff/diff_view.zig:942` Collapses or expands all patch bodies across files. | S | patch rows |
| Stacked view | `src/gui/app_panel.odin:411` | done | `ui/app/pages/diff/diff_body.zig:613` Draws unified stacked diff hunks with line numbers and syntax colors. | M | patch rows |
| Split view | `src/gui/app_panel.odin:411` | done | `ui/app/pages/diff/diff_view.zig:411` Side-by-side split view renders aligned before/after columns (`ui/app/pages/diff/diff_body.zig:714`). | M | paired patch rows |
| Wrap | `src/gui/app_panel.odin:419` | done | `ui/app/pages/diff/diff_body.zig:114` Reflows wrapped code lines via `visual_lines` and `next_wrap_end`. | S | patch layout |
| Whitespace | `src/gui/app_panel.odin:425` | done | `ui/app/pages/diff/diff_view.zig:414` Toggles whitespace-change visibility and reloads patch. | M | patch retrieval |
| Hide / show tests | `src/gui/app_panel.odin:433` | done | `ui/app/pages/diff/diff_view.zig:416` `hide_tests` filters test files out of the diff tree and body. | S | file classification |
| Toggle file tree | `src/gui/app_panel.odin:440` | done | `ui/app/pages/diff/diff_view.zig:942` Toggles the side file tree visibility. | S | file list |
| Empty source | `src/gui/app_panel.odin:237` | done | `ui/app/pages/diff/diff_view.zig:1695` `empty_state_text` shows source-specific empty messages (`No recorded patches.`, `No uncommitted changes`, `No changes vs ...`). | S | patch source |
| Truncated patch warning | `src/gui/app_panel.odin:228` | done | `ui/app/pages/diff/diff_view.zig:419` Displays truncation banner when server truncates a large diff. | S | patch source |
| File headers and +/- counts | `src/gui/app_diff.odin:853` | done | `ui/app/pages/diff/diff_view.zig:120` Renders styled folder/filename headers, `+/-` counts, and uncapped content-hashed viewed checkmarks (`ui/app/pages/diff/diff_view.zig:404`). | S | live file list |
| Toggle file section | `src/gui/app_diff.odin:908` | done | `ui/app/pages/diff/diff_view.zig:942` Folds and unfolds individual file patch bodies. | M | patch rows |
| Copy path | `src/gui/app_diff.odin:900` | done | `ui/app/pages/diff/diff_view.zig:942` Copies full file path with timed checkmark feedback. | S | clipboard |
| Open file | `src/gui/app_diff.odin:884` | done | `ui/app/pages/diff/diff_view.zig:220` Opens the diff file in an adjacent document tab (`ui/app/pages/diff/diff_view.zig:1475`). | M | file tab |
| Expand skipped context | `src/gui/app_diff.odin:975` | done | `ui/app/pages/diff/diff_body.zig:613` Expands skipped hunk-gap context lines on click. | M | context lines |
| Fold / unfold folders | `src/gui/app_panel.odin:579` | done | `ui/app/pages/files/FileTree.zig:45` Hierarchical diff file tree folds and unfolds folders. | S | directory nodes |
| Jump from tree | `src/gui/app_panel.odin:656` | done | `ui/app/pages/diff/diff_view.zig:942` Clicking a file in the diff tree scrolls directly to its section. | S | section offsets |
| Patch syntax colors | `src/gui/app_diff_ts.odin:252` | done | `ui/app/pages/diff/diff_body.zig:613` Applies tree-sitter syntax highlighting to diff patch lines. | M | highlighted patch rows |

### Diff — selection and find

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Pick lines | `src/gui/app_diff_sel.odin:129` | done | `ui/app/pages/diff/diff_body.zig:155` Gutter click/drag and Shift-extend pick line ranges (`diff_selection.zig:32`). | M | patch rows |
| Clear range | `src/gui/app_diff_sel.odin:240` | done | `ui/app/pages/diff/diff_body.zig:613` Selection bar `×` clears the picked line range. | S | line selection |
| Add to prompt action | `src/gui/app_diff_sel.odin:216` | done | `ui/app/pages/diff/diff_body.zig:613` Opens inline comment box in Add-to-prompt mode. | S | line selection |
| Prompt now action | `src/gui/app_diff_sel.odin:218` | done | `ui/app/pages/diff/diff_body.zig:613` Opens inline comment box in Prompt-now mode (`ui/app/app.zig:796`). | S | line selection |
| Cancel / Esc | `src/gui/app_diff_sel.odin:290` | done | `ui/app/pages/diff/diff_body.zig:613` Dismisses comment draft back to line selection. | S | comment editor |
| Insert line token | `src/gui/app_diff_sel.odin:297` | done | `ui/app/pages/chat/composer/composer.zig:779` Appends selected diff lines and comment as a diff context chip. | M | composer token |
| Send selected lines | `src/gui/app_diff_sel.odin:296` | done | `ui/app/app.zig:796` Sends/queues selected diff lines and comment immediately with refusal recovery. | M | composer dispatch |
| Sent reference chip / hover | `src/gui/app_diff_sel.odin:23` | done | `ui/app/pages/chat/timeline/timeline_view.zig:8743` Resolves sent diff envelopes into chips with line-excerpt hover cards. | M | reference decoder |
| Drag-select text | `src/gui/app_diff_text.odin:140` | done | `ui/app/pages/diff/diff_selection.zig:32` Drag-selects text per diff side. | M | patch text layout |
| Double-click word | `src/gui/app_diff_text.odin:148` | done | `ui/app/pages/diff/diff_body.zig:613` Double-click selects word in patch text. | S | patch text layout |
| Triple-click line | `src/gui/app_diff_text.odin:144` | done | `ui/app/pages/diff/diff_body.zig:613` Triple-click selects whole patch line. | S | patch text layout |
| Cmd+C / Esc | `src/gui/app_diff_text.odin:133` | done | `ui/app/pages/diff/diff_selection.zig:55` `Cmd+C` copies selected patch text without line numbers; Escape clears. | S | text selection |
| Right-click Copy | `src/gui/app_diff_text.odin:189` | done | `ui/app/layouts/overlays/ctx_menu.zig:402` Selection context menu offers Copy. | S | text selection |
| Cmd+F | `src/gui/app_diff_find.odin:37` | done | `ui/app/pages/diff/diff_find.zig:46` `Cmd+F` opens scoped diff find bar. | M | patch text |
| Highlight hits | `src/gui/app_diff_find.odin:89` | done | `ui/app/pages/diff/diff_find.zig:150` Highlights matched spans across patch lines. | S | hit index |
| Match count / none | `src/gui/app_diff_find.odin:160` | done | `ui/app/pages/diff/diff_find.zig:201` Shows `current/total`, capped count, or no-match state. | S | hit index |
| Previous / Shift+Enter | `src/gui/app_diff_find.odin:180` | done | `ui/app/pages/diff/diff_find.zig:46` Steps backward through diff hits. | S | hit index |
| Next / Enter | `src/gui/app_diff_find.odin:181` | done | `ui/app/pages/diff/diff_find.zig:46` Steps forward through diff hits. | S | hit index |
| Close / Esc | `src/gui/app_diff_find.odin:182` | done | `ui/app/pages/diff/diff_find.zig:46` Dismisses diff find bar. | S | find bar |
| Worker changes | `src/gui/app_worker_diff.odin:55` | done | `ui/app/pages/chat/subagents/SubagentDiff.zig:119` Loads and caches edits scoped to the viewed subagent run. | M | worker edit feed |
| Worker source context | `src/gui/app_panel.odin:497` | done | `ui/app/pages/diff/diff_view.zig:1699` Shows subagent worktree/removed/read-only source explanations. | S | worker edit feed |

### Files — project tree

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Refresh | `src/gui/app_files.odin:267` | done | `ui/app/pages/files/files_view.zig:192` Refreshes project file listing. | S | project file listing |
| Filter paths | `src/gui/app_files.odin:285` | done | `ui/app/pages/files/files_view.zig:421` `files_filter` filters project paths live. | S | project file listing |
| Loading | `src/gui/app_files.odin:288` | done | `ui/app/pages/files/files_view.zig:192` Shows loading notice while listing populates. | S | project file listing |
| Empty project | `src/gui/app_files.odin:311` | done | `ui/app/pages/files/files_view.zig:192` Shows empty-project notice when no files exist. | S | project file listing |
| No matches | `src/gui/app_files.odin:311` | done | `ui/app/pages/files/files_view.zig:441` Shows filtered empty state when no paths match. | S | project file listing |
| Expand / collapse folder | `src/gui/app_files.odin:330` | done | `ui/app/pages/files/FileTree.zig:45` Expands and collapses tree folders. | S | project file listing |
| Up / Down | `src/gui/app_files.odin:342` | done | `ui/app/pages/files/files_view.zig:317` Moves tree cursor with Up/Down. | S | project file listing |
| Right | `src/gui/app_files.odin:348` | done | `ui/app/pages/files/files_view.zig:317` Expands collapsed folder or moves to first child. | S | project file listing |
| Left | `src/gui/app_files.odin:353` | done | `ui/app/pages/files/files_view.zig:317` Collapses open folder or selects parent. | S | project file listing |
| Enter | `src/gui/app_files.odin:358` | done | `ui/app/pages/files/files_view.zig:441` Opens selected file or best filter match. | S | project file listing |
| Esc | `src/gui/app_files.odin:361` | done | `ui/app/pages/files/files_view.zig:317` Clears filter or releases tree focus. | S | project file listing |
| Open file from context menu | `src/gui/app_files.odin:207` | done | `ui/app/pages/files/files_view.zig:192` Opens file in a document tab (`ui/app/pages/diff/diff_view.zig:1475`). | S | project file listing |
| Copy absolute path | `src/gui/app_files.odin:208` | done | `ui/app/layouts/overlays/ctx_menu.zig:444` File context menu copies absolute path. | S | project file listing |
| Copy relative path | `src/gui/app_files.odin:209` | done | `ui/app/pages/files/files_view.zig:22` Copies project-relative path from tree menu. | S | project file listing |
| Reveal in file manager | `src/gui/app_files.odin:210` | done | `ui/app/pages/files/files_view.zig:28` Reveals file in Finder (`ui/gui/file_reveal.zig`). | S | project file listing |
| Mention in prompt | `src/gui/app_files.odin:211` | done | `ui/app/pages/files/files_view.zig:22` `.add` inserts `@path` mention into composer. | S | project file listing |
| Drag path to prompt | `src/gui/app_files.odin:436` | done | `ui/app/pages/files/files_view.zig:47` Supports dragging a file row to drop its `@path` into the composer. | S | project file listing |

### Files — document tab

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Close document | `src/gui/app_files.odin:143` | done | `ui/app/pages/diff/diff_view.zig:1491` Closes open file tab via `file_tab_close` or `Cmd+W`. | S | file read and document layout |
| Copy path from header | `src/gui/app_files.odin:510` | done | `ui/app/pages/files/files_view.zig:192` Document header copies file path with feedback. | S | file read and document layout |
| Markdown source / preview | `src/gui/app_files.odin:518` | done | `ui/app/pages/files/files_view.zig:173` Switches Markdown files between source and rendered preview (`ui/app/pages/chat/timeline/MarkdownPreview.zig:79`, including Mermaid diagrams). | S | file read and document layout |
| Missing file | `src/gui/app_files.odin:530` | done | `ui/app/pages/files/files_view.zig:192` Displays missing-file notice when read fails. | S | file read and document layout |
| Binary file | `src/gui/app_files.odin:531` | done | `ui/app/pages/files/files_view.zig:192` Displays binary-file size notice instead of raw bytes. | S | file read and document layout |
| Truncated file | `src/gui/app_files.odin:541` | done | `ui/app/pages/files/files_view.zig:192` Displays retained-vs-total size notice for truncated large files. | S | file read and document layout |
| Image document | `src/gui/app_files.odin:549` | done | `ui/app/pages/files/files_view.zig:192` Previews image files via `ImagePreview` (`ui/app/layouts/overlays/ImagePreview.zig:56`). | S | file read and document layout |
| Unreadable image | `src/gui/app_files.odin:554` | done | `ui/app/layouts/overlays/ImagePreview.zig:56` Shows decode-failure notice for unreadable images. | S | file read and document layout |
| Numbered source and syntax spans | `src/gui/app_files.odin:572` | done | `ui/app/pages/files/files_view.zig:192` Renders line-numbered source viewport with tree-sitter syntax highlighting. | S | file read and document layout |
| Select lines for prompt | `src/gui/app_files.odin:657` | done | `ui/app/pages/files/files_view.zig:192` Gutter range selection attaches source lines to the prompt. | S | file read and document layout |
| Find in document | `src/gui/app_files.odin:737` | done | `ui/app/pages/files/files_view.zig:12` Uses `DiffFind` (`ui/app/pages/diff/diff_find.zig:211`) for scoped document search with counts and prev/next/close. | S | file read and document layout |
| Drag text selection | `src/gui/app_files.odin:742` | done | `ui/app/pages/diff/diff_selection.zig:77` Supports drag text selection in document source. | S | file read and document layout |
| Double-click word | `src/gui/app_files.odin:755` | done | `ui/app/pages/files/files_view.zig:192` Double-click selects word in document source. | S | file read and document layout |
| Triple-click line | `src/gui/app_files.odin:751` | done | `ui/app/pages/files/files_view.zig:192` Triple-click selects whole line in document source. | S | file read and document layout |
| Cmd+C / Esc | `src/gui/app_files.odin:742` | done | `ui/app/app.zig:8301` `copy_selection` copies document selection on `Cmd+C`; Escape clears. | S | file read and document layout |
| Indent guides | `src/gui/app_files.odin:831` | done | `ui/app/pages/files/files_view.zig:1033` `draw_indent_guides` (`ui/app/pages/files/files_view.zig:1196`) paints vertical indentation guide lines in the source viewer. | S | file read and document layout |
| Mark matching identifiers | `src/gui/app_files.odin:848` | done | `ui/app/pages/files/files_view.zig:1050` `draw_ident_matches` (`ui/app/pages/files/files_view.zig:1266`) highlights occurrences of the caret/selected identifier in the source viewer. | S | file read and document layout |

### Chat images

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Collect chat images | `src/gui/app_images.odin:151` | done | `ui/app/services/ImagePipeline.zig:1` Collects and decodes user, tool, and assistant images off the UI thread (`ui/gui/ImageJobs.zig`). | S | image source and viewer |
| Show inline from image menu | `src/gui/app_images.odin:254` | done | `ui/app/layouts/overlays/ctx_menu.zig:430` Image context menu toggles inline thumbnail visibility. | S | image source and viewer |
| Hide inline (×) | `src/gui/app_images.odin:588` | done | `ui/app/pages/chat/timeline/timeline_layout.zig:534` Inline image cards provide dismiss/fold control. | S | image source and viewer |
| Unreadable thumbnail | `src/gui/app_images.odin:572` | done | `ui/app/services/ImagePipeline.zig:1` Displays decode-error label for unreadable inline thumbnails. | S | image source and viewer |
| Click image caption | `src/gui/app_images.odin:608` | done | `ui/app/layouts/overlays/ImagePreview.zig:56` Jumps to the image's source occurrence. | S | image source and viewer |
| Open image in tab | `src/gui/app_images.odin:277` | done | `ui/app/layouts/overlays/ctx_menu.zig:438` `Open in panel` opens the image in `ImagePreview` tabs (`ui/app/layouts/overlays/ImagePreview.zig:167`). | S | image source and viewer |
| Close image tab | `src/gui/app_images.odin:307` | done | `ui/app/layouts/overlays/ImagePreview.zig:177` `image_tab_close` closes the image tab and restores prior selection. | S | image source and viewer |
| Unreadable tab image | `src/gui/app_images.odin:618` | done | `ui/app/layouts/overlays/ImagePreview.zig:56` Shows fallback error when image bytes cannot be loaded. | S | image source and viewer |
| Zoom around pointer | `src/gui/app_images.odin:612` | done | `ui/app/layouts/overlays/ImagePreview.zig:68` Wheel zoom scales around the pointer. | S | image source and viewer |
| Drag to pan | `src/gui/app_images.odin:651` | done | `ui/app/layouts/overlays/ImagePreview.zig:56` Drag pans the zoomed image surface. | S | image source and viewer |
| Double-click to fit | `src/gui/app_images.odin:648` | done | `ui/app/layouts/overlays/ImagePreview.zig:119` Double-click resets zoom and pan to fit. | S | image source and viewer |
| Fit button | `src/gui/app_images.odin:677` | done | `ui/app/layouts/overlays/ImagePreview.zig:122` Fit toolbar button resets zoom and pan. | S | image source and viewer |
| Jump to source message | `src/gui/app_images.odin:690` | done | `ui/app/layouts/overlays/ImagePreview.zig:56` Clickable origin caption jumps back to the source message. | S | image source and viewer |

### Terminal

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open login shell per tab | `src/gui/app_term.odin:248` | done | `ui/gui/TerminalRuntime.zig:47` Spawns a login shell PTY per terminal tab via `Ctrl+\`` or `+` launcher. | L | PTY and VT grid |
| Close terminal | `src/gui/app_term.odin:84` | done | `ui/gui/TerminalRuntime.zig:28` Tears down the per-tab PTY on tab close. | S | PTY and VT grid |
| Run command in terminal | `src/gui/app_term.odin:98` | done | `ui/app/pages/chat/timeline/timeline_view.zig:1151` Opens a terminal tab and sends shell-fence command with Enter. | S | PTY and VT grid |
| Shell unavailable | `src/gui/app_term.odin:270` | done | `ui/app/pages/terminal/TerminalTabs.zig:508` Displays shell-start failure state when PTY launch fails. | S | PTY and VT grid |
| Resize terminal | `src/gui/app_term.odin:275` | done | `ui/gui/TerminalRuntime.zig:47` Propagates viewport cell dimensions to the PTY. | S | PTY and VT grid |
| Focus shell by click | `src/gui/app_term.odin:303` | done | `ui/app/pages/terminal/TerminalTabs.zig:330` Clicking the terminal viewport focuses shell key input. | S | PTY and VT grid |
| Yield input to overlays | `src/gui/app_term.odin:218` | done | `ui/app/pages/terminal/TerminalTabs.zig:330` Yields keyboard events whenever modal overlays or menus are active. | S | PTY and VT grid |
| Type into shell | `src/gui/app_term.odin:185` | done | `ui/app/pages/terminal/TerminalTabs.zig:330` Encodes UTF-8 text and modified keys to PTY bytes. | S | PTY and VT grid |
| Navigation and function keys | `src/gui/app_term.odin:223` | done | `ui/app/pages/terminal/TerminalTabs.zig:471` Encodes Escape, arrows, Home/End, PageUp/Down, and F1–F12 VT sequences. | S | PTY and VT grid |
| Paste | `src/gui/app_term.odin:201` | done | `ui/app/pages/terminal/TerminalTabs.zig:330` Forwards clipboard paste into the PTY. | S | PTY and VT grid |
| Cmd+C | `src/gui/app_term.odin:202` | done | `ui/app/pages/terminal/TerminalTabs.zig:330` Copies selected terminal grid cells on `Cmd+C`. | S | PTY and VT grid |
| Drag-select cells | `src/gui/app_term.odin:315` | done | `ui/app/pages/terminal/TerminalTabs.zig:330` Supports drag selection across terminal cells. | S | PTY and VT grid |
| Double-click word | `src/gui/app_term.odin:307` | done | `ui/app/pages/terminal/TerminalTabs.zig:330` Double-click selects word in terminal grid. | S | PTY and VT grid |
| Typing returns to prompt | `src/gui/app_term.odin:211` | done | `ui/app/pages/terminal/TerminalTabs.zig:330` Resets scrollback offset to bottom on key input. | S | PTY and VT grid |
| Wheel scrollback | `src/gui/app_term.odin:325` | done | `ui/app/pages/terminal/TerminalTabs.zig:330` Mouse wheel scrolls terminal scrollback history. | S | PTY and VT grid |
| Wheel in alternate screen | `src/gui/app_term.odin:331` | done | `ui/app/pages/terminal/TerminalTabs.zig:330` Forwards wheel or arrow sequences in alternate screen mode. | S | PTY and VT grid |
| Process exit | `src/gui/app_term.odin:342` | done | `ui/app/pages/terminal/TerminalTabs.zig:508` Retains grid and renders process exit status line. | S | PTY and VT grid |
| Paint terminal | `src/gui/app_term.odin:362` | done | `ui/app/pages/terminal/TerminalTabs.zig:508` Paints VT cell grid, ANSI/truecolor attributes, cursor, and search highlights. | S | PTY and VT grid |
| Terminal search (`Cmd+F`) | `ui/app/pages/terminal/TerminalTabs.zig:27` | done | `ui/app/pages/terminal/TerminalTabs.zig:386` `Cmd+F` opens scoped terminal find bar with match highlighting, count, and Prev/Next navigation across terminal scrollback (`ui/app/pages/terminal/TerminalTabs.zig:27`). | S | find index |

## Status, notifications and diagnostics

### Status row — contents and actions

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Format string | `src/gui/app_statusrow.odin:387` | done | `ui/app/layouts/status/status_format.zig:43` Parses format templates (`{ctx}`, `{tokens}`, `{cost}`, `{model}`, `{thinking}`, `{more}`, `{usage}`, `{fill}`, literals, and separators) rendered by `status.draw_format` (`ui/app/layouts/status/status.zig:903`). | M | status format |
| Context ring and counts | `src/gui/app_ctxmeter.odin:37` | done | `ui/app/layouts/status/status.zig:1314` `draw_context_ring` paints a proportional progress ring with percentage/used/window counts. | S | context paint |
| Click context | `src/gui/app_statusrow.odin:184` | done | `ui/app/layouts/status/status.zig:1118` Clicking the context ring opens `draw_context_popup` (`ui/app/layouts/status/status.zig:1142`) with breakdown and actions. | S | context popup |
| Compress | `src/gui/app_ctxmeter.odin:95` | done | `ui/app/layouts/status/status.zig:1142` Context popup offers Compress action (`Intent.compress` at `ui/app/app.zig:4416`). | S | compression intent |
| Compact now | `src/gui/app_ctxmeter.odin:107` | done | `ui/app/layouts/status/status.zig:1142` Context popup offers Compact now with busy/compacting guard (`compact_blocked` at `ui/app/layouts/status/status.zig:346`). | S | compaction intent |
| Input tokens | `src/gui/app_statusrow.odin:196` | done | `ui/app/layouts/status/status.zig:974` Formats positive input tokens with `↑`. | S | session stats |
| Output tokens | `src/gui/app_statusrow.odin:197` | done | `ui/app/layouts/status/status.zig:974` Formats positive output tokens with `↓`. | S | session stats |
| Cost | `src/gui/app_statusrow.odin:193` | done | `ui/app/layouts/status/status.zig:704` `draw_cost_part` and `draw_cost_popup` (`ui/app/layouts/status/status.zig:1363`) show cost breakdown, split bars, and estimates. | S | cost details |
| Cache read / write | `src/gui/app_statusrow.odin:199` | done | `ui/app/layouts/status/status.zig:340` Tracks and formats cache read/write token counts in status and cost popup. | S | cache token stats |
| Model in status | `src/gui/app_statusrow.odin:227` | done | `ui/app/layouts/status/status_format.zig:14` Supports `{model}` slot in the configurable status format. | S | status format |
| Thinking in status | `src/gui/app_statusrow.odin:230` | done | `ui/app/layouts/status/status_format.zig:7` Supports configurable thinking-level field in the status format. | S | status format |
| Skills button | `src/gui/app_statusrow.odin:244` | done | `ui/app/layouts/status/status.zig:1555` `draw_skills_chip` shows loaded count and toggles the Skills popup. | S | skills list |
| Open the status ellipsis menu | `src/gui/app_statusrow.odin:267` | done | `ui/app/layouts/status/status_more.zig:116` Status ellipsis opens `StatusMore` menu with keyboard and pointer support (`ui/app/layouts/status/status_more.zig:306`). | S | status menu |
| More → Skills | `src/gui/app_statusrow.odin:731` | done | `ui/app/layouts/status/status_more.zig:98` More bar opens Skills tab (`status_more.zig:306`) with empty-state tooltip. | S | More menu |
| More → Plugins | `src/gui/app_statusrow.odin:714` | done | `ui/app/layouts/status/status_more.zig:81` More bar opens Plugins/subscription popover (`plugins_open`). | S | More menu |
| More → Payload | `src/gui/app_statusrow.odin:727` | done | `ui/app/layouts/status/status_more.zig:101` `StatusMore` exposes Payload action opening the last-request payload inspector popover. | S | More menu |
| More → Profiler | `src/gui/app_statusrow.odin:723` | done | `ui/app/layouts/status/status_more.zig:104` `StatusMore` exposes Profiler action opening `ProfilerView` modal (`ui/app/pages/profiler/profiler_view.zig:285`). | S | More menu |
| Dismiss More | `src/gui/app_statusrow.odin:696` | done | `ui/app/layouts/status/status_more.zig:116` Dismisses More menu and popovers on Escape or outside click. | S | More menu |
| Extension status fields | `src/gui/app_statusrow.odin:279` | done | `ui/app/layouts/status/status_format.zig:7` Supports extension status slots in the status row. | M | extension slots |
| Right-click hide field | `src/gui/app_statusrow.odin:293` | done | `ui/app/pages/settings/SettingsPages.zig:770` Hidden status items persist and can be restored from Settings > Status bar (`draw_status_hidden`). | S | extension slots |
| Severity-colored status notice | `src/gui/app_statusrow.odin:300` | done | `ui/app/layouts/status/status.zig:903` Renders info, warning, and error notices with severity styling. | S | extension notices |
| Open build log from error | `src/gui/app_statusrow.odin:313` | done | `ui/app/services/Rebuild.zig:178` `log_link` and `open_log` open `<state>/build.log` from failed build error notice. | S | error metadata |
| Animate busy spinner while focused | `docs/design/zig-port/14-tui.md:407` | done | `ui/app/layouts/status/status.zig:903` Schedules spinner frames only while running and focused. | S | frame clock |

### More bar and popovers

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Plugins subscription setup | `src/gui/app_plugins.odin:35` | done | `ui/app/layouts/status/status_more.zig:99` Opens native subscription/provider setup from Plugins popover (`Choice.subscription`). | S | provider settings route |
| Last request payload | `src/gui/app_payload.odin:44` | done | `ui/app/layouts/status/status_more.zig:74` Last-request `PayloadSnapshot` popover renders segment breakdown. | M | last request segments |

### Usage row and provider popover

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Quota windows and balances | `src/gui/app_statusrow.odin:203` | done | `ui/app/pages/usage/usage_view.zig:162` Renders multi-window provider quota bars, stale fade, and balance warnings from live `ProviderUsage` (`ui/client/ProviderUsage.zig`). | M | quota feed |
| Direct ChatGPT management | `src/gui/app_usage.odin:90` | done | `ui/app/pages/usage/usage_view.zig:95` Links directly to provider usage management URL when available. | S | account source and URL opener |
| Hover, traverse gap, leave | `src/gui/app_usage.odin:421` | done | `ui/app/pages/usage/usage_view.zig:93` Keeps popover open across pointer traversal between chip and card and supports click pin. | S | popup layout |
| Refresh and reuse cache | `src/gui/app_usage.odin:450` | done | `ui/app/pages/usage/UsagePage.zig:233` Caches last-good snapshots per account/scope, refreshes on demand, and opens full Usage screen (`⇧⌘U`). | M | provider usage service |
| Usage detail | `src/gui/app_usage.odin:468` | done | `ui/app/pages/usage/usage_view.zig:185` Draws provider header, age, per-window meters, elapsed pace marker, reset countdown, and balance line. | M | normalized usage windows |
| Empty, stale and failed reads | `src/gui/app_usage.odin:247` | done | `ui/app/pages/usage/usage_view.zig:162` Displays stale last-good data on error, no-login/HTTP failure lines, and rate-limit retry countdowns. | M | error and retry timestamps |

### Desktop notifications

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Flash window until focused | `src/gui/app_dialogs.odin:525` | done | `ui/gui/window.zig:545` Calls `SDL_FlashWindow(r.window, SDL_FLASH_UNTIL_FOCUSED)` on alert triggers. | M | Desktop attention API |
| Send OS notification in system mode | `src/gui/app_dialogs.odin:531` | partial | `ui/app/layouts/overlays/dialogs.zig:462` `AlertState` computes `system_notify` actions and throttling; native OS notification banner dispatch is not yet wired in `ui/gui/`. | M | Desktop notification backend |
| Suppress alerts on initial observation | `src/gui/app_dialogs.odin:568` | done | `ui/app/layouts/overlays/dialogs.zig:462` Watcher suppresses alerts on initial session state observation. | S | Per-session watcher |
| Announce newly requested input | `src/gui/app_dialogs.odin:603` | done | `ui/app/layouts/overlays/dialogs.zig:504` Emits `AlertNotice` with dialog title and project when a new request arrives. | S | Per-session watcher |
| Announce failure immediately | `src/gui/app_dialogs.odin:604` | done | `ui/app/layouts/overlays/dialogs.zig:536` Announces session failure transitions immediately. | S | Per-session watcher |
| Announce completed run once after grace period | `src/gui/app_dialogs.odin:581` | done | `ui/app/layouts/overlays/dialogs.zig:416` Schedules delayed completion alert after `NOTIFY_DONE_MS = 2000`. | M | Per-session watcher |
| Cancel completion notice when work resumes | `src/gui/app_dialogs.odin:584` | done | `ui/app/layouts/overlays/dialogs.zig:397` Cancels pending `done_at` timer when work resumes before grace expiry. | S | Completion timer |
| Suppress completion alert for stop or agent exit | `src/gui/app_dialogs.odin:572` | done | `ui/app/layouts/overlays/dialogs.zig:397` Filters stop and agent-exit transitions from completion notifications. | S | Per-session watcher |

### Notifications — toasts

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Stack notices; evict oldest at capacity | `src/gui/app_toasts.odin:75` | done | `ui/app/layouts/shell/toasts.zig:25` Bounds stack to `TOAST_MAX = 4` and evicts oldest entry. | S | none |
| Expire error toast | `src/gui/app_toasts.odin:89` | done | `ui/app/layouts/shell/toasts.zig:27` Expires error toasts after `ERROR_MS = 8000`. | S | Frame clock |
| Repeat same error | `src/gui/app_toasts.odin:90` | done | `ui/app/layouts/shell/toasts.zig:262` Keeps place and extends deadline on repeated matching error. | S | Toast queue |
| Hold stack while hovered | `src/gui/app_toasts.odin:167` | done | `ui/app/layouts/shell/toasts.zig:37` Holds toast expiry (`HOLD_MS = 1500`) while hovered. | S | Pointer hit testing |
| Copy error and acknowledge copy | `src/gui/app_toasts.odin:206` | done | `ui/app/layouts/shell/toasts.zig:669` Copies error text with timed `Copied` acknowledgment. | S | Clipboard |
| Dismiss an individual toast | `src/gui/app_toasts.odin:199` | done | `ui/app/layouts/shell/toasts.zig:692` Routes close button (`toast_x`) to removal by index. | S | none |
| Informational toast without an action | `src/gui/app_toasts.odin:103` | done | `ui/app/layouts/shell/toasts.zig:59` Info/warning notices render close button without an action. | S | Info kind |
| Notify at launch about unseen crashes | `src/gui/app_toasts.odin:108` | done | `ui/gui/main.zig:757` `scan_startup_crashes` (`ui/gui/main.zig:899`) scans `<state>/crashes` and calls `toasts.push_crash_notice` (`ui/app/layouts/shell/toasts.zig:306`). | M | Crash-log discovery |
| Open Storage from disk warning | `src/gui/app_toasts.odin:139` | done | `ui/app/layouts/shell/toasts.zig:81` `UndoKind.open_storage` opens Settings > Storage from low-disk toast. | M | Storage screen |
| Undo hiding a session | `src/gui/app_toasts.odin:123` | done | `ui/app/layouts/shell/toasts.zig:74` `UndoKind` un-hides a hidden session from its undo toast. | M | Sidebar session visibility |
| Undo trashing a session | `src/gui/app_toasts.odin:124` | done | `ui/app/layouts/shell/toasts.zig:74` `UndoKind` restores a trashed session from its undo toast. | M | Session trash |
| Undo hiding a project | `src/gui/app_toasts.odin:125` | done | `ui/app/layouts/shell/toasts.zig:74` `UndoKind` restores a hidden project from its undo toast. | M | Hidden projects |
| Reopen closed session from toast | `src/gui/app_toasts.odin:132` | done | `ui/app/layouts/shell/toasts.zig:395` Retains closed session title/ID and reopens from undo toast. | M | Session reopen |
| Cmd+Z invokes latest eligible undo | `src/gui/app_toasts.odin:146` | done | `ui/app/app.zig:3520` `handle_undo_key` invokes the latest eligible toast undo when no text editor consumes `Cmd+Z`. | S | Undo actions |
| Produce low-space toast from live disk observations | `src/gui/app_disk.odin:23` | done | `ui/app/layouts/status/status.zig:384` Live periodic `statvfs` disk-space poll (`ui/app/app.zig:4336`) feeds `app.toasts.observe_disk` alongside fixture override. | M | Host free-space sampler |
| Route live errors to the toast stack | `src/gui/app_toasts.odin:81` | done | `ui/app/layouts/shell/toasts.zig:262` Routes fresh live session errors to copyable toasts and records them in `HISTORY_MAX = 20`. | S | Error event routing |
| Warn when a run loses its prompt cache | `src/gui/app_spend_watch.odin:47` | done | `ui/app/layouts/shell/toasts.zig:286` `push_cache_loss` alerts on repeated prompt-cache rewrites. | M | cache history |
| Warn about a worker cost outlier | `src/gui/app_spend_watch.odin:69` | done | `ui/app/state/spend_watch.zig:70` `SpendWatch.scan` compares subagent costs against peer median (`OUTLIER_X = 3`) and posts 30 s toast. | M | worker costs |
| Warn when weekly quota will run out before reset | `src/gui/app_spend_watch.odin:83` | done | `ui/app/app.zig:3950` Consumes `usage.take_burn_alert()` and posts weekly quota burn-rate warning toast. | S | quota windows |
| Notify about an available release | `src/gui/app_update.odin:55` | partial | `ui/app/pages/settings/SettingsPages.zig:868` Update-check setting and URL exist in Settings > Advanced; automatic background release-check toast is not yet wired. | S | update endpoint |

### Notifications — gating and toast details

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Suppress foreground alerts while the current session is visible | `src/gui/app_dialogs.odin:524` | done | `ui/app/layouts/overlays/dialogs.zig:536` Suppresses foreground alerts when the notifying session is focused and visible. | S | Desktop alert watcher |
| Rate-limit system notifications to one per second | `src/gui/app_dialogs.odin:526` | done | `ui/app/layouts/overlays/dialogs.zig:493` Enforces `ALERT_THROTTLE_MS = 1000` minimum interval between system notifications. | S | Desktop alert watcher |
| Keep toast stack clear of input controls | `src/gui/app_toasts.odin:175` | done | `ui/app/layouts/shell/toasts.zig:669` Offsets toast stack above composer/footer controls. | S | Layout bounds |
| Read full clipped error on hover | `src/gui/app_toasts.odin:209` | done | `ui/app/layouts/shell/toasts.zig:669` Attaches full toast text tooltip above clipped toast cards. | S | Tooltip |
| Identify dismiss button on hover | `src/gui/app_toasts.odin:197` | done | `ui/app/layouts/shell/toasts.zig:692` Attaches `Dismiss` tooltip to `toast_x`. | S | Tooltip |

### Profiler: modal

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Modal access | `src/gui/app_profiler.odin:462` | done | `ui/app/pages/profiler/profiler_view.zig:285` `ProfilerView.open_modal` opens the Session Profiler modal from More → Profiler. | M | profiler snapshot |
| Refresh | `src/gui/app_profiler.odin:495` | done | `ui/app/pages/profiler/profiler_view.zig:300` `ProfilerView.refresh` recomputes the profiler snapshot from live session data. | M | profiler snapshot |
| Live | `src/gui/app_profiler.odin:501` | done | `ui/app/pages/profiler/profiler_view.zig:307` `maybe_live_refresh` auto-refreshes when `profiler_live` is enabled (`ui/app/state/state.zig:195`). | M | profiler snapshot |
| Fit | `src/gui/app_profiler.odin:511` | done | `ui/app/pages/profiler/profiler_view.zig:322` `ProfilerView.fit` resets zoom level and turn-range brush to full session extent. | M | profiler snapshot |
| Loading, source notes and empty | `src/gui/app_profiler.odin:520` | done | `ui/app/pages/profiler/profiler_view.zig:250` Renders empty/loading states and session/model metadata in `ProfilerView.draw`. | M | profiler snapshot |
| Summary tiles | `src/gui/app_profiler.odin:603` | done | `ui/app/pages/profiler/profiler_view.zig:580` `draw_kpis` renders KPI summary tiles (turns, tools, subagents, errors, context, elapsed). | M | profiler snapshot |

### Profiler: timeline and details

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Turn strip | `src/gui/app_profiler.odin:680` | done | `ui/app/pages/profiler/profiler_view.zig:620` `draw_turn_strip` renders interactive turn-range brush strip. | M | profiler timeline |
| Zoom and pan | `src/gui/app_profiler.odin:555` | done | `ui/app/pages/profiler/profiler_view.zig:334` `zoom_in`, `zoom_out`, and `pan_offset` zoom and pan the profiler timeline window. | M | profiler timeline |
| Inspect time and zones | `src/gui/app_profiler.odin:579` | done | `ui/app/pages/profiler/profiler_view.zig:672` Clickable zones update `selected_zone` and show timing/status details. | M | profiler timeline |
| Lane tree | `src/gui/app_profiler.odin:799` | done | `ui/app/pages/profiler/profiler_view.zig:672` Main and subagent `Lane` hierarchy rendered in `draw_timeline_tab`. | M | profiler timeline |
| Plan, turn and tool zones | `src/gui/app_profiler.odin:850` | done | `ui/app/pages/profiler/profiler_view.zig:81` `ZoneKind` renders turn, tool, command, plan, compaction, subagent, and notice zones. | M | profiler timeline |
| Context plot | `src/gui/app_profiler.odin:912` | done | `ui/app/pages/profiler/profiler_view.zig:781` `draw_context_plot` plots per-turn context token growth. | M | profiler timeline |
| Statistics tabs | `src/gui/app_profiler.odin:990` | done | `ui/app/pages/profiler/profiler_view.zig:31` `Tab` enum switches between Timeline, Tools, Runs, and Audit tabs. | M | profiler timeline |
| Sort and scroll | `src/gui/app_profiler.odin:1028` | done | `ui/app/pages/profiler/profiler_view.zig:56` `ToolSort` sorts tool statistics by calls, errors, share, or name with scrollable tables. | M | profiler timeline |
| Tool highlight | `src/gui/app_profiler.odin:1070` | done | `ui/app/pages/profiler/profiler_view.zig:394` `set_highlighted_tool` highlights matching tool zones across lanes. | M | profiler timeline |
| Focus run | `src/gui/app_profiler.odin:1073` | done | `ui/app/pages/profiler/profiler_view.zig:408` `set_focused_run` and `Action.focus_run` focus a specific subagent run. | M | profiler timeline |
| Zone detail | `src/gui/app_profiler.odin:1119` | done | `ui/app/pages/profiler/profiler_view.zig:849` `draw_zone_detail` displays selected zone metadata, args summary, and output summary. | M | profiler timeline |
| Audit | `src/gui/app_profiler.odin:1148` | done | `ui/app/pages/profiler/profiler_view.zig:1039` `draw_audit_tab` surfaces repeat-read, error-burst, context-spike, and zero-progress findings. | M | profiler timeline |

## Settings

### Settings — navigation and reset

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Select a settings page | `src/gui/app_settings_nav.odin:336` | done | `ui/app/pages/settings/settings_index.zig:25` Grouped Settings page rail (`SettingsPage.RAIL_WIDTH` / narrow icon rail at `ui/app/pages/settings/settings_window.zig:196`). | M | Page registry |
| Focus search with / | `src/gui/app_settings_nav.odin:237` | done | `ui/app/pages/settings/settings_window.zig:455` `/` focuses the Settings navigation search field. | S | Navigation search |
| Tab to navigation search | `src/gui/app_settings_nav.odin:291` | done | `ui/app/pages/settings/settings_window.zig:455` Settings search field participates in modal Tab order. | S | Focus order |
| Search page, section and row titles | `src/gui/app_settings_nav.odin:222` | done | `ui/app/pages/settings/settings_index.zig:164` Indexes page, section, and row titles for instant filtering. | M | Settings index |
| Move among search results with Down/Up | `src/gui/app_settings_nav.odin:253` | done | `ui/app/pages/settings/settings_window.zig:455` Down/Up step through filtered Settings search results. | S | Settings index |
| Enter or click a result to jump to its row | `src/gui/app_settings_nav.odin:256` | done | `ui/app/pages/settings/settings_window.zig:410` `open_page_row` switches page, scrolls to row, and flashes highlight (`set_flash` at `ui/app/pages/settings/settings_window.zig:417`). | M | Row anchors |
| Hover clipped result to see full title and page | `src/gui/app_settings_nav.odin:309` | done | `ui/app/pages/settings/settings_window.zig:455` Displays full title and page attribution tooltip on hover. | S | Settings index |
| No search hits | `src/gui/app_settings_nav.odin:298` | done | `ui/app/pages/settings/settings_window.zig:455` Renders explicit empty search-results state. | S | Settings index |
| Escape clears query, then releases search focus | `src/gui/app_settings_nav.odin:244` | done | `ui/app/pages/settings/settings_window.zig:455` Escape clears active search text before releasing focus or closing Settings. | S | Search focus |
| Close settings by button | `src/gui/app_settings.odin:311` | done | `ui/app/pages/settings/settings_window.zig:65` Header provides explicit Close button (and `Cmd+,` / Escape close). | S | Settings shell |
| Escape closes nested selector before Settings | `src/gui/app_settings.odin:269` | done | `ui/app/pages/settings/settings_window.zig:455` Nested dropdowns/popovers consume Escape before closing Settings. | S | Settings shell |
| Yield settings to an incoming agent dialog | `src/gui/app_settings.odin:260` | done | `ui/app/app.zig:4008` Yields Settings focus/modal to incoming approval or structured-ask requests. | S | Modal arbitration |
| Reset one modified row to default | `src/gui/app_settings.odin:128` | done | `ui/app/pages/settings/settings_controls.zig:1` Modified settings rows show per-row reset control. | M | Defaults and scope |
| Offer restore only when settings differ | `src/gui/app_settings.odin:310` | done | `ui/app/pages/settings/settings_window.zig:97` `settings_restore` offers Restore defaults when settings diverge from defaults. | M | Default diff |
| Preview what Restore will change | `src/gui/app_settings_nav.odin:450` | done | `ui/app/pages/settings/settings_window.zig:242` Restore confirmation bar lists what will be reset. | S | Default diff |
| Cancel restore (button or Escape) | `src/gui/app_settings_nav.odin:452` | done | `ui/app/pages/settings/settings_window.zig:242` Cancels Restore confirmation on Cancel button or Escape. | S | Restore dialog |
| Confirm restore defaults | `src/gui/app_settings_nav.odin:453` | done | `ui/app/pages/settings/settings_window.zig:240` Executes batch reset of modified settings to defaults. | M | Scoped writes |
| Show Settings in the whole window | `src/gui/app_settings.odin:311` | done | `ui/app/pages/settings/settings_window.zig:151` Opens resizable Settings modal/window (`Cmd+,`, `app.open_settings_window` at `ui/app/app.zig:7014`) with persisted size and Default size reset. | L | settings shell |

### Settings — page state

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Resume each page at its last scroll position | `src/gui/app_settings.odin:349` | done | `ui/app/pages/settings/settings_window.zig:455` Retains per-page scroll offsets while switching Settings pages. | S | Page state |
| Keep last valid settings and surface a malformed external edit once | `src/gui/app_settings_file.odin:116` | partial | `ui/gui/persistence.zig:46` Falls back cleanly on corrupt/unreadable client state without crashing; no once-per-edit diagnostic banner for malformed external global config edits. | M | Host settings diagnostics |

### Settings — fields and narrow layout

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Stack controls beneath long labels at narrow widths | `src/gui/app_settings.odin:57` | done | `ui/app/pages/settings/settings_window.zig:183` Detects narrow widths (`panel.width < m.side_panel_frame_min`) and stacks responsive controls (`ui/ymui/kit/settings_row.zig`). | S | Settings page layout |
| Reveal a clipped row title on hover | `src/gui/app_settings.odin:79` | done | `ui/ymui/kit/settings_row.zig:1` Shows tooltip for clipped Settings row titles on hover. | S | Settings page layout |
| Activate a focused choice field and filter its options | `src/gui/app_settings.odin:216` | done | `ui/ymui/kit/select.zig:106` Tab-reachable `Select` control supports filterable option menus (`ui/ymui/kit/select.zig:119`). | S | Choice field |
| Keep open selector on screen, flipping above its field if needed | `src/gui/app_settings.odin:242` | done | `ui/ymui/kit/popover.zig:97` Anchored popovers flip above/below and clamp to window bounds. | S | Choice field |
| Drop a selector when its field leaves the layout | `src/gui/app_settings.odin:235` | done | `ui/ymui/kit/popover.zig:97` Closes open anchored selectors when their anchor disappears. | S | Choice field |

### Settings — General

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Choose launch folder or Git root for next launch | `src/gui/app_settings.odin:405` | done | `ui/app/pages/settings/SettingsPages.zig:260` `draw_general` configures startup folder / Git root preference. | M | Launch preference |
| Prefer codemode | `src/gui/app_settings.odin:409` | done | `ui/app/pages/settings/SettingsPages.zig:260` General page toggle with per-row reset. | S | Settings shell |
| Streamed codemode | `src/gui/app_settings.odin:415` | done | `ui/app/pages/settings/SettingsPages.zig:260` General page selector (`on`/`reads`/`off`) with env-override note and reset. | S | Settings shell |
| Select off, flash or system notifications | `src/gui/app_settings.odin:421` | done | `ui/app/pages/settings/SettingsPages.zig:260` General page notification mode selector (`off`/`flash`/`system`). | M | Desktop notifications |
| Choose off/on/prefer for asking questions | `src/gui/app_settings.odin:426` | done | `ui/app/pages/settings/SettingsPages.zig:260` General page structured-ask preference selector. | S | Ask preference |
| Set default thinking level | `src/gui/app_thinking_levels.odin:114` | done | `ui/app/pages/settings/settings_window.zig:269` `draw_general_thinking` configures global default thinking level with reset. | S | Scoped defaults |
| Choose search tool | `src/gui/app_search.odin:129` | done | `ui/app/pages/settings/SettingsPages.zig:260` General page search tool selector (`fff`/`rg`/`builtin`) alongside `settings_fff`. | S | Settings shell |
| Display search library version and installed/shipped/missing source | `src/gui/app_search.odin:142` | done | `ui/app/pages/settings/settings_fff.zig:89` Displays fff library version and installed/shipped/missing provenance. | M | Search library probe |
| Check for new search library | `src/gui/app_search.odin:145` | done | `ui/app/pages/settings/settings_fff.zig:14` `.check` command queries latest release with busy guard (`ui/app/pages/settings/settings_fff_link.zig`). | M | Release lookup |
| Install available search library | `src/gui/app_search.odin:144` | done | `ui/app/pages/settings/settings_fff.zig:14` `.install` command installs available fff release. | M | Installer |
| Restore previous library | `src/gui/app_search.odin:148` | done | `ui/app/pages/settings/settings_fff.zig:14` `.previous` command rolls back to previous fff library. | M | Installed version history |
| Show release lookup or install error | `src/gui/app_search.odin:105` | done | `ui/app/pages/settings/settings_fff.zig:69` Displays lookup or install error reason. | S | Installer result |
| Show no release found | `src/gui/app_search.odin:106` | done | `ui/app/pages/settings/settings_fff.zig:89` Displays empty release state when none found. | S | Release lookup |
| Display current versus available release | `src/gui/app_search.odin:110` | done | `ui/app/pages/settings/settings_fff.zig:89` Compares current installed version against available release. | S | Release lookup |
| Warn about nightly release | `src/gui/app_search.odin:150` | done | `ui/app/pages/settings/settings_fff.zig:152` Displays explicit nightly-builds notice (`state.nightly`). | S | Release metadata |

### Settings — Appearance

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Choose comfortable, wide or full chat width | `src/gui/app_settings.odin:440` | done | `ui/app/pages/settings/SettingsPages.zig:340` `draw_appearance_layout` configures comfortable/wide/full chat width. | S | Settings page |
| Show or hide timeline outline | `src/gui/app_settings.odin:444` | done | `ui/app/pages/settings/SettingsPages.zig:340` Toggles timeline message rail/outline visibility. | S | Settings page |
| Adjust interface scale in 5% steps | `src/gui/app_settings.odin:450` | done | `ui/app/pages/settings/SettingsPages.zig:378` `draw_appearance_scale` steps live UI scale in 5% increments. | S | Settings page |
| Adjust contrast in 10% steps | `src/gui/app_settings.odin:454` | done | `ui/app/pages/settings/SettingsPages.zig:378` Steps live contrast in 10% increments. | S | Settings page |
| Reduce motion | `src/gui/app_settings.odin:458` | done | `ui/app/pages/settings/settings_window.zig:1355` Live reduce-motion toggle disables shimmer and pulsing animations immediately. | S | Settings page |
| Choose interface theme | `src/gui/app_themes.odin:152` | done | `ui/app/pages/settings/settings_themes.zig:71` Selects built-in or user file interface themes (`ui/app/pages/settings/WindowThemes.zig`). | M | Theme catalog |
| Choose independent code theme | `src/gui/app_themes.odin:153` | done | `ui/app/pages/settings/settings_themes.zig:71` Selects independent syntax/code theme. | M | Theme catalog |
| Report a missing saved theme | `src/gui/app_themes.odin:133` | done | `ui/app/pages/settings/settings_themes.zig:71` Reports missing saved theme name alongside fallback. | M | Theme catalog |
| Show theme directory | `src/gui/app_themes.odin:155` | done | `ui/app/pages/settings/settings_themes.zig:71` Displays user theme directory path. | M | Theme catalog |
| Reload theme files | `src/gui/app_themes.odin:159` | done | `ui/app/pages/settings/settings_themes.zig:91` Reload button rescans theme files with `reload_pending` state. | M | Theme catalog |
| Show invalid theme diagnostics | `src/gui/app_themes.odin:164` | done | `ui/app/pages/settings/settings_themes.zig:132` Renders invalid theme file/line/column/field diagnostics. | M | Theme catalog |
| Choose UI font family or system default | `src/gui/app_fonts.odin:39` | done | `ui/app/pages/settings/FontSettings.zig:155` Selects system UI font family from discovered catalog or System default. | S | Font preferences |
| Step UI font size | `src/gui/app_fonts.odin:45` | done | `ui/app/pages/settings/FontSettings.zig:155` Steps independent UI font size live. | S | Font preferences |
| Choose fixed-width code family or system mono | `src/gui/app_fonts.odin:49` | done | `ui/app/pages/settings/FontSettings.zig:155` Selects monospace code font family or System mono. | S | Font preferences |
| Step code font size | `src/gui/app_fonts.odin:55` | done | `ui/app/pages/settings/FontSettings.zig:155` Steps independent code font size live. | S | Font preferences |
| Warn when a saved font cannot be found | `src/gui/app_fonts.odin:96` | done | `ui/app/pages/settings/FontSettings.zig:78` `found` tracks font lookup and warns when falling back. | S | Font preferences |
| Scale all spacing | `src/gui/app_spacing.odin:67` | done | `ui/app/pages/settings/spacing_settings.zig:23` Scales all spacing via slider (`ui/ymui/slider.zig:88`). | S | Layout metrics |
| Adjust message gap | `src/gui/app_spacing.odin:50` | done | `ui/app/pages/settings/spacing_settings.zig:23` Steps message gap live. | S | Layout metrics |
| Adjust reply gap | `src/gui/app_spacing.odin:52` | done | `ui/app/pages/settings/spacing_settings.zig:23` Steps reply gap live. | S | Layout metrics |
| Adjust run gap | `src/gui/app_spacing.odin:53` | done | `ui/app/pages/settings/spacing_settings.zig:23` Steps run gap live. | S | Layout metrics |
| Adjust tool-row gap | `src/gui/app_spacing.odin:54` | done | `ui/app/pages/settings/spacing_settings.zig:23` Steps tool-row gap live. | S | Layout metrics |
| Adjust notice gap | `src/gui/app_spacing.odin:55` | done | `ui/app/pages/settings/spacing_settings.zig:23` Steps notice gap live. | S | Layout metrics |
| Adjust queue gap | `src/gui/app_spacing.odin:56` | done | `ui/app/pages/settings/spacing_settings.zig:23` Steps queue gap live. | S | Layout metrics |
| Adjust worker row height | `src/gui/app_spacing.odin:81` | done | `ui/app/pages/settings/spacing_settings.zig:23` Steps subagent row height live. | S | Layout metrics |

### Settings — Chat

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Change default image folding | `src/gui/app_settings.odin:470` | done | `ui/app/pages/settings/SettingsPages.zig:429` `draw_chat` toggles default image folding and resets per-item overrides. | S | Settings page |
| Change default line wrapping | `src/gui/app_settings.odin:476` | done | `ui/app/pages/settings/SettingsPages.zig:429` Configures default code/output wrapping. | S | Settings page |
| Reverse tab wheel direction | `src/gui/app_settings.odin:482` | done | `ui/app/pages/settings/SettingsPages.zig:429` Toggles tab-strip horizontal wheel direction. | S | Settings page |
| Place worker bar above or below | `src/gui/app_settings.odin:485` | done | `ui/app/pages/settings/SettingsPages.zig:429` Toggles `subagent_bar_bottom` placement (`ui/app/app.zig:3155`). | S | Settings page |
| Choose Enter or Cmd+Enter to send | `src/gui/app_settings.odin:490` | done | `ui/app/pages/settings/SettingsPages.zig:429` Configures `SendKey` (`enter` vs `cmd_enter`). | S | Settings page |
| Edit a trigger symbol | `src/gui/app_settings.odin:505` | done | `ui/app/pages/settings/SettingsPages.zig:188` `set_trigger_symbol` edits composer trigger symbols. | S | Settings page |
| Map trigger to off, files, commands, skills or shell | `src/gui/app_settings.odin:509` | done | `ui/app/pages/settings/SettingsPages.zig:429` Maps trigger symbols to off/files/commands/skills (shell trigger option removed with GUI shell lines in `bfe7b1fd0`). | S | Settings page |
| Flag invalid trigger symbols | `src/gui/app_settings.odin:515` | done | `ui/app/pages/settings/SettingsPages.zig:177` `parse_trigger_symbol` validates trigger codepoints and flags invalid/duplicate entries. | S | Settings page |
| Restore default triggers | `src/gui/app_settings.odin:520` | done | `ui/app/pages/settings/SettingsPages.zig:158` `reset_triggers` restores default trigger bindings. | S | Settings page |

### Settings — Keyboard

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Look up general keyboard shortcuts | `src/gui/app_settings_nav.odin:475` | done | `ui/app/pages/settings/settings_keyboard.zig:68` Renders general shortcut reference with platform keycaps. | S | Settings page |
| Look up session shortcuts (including Cmd+N and Cmd+Shift+T for btw) | `src/gui/app_settings_nav.odin:476` | done | `ui/app/pages/settings/settings_keyboard.zig:68` Lists session and `/btw` shortcuts with keycaps. | S | Settings page |
| Look up current send, steer and newline bindings | `src/gui/app_settings_nav.odin:467` | done | `ui/app/pages/settings/settings_keyboard.zig:93` Dynamically updates Send, Steer, and New line keycaps from `SendKey`. | S | Settings page |

### Settings — Status Bar

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Edit default status format | `src/gui/app_statusrow.odin:541` | done | `ui/app/pages/settings/status_format_setting.zig:62` Edits default status-row format template. | M | Format grammar |
| Set project format or inherit | `src/gui/app_statusrow.odin:585` | done | `ui/app/pages/settings/status_format_setting.zig:62` Sets project-scoped status format or inherits default. | M | Scoped format |
| Set model format or inherit | `src/gui/app_statusrow.odin:587` | done | `ui/app/pages/settings/status_format_setting.zig:62` Sets model-scoped status format or inherits. | M | Scoped format |
| Explain why model field is unavailable | `src/gui/app_statusrow.odin:589` | done | `ui/app/pages/settings/status_format_setting.zig:62` Displays hint when no model is selected. | S | Format editor |
| Reject invalid format without replacing saved value | `src/gui/app_statusrow.odin:516` | done | `ui/app/pages/settings/status_format_setting.zig:62` Validates format string before committing. | M | Format grammar |
| Preview last-focused or effective format | `src/gui/app_statusrow.odin:549` | done | `ui/app/pages/settings/status_format_setting.zig:62` Previews live format via `status.draw_format`. | M | Format renderer |
| Show empty preview placeholder | `src/gui/app_statusrow.odin:551` | done | `ui/app/pages/settings/status_format_setting.zig:62` Renders empty preview placeholder when template renders nothing. | S | Format preview |
| Insert a field into the last-focused editor | `src/gui/app_statusrow.odin:570` | done | `ui/app/pages/settings/status_format_setting.zig:62` Clickable token pills insert fields into the active format editor. | S | Format editor |
| Remove another project’s saved override | `src/gui/app_statusrow.odin:586` | done | `ui/app/pages/settings/status_format_setting.zig:62` Lists and removes saved project overrides. | S | Scoped format |
| Remove another model’s saved override | `src/gui/app_statusrow.odin:590` | done | `ui/app/pages/settings/status_format_setting.zig:62` Lists and removes saved model overrides. | S | Scoped format |
| Restore a hidden status item | `src/gui/app_settings.odin:612` | done | `ui/app/pages/settings/SettingsPages.zig:770` `draw_status_hidden` lists hidden items with Show buttons. | S | Visibility preferences |
| No hidden status items | `src/gui/app_settings.odin:607` | done | `ui/app/pages/settings/SettingsPages.zig:770` Shows empty-state text when no status items are hidden. | S | Visibility preferences |

### Settings — Context

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Compact at | `src/gui/app_context_settings.odin:45` | done | `ui/app/pages/settings/settings_index.zig:38` Context page configures compaction threshold with reset to model default. | S | compaction policy |
| Keep after compaction | `src/gui/app_context_settings.odin:49` | done | `ui/app/pages/settings/settings_index.zig:38` Context page configures post-compaction token retention with reset. | S | compaction policy |

### Settings — Providers

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Connected / Add groups, credential location note, none connected / all connected | `src/gui/app_providers.odin:666` | done | `ui/app/pages/settings/settings_providers.zig:774` Groups providers into Connected / Add with credential location note and empty states. | M | Provider inventory |
| Source/status: unknown/loading, account plan/email, shell variable, saved token/key/grant or custom names | `src/gui/app_providers.odin:685` | done | `ui/app/pages/settings/settings_providers.zig:81` Shows `ProvAuth` provenance (login, shell env, saved file), plan/email, and custom provider names. | M | Redacted account status |
| Connect or manage a provider | `src/gui/app_providers.odin:705` | done | `ui/app/pages/settings/settings_providers.zig:774` Opens provider detail/configuration form. | M | Forms, secret input |
| Back out of the provider form | `src/gui/app_providers.odin:705` | done | `ui/app/pages/settings/settings_providers.zig:774` Back button / Escape returns to provider list. | M | Forms, secret input |
| Tab between credential fields without exposing secrets | `src/gui/app_providers.odin:705` | done | `ui/app/pages/settings/settings_providers.zig:774` Masked credential inputs support Tab focus traversal. | M | Forms, secret input |
| Refresh models for connected OpenAI API, ChatGPT, Codex and both Z.ai endpoints; in-flight label and retry | `src/gui/app_providers.odin:755` | done | `ui/app/pages/settings/settings_providers.zig:84` Per-provider model refresh with in-flight status and retry. | M | Host discovery |
| Z.ai API vs Coding Plan keys; unavailable discovery warning, published GLM fallback/plan caveat | `src/gui/app_provider_catalogs.odin:28` | done | `ui/app/pages/settings/settings_providers.zig:774` Distinguishes Z.ai API vs Coding Plan endpoints with fallback caveats. | S | Discovery status |
| Inspect Claude Code login or missing CLI | `src/gui/app_providers.odin:765` | done | `ui/app/pages/settings/settings_providers.zig:120` `ClaudeLoginState` inspects Claude Code login method/email and missing CLI. | M | Host CLI status, terminal, clipboard |
| Run the token setup command | `src/gui/app_providers.odin:765` | done | `ui/app/pages/settings/settings_providers.zig:774` Runs Claude token setup command flow. | M | Host CLI status, terminal, clipboard |
| Copy the token setup command | `src/gui/app_providers.odin:765` | done | `ui/app/pages/settings/settings_providers.zig:774` Copies token setup command to clipboard. | M | Host CLI status, terminal, clipboard |
| Verify and save a Claude Code token | `src/gui/app_providers.odin:776` | done | `ui/app/pages/settings/settings_providers.zig:774` Verifies and saves Claude token credential. | M | Credential verification |
| Remove a saved Claude Code token | `src/gui/app_providers.odin:776` | done | `ui/app/pages/settings/settings_providers.zig:774` Removes saved Claude token credential. | M | Credential verification |
| Native Claude subscription: recognize subscription login (not API login), or paste token; account catalog with fallback, discard stale-account result | `src/gui/app_providers.odin:355` | done | `ui/app/pages/settings/settings_providers.zig:19` Handles `native_subscription` recognition, token paste, account catalog fallback, and stale-result rejection. | M | Host account identity, catalog |

### Settings — Providers: connection flows

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Start ChatGPT browser sign-in | `src/gui/app_providers.odin:790` | done | `ui/app/pages/settings/settings_providers.zig:84` Starts ChatGPT browser OAuth flow. | L | Host authorization jobs, browser |
| Start Codex browser sign-in | `src/gui/app_providers.odin:790` | done | `ui/app/pages/settings/settings_providers.zig:84` Starts Codex browser OAuth flow. | L | Host authorization jobs, browser |
| Cancel an in-flight sign-in | `src/gui/app_providers.odin:790` | done | `ui/app/pages/settings/settings_providers.zig:84` Cancels active OAuth sign-in flow. | L | Host authorization jobs, browser |
| Sign out a saved grant | `src/gui/app_providers.odin:790` | done | `ui/app/pages/settings/settings_providers.zig:84` Signs out and removes saved OAuth grant. | L | Host authorization jobs, browser |
| OAuth callback port busy, invalid callback, denial/state mismatch, timeout, exchange/no-token error; signed-in confirmation | `src/gui/app_providers.odin:191` | done | `ui/app/pages/settings/settings_providers.zig:774` Surfaces OAuth callback, state, timeout, exchange, and signed-in results. | M | OAuth job results |
| Expiring grants: independent refresh, re-read on success; show reconnect message on failure | `src/gui/app_providers.odin:381` | done | `ui/app/pages/settings/settings_providers.zig:66` Refreshes expiring grants on `PROV_CHECK_MS` and shows reconnect prompt on failure. | M | Grant lifecycle |
| Verify and save a provider key | `src/gui/app_providers.odin:814` | done | `ui/app/pages/settings/settings_providers.zig:84` Verifies provider API key before saving. | M | Credential service |
| Save a provider key without verification | `src/gui/app_providers.odin:814` | done | `ui/app/pages/settings/settings_providers.zig:84` Allows saving provider API key without online verification. | M | Credential service |
| Remove a saved provider key | `src/gui/app_providers.odin:814` | done | `ui/app/pages/settings/settings_providers.zig:84` Removes saved provider key. | M | Credential service |
| Test and save a custom endpoint | `src/gui/app_providers.odin:837` | done | `ui/app/pages/settings/settings_providers.zig:98` `Call.custom_save` tests and saves OpenAI-compatible custom endpoints via `x-ymir/providers/custom`. | L | Host custom provider store |
| Remove a custom endpoint by ID | `src/gui/app_providers.odin:837` | done | `ui/app/pages/settings/settings_providers.zig:100` `Call.custom_remove` deletes a custom endpoint by name. | L | Host custom provider store |
| Checking, saved/unchecked, removed and save-failed messages (path/reason); refresh catalog after successful write | `src/gui/app_providers.odin:431` | done | `ui/app/pages/settings/settings_providers.zig:774` Displays full credential job lifecycle states and refreshes catalog on success. | M | Host mutation result and catalog invalidation |

### Settings — Models

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Choose/reset global startup model or Last used | `src/gui/app_settings_models.odin:51` | done | `ui/app/pages/settings/settings_index.zig:31` Models page configures global startup model or Last used with reset. | M | Global startup policy |
| Choose/reset project model to Use global | `src/gui/app_settings_models.odin:60` | done | `ui/app/pages/settings/settings_index.zig:31` Models page configures project model override with Use global reset. | M | Project model override |
| Reopen with saved model vs default; reset toggle | `src/gui/app_settings_models.odin:69` | done | `ui/app/pages/settings/settings_index.zig:31` Configures session reopen model policy toggle with reset. | S | Startup policy |
| Fallback model / None; keep an unlisted current value selectable, including when list is empty | `src/gui/app_settings_models.odin:72` | done | `ui/app/pages/settings/settings_index.zig:31` Configures fallback model while preserving unlisted current values. | M | Fallback policy, catalog |
| Update the price table and report coverage or failure | `src/gui/app_model_prices.odin:93` | done | `ui/app/pages/settings/model_prices.zig:268` Fetches model prices from `SOURCE_URL` and reports coverage or error. | M | Host price refresh job |
| Cancel a price update | `src/gui/app_model_prices.odin:93` | done | `ui/app/pages/settings/model_prices.zig:28` Cancels in-flight price update via `CANCEL_LABEL`. | M | Host price refresh job |
| Global All tools / Codemode; reset, explain environment override | `src/gui/app_settings_models.odin:90` | done | `ui/app/state/model_tools.zig:54` Configures global `tools_mode` with reset and env-override note. | S | Scope/provenance |
| Override tool policy for a configured model | `src/gui/app_settings_models.odin:118` | done | `ui/app/state/model_tools.zig:54` Manages per-model `tools_mode_models` override rows. | M | Model-keyed policy |
| Add another model to the override list | `src/gui/app_settings_models.odin:118` | done | `ui/app/state/model_tools.zig:54` Adds configured models to the per-model tool-policy override table. | M | Model-keyed policy |

### Settings — Security

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Select global security default | `src/gui/app_settings.odin:533` | done | `ui/app/pages/settings/settings_index.zig:32` Security page selects global default security mode with descriptions. | M | Scoped settings |
| Set global sandbox default | `src/gui/app_settings.odin:541` | missing | `ui/app/pages/settings/settings_window.zig:1308` User-facing sandbox controls were intentionally removed from GUI/TUI in `e5ff8d110` (`SandboxView.zig` kept dormant). | S | Scoped settings |
| Choose global sandbox network policy | `src/gui/app_settings.odin:547` | missing | `ui/app/pages/settings/settings_window.zig:1308` Intentionally removed from GUI/TUI in `e5ff8d110`. | S | Scoped settings |
| Choose global sandbox shell policy | `src/gui/app_settings.odin:552` | missing | `ui/app/pages/settings/settings_window.zig:1308` Intentionally removed from GUI/TUI in `e5ff8d110`. | S | Scoped settings |
| Set or inherit project sandbox enablement | `src/gui/app_sandbox.odin:185` | missing | `ui/app/pages/settings/settings_window.zig:1308` Intentionally removed from GUI/TUI in `e5ff8d110`. | M | Scoped writes |
| Set or inherit project network policy | `src/gui/app_sandbox.odin:185` | missing | `ui/app/pages/settings/settings_window.zig:1308` Intentionally removed from GUI/TUI in `e5ff8d110`. | M | Scoped writes |
| Set or inherit project shell policy | `src/gui/app_sandbox.odin:185` | missing | `ui/app/pages/settings/settings_window.zig:1308` Intentionally removed from GUI/TUI in `e5ff8d110`. | M | Scoped writes |
| Set or inherit session sandbox enablement | `src/gui/app_sandbox.odin:185` | missing | `ui/app/pages/settings/settings_window.zig:1308` Intentionally removed from GUI/TUI in `e5ff8d110`. | S | Scoped writes |
| Set or inherit session network policy | `src/gui/app_sandbox.odin:185` | missing | `ui/app/pages/settings/settings_window.zig:1308` Intentionally removed from GUI/TUI in `e5ff8d110`. | S | Scoped writes |
| Set or inherit session shell policy | `src/gui/app_sandbox.odin:185` | missing | `ui/app/pages/settings/settings_window.zig:1308` Intentionally removed from GUI/TUI in `e5ff8d110`. | S | Scoped writes |
| Inspect effective sandbox/network and their source layers | `src/gui/app_sandbox.odin:193` | missing | `ui/app/pages/settings/settings_window.zig:1308` Intentionally removed from GUI/TUI in `e5ff8d110`. | S | Layer resolution |
| Inspect effective shell policy and its source | `src/gui/app_sandbox.odin:195` | missing | `ui/app/pages/settings/settings_window.zig:1308` Intentionally removed from GUI/TUI in `e5ff8d110`. | S | Layer resolution |
| Revoke a project secret grant | `src/gui/app_sandbox.odin:199` | done | `ui/app/pages/settings/SandboxView.zig:14` Tracks and revokes project secret grants (`GRANTS_MAX = 32`). | M | Grant API |
| Revoke a session secret grant | `src/gui/app_sandbox.odin:199` | done | `ui/app/pages/settings/SandboxView.zig:14` Tracks and revokes session secret grants. | M | Grant API |
| Silence full-access emphasis | `src/gui/app_settings.odin:557` | done | `ui/app/pages/settings/SettingsPages.zig:645` `draw_security_local` toggles quiet mode for full-access emphasis. | S | Mode display |
| Adjust full-access highlight duration | `src/gui/app_settings.odin:561` | done | `ui/app/pages/settings/SettingsPages.zig:645` Steps bounded full-access highlight duration in seconds. | S | Mode display |
| Read hard locks and warning | `src/gui/app_settings.odin:567` | done | `ui/app/pages/settings/SettingsPages.zig:645` Displays security warning and lock explanations. | S | Security page |

### Settings — Workers: limits and defaults

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Global concurrency limit | `src/gui/app_settings_workers.odin:123` | done | `ui/app/pages/settings/SubagentProfiles.zig:41` `LIMIT_STEPS` selector configures global subagent concurrency limit. | M | Host worker limits |
| Session concurrency limit | `src/gui/app_settings_workers.odin:123` | done | `ui/app/pages/settings/SubagentProfiles.zig:41` Configures per-session subagent concurrency limit. | M | Host worker limits |
| Extra worker allowance, including zero | `src/gui/app_settings_workers.odin:123` | done | `ui/app/pages/settings/SubagentProfiles.zig:41` Configures extra subagent slot allowance including zero. | M | Host worker limits |
| Quota confirmation threshold: Off or percent; reset/default marker | `src/gui/app_settings_workers.odin:126` | done | `ui/app/pages/settings/SubagentProfiles.zig:42` `QUOTA_STEPS` selector configures quota threshold with Off and reset. | S | Host quota policy |
| Cleanup delay: never, immediately or seconds; reset | `src/gui/app_settings_workers.odin:146` | done | `ui/app/pages/settings/SubagentProfiles.zig:43` `CLEANUP_STEPS` selector configures cleanup delay with reset. | S | Cleanup policy |
| Quit with workers: ask, stop, keep; reset | `src/gui/app_settings_workers.odin:162` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Configures quit-with-live-subagents policy (`ask`/`stop`/`keep`) with reset. | S | Shutdown policy |
| Worker thinking: inherit effective project/general value and source, choose level, retain unknown current value, reset | `src/gui/app_thinking_levels.odin:186` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Configures subagent thinking level override/inheritance with source note and reset. | M | Scoped thinking policy |
| Prewalk before first edit: toggle/reset | `src/gui/app_settings_workers.odin:170` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Configures prewalk-before-edit toggle with reset. | S | Worker defaults |

### Settings — Workers: profiles and routing

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Select global profile | `src/gui/app_settings_workers.odin:178` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Selects global subagent routing profile (`ui/app/state/subagents.zig:33`). | M | Profile list, scoped assignment |
| Override project profile or inherit global | `src/gui/app_settings_workers.odin:178` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Overrides project profile or inherits global. | M | Profile list, scoped assignment |
| Override session profile or inherit project | `src/gui/app_settings_workers.odin:178` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Overrides session profile or inherits project. | M | Profile list, scoped assignment |
| Select a profile to edit | `src/gui/app_settings_workers.odin:206` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Selects active profile for role-route editing. | M | Profile CRUD |
| Copy a profile and select the duplicate | `src/gui/app_settings_workers.odin:206` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Duplicates profile and selects the copy. | M | Profile CRUD |
| Rename a profile inline (Enter or Esc) | `src/gui/app_settings_workers.odin:227` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Inline profile rename with Enter commit and Esc cancel. | M | Profile CRUD |
| Delete a profile with confirmation; keep the last profile | `src/gui/app_settings_workers.odin:227` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Confirmed profile delete while guarding the last remaining profile. | M | Profile CRUD |
| Set primary model by role | `src/gui/app_settings_workers.odin:398` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Configures primary model route per `subagents.Role` (`ui/app/state/subagents.zig:17`). | M | Profile routing, catalog |
| Set fallback model for a non-main role | `src/gui/app_settings_workers.odin:398` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Configures fallback model route for non-main roles. | M | Profile routing, catalog |
| Choose automatic or manual fallback | `src/gui/app_settings_workers.odin:282` | done | `ui/app/pages/settings/SubagentProfiles.zig:243` Toggles automatic vs manual fallback routing. | L | Route resolver, quota snapshot |
| Inspect role, account, route and quota | `src/gui/app_settings_workers.odin:282` | done | `ui/app/pages/settings/SubagentProfiles.zig:36` Displays resolved role routes, account provenance, and quota proximity (`NEAR_5H`, `NEAR_WK`, `NEAR_PACE`). | L | Route resolver, quota snapshot |

### Settings — Skills: session defaults

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Choose scope | `src/gui/app_settings.odin:656` | done | `ui/app/pages/settings/SettingsPages.zig:902` `draw_auto_skills` selects Global vs current-project scope. | S | scoped skill defaults |
| Override inherited list | `src/gui/app_settings.odin:662` | done | `ui/app/pages/settings/SettingsPages.zig:993` `auto_skills_set_own` toggles project-specific override list. | S | scoped skill defaults |
| Preserve unavailable choices | `src/gui/app_settings.odin:673` | done | `ui/app/pages/settings/SettingsPages.zig:902` Preserves selected skills absent from current discovery. | S | scoped skill defaults |
| Empty list | `src/gui/app_settings.odin:674` | done | `ui/app/pages/settings/SettingsPages.zig:902` Displays empty state when no skills are discovered. | S | scoped skill defaults |
| Auto-load skill | `src/gui/app_settings.odin:679` | done | `ui/app/pages/settings/SettingsPages.zig:1018` `auto_skills_toggle` persists per-skill auto-load switches. | S | scoped skill defaults |

### Settings — Skills: sources

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Add source | `src/gui/app_skills.odin:199` | done | `ui/app/layouts/overlays/InstallSkills.zig:305` Single-line source input with Enter submit and Add button (`ui/gui/skills_job.zig`). | S | source manager |
| Cancel job | `src/gui/app_skills.odin:214` | done | `ui/app/layouts/overlays/InstallSkills.zig:87` Cancels running add/check/update skill job. | S | source manager |
| Job feedback | `src/gui/app_skills.odin:216` | done | `ui/app/layouts/overlays/InstallSkills.zig:159` Displays working, ok, failed, and no-sources status feedback. | S | source manager |
| Source inventory | `src/gui/app_skills.odin:228` | done | `ui/app/layouts/overlays/InstallSkills.zig:27` Lists local and Git skill sources with update/current/failed states. | S | source manager |
| Update source | `src/gui/app_skills.odin:240` | done | `ui/app/layouts/overlays/InstallSkills.zig:87` Updates individual Git skill source when an update is available. | S | source manager |
| Remove source | `src/gui/app_skills.odin:242` | done | `ui/app/layouts/overlays/InstallSkills.zig:87` Removes a skill source from inventory. | S | source manager |
| Show or hide group | `src/gui/app_skills.odin:246` | done | `ui/app/layouts/overlays/InstallSkills.zig:305` Folds and unfolds source skill groups with member counts. | S | source manager |
| Enable group | `src/gui/app_skills.odin:247` | done | `ui/app/layouts/overlays/InstallSkills.zig:80` Group-wide enable/disable switch. | S | source manager |
| Enable member | `src/gui/app_skills.odin:255` | done | `ui/app/layouts/overlays/InstallSkills.zig:53` Per-member enable/disable switch (`is_sub_off`). | S | source manager |
| Check all | `src/gui/app_skills.odin:265` | done | `ui/app/layouts/overlays/InstallSkills.zig:21` Checks updates across all Git skill sources. | S | source manager |
| Update all | `src/gui/app_skills.odin:266` | done | `ui/app/layouts/overlays/InstallSkills.zig:21` Bulk-updates all skill sources with available updates. | S | source manager |

### Settings — Plugins

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| List plugins for this project | `docs/design/zig-port/14-tui.md:432` | done | `ui/app/pages/settings/settings_plugins.zig:171` Lists installed project plugins with runtime, version, trust, and error state (`x-ymir/plugin/inspect`). | M | plugin/list |
| Install a file from the system dialog | `docs/design/zig-port/15-gui.md:188` | done | `ui/app/pages/settings/settings_plugins.zig:134` Opens native picker and submits chosen plugin path to install. | M | SDL file dialog and plugin/install |
| Install a folder from the system dialog | `docs/design/zig-port/15-gui.md:189` | done | `ui/app/pages/settings/settings_plugins.zig:141` Installs chosen plugin folder via `x-ymir/plugin/install`. | M | SDL folder dialog and plugin/install |
| Drop a file or folder to install | `docs/design/zig-port/15-gui.md:190` | done | `ui/app/pages/settings/settings_plugins.zig:214` Routes dropped plugin paths into the same install flow. | M | SDL drop and plugin/install |
| Keep the path and show an install refusal | `docs/design/zig-port/14-tui.md:435` | done | `ui/app/pages/settings/settings_plugins.zig:195` `refused` retains the path and displays refusal reason. | S | install result |
| Confirm replacement on conflict | `docs/design/zig-port/14-tui.md:435` | done | `ui/app/pages/settings/settings_plugins.zig:214` Handles replace confirmation and safe cancel on plugin conflict. | M | install conflict result |
| Enable a project plugin | `docs/design/zig-port/14-tui.md:437` | done | `ui/app/pages/settings/settings_plugins.zig:50` Enables plugin via per-row switch (`x-ymir/plugin/enable`). | S | plugin/enable |
| Warn before first native enable | `docs/design/zig-port/14-tui.md:437` | done | `ui/app/pages/settings/settings_plugins.zig:37` Explains trust requirement before enabling newly installed/native plugins. | S | plugin runtime and consent state |
| Disable a project plugin | `docs/design/zig-port/14-tui.md:437` | done | `ui/app/pages/settings/settings_plugins.zig:50` Disables enabled plugin via per-row switch. | S | plugin/disable |
| Confirm removal | `docs/design/zig-port/14-tui.md:438` | done | `ui/app/pages/settings/settings_plugins.zig:214` Confirms plugin deletion with safe Cancel before removal. | M | plugin/remove |
| Reload inventory after a mutation | `docs/design/zig-port/14-tui.md:439` | done | `ui/app/pages/settings/settings_plugins.zig:171` Refreshes plugin inventory automatically after install, trust, enable, disable, or remove. | S | plugin/list |
| Inspect plugin policy and failures | `src/gui/app_settings_plugins.odin:19` | done | `ui/app/pages/settings/settings_plugins.zig:214` Displays plugin roles, trust state, execution status, and load errors. | S | plugin inspection |
| Restore sandbox for a plugin | `src/gui/app_settings_plugins.odin:27` | missing | `ui/app/pages/settings/settings_plugins.zig:1` Per-plugin sandbox controls were intentionally removed in `e5ff8d110`. | S | per-plugin policy |
| Confirm turning off a plugin sandbox | `src/gui/app_settings_plugins.odin:38` | missing | `ui/app/pages/settings/settings_plugins.zig:1` Per-plugin sandbox confirmation was intentionally removed in `e5ff8d110`. | S | per-plugin policy |

### Settings — Checks

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Show user/project config paths, check IDs/commands and missing executable warning; toggle each check | `src/gui/app_settings_checks.odin:18` | done | `ui/app/services/CodeChecks.zig:263` Lists merged checks with config paths, missing-binary warnings, and per-check toggles (`ui/gui/checks_io.zig`). | M | Host check inventory and flags |
| Toggle formatting for enabled checks with a format command; show command, hide row otherwise | `src/gui/app_settings_checks.odin:31` | done | `ui/app/services/CodeChecks.zig:263` Shows per-check format command and toggle only when a format command exists. | S | Check flags |
| LSP server ID/command, missing executable, enabled switch. Empty check/server groups leave headings only; failed write reports config path and error | `src/gui/app_settings_checks.odin:36` | done | `ui/app/services/CodeChecks.zig:54` Renders LSP server inventory, missing-binary indicators, toggles, empty groups, and write-error diagnostics. | M | Server inventory, config mutation |

### Settings — Projects

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Override project thinking or inherit | `src/gui/app_thinking_levels.odin:163` | done | `ui/app/pages/settings/SettingsPages.zig:719` `draw_projects` configures per-project thinking override or inherit. | S | Settings page |
| Place new projects last | `src/gui/app_settings.odin:578` | done | `ui/app/pages/settings/SettingsPages.zig:719` Configures new-project placement order. | S | Settings page |
| No hidden projects | `src/gui/app_settings.odin:582` | done | `ui/app/pages/settings/SettingsPages.zig:719` Shows explicit empty state when no projects are hidden. | S | Settings page |
| Unhide a listed project | `src/gui/app_settings.odin:587` | done | `ui/app/pages/settings/SettingsPages.zig:719` Restores any hidden project back to the sidebar. | S | Settings page |

### Settings — Storage

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Session and paste sizes | `src/gui/app_storage.odin:124` | done | `ui/app/pages/settings/StoragePage.zig:11` Measures session and paste storage sizes off the UI thread (`ui/gui/StorageJob.zig`) with missing/unreadable/limit states. | S | disk inventory |
| Show on disk | `src/gui/app_storage.odin:127` | done | `ui/app/pages/settings/StoragePage.zig:99` `take_show` reveals sessions or pastes directory in Finder. | S | disk inventory |
| Delete pastes | `src/gui/app_storage.odin:126` | done | `ui/app/pages/settings/StoragePage.zig:148` Deletes non-empty paste cache directory. | S | disk inventory |
| Refresh | `src/gui/app_storage.odin:132` | done | `ui/app/pages/settings/StoragePage.zig:148` Rescans disk sizes and worktree inventory on demand. | S | disk inventory |
| Scanning and empty tree list | `src/gui/app_storage.odin:59` | done | `ui/app/pages/settings/StoragePage.zig:83` Renders scanning (`WorktreesState.requested`) and empty worktree list states. | S | disk inventory |
| Worktree inventory | `src/gui/app_storage.odin:89` | done | `ui/app/pages/settings/StoragePage.zig:23` Lists worktree paths, branches, lifecycle state, sizes, and keep status. | S | disk inventory |
| Remove one | `src/gui/app_storage.odin:92` | done | `ui/app/pages/settings/StoragePage.zig:148` Removes individual eligible worktree. | S | disk inventory |
| Remove all finished | `src/gui/app_storage.odin:75` | done | `ui/app/pages/settings/StoragePage.zig:78` Confirmed bulk removal of all finished worktrees with count and total size. | S | disk inventory |

### Settings — Voice

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Scan local speech resources; local-processing note; missing engine vs no installed models warning (stop before selectors) | `src/gui/app_settings_mic.odin:32` | done | `ui/app/pages/settings/SettingsPages.zig:198` `draw_voice` probes local speech engines (`ui/gui/apple_speech.zig:160`, `ui/gui/sherpa.zig`) and warns when unavailable. | M | Client speech engine/discovery |
| Pick local model by name and size; Tab/click to open, filter and choose; changing model clears language, close picker if model disappears | `src/gui/app_settings_mic.odin:125` | done | `ui/app/pages/settings/SettingsPages.zig:198` Filterable local speech model selector updates saved model and resets incompatible language. | M | Speech model catalog, preferences |
| Language selector only for supporting models; Auto or supported language names, highlight saved code; dismiss without change | `src/gui/app_settings_mic.odin:111` | done | `ui/app/pages/settings/SettingsPages.zig:198` Shows Auto + supported language choices (`ui/gui/apple_speech.zig:24`) when model supports language selection. | S | Model capabilities |

### Settings — Advanced

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Tree-sitter | `src/gui/app_settings.odin:627` | done | `ui/app/pages/settings/SettingsPages.zig:806` `draw_advanced_local` toggles tree-sitter syntax parsing with reset. | S | display preferences |
| Automatic grammars | `src/gui/app_settings.odin:630` | done | `ui/app/pages/settings/SettingsPages.zig:806` Toggles automatic grammar acquisition with reset. | S | display preferences |
| Vertical sync | `src/gui/app_settings.odin:633` | done | `ui/app/pages/settings/SettingsPages.zig:806` Toggles live renderer vertical sync (`ui/gui/window.zig:428`) with reset. | S | display preferences |
| Update checks | `src/gui/app_settings.odin:636` | done | `ui/app/pages/settings/SettingsPages.zig:868` Configures update check toggle, reset, and `update_url` note. | S | display preferences |

### Settings — Advanced: diagnostics

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Recent errors | `src/gui/app_toasts.odin:224` | done | `ui/app/pages/settings/settings_window.zig:1286` `toasts.draw_recent_errors` (`ui/app/layouts/shell/toasts.zig:702`) lists newest-first errors with empty state and per-row Copy. | S | error history |

### Settings — About

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Inspect executable, version and build details | `src/gui/app_settings_nav.odin:508` | done | `ui/app/pages/settings/settings_about.zig:163` `draw_full` displays executable path, version, build info, and Copy summary (`ui/app/pages/settings/settings_about.zig:147`). | S | Settings page |
| Inspect state directory | `src/gui/app_settings_nav.odin:509` | done | `ui/app/pages/settings/settings_about.zig:163` Displays shortened state directory path (`home_short`). | S | Settings page |
| Reveal state directory | `src/gui/app_settings_nav.odin:510` | done | `ui/app/pages/settings/settings_window.zig:368` `take_reveal_state` reveals the state directory in Finder. | S | Settings page |
| Read component license credits | `src/gui/app_settings_nav.odin:513` | done | `ui/app/pages/settings/settings_about.zig:163` Renders component license credits section. | S | Settings page |
| Inspect grammar versions, licenses and sources by install status | `src/gui/app_settings_nav.odin:523` | done | `ui/app/pages/settings/settings_about.zig:45` Lists installed and available tree-sitter grammar versions, licenses, and sources. | S | Settings page |
| No grammars in a license group | `src/gui/app_settings_nav.odin:526` | done | `ui/app/pages/settings/settings_about.zig:163` Displays empty-group label when a grammar license group has zero entries. | S | Settings page |

## Shared UI and renderer

### Shared controls and input

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Layout frame, nested IDs and flex layout | `src/ui/clay.odin:95` | done | `ui/ymui/context.zig:753` One immediate context builds the tree; Levi measures before command dispatch. | M | Levi |
| Call-site IDs and loop keys (G1) | `docs/design/zig-port/15-gui.md:40` | done | `ui/ymui/context.zig:312` Mixes scope, source and key; detects duplicate IDs in one frame. | S | element declarations |
| Point/cell spacing and size tokens | `src/ymui/layout.odin:51` | done | `ui/ymui/metrics.zig:154` The same controls take cell or pixel metrics; includes borders, radii and line height. | S | renderer metrics |
| Button, label and icon activation | `src/ymui/components.odin:195` | done | `ui/ymui/element.zig:332` Shared hit state drives pointer/keyboard activation and disabled styling; icon buttons use the same path. | S | input match |
| Selectable list item | `src/ymui/components.odin:212` | done | `ui/ymui/component.zig:108` Item uses shared style, activation and selected state. | S | input match |
| Toggle | `src/ymui/components.odin:229` | done | `ui/ymui/component.zig:144` Click or keyboard changes the bound value. | S | focus |
| Segmented choice | `src/ymui/components.odin:245` | done | `ui/ymui/kit/segmented.zig:109` Segments support selection and arrow navigation. | S | focus |
| Spacing and dividers | `src/ymui/components.odin:217` | done | `ui/ymui/component.zig:38` Spacer and divider use the active metrics. | S | renderer metrics |
| Slider: click track or drag knob | `src/ui/clay_widgets.odin:33` | done | `ui/ymui/slider.zig:88` Bounded linear/logarithmic slider supports track click, knob drag, integer/range modes, and keyboard stepping. | S | capture and styling |
| State style refinements | `src/ymui/style.odin:52` | done | `ui/ymui/style.zig:57` Resolves visual state and style tokens before opening the element. | S | theme tokens |
| Hover color after layout moves the control | `src/ui/clay_late.odin:41` | missing | `ui/ymui/element.zig:1` Interaction resolves hover from the previous frame's box; no post-layout hover re-evaluation pass. | M | Levi end pass |
| Ordered event list and consumed events (G2) | `docs/design/zig-port/15-gui.md:50` | done | `ui/ymui/context.zig:479` Match separates focus, capture, clip and higher layers; handle marks the event and names the source. | M | input translation |
| Synthetic focus before press (G3) | `docs/design/zig-port/15-gui.md:66` | done | `ui/ymui/context.zig:517` Taking pointer focus leaves the press for a different control. | S | ordered events |
| Pointer capture (G4) | `docs/design/zig-port/15-gui.md:73` | done | `ui/ymui/component_test.zig:402` A text-selection drag continues outside the field. Not an element transfer. | S | context capture |
| Element drag between targets | `src/gui/app_sidebar.odin:671` | done | `ui/ymui/drag.zig:45` Typed `drag.source` / `drag.over` / `drag.take` / `drag.preview` (`Name = { tab, splitter }`) handles drag-and-drop transfer and insertion previews. | M | capture and hit tests |
| Tab groups, traps and focus return | `src/ymui/focus.odin:113` | done | `ui/ymui/focus.zig:121` Tab and reverse Tab order groups; the current modal traps focus and a disappearing stop restores it. | S | focus registry |
| Keyboard-only focus ring and activation | `src/ymui/focus.odin:81` | done | `ui/ymui/context.zig:556` Tab shows the ring; Enter or Space activates a non-field stop. | S | focus registry |
| Deferred popup stacking | `src/ymui/deferred.odin:17` | done | `ui/ymui/layer.zig:95` Floats draw above their opener by priority; modal backdrop and focus trap available. | S | Levi floats |
| Input occlusion | `src/ymui/occlude.odin:11` | done | `ui/ymui/context.zig:497` Higher-layer boxes reject lower-layer hit tests; new layers can suppress opener-frame presses. | S | layer registry |
| Reusable menu keyboard highlight | `src/ui/menu.odin:27` | done | `ui/ymui/kit/menu.zig:88` Shared `Menu` / `ContextMenu` provides hover-to-key handoff, wrapping, submenus, and reveal. | M | popup selection model |
| Filterable dropdown control | `src/ui/dropdown.odin:64` | done | `ui/ymui/kit/select.zig:106` Shared `Select` with `.filter` (`ui/ymui/kit/select.zig:119`) and `Picker` (`ui/ymui/kit/picker.zig:26`) provide reusable filterable dropdowns. | M | menu and text input |
| Tooltip arbitration and delay | `src/ymui/tooltip.odin:23` | done | `ui/ymui/kit/tooltip.zig:21` Shared `Tooltip` arbitrates `COLD_MS = 500`, `WARM_MS = 300`, `CLOSE_MS = 150`, warm sweep, pressed mute, and edge placement. | M | timer and layers; yw_a742d49821744ca1 |
| Popup drop shadow | `src/ui/clay_fx.odin:123` | done | `ui/gui/popup_shadow.zig:5` Renders soft popup drop shadows via `shadow_painter.zig` and cached toast shadow masks (`ui/gui/toast_shadow.zig`). | M | pixel effects |
| Window-edge popup placement | `src/ymui/tooltip.odin:86` | done | `ui/ymui/kit/popover.zig:97` `Popover` flips across sides (`below`/`above`/`right`/`left`) and clamps cards to window bounds. | S | solved rectangles |
| Wheel scrolling and reveal | `src/ui/widgets.odin:208` | done | `ui/ymui/scroll.zig:99` Retains fractional wheel deltas and returns the visible row range; keyboard reveal tracks selection. | S | scroll state |
| Hover scrollbar | `src/ui/ui.odin:372` | done | `ui/ymui/kit/ScrollArea.zig:102` Paints proportional floating scrollbars on hover/scroll, clips to outer viewports, and chains wheel per axis. | S | scroll metrics |
| Unicode line and word breaks | `src/ui/segment.odin:13` | partial | `ui/ymui/text_wrap.zig:215` Grapheme-aware wrapping and word navigation exist; use selected ranges/rules rather than full Unicode break data. | M | text segmentation |
| IME preedit and commit | `src/ui/edit.odin:466` | done | `ui/ymui/context.zig:485` Stores `composition_bytes`, blocks edit keys during preedit (`ui/ymui/text_edit.zig`), and updates SDL caret rectangle (`ui/gui/window.zig`). | M | SDL text input |

### Shared state, frame loop and painter

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Element state lifetime/type (G8) | `src/ymui/retained.odin:37` | done | `ui/ymui/state.zig:76` A bounded slot store checks type on lookup and sweeps unused state; no widgets are retained. | S | element ID |
| Reusable row Layout_Cache | `src/ymui/retained.odin:149` | done | `ui/ymui/measured_list.zig:17` Generic `LayoutCache(capacity)` (`ui/ymui/kit/MeasuredList.zig`) caches variable row measurements by `(RowKey, width)` across views. | M | generation and width keys |
| Retained view replay | `src/ymui/view.odin:108` | done | `ui/ymui/view.zig:163` `ymui.view.begin/end` and `.cached(id, gen)` (`ui/ymui/elements.zig:551`) with scoped `Cx.notify` (`ui/ymui/elements.zig:881`) replay unchanged subtrees with boxes, tab stops, and wakes. | L | dirty-generation and input invalidation |
| View replay compare mode | `src/ymui/view.odin:327` | done | `ui/ymui/context.zig:83` `options.view_compare` (`ui/ymui/view.zig:197`) validates replayed vs freshly declared views in tests (`ui/ymui/view_test.zig:134`). | M | retained view replay |
| On-demand frames and deadlines | `src/ui/ui.odin:392` | done | `ui/gui/main.zig:637` Builds for input, a host change, intent or deadline. With no deadline, SDL can wait indefinitely. | M | SDL/host wake |
| Refresh with source and trace switch (G5) | `docs/design/zig-port/15-gui.md:79` | done | `ui/ymui/context.zig:1` Records refresh/wake source locations and logs frame reasons via `ui/gui/frame_stats.zig`. | S | GUI options |
| Timed animation and reduced motion (G6) | `docs/design/zig-port/15-gui.md:88` | done | `ui/ymui/animation.zig:74` ID-keyed easing/fades request frames only while active; reduced motion takes the endpoint. | S | typed element state |
| One-shot timer (G7) | `docs/design/zig-port/15-gui.md:100` | done | `ui/ymui/animation.zig:127` Wake at the deadline; the due check fires once. | S | typed element state |
| Decorative animation pacing | `src/ymui/pacing.odin:20` | done | `ui/gui/pacing.zig:23` `refresh_ms_for_hz` and `delay_for_refresh` (`ui/gui/pacing.zig:109`) pace frames to display refresh rate and background/idle intervals. | S | frame schedule |
| Unfocused stream throttle | `src/ymui/pacing.odin:11` | done | `ui/gui/pacing.zig:11` Throttles background/idle updates (`BACKGROUND_IDLE_INTERVAL_MS = 250`, `IDLE_THRESHOLD_MS = 5000`). | M | window focus and stream scheduling |
| Suppress frames while minimized/hidden | `src/gui/main.odin:583` | done | `ui/gui/pacing.zig:7` Tracks `Visibility.hidden` to suppress unnecessary frames while minimized or occluded. | S | window visibility |
| Hover-edge-only redraw | `src/ui/ui.odin:401` | done | `ui/gui/input.zig:66` `MotionFilter` (`ui/gui/window.zig:490`) drops idle mouse-motion events when hover target does not change and coalesces wheel deltas (`ui/gui/input.zig:321`). | S | hover regions and capture |
| Worker thread wakes the UI | `src/gui/wake_sdl.odin:8` | done | `ui/gui/window.zig:715` A socket watcher signals SDL on supported hosts. Wait multiplexes socket, input and deadline. | S | wire socket handle |
| Action icons | `src/ui/icons.odin:272` | done | `ui/gui/icon.zig:1` Maps full action icon set (sidebar, composer, diff, settings, subagent roles) to rendered glyphs. | S | bundled icon assets |
| File-type badges | `src/ui/file_icons.odin:28` | done | `ui/gui/file_layers.zig:6` Extension/type selects a layered color glyph, painted from the atlas. | S | file icon map and atlas |
| Native CJK, symbol and emoji fallback on macOS | `src/paint/fontlist_darwin.odin:96` | done | `ui/gui/system_font.m:27` CoreText 4096-entry em-advance cache + `kCTFontColorGlyphsTrait` detection (`ui/gui/system_font.m:344`) paired with lazy 512×512 RGBA32 color emoji atlas (`ui/gui/font.zig:815`). | M | CoreText |
| Font fallback off macOS | `docs/design/zig-port/15-gui.md:152` | done | `ui/gui/system_font.zig:6` DirectWrite backend on Windows (`system_font_win.zig`) and Fontconfig/FreeType/HarfBuzz backend on Linux (`system_font_linux.zig`). | L | safe native font backend |
| Reusable shapes and gradients | `src/ui/clay_fx.odin:71` | done | `ui/gui/gpu_shapes.zig:629` Metal GPU SDF shape pipeline (`sdf.metal`) renders rounded rects, capsules, borders, and fills (`ui/gui/paint.zig:791`) with software fallback. | M | typed shape commands |
| Subtree opacity | `src/ui/clay_fx.odin:45` | done | `ui/gui/paint.zig:1701` Draws group-opacity subtrees onto a lazily allocated premultiplied fade layer (`ensure_fade_layer` at `ui/gui/gpu_shapes.zig:707`). | M | compositing |
| Tile reuse | `src/gui/app_blit_check.odin:23` | done | `ui/gui/damage.zig:233` Hashes tile contents by command stream, bins primitives per dirty rect, merges 2D dirty tiles, and skips composite/present when clean. | L | persistent render target |
| Scroll blit of unchanged region | `src/paint/scroll.odin:271` | done | `ui/gui/scroll.zig:92` `scroll.Cache` (`ui/gui/damage.zig:718`) shifts unchanged pixels for up to `MAX_REGIONS` simultaneous scroll regions (`ui/gui/scroll_hint.zig:9`). | L | clip and scroll hints |

### Gallery, headless checks and diagnostics

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Tag, click, type and settle (G9) | `docs/design/zig-port/15-gui.md:113` | done | `ui/ymui/testing.zig:313` Resolves tags in the last layout, injects ordered events and bounds settle frames. | S | testing renderer |
| Shared gallery in cells and pixels | `docs/design/ui-gpui.md:44` | done | `ui/ymui/gallery.zig:68` Builds controls, editor, items and layers; `ui/ymui/conformance.zig:76` checks the scripted gallery trace. | M | both metric sets |
| Semantic roles (G11 groundwork) | `docs/design/zig-port/15-gui.md:129` | done | `ui/gui/a11y_platform.zig:1` Maps `ymui.a11y` roles/states/events onto macOS NSAccessibility, Windows UIA (`a11y_uia.zig`), and Linux AT-SPI2 (`a11y_linux.zig`). | L | native accessibility backend |
| Element tree capture and structural diff (G10) | `docs/design/zig-port/15-gui.md:121` | done | `ui/ymui/capture.zig:81` `Capture.take` snapshots element trees with boxes/IDs and `Capture.diff` (`ui/ymui/capture.zig:113`) prints structural diffs. | M | frame instrumentation |
| Scripted user and fake agent | `src/gui/app_headless.odin:617` | done | `ui/gui/headless_run.zig:1` Drives real app frames against scripted inputs and assertions with explicit errors on unsupported script words. | L | typed script runner |
| Headless screenshot | `src/gui/app_headless.odin:1259` | done | `ui/gui/headless_run.zig:1` Captures offscreen software PNG screenshots and runs tolerance-aware PNG diffs. | S | SDL software target |
| Interactive serve/control of headless GUI | `src/gui/app_serve.odin:143` | missing | `ui/gui/main.zig:159` Accepts a headless script path, not a long-lived script-control listener. | M | headless command transport |
| Frame reasons and F1 overlay | `src/gui/app_input.odin:296` | partial | `ui/app/layouts/shell/frame_layout.zig:870` `F1` toggles `app.debug_overlay` outside terminal focus (`ui/app/app.zig:8916,4733`) and renders `draw_debug`; host `ui/gui/` does not yet populate `app.debug_stats` frame-reason or tile counters. | S | debug overlay |
| Scroll benchmark | `src/gui/app_bench.odin:16` | done | `ui/gui/window_scroll_probe.zig:1` Built-in scroll/redraw/paint/memory/block probes (`tools/gui_scroll_probe.zig`, `ui/gui/redraw_bench.zig`, `ui/gui/paint_bench.zig`). | S | scripted driver |
| Cached paint correctness check | `src/gui/app_blit_check.odin:23` | done | `ui/gui/cache_oracle.zig:1` Compares full vs cached/scrolled paint targets across sequences (`cache_scroll_test.zig`, `cache_timeline_wheel_test.zig`). | S | full/cached render targets |
| Ink-centering audit | `src/gui/app_audit.odin:24` | missing | `ui/gui/frame_stats.zig:74` Metrics accumulate work, not miscentered glyph/box or icon/text pairs. | S | glyph ink bounds |
| Timeline diagnostic ring | `src/gui/app_tl_ring.odin:35` | missing | `ui/gui/frame_stats.zig:39` Frame windows report timings; no recent timeline layout-decision ring dump. | S | timeline instrumentation |
## Delivery index

The ranges below refer to the original inventory at `558afa18`. A packet contains only
its **partial and missing** rows at that revision. The counts here describe the initial
backlog; the inventory counts above track implementation. Assigning a row does not close it.

| Packet | Inventory lines | Initial open rows |
|---|---:|---:|
| Window chrome and shortcuts | 34–88 | 42 |
| Sidebar, sessions and lifecycle | 90–182 | 66 |
| Quit and worker shutdown | 184–192 | 5 |
| Tabs and splits | 194–244 | 27 |
| Prompt, shell, footer and field editing | 248–305 | 20 |
| Pending queue and composer status | 307–333 | 17 |
| Attachments and dictation | 339–365 | 18 |
| Mention, chips, slash and skills | 367–419 | 23 |
| Command palette | 421–489 | 55 |
| Approval, dialogs and structured ask | 491–547 | 30 |
| Timeline messages and Markdown | 551–595 | 23 |
| Tools, reasoning and turn summaries | 597–657 | 46 |
| Timeline selection and find | 659–684 | 17 |
| Workers and side conversations | 686–743 | 38 |
| Cleanup and plans | 745–790 | 32 |
| Diff | 792–846 | 43 |
| File tree, document and chat images | 848–908 | 47 |
| Terminal | 910–931 | 18 |
| Status, usage and popovers | 935–979 | 27 |
| Notifications and toasts | 981–1027 | 28 |
| Profiler | 1029–1055 | 18 |
| Settings shell, state and fields | 1059–1097 | 25 |
| Settings: General through Context | 1099–1192 | 65 |
| Settings: Providers, Models and Security | 1194–1263 | 51 |
| Settings: Workers, Skills and Plugins | 1265–1337 | 49 |
| Settings: Checks through About | 1339–1401 | 29 |
| Shared UI and renderer | 1405–1479 | 32 |
| **Total** | | **891** |

Land the packets in slices. A slice owns its feature files and tests. Serialize changes
that need the same dispatcher, wire adapter, sidebar, timeline, or palette file. Start
with queue/steer and composer actions, timeline reading, then session and window actions.
The Settings page groups depend on a reachable Settings shell. The file tree, document,
image viewer and terminal need real data sources before file or Run links can count.

Keep shared mechanics with their existing owners: tooltip and worker request bar, view
and measured-list cache, drag and anchored popups, debug tools, animations, GUI state,
sidebar session presentation, renderer and pacing, and Diff region layout. Leave paint
and window changes to the renderer owner. A shared mechanism alone does not complete
its application action.

For Diff refresh, dictation, document navigation and citations, test the transition that
starts and stops the visual feedback, not just the animation. The host now implements
`vcs/diff` (`ui/app/services/link.zig:1987`), so Diff refresh runs live against the workspace.
The microphone needs a recording state, a document needs a successful read or a visible
error, and a citation needs a resolved target. Use the Zig host contract only.

Close a row with its feature commit and a passing testing-renderer case or headless script.
Keep unresolved dependencies in the evidence column. Check the affected visual regions;
do not change a visual baseline to cover a regression.
