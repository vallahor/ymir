# GUI feature inventory

**Snapshot:** Zig `10cd629`; reference `a0301b53d`. This is a source audit, not a screenshot score or a claim that
the GUI ran every flow. Paths in the Reference column belong to the reference repository; paths in the Evidence
column belong to this repository. A design path marks a requirement that extends the reference implementation.

**How to read a row:** `done` means the named behavior has an implementation in this revision. `partial` means a
subset, a fixture-only path or a visible control without its full effect. `missing` means no implementation of the
named action at that entry point; the cited Zig line is the nearest control, dispatcher or surface. Read a status
with its feature name: having a keyboard command does not implement the corresponding context-menu action. Size is
the size of the change or existing feature **after** its dependency is available: S is a local change, M spans a
screen or a wire interaction, L needs a new subsystem. A dependency is not a claim that the server lacks that
method.

Counted scope: application screens and actions, then the shared mechanisms on which they depend. The target is the
Zig host. Git and jj views (including PRs), the Balanced chip and slash entries other than `/compact`, `/btw` and
`/plan` are not requirements. Diff display and selection remain in scope. Where a decision changes navigation, judge
the chosen behavior (Main plus a launcher, preview/pinned workers, splits, full-window Settings), not the old
navigation.

## Inventory counts

| Area | Done | Partial | Missing | Total |
|---|---:|---:|---:|---:|
| Window, sidebar and sessions | 22 | 27 | 113 | 162 |
| Composer, menus and dialogs | 43 | 33 | 130 | 206 |
| Timeline, workers and split views | 23 | 36 | 228 | 287 |
| Status, notifications and diagnostics | 12 | 6 | 64 | 82 |
| Settings | 0 | 30 | 189 | 219 |
| Shared UI and renderer | 29 | 14 | 18 | 61 |
| **Total** | **129** | **146** | **742** | **1017** |

These are counts of individual behaviors, not a percentage of engineering effort. A missing screen can account for
many missing actions.

## Findings to act on first

- The user approved the toast (`ae09f3c`, #3662), not the gallery or composer as a whole.
  Gallery and composer outlines still look too bold (#3665). Check ordinary, hover and focused
  strokes against the reference, then have main capture both screens for another user review.
- The Diff toolbar label “Changes” exposes a test error, not a missing glyph row. At 1×,
  both renderers give the top of `h` the same mask (118) and atlas alpha (127). The reference
  GPU counts that pixel on the frozen palette but not on Mocha. With Mocha and software
  blending, both renderers produce the same RGB sum, 371 (#3887). Keep the 56×14 and 111×26
  expectations. Do not use classifier `15773d7`: it recovered 1× but widened the frozen
  separator and the 2× candidate “Changes”, and made two other labels taller (#3900).
- Do not start a second macOS font-fallback implementation. The SDL renderer calls `Fonts.init_system`; the native
  atlas test checks CJK, a symbol and emoji. Other platforms still take the bundled path. Family selection in
  Settings is a separate feature.
- A frame cache is not a view cache. Zig can skip painting unchanged tiles and skip remeasuring unchanged timeline
  rows. It cannot yet replay a shared view with its hit boxes, tab stops and wake deadline. Idle waits exist;
  inactive-window and decorative pacing are separate gaps.
- Split the sidebar work into data, tree and actions. Folding, selecting and showing more local rows work; live
  multi-project data, worker children, drag and row menus do not follow from rendering a fixture. The folder control
  discards its result.
- Separate pointer capture from element transfer. Text selection has capture. There is no general draggable element
  or transfer of tabs between splits. Popup z-order is implemented; popup shadow and delayed tooltip behavior are
  not. Tooltip work is assigned to `yw_a742d49821744ca1`.
- The paperclip and mic are disabled controls. The status ellipsis is not the working Skills button. Follow each
  button to a state change or wire intent before counting it. The full plugin manager needs the
  install/replace/warning flow in design section 7, not just plugin commands or a settings value.
- In-memory UI state is not restart persistence. The report credits per-session in-memory drafts, not a durable
  draft, pin or split store. Persistence work is assigned to `yw_412f4dca07480768`.

## Window, sidebar and sessions

### Window, title bar and header

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Three cards and narrow layout | `src/gui/app_layout.odin:87` | done | `ui/app/frame_layout.zig:130` Fits panel visibility to viewport; cards share frame metrics and borders. | M | layout metrics |
| Drag left divider | `src/gui/app_layout.odin:307` | missing | `ui/app/frame_layout.zig:171` Computes widths without a pointer-controlled sidebar width. | S | splitter state |
| Drag right divider | `src/gui/app_layout.odin:319` | missing | `ui/app/frame_layout.zig:171` No pointer-controlled right width. | S | splitter state |
| Draw under native title bar | `src/gui/app_titlebar.odin:23` | missing | `ui/gui/window.zig:159` Creates an ordinary resizable high-density window, not a transparent full-content title bar. | S | native window setup |
| Inset for native buttons | `src/gui/app_titlebar.odin:33` | partial | `ui/app/title_strip.zig:42` Pads the title row but does not integrate floating traffic lights. | S | native title bar |
| Drag window by unoccupied strip | `src/gui/app_titlebar.odin:51` | missing | `ui/gui/window.zig:159` No custom hit-test regions for content strip. | S | SDL hit test |
| Redraw during native live resize | `src/gui/app_live_resize.odin:25` | partial | `ui/gui/window.zig:684` Resize enqueues a size event; no live-resize watch drawing inside native tracking. | M | window event watch |
| Display sync | `src/gui/app_display.odin:9` | partial | `ui/gui/window.zig:185` Enables renderer vsync on window surfaces; no user sync toggle here. | S | display settings |
| Toggle left pane | `src/gui/app_layout.odin:255` | done | `ui/app/title_strip.zig:65` Left button returns left-toggle action. | S | panel state |
| Toggle right pane | `src/gui/app_layout.odin:255` | done | `ui/app/title_strip.zig:69` Right button returns right-toggle action. | S | panel state |
| Project and session breadcrumb | `src/gui/app_header.odin:693` | partial | `ui/app/title_strip.zig:45` Draws project and session labels but neither opens its menu. | S | breadcrumb selection |
| Empty session title | `src/gui/app_header.odin:643` | partial | `ui/app/app.zig:277` Falls back to New session; no first-prompt fallback in crumb resolver. | S | session title |
| Worker or Main breadcrumb | `src/gui/app_header.odin:701` | missing | `ui/app/title_strip.zig:48` Strip stops at session even with a worker selected. | S | worker selection |
| Project menu: switch active/recent session | `src/gui/app_header.odin:483` | missing | `ui/app/title_strip.zig:45` Project label has no open/recent list, row choice or keyboard navigation. | M | project/sessions and live registry |
| Project menu: new session, including empty list | `src/gui/app_header.odin:489` | missing | `ui/app/title_strip.zig:45` No always-available create row. | S | session/create |
| Session or worker menu: return to Main | `src/gui/app_header.odin:568` | missing | `ui/app/title_strip.zig:48` No Main choice on the breadcrumb. | S | worker menu |
| Session or worker menu: open worker | `src/gui/app_header.odin:592` | missing | `ui/app/title_strip.zig:48` No status-marked worker choices on crumb. | S | worker roster |
| Session or worker menu: open fork parent | `src/gui/app_header.odin:576` | missing | `ui/app/title_strip.zig:48` No parent row or lineage navigation. | S | fork lineage |
| Session or worker menu: no workers | `src/gui/app_header.odin:580` | missing | `ui/app/title_strip.zig:48` No nonselectable empty-roster message. | S | worker menu |
| Toggle session ⋯ menu | `src/gui/app_header.odin:716` | partial | `ui/app/title_strip.zig:52` Button appears only for an open session but discards activation. Its shared actions are in the sidebar context-menu batch. | S | session menu |
| Stale-host warning | `src/gui/app_host_restart.odin:33` | partial | `ui/app/link.zig:85` Reports build mismatch in a composer notice, not a persistent actionable strip. | S | host build identity |
| Restart stale host and reopen | `src/gui/app_host_restart.odin:114` | missing | `ui/app/link.zig:82` Notice has no restart or reopen action. | M | host lifecycle |

### Window and tab shortcuts

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Ctrl+Tab: next tab | `src/gui/app_input.odin:242` | missing | `ui/app/app.zig:1182` Modified Tab is rejected; plain Tab moves pane focus. | S | tab order |
| Ctrl+Shift+Tab: previous tab | `src/gui/app_input.odin:242` | missing | `ui/app/app.zig:1182` No reverse or wrapping tab walk. | S | tab order |
| Shift+Esc: maximize/restore split | `src/gui/app_input.odin:248` | done | `ui/app/app.zig:1092` Toggles maximized state when right pane is visible. | S | panel state |
| Cmd+O: project palette | `src/gui/app_input.odin:266` | missing | `ui/app/app.zig:1175` No project-palette binding (Odin opens the palette, not the native folder picker). | S | project palette |
| Cmd+B: sidebar | `src/gui/app_input.odin:268` | partial | `ui/app/app.zig:1178` Command B toggles; worker view only routes these keys from sidebar focus at `ui/app/app.zig:523`. | S | global key routing |
| Cmd+D: right pane | `src/gui/app_input.odin:270` | partial | `ui/app/app.zig:1179` Command D toggles with the same worker-focus restriction. | S | global key routing |
| Cmd+F: find in focused surface | `src/gui/app_input.odin:272` | missing | `ui/app/app.zig:1175` No routing to settings, panel or timeline search. | S | find routing |
| Cmd+backslash: cycle chat width | `src/gui/app_input.odin:273` | missing | `ui/app/app.zig:1175` No width-cycle command. | S | chat width setting |
| Cmd+Shift+[: previous session | `src/gui/app_input.odin:277` | missing | `ui/app/app.zig:1175` No backward session jump. | S | session order |
| Cmd+Shift+]: next session | `src/gui/app_input.odin:281` | missing | `ui/app/app.zig:1175` No forward session jump. | S | session order |
| Cmd+comma: settings | `src/gui/app_input.odin:283` | missing | `ui/app/app.zig:1175` No global settings toggle. | S | settings navigation |
| Cmd+R: reload | `src/gui/app_input.odin:286` | missing | `ui/app/app.zig:1175` No reload dispatch. | S | reload integration |
| Cmd+Shift+R: rebuild and reload | `src/gui/app_input.odin:286` | missing | `ui/app/app.zig:1175` No rebuild dispatch. | S | relaunch integration |
| Cmd+Shift+N: new session | `src/gui/app_input.odin:289` | missing | `ui/app/app.zig:1193` Only unmodified n in sidebar creates. | S | session/create |
| Cmd+N: new /btw | `src/gui/app_input.odin:290` | missing | `ui/app/app.zig:1175` No side-fork shortcut. | S | side sessions |
| Cmd+Shift+T: reopen /btw | `src/gui/app_input.odin:291` | missing | `ui/app/app.zig:1175` No reopen-last-side-chat shortcut. | S | side sessions |
| Cmd+Shift+E: Files | `src/gui/app_input.odin:292` | missing | `ui/app/app.zig:1175` No Files launcher binding. | S | Files surface |
| Ctrl+grave: Terminal | `src/gui/app_input.odin:293` | missing | `ui/app/app.zig:1175` No terminal launcher binding. | S | terminal surface |
| Cmd+W: context-sensitive close | `src/gui/app_input.odin:294` | missing | `ui/app/app.zig:1175` No close-key command for active tab or screen. | S | tab focus |
| Cmd+1–9: sidebar session jump | `src/gui/app_input.odin:295` | missing | `ui/app/app.zig:1175` No numbered session dispatch. | S | visible row order |
| F2: toggle painter cache | `src/gui/app_input.odin:297` | missing | `ui/app/app.zig:1175` No runtime cache toggle in window key map. | S | renderer control |
| F5: hot-reload restart | `src/gui/app_input.odin:298` | missing | `ui/app/app.zig:1175` No developer restart binding. | S | relaunch integration |
| Guard reload while work is in progress | `src/gui/app_rebuild.odin:71` | missing | `ui/app/app.zig:1175` No safe-reload decision or explanation for a busy worker, turn or pending prompt. | S | relaunch and activity state |
| Report build progress or failure | `src/gui/app_rebuild.odin:125` | missing | `ui/app/status.zig:274` No build job changes status from running to success or failure in the window. | M | development build job |

### Sidebar — toolbar, groups and rows

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Search button | `src/gui/app_sidebar.odin:1086` | missing | `ui/app/sidebar.zig:461` Hit state styles the field; click does not open session search. | S | palette routing |
| Active-only eye | `src/gui/app_sidebar.odin:1103` | partial | `ui/app/sidebar.zig:483` Filters current/running sessions; filter is not saved across launches. | S | client preferences |
| Open project folder | `src/gui/app_sidebar.odin:1107` | missing | `ui/app/sidebar.zig:489` Folder button discards its result. | M | folder picker and project switch |
| Create current-project session | `src/gui/app_sidebar.odin:1109` | done | `ui/app/sidebar.zig:491` Sends create intent and focuses composer; host creation is in `ui/app/link.zig:182`. | S | session/create |
| Settings gear | `src/gui/app_sidebar.odin:1126` | partial | `ui/app/sidebar.zig:506` Opens settings navigation in palette, not a settings-screen toggle. | S | settings navigation |
| Pinned section | `src/gui/app_sidebar.odin:1222` | partial | `ui/app/sidebar.zig:311` Shows pin heading only for nonempty pins and lists project-tagged rows; pin input is fixture-only. | S | saved pins |
| Project groups and branch | `src/gui/app_sidebar.odin:989` | partial | `ui/app/sidebar.zig:691` Renders branch if supplied; live session list is for one project, branch and extra groups come from fixture. | M | project catalog and branch metadata |
| Fold project | `src/gui/app_sidebar.odin:1006` | done | `ui/app/sidebar.zig:657` Toggles group and retains current session when folded. | S | local layout |
| Folded group status/count | `src/gui/app_sidebar.odin:1000` | done | `ui/app/sidebar.zig:703` Draws urgency mark for hidden activity and session count. | S | session summaries |
| Drag project before another or to end | `src/gui/app_sidebar.odin:704` | missing | `ui/app/sidebar.zig:655` Header dispatch toggles fold; no drag target, insertion line or saved order. | M | project ordering |
| No Project group | `src/gui/app_sidebar.odin:1015` | missing | `ui/app/sidebar.zig:317` Planner iterates registered groups; no loose-session tray or independent fold. | S | ungrouped sessions |
| Show more | `src/gui/app_sidebar.odin:1041` | partial | `ui/app/sidebar.zig:840` Reveals next local batch; host list fetches only its first page (`ui/app/link.zig:64`). | S | session pagination |
| Show less | `src/gui/app_sidebar.odin:1046` | done | `ui/app/sidebar.zig:846` Resets group to its initial row limit. | S | local layout |
| Select session | `src/gui/app_sidebar.odin:730` | done | `ui/app/sidebar.zig:744` Selection sends an open intent and focuses composer. | S | session/subscribe |
| Open-row highlight | `src/gui/app_sidebar.odin:724` | partial | `ui/app/sidebar.zig:753` Highlights current session but does not transfer fill to its viewed worker child. | S | worker tree |
| Status glyph and reason | `src/gui/app_sidebar.odin:746` | partial | `ui/app/sidebar.zig:770` Uses one colored pyramid, as intended. The row does not show the reason for the state. | S | session status |
| Clipped session title | `src/gui/app_sidebar.odin:762` | done | `ui/app/sidebar.zig:925` Fits title at a codepoint boundary with ellipsis. | S | text metrics |
| Session age | `src/gui/app_sidebar.odin:789` | partial | `ui/app/sidebar.zig:815` Formats last-active time but requires a fixture clock. | S | live clock |
| Unread indication | `src/gui/app_sidebar.odin:762` | partial | `ui/app/sidebar.zig:271` Supports unread styling; live updates do not maintain unread marks. | S | per-session read state |
| Held-command number hint | `src/gui/app_sidebar.odin:783` | missing | `ui/app/sidebar.zig:815` Age slot has no numbered shortcut overlay. | S | modifier state |
| Session hover details | `src/gui/app_sidebar.odin:757` | missing | `ui/app/sidebar.zig:751` Hover only changes row appearance; no full title or status tooltip. | S | row tooltip |
| Worker count/fold | `src/gui/app_sidebar.odin:768` | missing | `ui/app/sidebar.zig:363` Session row has no worker count or fold control. | S | worker tree |
| Nested worker rows | `src/gui/app_sidebar.odin:855` | missing | `ui/app/sidebar.zig:363` No child rows, role/attention icons, objective or age. | M | worker hierarchy |
| Worker state and line counts | `src/gui/app_sidebar.odin:876` | missing | `ui/app/sidebar.zig:363` No colored detail line or additions/deletions in the tree. Follow the host state for the same run on each update, without checking a client PID. Test Failed → Queued → Running and Done → Queued → Running with the sidebar open and no restart (reference fix `ad0c8cf45`). | S | worker metadata |
| Select worker from tree | `src/gui/app_sidebar.odin:842` | partial | `ui/app/diff_view.zig:550` Only the center launcher has a worker target; cannot open one under another owner in the sidebar. | M | worker tree and owner switch |
| Worker hover card | `src/gui/app_sidebar.odin:1248` | missing | `ui/app/sidebar.zig:620` Row dispatcher has no worker hover target. | S | worker tree |
| Side-chat child row | `src/gui/app_sidebar.odin:920` | missing | `ui/app/sidebar.zig:620` No /btw question row to select under its owner. | M | side-session model |
| Oracle child row | `src/gui/app_sidebar.odin:919` | missing | `ui/app/sidebar.zig:620` No oracle row, hover card or ellipsis trigger. | M | side-session model |
| Navigate visible sessions with the keyboard | `src/gui/app_sidebar.odin:730` | done | `ui/app/app.zig:1143` Up and Down select. Enter opens the session and moves focus to the composer. | S | visible session order |

### Sidebar context menus

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Session: copy ID | `src/gui/app_ctxmenu.odin:257` | missing | `ui/app/sidebar.zig:742` No clipboard command for row ID. | S | clipboard |
| Session: pin/unpin (also hover button) | `src/gui/app_ctxmenu.odin:258` | missing | `ui/app/sidebar.zig:742` No pin mutation on click or context press. | S | saved pins |
| Session: clone current | `src/gui/app_ctxmenu.odin:259` | missing | `ui/app/sidebar.zig:742` No fork action. | M | session/fork |
| Session: continue in another project | `src/gui/app_ctxmenu.odin:260` | missing | `ui/app/sidebar.zig:742` No destination chooser or targeted fork. | M | project picker and fork |
| Session: rename inline | `src/gui/app_ctxmenu.odin:263` | missing | `ui/app/sidebar.zig:742` No edit field, Enter commit or Escape/outside cancel. | S | session/update |
| Session: mark noncurrent unread | `src/gui/app_ctxmenu.odin:264` | missing | `ui/app/sidebar.zig:742` No read-state write. | S | read markers |
| Session: reveal file | `src/gui/app_ctxmenu.odin:265` | missing | `ui/app/sidebar.zig:742` No reveal command. | S | platform reveal |
| Session: export Markdown | `src/gui/app_ctxmenu.odin:267` | missing | `ui/app/sidebar.zig:742` No export destination or Markdown writer invoked. | M | session snapshot and file output |
| Session: rebuild and reload | `src/gui/app_ctxmenu.odin:269` | missing | `ui/app/sidebar.zig:742` No developer reload action. | M | build/relaunch integration |
| Session: dismiss listed workers | `src/gui/app_ctxmenu.odin:271` | missing | `ui/app/sidebar.zig:742` No dismiss command. | S | worker roster |
| Session: hide noncurrent | `src/gui/app_ctxmenu.odin:272` | missing | `ui/app/sidebar.zig:742` No visibility mutation or current-row guard. | S | saved visibility |
| Session: move to trash | `src/gui/app_ctxmenu.odin:273` | missing | `ui/app/sidebar.zig:742` No trash request or busy confirmation. | M | trash and busy state |
| Session: end | `src/gui/app_ctxmenu.odin:274` | missing | `ui/app/sidebar.zig:742` No end request or confirmation. | M | session end |
| Project: open pending worktree cleanup | `src/gui/app_ctxmenu.odin:277` | missing | `ui/app/sidebar.zig:655` No pending-cleanup command. | M | cleanup queue |
| Project: copy path | `src/gui/app_ctxmenu.odin:279` | missing | `ui/app/sidebar.zig:655` No header clipboard command. | S | project root and clipboard |
| Project: pin/unpin (also hover button) | `src/gui/app_ctxmenu.odin:280` | missing | `ui/app/sidebar.zig:655` No project pin state or mutation. | S | saved ordering |
| Project: hide noncurrent | `src/gui/app_ctxmenu.odin:281` | missing | `ui/app/sidebar.zig:655` No hide command or current-project guard. | S | saved visibility |
| Worker/oracle: copy target ID | `src/gui/app_ctxmenu.odin:151` | missing | `ui/app/sidebar.zig:620` No worker or oracle row menu. | S | target identity and clipboard |
| Worker/oracle: cite in owner draft | `src/gui/app_ctxmenu.odin:152` | missing | `ui/app/sidebar.zig:620` No target/draft dispatch. | S | owner draft |
| Worker/oracle: ask | `src/gui/app_ctxmenu.odin:153` | missing | `ui/app/sidebar.zig:620` No target-question dispatch. | M | owner session |
| Worker: change model | `src/gui/app_ctxmenu.odin:154` | missing | `ui/app/sidebar.zig:620` No worker-row model chooser. | S | worker model action |
| Worker: resume paused worker | `src/gui/app_ctxmenu.odin:155` | missing | `ui/app/sidebar.zig:620` No conditional resume action. | S | worker resume |
| Session: close open session | `src/gui/app_ctxmenu.odin:270` | missing | `ui/app/sidebar.zig:742` Click opens a session. The row has no close command. | S | open-session registry |
| Session: stop running turn | `src/gui/app_ctxmenu.odin:275` | missing | `ui/app/sidebar.zig:742` No row interrupt. Escape interrupts only the foreground at `ui/app/app.zig:1107`. | S | turn/interrupt |
| Project: reveal hidden sessions | `src/gui/app_ctxmenu.odin:276` | missing | `ui/app/sidebar.zig:655` No conditional unhide command. The eye is an activity filter. | S | saved visibility |
| Project: new session here (also hover button) | `src/gui/app_ctxmenu.odin:278` | missing | `ui/app/sidebar.zig:655` Header folds. The toolbar creates only for the current project. | S | project-targeted create |

### Session switch, startup and empty states

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Keep background sessions live in UI | `src/gui/app_sessions.odin:590` | partial | `ui/app/link.zig:123` Switch subscribes to the new session and unsubscribes the old. Host work can continue, but the client ignores other sessions’ events. | M | multi-session subscriptions |
| Instant switch to already-open session | `src/gui/app_sessions.odin:251` | missing | `ui/app/link.zig:115` Each open subscribes with full snapshot and rebuilds one timeline; no retained session view. | M | session view cache |
| Unseen activity divider on return | `src/gui/app_unseen.odin:88` | missing | `ui/app/link.zig:484` Drops noncurrent events; no leave watermark or unseen summary. | M | per-session event sequence |
| Large history initial open | `src/gui/app_hist.odin:195` | partial | `ui/app/link.zig:115` Awaits and loads a full snapshot before setting current. No background history decode on this path. | M | bounded initial snapshot |
| First run: configure provider | `src/gui/app_layout.odin:1007` | missing | `ui/app/timeline_view.zig:1202` Empty layout has no provider setup button. | S | provider settings |
| Empty session: continue last | `src/gui/app_layout.odin:1026` | missing | `ui/app/timeline_view.zig:1202` No last-active-session button. | S | project/sessions |
| Empty session: choose recent | `src/gui/app_layout.odin:1039` | missing | `ui/app/timeline_view.zig:1202` No recent-session picker in empty center. | S | project/sessions |
| Start with -c | `src/gui/main.odin:215` | missing | `ui/gui/main.zig:169` The headless session option exists; no continue-last flag. | S | last-session selection |
| Reconnect after a lost link | `docs/design/zig-port/14-tui.md:407` | done | `ui/app/link.zig:553` Retries the connection and resumes the subscription after the last sequence. A resync fetches a fresh snapshot. | M | wire reconnect and replay |

### Session lifecycle, recovery and quit

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Confirm end or busy trash | `src/gui/app_end_session.odin:224` | missing | `ui/app/link.zig:160` No confirmed end/trash intent or reason modal. | M | session ownership and lifecycle |
| Cancel end or trash (default Enter) | `src/gui/app_end_session.odin:223` | missing | `ui/app/app.zig:550` No lifecycle modal or safe default action. | S | end confirmation |
| Pending continuation status | `src/gui/app_continue.odin:35` | missing | `ui/app/link.zig:495` No waiting/pending presentation or continuation event dispatch. | S | continuation state |
| Edit continuation message | `src/gui/app_continue.odin:38` | missing | `ui/app/link.zig:160` No edit-message intent. | S | continuation command |
| Edit continuation time | `src/gui/app_continue.odin:38` | missing | `ui/app/link.zig:160` No edit-time intent. | S | continuation command |
| Cancel continuation | `src/gui/app_continue.odin:38` | missing | `ui/app/link.zig:160` No cancel-continuation intent. | S | continuation command |
| Recover queued prompts | `src/gui/app_queue_keep.odin:118` | partial | `ui/app/link.zig:207` Submission recognizes host queueing; no client rehydration of editable rows and attached images on reopen. | M | queue snapshot and attachments |
| Recover per-session composer draft | `src/gui/app_queue_keep.odin:93` | missing | `ui/gui/main.zig:417` Loads fixture draft, not a saved user draft after restart. | M | draft storage |
| Recover composer images | `src/gui/app_queue_keep.odin:122` | missing | `ui/app/link.zig:118` Session open does not restore stashed composer attachments. | M | attachment persistence |
| Save local UI changes and retry failed saves | `src/gui/app_state.odin:142` | missing | `ui/gui/main.zig:635` The frame loop resets its arena and performs live intents. No debounced client view-state write, retry or flush on shutdown. | M | client state store |

### Quit dialog

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Prompt when quitting with live workers | `src/gui/app_quit.odin:94` | missing | `ui/gui/window.zig:691` Window close sets quit flag unconditionally; no live-worker census or cost summary. | M | live worker roster |
| Stop and save | `src/gui/app_quit.odin:274` | missing | `ui/gui/window.zig:691` No bounded worker pause/save before quitting. | M | worker pause and save |
| Keep running | `src/gui/app_quit.odin:275` | partial | `ui/gui/main.zig:634` Exits renderer loop without worker stop, but provides no explicit keep-running choice. | S | quit dialog |
| Cancel quit | `src/gui/app_quit.odin:276` | missing | `ui/gui/window.zig:691` Cannot retract window-close request in a dialog. | S | quit dialog |
| Remember quit choice | `src/gui/app_quit.odin:260` | missing | `ui/gui/window.zig:691` No stored stop/keep preference. | S | client preferences |

### Center strip and worker previews

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Permanent Main, including empty roster | `src/gui/app_tabs.odin:346` | done | `ui/app/diff_view.zig:422` Always draws Main; selecting it clears worker selection. | S | local tabs |
| Open center + menu | `src/gui/app_surfaces.odin:230` | done | `ui/app/diff_view.zig:431` Places launcher immediately after Main, before workers. | S | launcher |
| Worker preview | `src/gui/app_workers.odin:465` | done | `ui/app/worker_tabs.zig:101` A launcher selection reuses the unpinned slot or adds one; selecting an open worker focuses its existing tab. | S | worker roster |
| Pin/unpin preview | `src/gui/app_tab_order.odin:244` | done | `ui/app/diff_view.zig:409` Worker context menu toggles pin. Pin survives preview replacement; unpin removes a competing preview. | S | worker tab state |
| Select open worker | `src/gui/app_tabs.odin:390` | done | `ui/app/diff_view.zig:455` Select updates active worker without opening another slot. | S | tab state |
| Close worker × | `src/gui/app_tabs.odin:386` | done | `ui/app/worker_tabs.zig:119` Removes slot; closing active worker returns to Main. | S | tab state |
| Worker tab label and hover | `src/gui/app_tabs.odin:375` | partial | `ui/app/worker_tabs.zig:24` Label is ID, not objective. Status colors the square; no role/attention/result tooltip. | S | worker metadata |
| Restore tabs on roster refresh | `src/gui/app_tab_order.odin:100` | partial | `ui/app/worker_tabs.zig:79` Matches surviving IDs, pins and active slot; no saved per-session strip order. | M | session tab store |
| Select Oracle tab | `src/gui/app_tabs.odin:355` | missing | `ui/app/diff_view.zig:434` Only worker tabs follow the launcher. | S | oracle session |
| Close Oracle tab | `src/gui/app_tabs.odin:353` | missing | `ui/app/diff_view.zig:434` No oracle tab-close action. | S | oracle session |
| Select /btw tab | `src/gui/app_tabs.odin:363` | missing | `ui/app/diff_view.zig:434` No side-chat tab or owner switch. | S | side session |
| Close /btw tab | `src/gui/app_tabs.odin:361` | missing | `ui/app/diff_view.zig:434` No side-chat close action. | S | side session |

### Both tab strips: overflow and ordering

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Scroll overflowing tabs with wheel | `src/gui/app_tabs.odin:179` | missing | `ui/app/diff_view.zig:277` Strip row has no horizontal wheel scroll. | S | strip viewport |
| Previous clipped tab arrow | `src/gui/app_tabs.odin:167` | missing | `ui/app/diff_view.zig:277` No leading-edge reveal button. | S | strip viewport |
| Next clipped tab arrow | `src/gui/app_tabs.odin:161` | missing | `ui/app/diff_view.zig:277` No trailing-edge reveal button. | S | strip viewport |
| Reveal newly active tab | `src/gui/app_tabs.odin:117` | missing | `ui/app/diff_view.zig:419` Selection changes active fill, not strip scroll offset. | S | strip viewport |
| Drag reorder within strip | `src/gui/app_tab_order.odin:122` | missing | `ui/app/diff_view.zig:327` Tab handles select, close and worker pin, not drag or insertion position. | M | ordered strip state |
| Menu: move to start | `src/gui/app_tab_order.odin:246` | missing | `ui/app/diff_view.zig:409` Only worker pin action; no move within pin group. | S | ordered strip state |
| Menu: move to end | `src/gui/app_tab_order.odin:247` | missing | `ui/app/diff_view.zig:409` No end-of-group move action. | S | ordered strip state |
| Menu: close tab | `src/gui/app_tab_order.odin:248` | missing | `ui/app/diff_view.zig:409` Close exists as ×, not as context action. | S | tab menu |
| Menu: close other tabs | `src/gui/app_tab_order.odin:249` | missing | `ui/app/diff_view.zig:409` No bulk close excluding selected tab. | S | tab menu |
| Menu: close tabs to right | `src/gui/app_tab_order.odin:250` | missing | `ui/app/diff_view.zig:409` No positional bulk close. | S | tab menu |
| Menu: pin right-pane tab | `src/gui/app_tab_order.odin:244` | missing | `ui/app/diff_view.zig:466` Right pane has fixed Diff chrome, not a pinnable tab. | S | shared tab model |

### Split and launcher

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open right + menu | `src/gui/app_panel.odin:118` | done | `ui/app/diff_view.zig:482` Right + toggles the anchored launcher. | S | launcher |
| Dismiss launcher | `src/gui/app_surfaces.odin:237` | done | `ui/app/app.zig:1068` Outside press closes it; Escape closes via key dispatch. | S | popup routing |
| Open Diff (D/Enter) | `src/gui/app_surfaces.odin:205` | partial | `ui/app/app.zig:1057` Reveals right Diff on D/Enter; center selection also targets right rather than inserting a center tab. | S | split destination |
| Open Files (F) | `src/gui/app_surfaces.odin:208` | missing | `ui/app/diff_view.zig:533` Files entry disabled; no F dispatch. | M | Files surface |
| Open Plan (A) | `src/gui/app_surfaces.odin:207` | missing | `ui/app/diff_view.zig:533` Plan entry disabled; no A dispatch. | M | Plan surface |
| Open Terminal (T) | `src/gui/app_surfaces.odin:209` | missing | `ui/app/diff_view.zig:533` Terminal entry disabled; no T dispatch. | M | terminal lifecycle |
| Open image tab | `src/gui/app_panel.odin:108` | missing | `ui/app/diff_view.zig:533` Image entry disabled; no image tab selection. | M | image source |
| Open /btw from + | `src/gui/app_tabs.odin:359` | missing | `ui/app/diff_view.zig:533` Side-chat entry disabled. | M | side fork |
| Select alternate right tab | `src/gui/app_panel.odin:101` | missing | `ui/app/diff_view.zig:466` Right strip always renders Diff; no selected surface index. | M | shared strip state |
| Close right tab | `src/gui/app_panel.odin:86` | partial | `ui/app/app.zig:638` Diff × hides right pane; no independent close for other surfaces. | S | shared strip state |
| Move tab between splits | `src/gui/app_tab_order.odin:122` | missing | `ui/app/diff_view.zig:463` Separate fixed strip implementations; neither transfers ownership on drop. Odin anchor is its within-strip drag surface. | L | shared tab model |
| Expand split | `src/gui/app_panel.odin:129` | done | `ui/app/app.zig:639` Maximize action sets panel_maxed. | S | panel state |
| Restore split | `src/gui/app_panel.odin:134` | done | `ui/app/app.zig:640` Restore layout clears panel_maxed; Escape also clears it. | S | panel state |
| Return to prior session’s pane | `src/gui/app_panel_keep.odin:143` | missing | `ui/app/app.zig:634` Draws one app-wide Diff state; no session-keyed restore of view or scroll. | M | per-session pane state |

## Composer, menus and dialogs

### Composer — prompt and inline context

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Focus border and rounded prompt | `src/gui/app_center.odin:330` | done | `ui/app/composer.zig:514` Draws a pill with a focus-dependent border. | S | text input |
| Send nonblank text with Enter | `src/gui/app_center.odin:339` | done | `ui/app/link.zig:197` Blank input is ignored; creates a session if needed, then sends text. | S | turn/start |
| Shift+Enter newline | `src/gui/app_center.odin:339` | done | `ui/app/composer.zig:536` Multiline submit input accepts Shift+Enter or Alt+Enter for a newline. | S | text input |
| Choose Cmd+Enter instead of Enter to send | `src/gui/app_center.odin:339` | missing | `ui/app/composer.zig:537` Enter policy is fixed to submit; no send-preference branch. | S | keyboard settings |
| Browse sent prompts with Up and Down | `src/gui/app_history.odin:178` | done | `ui/app/composer.zig:584` Unused arrows walk history loaded from the timeline. | S | session history |
| Escape from recall | `src/gui/app_history.odin:173` | done | `ui/app/composer.zig:590` Restores the draft instead of sending the recalled prompt. | S | history cursor |
| Switch sessions with draft and caret | `src/gui/app_history.odin:115` | done | `ui/app/composer.zig:370` Restores the keyed in-memory draft and caret. | S | session identity |
| Undo and redo | `src/gui/app_mention.odin:535` | done | `ui/app/composer.zig:541` Input owns undo history; programmatic mention edits use it too. | S | text editor |
| IME composition | `src/gui/app_history.odin:171` | done | `ui/app/composer.zig:533` Uses shared text input; ui/gui/input.zig:171 forwards SDL editing and ui/ymui/text_input.zig:600 handles preedit. | S | SDL text input |
| Keep text after refused send | `src/gui/app_center.odin:356` | done | `ui/app/link.zig:203` Remote refusal sets the reason; only acceptance calls sent and clears the prompt. | S | turn/start |
| Turn large paste into a chip | `src/gui/app_attach.odin:227` | done | `ui/app/mention.zig:1121` Stores pasted text and inserts a bounded label instead of flooding the editor. | S | paste hook |
| Send pasted text as numbered context | `src/gui/app_context_tokens.odin:40` | done | `ui/app/mention.zig:1208` Builds numbered references and appends each referenced body once. | S | turn/start |
| Add selected diff lines as context | `src/gui/app_tokens.odin:134` | missing | `ui/app/mention.zig:1121` Token store accepts pasted bodies, not a diff path/range selection. | M | diff selection |
| Restore sent context chips and hover detail | `src/gui/app_context_tokens.odin:259` | missing | `ui/app/mention.zig:1186` Expands on send; no inverse sent-bubble chip renderer here. | M | timeline context parser |

### Composer — shell lines

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Tag a shell line before sending | `docs/design/zig-port/14-tui.md:417` | done | `ui/app/composer.zig:494` Shows sandboxed and bypass tags; bypass uses danger styling. | S | composer and command identity |
| Run a shell line | `docs/design/zig-port/14-tui.md:420` | done | `ui/app/link.zig:215` Sends the trimmed command and bypass flag via command/exec. A refusal keeps the text. | S | composer and command identity |
| Treat pasted ! text as a prompt | `docs/design/zig-port/14-tui.md:416` | missing | `ui/app/composer.zig:193` Classifies by prefix only. A short paste gets no distinct origin flag. | S | composer and command identity |
| Interrupt the running command | `docs/design/zig-port/14-tui.md:423` | partial | `ui/app/link.zig:234` Escape interrupts the recorded command item. There is no corresponding global Ctrl+C interrupt. | S | composer and command identity |

### Composer footer — actions and pickers

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Model and thinking label | `src/gui/app_header.odin:767` | done | `ui/app/prompt_footer.zig:49` Shows model and current level, or just the model; click opens picker. | S | model and thinking state |
| Access label and sandbox suffix | `src/gui/app_header.odin:797` | done | `ui/app/prompt_footer.zig:43` Renders access_label with disclosure arrow; click opens access choices. | S | mode and sandbox state |
| Send button | `src/gui/app_center.odin:420` | partial | `ui/app/prompt_footer.zig:65` Round arrow submits nonempty text. No busy clock, queued-edit checkmark or blocked-reason tooltip. | S | queue state |
| Stop an active turn | `src/gui/app_center.odin:409` | partial | `ui/app/prompt_footer.zig:63` Empty running prompt exposes Stop; app dispatches interrupt. No pending-stop latch or retry hint. | S | turn/interrupt |
| Queue/edit hint | `src/gui/app_center.odin:384` | missing | `ui/app/prompt_footer.zig:60` Spacer has no text explaining queue or save. | S | queue editor |
| Choose model | `src/gui/app_header.odin:203` | done | `ui/app/palette.zig:549` Marks current provider/id; writes selected or typed model. | S | model/list, settings/write |
| Group models by provider | `src/gui/app_header.odin:377` | missing | `ui/app/palette.zig:545` One flat iteration; no provider headers. | S | provider metadata |
| No-key marks and missing models | `src/gui/app_header.odin:203` | partial | `ui/app/palette.zig:831` Loading and no-model hint, plus typed provider/id fallback; no per-provider key marks. | S | provider credentials metadata |
| Set thinking in model menu | `src/gui/app_thinking_levels.odin:37` | missing | `ui/app/palette.zig:543` Model level lists only model rows, no supported thinking band or inherited-source label. | M | model capability levels |
| Set access mode | `src/gui/app_security.odin:131` | done | `ui/app/palette.zig:581` Enumerates modes, marks current and emits settings write. | S | settings/write |
| Toggle sandbox | `src/gui/app_sandbox.odin:76` | done | `ui/app/palette.zig:595` Adds a marked Sandbox toggle if schema offers the setting. | S | settings schema/write |
| Picker keyboard navigation | `src/gui/app_header.odin:144` | partial | `ui/app/palette.zig:662` Up/Down wrap, Enter chooses, Esc backs out; no Home/End handler. | S | picker keys |
| Choose a footer row by pointer | `src/gui/app_header.odin:203` | done | `ui/app/palette.zig:858` Footer-originated rows hit-test and close on choice. | S | footer palette |

### Field edit popup

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Cut selection | `src/gui/app_field_menu.odin:24` | missing | `ui/app/composer.zig:533` Keyboard cut exists; no field menu with masked/empty-selection gating. | S | field context menu |
| Copy selection | `src/gui/app_field_menu.odin:25` | missing | `ui/app/composer.zig:533` Keyboard copy exists; no selection-aware Copy row. | S | field context menu |
| Paste clipboard | `src/gui/app_field_menu.odin:26` | missing | `ui/app/composer.zig:544` Text paste hook exists; no enabled-by-clipboard Paste row. | S | field context menu |
| Select All | `src/gui/app_field_menu.odin:27` | missing | `ui/app/composer.zig:533` Text editor exists; no nonempty-field Select All menu item. | S | field context menu |
| Attach files… | `src/gui/app_field_menu.odin:29` | missing | `ui/app/prompt_footer.zig:42` Paperclip disabled; no popup action to choose files. | S | file picker |
| Insert file (@) | `src/gui/app_field_menu.odin:30` | missing | `ui/app/app.zig:1007` Typing @ activates suggestions; no menu insertion at caret. | S | field context menu |
| Dictate | `src/gui/app_field_menu.odin:31` | missing | `ui/app/prompt_footer.zig:62` Mic disabled; no field menu trigger. | S | mic service |
| Clear prompt | `src/gui/app_field_menu.odin:46` | missing | `ui/app/composer.zig:541` Undo exists but no clear-as-one-edit popup action. | S | field context menu |

### Queue and steer

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Queue a follow-up during a turn | `src/gui/app_center.odin:350` | done | `ui/app/link.zig:202` Plain turn/start may return queued; composer clears only after success. | S | turn/start |
| Steer typed text at next boundary (Cmd+Enter or Cmd+click) | `src/gui/app_center.odin:353` | missing | `ui/app/link.zig:202` Submit sends no mode distinguishing steer from follow-up. | M | turn/start mode |
| List queued prompts and pending steers | `src/gui/app_queue.odin:342` | missing | `ui/app/timeline_view.zig:1197` Timeline has no queue/list projection or actionable pending bubbles. | M | queue/list |
| Collapse or show all queued rows | `src/gui/app_queue.odin:443` | missing | `ui/app/timeline_view.zig:1197` No folded queue group or independent queue scroll. | S | queue rows |
| Expand or collapse long queued text | `src/gui/app_queue.odin:335` | missing | `ui/app/timeline_view.zig:1197` No per-bubble fold state. | S | queue rows |
| Edit pending prompt; stash current draft | `src/gui/app_queue.odin:170` | missing | `ui/app/composer.zig:355` Session drafts exist, but no queue-row editing stash. | M | queue rows |
| Save edited prompt | `src/gui/app_queue.odin:219` | missing | `ui/app/link.zig:202` Submit starts a turn, not a queue replacement. | M | queue mutation |
| Cancel edit and restore old draft | `src/gui/app_queue.odin:185` | missing | `ui/app/composer.zig:345` Escape restores history browsing, not a queue-edit stash. | S | queue editor |
| Remove one queued prompt | `src/gui/app_queue.odin:422` | missing | `ui/app/link.zig:153` Intent dispatcher has no queue/cancel. | S | queue/cancel |
| Send selected row now | `src/gui/app_queue.odin:245` | missing | `ui/app/link.zig:202` No queued-item send/steer intent. | M | queue row identity |
| Steer first queued prompt (⌘⇧Enter on empty) | `src/gui/app_queue.odin:323` | missing | `ui/app/app.zig:1175` No first-row shortcut. | S | queue actions |
| Edit newest queued prompt (Alt+Up) | `src/gui/app_queue.odin:326` | missing | `ui/app/composer.zig:583` History ignores modified arrows; no queue editor. | S | queue actions |
| Pull pending steer for editing | `src/gui/app_queue.odin:393` | missing | `ui/app/link.zig:153` No pull, edit or re-steer dispatch. | M | pending steer identity |
| Return pending steer to queue | `src/gui/app_queue.odin:397` | missing | `ui/app/link.zig:153` No action changes an undelivered steer to a follow-up. | M | queue mutation |
| Stop and clear pending messages back into draft | `src/gui/app_queue.odin:253` | partial | `ui/app/link.zig:230` Interrupts command or turn; no queue/clear or restoration of outstanding text/images. | M | queue/clear |
| Recover queued drafts on agent exit | `src/gui/app_queue.odin:275` | missing | `ui/app/composer.zig:258` A refused new send stays, but no queued-row recovery on disconnect. | M | queue snapshot |

### Composer status strip

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Continue held Main mail | `src/gui/app_held.odin:29` | missing | `ui/app/status.zig:274` No held count, item tooltip or one-shot release button. | S | held mail state and release |
| Trust current working tree | `src/gui/app_trust.odin:27` | missing | `ui/app/status.zig:274` No untrusted-root indicator, skipped-content tooltip or Trust action. | S | trust state and command |
| Offer missing grammars | `src/gui/app_grammars.odin:100` | done | `ui/app/app.zig:903` Automatic grammar notice appears above prompt; explicitly opened card is centered. | S | grammar census |
| Install selected languages | `src/gui/app_grammars.odin:127` | done | `ui/app/grammar_card.zig:302` Choose languages then install the queued IDs; keyboard and buttons supported. | S | grammars/install |
| Dismiss for now | `src/gui/app_grammars.odin:123` | done | `ui/app/grammar_card.zig:274` Later dismisses without installing. | S | grammar offer state |
| Track grammar progress and refusal | `src/gui/app_grammars.odin:49` | done | `ui/app/grammar_card.zig:187` Tracks per-language progress and completion; refused handler clears pending install state. | S | grammar events |

### Attachments

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Choose multiple files; cancel/error returns to composer | `src/gui/app_attach.odin:267` | missing | `ui/app/prompt_footer.zig:42` Paperclip is drawn disabled; no native picker or callback. | M | SDL file picker |
| Drop a file or local URI | `src/gui/app_attach.odin:169` | partial | `ui/app/composer.zig:533` SDL emits path and position (ui/gui/input.zig:271); composer does not consume the drop. | M | drop dispatch |
| Insert non-image or directory as @mention | `src/gui/app_attach.odin:203` | missing | `ui/app/mention.zig:411` Can complete a typed mention, not convert picked/dropped paths at caret. | S | file intake |
| Paste clipboard image without text | `src/gui/app_attach.odin:238` | missing | `ui/app/composer.zig:544` Paste hook takes text; no PNG/JPEG bytes or sniffing. | M | clipboard image intake |
| Reject excessive count, individual/total bytes or unreadable file | `src/gui/app_attach.odin:175` | missing | `ui/app/prompt_footer.zig:42` No attachment intake, limits or refusal notices. | S | attachment store |
| Insert or delete image chips in text order | `src/gui/app_tokens.odin:195` | missing | `ui/app/mention.zig:1075` Handles padded text tokens; no image-byte ownership or remapping after removal. | M | image token store |
| Send ordered image payload | `src/gui/app_attach.odin:154` | missing | `ui/app/link.zig:202` turn/start supplies text only; no input.images. | M | attachment encoding |
| Restore draft images on session switch | `src/gui/app_history.odin:122` | missing | `ui/app/composer.zig:370` Restores text/caret, not associated image bytes. | M | draft attachment store |
| Keep image thumbnails with queued rows and edits | `src/gui/app_queue.odin:456` | missing | `ui/app/link.zig:207` Only queued acknowledgment is retained; no row thumbnails or image round trip. | M | queue and image stores |
| Recover images on rejected steer | `src/gui/app_attach.odin:142` | missing | `ui/app/link.zig:204` Remote refusal retains text, not detached pending images. | S | steer attachment ownership |

### Dictation

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Start and stop local dictation | `src/gui/app_mic.odin:143` | missing | `ui/app/prompt_footer.zig:62` Mic control is disabled; no recording or transcribing state. | L | local speech helper |
| Push to talk (⌘⇧D); tap to toggle | `src/gui/app_mic.odin:80` | missing | `ui/app/app.zig:1175` No mic key-down/key-up duration handler. | M | capture state |
| Cancel by × or Escape | `src/gui/app_center.odin:403` | missing | `ui/app/prompt_footer.zig:62` No active-recording cancel control. | S | capture state |
| Show loading, level meter and recording status | `src/gui/app_mic.odin:254` | missing | `ui/app/prompt_footer.zig:62` Static icon, no levels or status feedback. | S | helper events |
| Show partial transcript | `src/gui/app_mic.odin:257` | missing | `ui/app/composer.zig:533` No fixed/live transcript overlay while recording. | M | partial speech events |
| Insert final transcript once at target caret | `src/gui/app_mic.odin:280` | missing | `ui/app/composer.zig:544` Ordinary paste only; no deferred spoken text, target field or modal guard. | M | field focus and helper events |
| Report missing engine/model or helper failure | `src/gui/app_mic.odin:159` | missing | `ui/app/prompt_footer.zig:62` No availability check, recovery or diagnostic. | M | speech service |
| Select dictation model and language | `src/gui/app_settings_mic.odin:94` | missing | `ui/app/palette.zig:483` Generic schema settings, no local voice model/language picker. | M | local model discovery |

### Mention picker

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Find project files at @ | `src/gui/app_mention.odin:452` | done | `ui/app/link.zig:353` Queries files/find for the active session and supplies returned paths to the menu. | S | files/find |
| Browse home, absolute or parent directory prefixes | `src/gui/app_mention.odin:389` | missing | `ui/app/link.zig:353` Passes current session and query; no directory-prefix browser or dot-entry filtering. Resolve these paths on the server, not the client. | M | server directory listing |
| Complete a quoted file path | `src/gui/app_mention.odin:522` | done | `ui/app/mention.zig:411` Replaces active path, quoting spaces; applies an undoable edit. | S | mention parser |
| Navigate with Up/Down, accept with Enter/Tab, dismiss with Esc | `src/gui/app_mention.odin:540` | done | `ui/app/mention.zig:914` Wraps selection; empty Enter can send and empty Tab falls through. | S | composer focus |
| Place popup at caret and flip if clipped | `src/gui/app_mention.odin:634` | partial | `ui/app/app.zig:912` Menu layer is above the prompt, not positioned from the character caret. | S | caret geometry |
| Hover and click a file result | `src/gui/app_mention.odin:658` | missing | `ui/app/mention.zig:994` Draws selected rows without a pointer interaction or click-to-accept. | S | row hit testing |
| Choose structural kind | `src/gui/app_mention.odin:248` | done | `ui/app/mention.zig:818` Filters structural kinds; indicates missing path or no matching kind. | S | kind vocabulary |
| Complete symbol or bind a folder result to its file | `src/gui/app_mention.odin:534` | done | `ui/app/mention.zig:427` Selector edit can replace path and selector together. | S | symbols/find |
| Loading, incomplete and unavailable symbol lookup | `src/gui/app_mention.odin:319` | done | `ui/app/mention.zig:769` Distinguishes searching, no match, partial and unavailable; remote refusal reports its reason at link.zig:379. | S | lookup status |
| Complete a session ID/prefix | `src/gui/app_mention.odin:491` | missing | `ui/app/mention.zig:527` Only file, kind and symbol rows; no cross-project session matches. | M | session index |
| Attach session transcript or report export failure | `src/gui/app_mention.odin:526` | missing | `ui/app/mention.zig:935` No session row to export, insert or report as unreadable. | M | transcript export |

### Sent mention chips

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Select a whole mention in the editor | `src/gui/app_mention.odin:204` | done | `ui/app/composer.zig:542` Registers the mention-aware word scope. | S | text input |
| Step across atomic context chips | `src/gui/app_tokens.odin:306` | done | `ui/app/composer.zig:543` Registers chip_next, which recognizes padded token spans; a plain @path is not a padded token. | S | text input |
| Render sent file/symbol chip with resolution state | `src/gui/app_mention_chips.odin:70` | missing | `ui/app/timeline_view.zig:1936` No resolved/invalid mention chip in the timeline line renderer. | M | mention records |
| Inspect failure reason or included snapshot | `src/gui/app_mention_chips.odin:95` | missing | `ui/app/timeline_view.zig:2265` Inline rendering has no mention-record tooltip or snapshot action. | M | resolution metadata |
| Jump to unique definition | `src/gui/app_mention_nav.odin:58` | missing | `ui/app/timeline_view.zig:2265` No click-to-resolve mention target and jump to line. | M | definition resolver |
| Choose among definitions; dismiss with Esc/outside click | `src/gui/app_mention_nav.odin:72` | missing | `ui/app/app.zig:923` Popup dispatch has completion, not a definition destination picker. | M | destination list |
| Reject stale, missing or unavailable destination | `src/gui/app_mention_nav.odin:55` | missing | `ui/app/app.zig:923` No definition lookup lifetime or failed-jump notice. | S | definition resolver |

### Slash popup

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open and filter slash completions | `src/gui/app_mention.odin:338` | partial | `ui/app/slash_menu.zig:340` Recognizes a space-free leading / word; server-provided rows are not the three pinned local commands. | S | commands/list |
| Navigate slash results | `src/gui/app_mention.odin:540` | partial | `ui/app/slash_menu.zig:180` Arrows wrap, Esc closes, Tab completes; Enter on an exact insertion row sends instead of completing. | S | menu key handling |
| Choose slash row with mouse | `src/gui/app_mention.odin:658` | missing | `ui/app/slash_menu.zig:227` Rows draw matches and descriptions but have no click target. | S | row interaction |
| /compact | `src/gui/app_ctxmeter.odin:115` | missing | `ui/app/app.zig:860` No local compact dispatch or guaranteed row; server command entries only insert text. | M | compaction operation |
| /btw | `src/gui/app_btw.odin:47` | missing | `ui/app/link.zig:202` Sends typed text; no local side-session fork/open or return action. | M | side-session lifecycle |
| /plan [number] | `src/gui/app_plan.odin:320` | missing | `ui/app/link.zig:202` Sends ordinary prompt text instead of showing fresh plan Markdown locally. No current-plan or numbered lookup. | M | project plan snapshot |

### Skills popup

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Trigger skill completion with $ | `src/gui/app_mention.odin:360` | missing | `ui/app/slash_menu.zig:341` Only / starts the command word; $ inside an @ selector means structural kind, not skill. | S | skills catalog |
| Open Skills and list loaded entries | `src/gui/app_queue.odin:633` | done | `ui/app/skills_menu.zig:135` Shows loaded rows or an explicit empty state. | S | commands/list skill state |
| Open Available submenu | `src/gui/app_queue.odin:643` | partial | `ui/app/skills_menu.zig:160` Clickable and disabled when empty; no hover-to-open grace corridor. | S | submenu interaction |
| Navigate menus by keyboard | `src/gui/app_queue.odin:589` | done | `ui/app/skills_menu.zig:72` Arrows/Home/End move, Right/Enter open Available, Left/Esc back out. | S | menu focus |
| See skill description and path on hover | `src/gui/app_queue.odin:832` | missing | `ui/app/skills_menu.zig:205` Skill list rows lack the detail hover card. | S | skill metadata |
| Insert skill invocation at prompt start | `src/gui/app_queue.odin:298` | done | `ui/app/app.zig:712` Prepends /skill:NAME as one undoable edit and returns focus. | S | composer edits |
| Load available skill without a new prompt | `src/gui/app_queue.odin:882` | missing | `ui/app/app.zig:712` Picking a skill inserts text; no immediate context-load intent. | M | skill context control |
| Remove loaded skill from context | `src/gui/app_queue.odin:904` | missing | `ui/app/app.zig:711` No remove intent or project auto-skill update. | M | skill context control |
| Manage skills… | `src/gui/app_queue.odin:801` | partial | `ui/app/app.zig:726` Opens generic settings, not a Skills management page. | M | settings routing |
| Dismiss by pressing outside | `src/gui/app_queue.odin:627` | missing | `ui/app/app.zig:937` Dispatch handles a list choice, not an outside-press close. Button toggle and Escape are separate actions. | S | Popup hit testing |

### Command palette — navigation

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open ⌘K | `src/gui/app_palette.odin:149` | missing | `ui/app/app.zig:1175` Global map binds B and D, not K. | M | global key map |
| Recent sessions | `src/gui/app_palette.odin:298` | missing | `ui/app/palette.zig:526` Root lists commands, skills and its own rows, not these results. | M | session/project index |
| Search session title or project | `src/gui/app_palette.odin:303` | missing | `ui/app/palette.zig:526` Root lists commands, skills and its own rows, not these results. | M | session/project index |
| Resolve session link, UUID or unique prefix and jump to entry | `src/gui/app_palette.odin:285` | missing | `ui/app/palette.zig:526` Root lists commands, skills and its own rows, not these results. | M | session/project index |
| Open matching worker transcript | `src/gui/app_palette.odin:324` | missing | `ui/app/palette.zig:526` Root lists commands, skills and its own rows, not these results. | M | session/project index |
| Open matching project file | `src/gui/app_palette.odin:385` | missing | `ui/app/palette.zig:526` Root lists commands, skills and its own rows, not these results. | M | session/project index |
| Rank and highlight matches | `src/gui/app_palette.odin:480` | partial | `ui/app/palette.zig:625` Ranks labels, but not sessions against actions or projects. | S | result groups |
| Navigate, activate and dismiss modal | `src/gui/app_palette.odin:413` | partial | `ui/app/palette.zig:662` Settings has arrows, Enter and Esc/back; no group skipping or command modal focus return. | S | ⌘K modal |
| Hover, wheel, backdrop and × | `src/gui/app_palette.odin:440` | missing | `ui/app/palette.zig:858` Only footer rows take pointer hits here; no command-modal selection, independent wheel, backdrop or close button. | S | ⌘K modal |
| Empty results and Enter | `src/gui/app_palette.odin:497` | partial | `ui/app/palette.zig:830` Settings shows No match and ignores Enter with zero rows; no session-specific state. | S | session search |
| Folder path Tab completion | `src/gui/app_palette.odin:432` | missing | `ui/app/palette.zig:662` No folder query or completion key. | M | folder picker |

### Command palette — actions

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| New session (⌘⇧N) | `src/gui/app_palette.odin:341` | partial | `ui/app/app.zig:1193` Sidebar n creates a session; no palette row. | S | command action registry |
| New session in… | `src/gui/app_palette.odin:342` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Open folder… (⌘O); resume newest or create | `src/gui/app_palette.odin:343` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Settings (⌘,) | `src/gui/app_palette.odin:344` | partial | `ui/app/palette.zig:892` Available from slash navigation, not ⌘K. | S | command action registry |
| Toggle sidebar (⌘B) | `src/gui/app_palette.odin:345` | partial | `ui/app/app.zig:1178` Shortcut works; no action row. | S | command action registry |
| Toggle right panel (⌘D) | `src/gui/app_palette.odin:346` | partial | `ui/app/app.zig:1179` Shortcut works; no action row. | S | command action registry |
| Maximize panel (⇧Esc) | `src/gui/app_palette.odin:347` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Close tab (⌘W) | `src/gui/app_palette.odin:348` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Previous session (⌘⇧[) | `src/gui/app_palette.odin:349` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Next session (⌘⇧]) | `src/gui/app_palette.odin:350` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Find in changes (⌘F) | `src/gui/app_palette.odin:351` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Cycle width (⌘\) | `src/gui/app_palette.odin:352` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Rebuild (⌘⇧R) | `src/gui/app_palette.odin:353` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Plugins: Reload | `src/gui/app_palette.odin:355` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Plugins: Inspect and copy diagnostics | `src/gui/app_palette.odin:355` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Invoke named plugin command | `src/gui/app_palette.odin:357` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Set access mode | `src/gui/app_palette.odin:360` | partial | `ui/app/palette.zig:580` Footer lists modes; no command action per mode. | S | command action registry |
| Open model chooser | `src/gui/app_palette.odin:361` | partial | `ui/app/palette.zig:543` Footer lists models; no command action. | S | command action registry |
| Set thinking level | `src/gui/app_palette.odin:362` | partial | `ui/app/palette.zig:603` Settings choices exist, not per-level command actions. | S | command action registry |
| Open Skills with keyboard focus | `src/gui/app_palette.odin:363` | partial | `ui/app/app.zig:692` Button opens Skills; no command action. | S | command action registry |
| Manage skills | `src/gui/app_palette.odin:364` | partial | `ui/app/app.zig:726` Manage opens generic settings; no direct page or command action. | S | command action registry |
| Toggle Changes panel | `src/gui/app_palette.odin:364` | missing | `ui/app/palette.zig:891` No such local action in the root row table. | S | command action registry |
| Compact now | `src/gui/app_palette.odin:364` | missing | `ui/app/palette.zig:891` No compact action in a command palette. | S | command action registry |
| Open Files (⌘⇧E) | `src/gui/app_palette.odin:365` | missing | `ui/app/palette.zig:891` No file-browser action. | S | command action registry |
| Open Terminal (Ctrl+grave) | `src/gui/app_palette.odin:365` | missing | `ui/app/palette.zig:891` No terminal action. | S | command action registry |
| Copy session file path | `src/gui/app_palette.odin:366` | missing | `ui/app/palette.zig:891` No path-copy action. | S | command action registry |

### Command palette — Settings page actions

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Settings: General | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no General page action. | S | settings page routing |
| Settings: Appearance | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Appearance page action. | S | settings page routing |
| Settings: Chat | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Chat page action. | S | settings page routing |
| Settings: Keyboard | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Keyboard page action. | S | settings page routing |
| Settings: Providers | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Providers page action. | S | settings page routing |
| Settings: Models | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Models page action. | S | settings page routing |
| Settings: Security | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Security page action. | S | settings page routing |
| Settings: Workers | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Workers page action. | S | settings page routing |
| Settings: Code Checks | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Code Checks page action. | S | settings page routing |
| Settings: Skills | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Skills page action. | S | settings page routing |
| Settings: Plugins | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Plugins page action. | S | settings page routing |
| Settings: Voice | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Voice page action. | S | settings page routing |
| Settings: Context | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Context page action. | S | settings page routing |
| Settings: Projects | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Projects page action. | S | settings page routing |
| Settings: Status Bar | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Status Bar page action. | S | settings page routing |
| Settings: Storage | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Storage page action. | S | settings page routing |
| Settings: Advanced | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no Advanced page action. | S | settings page routing |
| Settings: About | `src/gui/app_palette.odin:367` | missing | `ui/app/palette.zig:483` Lists individual schema keys; no About page action. | S | settings page routing |

### Approval card

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Present oldest outstanding request | `src/gui/app_dialogs.odin:296` | partial | `ui/app/card.zig:221` Chooses first open request; GUI draws centered modal, not a card just above status (app.zig:907). | S | request events |
| Allow once | `src/gui/app_dialogs.odin:472` | done | `ui/app/card.zig:50` Y or clickable Allow once returns once if offered. | S | request/respond |
| Allow for session | `src/gui/app_dialogs.odin:413` | done | `ui/app/card.zig:51` S or clickable decision returns session if offered; Odin anchor is generic option-list rendering, not a hardcoded session label. | S | request/respond |
| Allow for project | `src/gui/app_dialogs.odin:413` | done | `ui/app/card.zig:52` P or clickable decision returns project if offered; Odin likewise renders supplied options. | S | request/respond |
| Deny | `src/gui/app_dialogs.odin:475` | done | `ui/app/card.zig:53` N or clickable Deny returns deny. | S | request/respond |
| Cancel with Escape | `src/gui/app_dialogs.odin:501` | done | `ui/app/card.zig:267` Sends cancel where offered, otherwise deny; nonapproval dialogs send cancelled. | S | offered decisions |
| Arm card without taking an in-flight keystroke | `src/gui/app_dialogs.odin:333` | missing | `ui/app/card.zig:96` Consumes eligible keys immediately; no recent-typing guard, Tab-to-arm or one-frame focus safety. | S | focus ownership |
| Show long command and scroll details | `src/gui/app_dialogs.odin:405` | partial | `ui/app/card.zig:149` Shows request body as a label; no dedicated scrollable command block or overflow affordance. | S | card layout |
| Handle expired/already-answered request | `src/gui/app_dialogs.odin:286` | partial | `ui/app/link.zig:255` Hides on submit and reports remote refusal; no retry reset here for a request still open. | S | request lifecycle |

### General dialogs

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Select option by number, arrows/Enter or click | `src/gui/app_dialogs.odin:321` | done | `ui/app/card.zig:297` Numbers 1–9 map to options; arrow cursor, Enter and clickable rows share the reply path. | S | request/respond |
| Confirm or decline | `src/gui/app_dialogs.odin:471` | done | `ui/app/card.zig:292` Yes/No click or Y/N returns a Boolean. | S | request/respond |
| Enter single-line answer | `src/gui/app_dialogs.odin:443` | partial | `ui/app/card.zig:158` Focused one-line field submits on Enter; no explicit mouse Submit or Cancel buttons. | S | text input |
| Edit multiline answer | `src/gui/app_dialogs.odin:480` | partial | `ui/app/card.zig:160` Multiline field works; Enter submits and modified Enter inserts newline rather than plain Enter newline and Cmd+Enter submit. | S | editor key map |
| Cancel via visible × or button | `src/gui/app_dialogs.odin:386` | missing | `ui/app/card.zig:185` Draws a key hint, not close/cancel controls; Esc is supported separately. | S | card controls |
| Keep modal keys from composer | `src/gui/app_dialogs.odin:328` | done | `ui/app/card.zig:208` Swallows remaining key and paste events. | S | modal focus |
| Route input to the topmost prompt | `src/gui/app_popups.odin:99` | partial | `ui/app/app.zig:522` Card, grammar, palette and menu input have explicit priority. Not all reference menus and modal sheets exist or participate. | M | modal arbitration |
| Choose popup presentation | `src/gui/app_dialogs.odin:296` | partial | `ui/app/app.zig:915` The shared screen can draw a layer or an inline box. The GUI has no preference that selects flow mode. | S | display preferences |

### Structured ask — questions and answers

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Show structured question in composer area | `src/gui/app_ask.odin:277` | partial | `ui/app/card.zig:131` Shows a generic request title/body and controls; does not decode an ask questionnaire. | M | ask payload decoder |
| Choose numbered single answer | `src/gui/app_ask.odin:172` | partial | `ui/app/card.zig:297` Plain select accepts a number but replies immediately; no draft followed by Next. | S | ask draft state |
| Toggle multiple choices with Space or click | `src/gui/app_ask.odin:129` | missing | `ui/app/card.zig:305` Choice emits one option, not a set of checkboxes. | M | ask draft state |
| Rank options with buttons or Alt+arrows | `src/gui/app_ask.odin:496` | missing | `ui/app/card.zig:116` Arrows move cursor only; no reorder operation. | M | rank question |
| Adjust numeric answer with arrows | `src/gui/app_ask.odin:119` | missing | `ui/app/card.zig:239` Request kind has no numeric step control. | S | number question |
| Filter many choices | `src/gui/app_ask.odin:435` | missing | `ui/app/card.zig:298` Lists options in given order; no filter field. | S | option filter |
| Enter Other answer; Tab between card and field | `src/gui/app_ask.odin:105` | missing | `ui/app/card.zig:153` Typed and choice controls are mutually exclusive. | M | mixed question controls |
| Attach file to Other | `src/gui/app_ask.odin:212` | missing | `ui/app/card.zig:158` Plain input has no file-to-answer path. | M | attachment intake |
| Paste image into Other | `src/gui/app_ask.odin:226` | missing | `ui/app/card.zig:158` Plain input has no image attachment or paste target. | M | attachment intake |
| Navigate question tabs; skip conditional questions | `src/gui/app_ask.odin:367` | missing | `ui/app/card.zig:221` Selects a request, not a visible question within it. | M | question visibility model |
| Previous or Next while retaining answers | `src/gui/app_ask.odin:573` | missing | `ui/app/card.zig:119` Enter answers current request; no per-question history or navigation. | M | ask draft state |
| Validate then submit all answers | `src/gui/app_ask.odin:185` | missing | `ui/app/card.zig:339` Encodes one option, Boolean or text; no required-answer guard or aggregate reply. | M | structured reply |

### Structured ask — detail and references

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Render why/recommendation | `src/gui/app_ask.odin:421` | missing | `ui/app/card.zig:149` Generic body label; no rationale block or recommendation tooltip. | S | question metadata |
| Preview selected option | `src/gui/app_ask.odin:542` | missing | `ui/app/card.zig:170` Option rows have labels only, no Markdown preview keyed to cursor. | S | option metadata |
| Let the agent decide | `src/gui/app_ask.odin:578` | missing | `ui/app/card.zig:279` Choice dispatch has no delegated answer. | S | structured reply |
| Remember a keyed answer | `src/gui/app_ask.odin:584` | missing | `ui/app/card.zig:326` No persistent answer key or remember field in reply. | S | keyed answers |
| Jump to quoted conversation text | `src/gui/app_ask_refs.odin:196` | missing | `ui/app/card.zig:149` Request body has no quote-chip interaction. | M | transcript search |
| Preview and open referenced file at line | `src/gui/app_ask_refs.odin:199` | missing | `ui/app/card.zig:149` No file chip, excerpt or open-line dispatch. | M | file viewer |
| Open referenced image | `src/gui/app_ask_refs.odin:203` | missing | `ui/app/card.zig:149` No image chip or preview action. | M | image viewer |
| Browse related transcript hits | `src/gui/app_ask_refs.odin:255` | missing | `ui/app/card.zig:149` No related search, result list or jump. | M | transcript index |
| Show option-specific reference chips | `src/gui/app_ask_refs.odin:319` | missing | `ui/app/card.zig:178` Option list items have no nested reference controls. | S | reference chip renderer |

## Timeline, workers and split views

### Timeline — center and message actions

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Center column | `src/gui/app_center.odin:152` | done | `ui/app/app.zig:774` Draws the timeline above the composer and status. | S | none |
| Scroll to end | `src/gui/app_center.odin:211` | done | `ui/app/timeline_view.zig:1381` Click clears the cursor and requests tail-follow. | S | none |
| Queued-count tooltip | `src/gui/app_center.odin:225` | missing | `ui/app/timeline_view.zig:1381` The pill has no queued count. | S | queue count |
| Fade near bottom | `src/gui/app_center.odin:155` | missing | `ui/app/timeline_view.zig:1376` Bottom layer contains the button, not a scroll-distance fade. | S | viewport |
| Queue at transcript end | `src/gui/app_center.odin:15` | missing | `ui/app/app.zig:782` Center proceeds from timeline to composer without queued-message rows. | M | queue model |
| Empty center | `src/gui/app_center.odin:188` | partial | `ui/app/timeline_view.zig:1248` Distinguishes empty open session from no session; no agent-start explanation. | S | session state |
| User bubble | `src/gui/app_msg_actions.odin:45` | done | `ui/app/timeline_view.zig:1892` Paints the user message in its own rounded bubble. | S | none |
| Copy message | `src/gui/app_msg_actions.odin:82` | partial | `ui/app/timeline_view.zig:1933` Hover/focus Copy copies the user row; no corresponding assistant action strip. | S | clipboard |
| Copy link | `src/gui/app_msg_actions.odin:78` | missing | `ui/app/timeline_view.zig:1925` Only the text-copy interaction exists. | S | entry permalink |
| Copy turn Markdown | `src/gui/app_msg_actions.odin:84` | missing | `ui/app/timeline_view.zig:1925` No last-message turn-copy action. | S | turn serialization |
| Fork here | `src/gui/app_msg_actions.odin:87` | missing | `ui/app/timeline_view.zig:1925` No fork button or eligibility state. | M | session fork intent |
| Message time / hold Option | `src/gui/app_msg_actions.odin:101` | partial | `ui/app/timeline_view.zig:1916` Hover/focus can show HH:MM, but no Option override for all messages or local offset conversion. | S | timestamps |
| Copied feedback | `src/gui/app_msg_actions.odin:65` | missing | `ui/app/timeline_view.zig:1931` icon stays Copy; no timed check or Copied tooltip. | S | per-action feedback |
| Full timestamp tooltip | `src/gui/app_msg_actions.odin:95` | missing | `ui/app/timeline_view.zig:1923` short time label has no full-date tooltip. | S | timestamp formatting |

### Timeline — Markdown

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Headings | `src/gui/app_markdown.odin:445` | done | `ui/app/timeline_view.zig:2005` Uses heading-specific text roles. | S | none |
| Paragraphs | `src/gui/app_markdown.odin:443` | done | `ui/app/timeline_view.zig:2004` Wrapped pieces render inline runs. | S | none |
| Bullet lists | `src/gui/app_markdown.odin:449` | done | `ui/app/timeline_view.zig:2014` Draws a separate marker and wrapped content. | S | none |
| Numbered lists | `src/gui/app_markdown.odin:449` | done | `ui/app/timeline_view.zig:1057` Formats the ordinal rather than using a bullet. | S | none |
| Quotes | `src/gui/app_markdown.odin:471` | done | `ui/app/timeline_view.zig:1974` Draws a quote lead beside the inline text. | S | none |
| Horizontal rule | `src/gui/app_markdown.odin:478` | missing | `ui/app/markdown.zig:35` No standalone rule block in the line dispatcher. | S | block parser |
| Tables | `src/gui/app_markdown.odin:481` | done | `ui/app/timeline_view.zig:1688` Draws a grid with shared column widths. | M | none |
| Inline code | `src/gui/app_markdown.odin:871` | done | `ui/app/timeline_view.zig:2305` Uses padded mono chips. | S | none |
| Open hyperlink | `src/gui/app_markdown.odin:869` | partial | `ui/app/timeline_view.zig:2342` Emits styled text and URL metadata. The GUI has no URL-open action for that span. | S | link hit testing and platform opener |
| Fenced code header | `src/gui/app_markdown.odin:495` | partial | `ui/app/timeline_view.zig:1529` Displays the language as text, without its file icon. | S | language icon |
| Copy fence | `src/gui/app_markdown.odin:1094` | partial | `ui/app/timeline_view.zig:1536` Hover button copies original source bytes; no timed Copied check. | S | copy feedback |
| Wrap fence | `src/gui/app_markdown.odin:1089` | done | `ui/app/timeline_view.zig:1539` Tracks wrap per block and requests relayout. | S | none |
| Run shell fence | `src/gui/app_markdown.odin:1067` | missing | `ui/app/timeline_view.zig:1534` Hover offers Copy and Wrap, not Run. | M | terminal tab |
| Streamed layout | `src/gui/app_md_grow.odin:86` | partial | `ui/app/timeline_view.zig:495` Caches row layout; changing a reply rebuilds its message rather than replaying unchanged Markdown segments. | M | block cache |
| Diagram | `src/gui/app_mermaid.odin:37` | missing | `ui/app/timeline_view.zig:1493` A mermaid fence takes the ordinary code path; no node/edge rendering. | L | diagram renderer |
| Show source / diagram | `src/gui/app_markdown.odin:1073` | missing | `ui/app/timeline_view.zig:1534` No eye button or diagram/source state. | S | diagram renderer |
| Bold | `src/gui/app_markdown.odin:792` | done | `ui/app/timeline_view.zig:2338` uses the bold role and strong color. | S | none |
| Italic | `src/gui/app_markdown.odin:794` | done | `ui/app/timeline_view.zig:2337` sets the italic modifier. | S | none |
| Strikethrough | `src/gui/app_markdown.odin:866` | missing | `ui/app/timeline_view.zig:2337` inline style dispatch handles italic and bold, not strike decoration. | S | inline parser |
| Task-list items | `src/gui/app_markdown.odin:456` | missing | `ui/app/timeline_view.zig:2014` list markers do not become empty/checked boxes or dim completed text. | S | list parser |
| Local links to images | `src/gui/app_markdown.odin:1119` | missing | `ui/app/timeline_view.zig:2345` attaches URL metadata but does not route an existing image to the image panel. | S | image viewer |
| File chip with line target | `src/gui/app_markdown.odin:1133` | partial | `ui/app/timeline_view.zig:2319` sets a matching file open, without revealing its pane, jumping to a line, opening unchanged files or revealing a directory. | M | file/diff navigation |

### Timeline — reasoning, working and tools

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Thinking / Thought for | `src/gui/app_thinking.odin:30` | partial | `ui/app/timeline_view.zig:580` Reasoning is a generic first-line note; no live or final duration. | S | reasoning times |
| Thought preview | `src/gui/app_thinking.odin:42` | partial | `ui/app/timeline_view.zig:591` Uses first line, not first plain sentence stripped of Markdown. | S | preview formatter |
| Expand thought | `src/gui/app_thinking.odin:21` | missing | `ui/app/timeline_view.zig:588` No click-to-expand muted Markdown body. | S | reasoning disclosure |
| Elapsed working line | `src/gui/app_working.odin:71` | partial | `ui/app/timeline_view.zig:1371` Updates elapsed seconds at the tail; no mm:ss and thinking/tool suffix. | S | activity state |
| Working shimmer | `src/gui/app_working.odin:71` | missing | `ui/app/timeline_view.zig:1373` Static muted label, no moving shine. | S | paint animation |
| Show Work counts | `src/gui/app_compact_live.odin:75` | done | `ui/app/timeline_view.zig:628` Counts top-level tools, retained calls and running members. | M | none |
| Click Show / Hide Work | `src/gui/app_compact_live.odin:125` | done | `ui/app/timeline_view.zig:1429` Toggles the group and refreshes its visible rows. | S | none |
| Tool icons | `src/gui/app_tools.odin:139` | partial | `ui/app/timeline_view.zig:2064` Read, command, search and write have icons; other verbs fall back to state. | S | tool taxonomy |
| State-sensitive verbs | `src/gui/app_tools.odin:359` | partial | `ui/app/timeline_view.zig:2087` Known verbs change tense; other tools use the title. | S | tool taxonomy |
| Failed exit | `src/gui/app_tools.odin:73` | partial | `ui/app/timeline_view.zig:2118` Command rows show a red nonzero exit; the tool branch does not print a parsed exit code. | S | tool result |
| Open output | `src/gui/app_tools.odin:457` | partial | `ui/app/timeline_view.zig:1434` Double-click or keyboard opens tool details; a single row press selects. | S | row disclosure |
| Colored output | `src/gui/app_tools.odin:705` | partial | `ui/app/timeline_view.zig:2126` Paints supplied highlight spans or muted mono text, not a terminal-output viewport. | M | terminal spans |
| Scroll output independently | `src/gui/app_tools.odin:740` | missing | `ui/app/timeline_view.zig:2124` Output lines belong to the timeline scroll list. | M | nested scrolling |
| Empty output | `src/gui/app_tools.odin:729` | missing | `ui/app/timeline_view.zig:578` No explicit No output placeholder. | S | output state |
| Output Copy button | `src/gui/app_tools.odin:907` | missing | `ui/app/timeline_view.zig:2124` No output toolbar copy action. | S | clipboard |
| Show all / less | `src/gui/app_tools.odin:912` | missing | `ui/app/timeline_view.zig:2124` No output-height control. | S | output viewport |
| Wrap output | `src/gui/app_tools.odin:920` | missing | `ui/app/timeline_view.zig:2131` Output labels have no wrap toggle. | S | output layout |
| Silent tool indicator | `src/gui/app_tools.odin:621` | missing | `ui/app/timeline_view.zig:2059` No elapsed silence text in tool header. | S | activity times |
| Output links | `src/gui/app_tools.odin:837` | missing | `ui/app/timeline_view.zig:2124` No link target in output text. | S | output hit testing |
| Exploration summary | `src/gui/app_tool_groups.odin:83` | missing | `ui/app/timeline_view.zig:1955` Work totals do not summarize files explored, commands run and failures. | M | grouped activity |
| Expand exploration group | `src/gui/app_tool_groups.odin:132` | partial | `ui/app/timeline_view.zig:1429` Can unfold Show Work, not a distinct exploration group. | S | grouped activity |
| Hidden script lines | `src/gui/app_tools.odin:520` | done | `ui/app/timeline_view.zig:2192` Collapsed block reports its remaining line count. | S | none |
| Script source | `src/gui/app_tools.odin:645` | done | `ui/app/timeline_view.zig:2175` Draws script lines with supplied code spans. | S | none |
| Show executed / script | `src/gui/app_tools.odin:652` | missing | `ui/app/timeline_view.zig:2175` No source-versus-execution switch. | M | execution structure |
| Nested call rows | `src/gui/app_tools.odin:457` | partial | `ui/app/timeline_view.zig:2177` Uses depth indentation, not the full nested descriptor and action set. | S | nested descriptors |
| Running output | `src/gui/app_tools.odin:636` | partial | `ui/app/timeline_view.zig:578` Open rows draw current output, but collapsed running commands lack the live last-line preview. | S | live row state |
| Show inline edits under the tool | `src/gui/app_tools.odin:436` | done | `ui/app/timeline_view.zig:573` Inserts patch rows directly below the tool; additions and removals have dedicated fills at `ui/app/timeline_view.zig:1770`. This does not depend on opening Diff. | M | file-change item |

### Timeline — turn summary and extra rows

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Changed files and totals | `src/gui/app_turn_card.odin:93` | missing | `ui/app/timeline_view.zig:570` Per-item file changes, no end-of-turn rollup. | M | per-turn file rollup |
| Fold card | `src/gui/app_turn_card.odin:86` | missing | `ui/app/timeline_view.zig:570` No turn-level header disclosure. | S | turn card |
| Open turn diff | `src/gui/app_turn_card.odin:95` | missing | `ui/app/timeline_view.zig:570` No turn-level Open diff button. | M | turn diff source |
| Fold directory | `src/gui/app_turn_card.odin:105` | missing | `ui/app/timeline_view.zig:570` No turn tree or directory disclosure. | M | per-turn tree |
| Open changed file | `src/gui/app_turn_card.odin:107` | missing | `ui/app/timeline_view.zig:570` No file jump from a turn card. | S | turn diff source |
| Compaction summary | `src/gui/app_extra_rows.odin:64` | partial | `ui/app/timeline_view.zig:584` Generic note; no formatted reduction label or hover explanation. | S | compaction metadata |
| Branch summary | `src/gui/app_extra_rows.odin:66` | missing | `ui/app/timeline_view.zig:565` No branch-summary-specific dispatch. | S | branch-summary row |
| Extension message | `src/gui/app_extra_rows.odin:68` | partial | `ui/app/timeline_view.zig:587` First-line note, not expandable Markdown. | S | custom row |
| Automatic notices | `src/gui/app_notices.odin:19` | partial | `ui/app/timeline_view.zig:582` Displays note rows without batch-specific presentation. | S | notice grouping |
| Show more / less | `src/gui/app_notices.odin:78` | missing | `ui/app/timeline_view.zig:588` No notice-part disclosure. | S | notice state |
| Open referenced worker | `src/gui/app_notices.odin:62` | missing | `ui/app/timeline_view.zig:588` No notice click target. | S | worker target |
| Worker completion notice | `src/gui/app_notices.odin:165` | missing | `ui/app/timeline_view.zig:588` No differentiated finished, failed or cancelled card. | S | worker result |
| Expand activated pack | `src/gui/app_notices.odin:196` | missing | `ui/app/timeline_view.zig:588` No pack disclosure. | S | activation metadata |
| Horizontal wheel | `src/gui/app_hscroll.odin:46` | done | `ui/app/timeline_view.zig:335` Sideways delta updates the selected block shift. | S | none |
| Hover scrollbar | `src/gui/app_hscroll.odin:16` | missing | `ui/app/timeline_view.zig:1550` Code is offset and clipped; no hover bar or draggable thumb. | S | scroll affordance |
| Message rail | `src/gui/app_rail.odin:53` | missing | `ui/app/timeline_view.zig:1271` Timeline has no per-user-message strips. | M | message positions |
| Hover rail card | `src/gui/app_rail.odin:222` | missing | `ui/app/timeline_view.zig:1271` No preview over a strip. | S | rail hit testing |
| Jump from rail | `src/gui/app_rail.odin:184` | missing | `ui/app/timeline_view.zig:1271` No strip click or animated jump. | S | rail hit testing |
| Lasting exit reason | `src/gui/app_center.odin:173` | missing | `ui/app/app.zig:774` No exited-agent strip above composer. | S | agent lifecycle |
| Restart / New session button | `src/gui/app_center.odin:185` | missing | `ui/app/app.zig:774` No contextual recovery button in that strip. | S | restart intent |
| Error line | `src/gui/app_statusrow.odin:420` | partial | `ui/app/status.zig:299` No-key warning exists, not the general error banner. | S | error model |
| Plugin render rows | `src/gui/app_tools.odin:680` | missing | `ui/app/timeline_view.zig:587` Custom items resolve to a generic note, not plugin-defined display operations. | M | plugin display model |
| Finished-turn Show Work | `src/gui/app_markdown.odin:1168` | partial | `ui/app/timeline_view.zig:1955` Zig unfolds adjacent tool work, but lacks the finished-turn duration, file +/- totals and failure count above the answer. | M | turn aggregation |
| Automatic retry wait | `src/gui/app_working.odin:29` | missing | `ui/app/timeline_view.zig:1371` The elapsed working caption has neither time to next retry nor attempt/limit. | S | retry status |
| Dismiss error / extension warning | `src/gui/app_statusrow.odin:443` | missing | `ui/app/status.zig:299` No banner × to clear the error or lower notice severity. | S | banner state |

### Timeline — text selection

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Drag across text and rows | `src/gui/app_select.odin:454` | missing | `ui/app/timeline_view.zig:1433` Pointer input selects the item, not character endpoints. | S | text hit testing |
| Scroll at the edge during selection | `src/gui/app_select.odin:462` | missing | `ui/app/timeline_view.zig:1433` No captured selection drag to extend beyond the viewport. | S | selection range |
| Double-click a word | `src/gui/app_select.odin:442` | missing | `ui/app/timeline_view.zig:1434` Double click toggles an openable row, not word selection. | S | text hit testing |
| Triple-click a paragraph | `src/gui/app_select.odin:443` | missing | `ui/app/timeline_view.zig:1434` There is no paragraph range action. | S | text hit testing |
| Copy a text range | `src/gui/app_select.odin:479` | missing | `ui/app/timeline_view.zig:307` Copy operates on the current item, not a selected text range. | S | selection range |
| Escape clears the range | `src/gui/app_select.odin:475` | missing | `ui/app/timeline_view.zig:278` Row-key dispatch has no text-range clear action. | S | selection range |
| Open selection context menu | `src/gui/app_select.odin:471` | missing | `ui/app/timeline_view.zig:1433` No right-click menu over selected transcript text. | S | selection range |
| Cite selected text in a draft | `src/gui/app_select.odin:435` | missing | `ui/app/timeline_view.zig:1433` No Cite button with length check or quote token. | S | selection range and composer tokens |
| Return to citation source | `src/gui/app_select.odin:568` | missing | `ui/app/timeline_view.zig:2316` Inline chip navigation targets diff records, not quoted message ranges. | S | message range identity |

### Timeline — find

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Cmd+F | `src/gui/app_find.odin:45` | missing | `ui/app/timeline_view.zig:1271` No search field above the list. | M | timeline search |
| Match message and tool output | `src/gui/app_find.odin:55` | missing | `ui/app/timeline_view.zig:1271` No case-folded hit index across both kinds. | M | searchable text |
| Tint matching spans | `src/gui/app_find.odin:257` | missing | `ui/app/timeline_view.zig:1271` No current or secondary match decoration. | S | hit index |
| Reveal hidden result | `src/gui/app_find.odin:210` | missing | `ui/app/timeline_view.zig:1271` No open-and-scroll to matched row or output line. | M | hit index |
| Count / no results | `src/gui/app_diff_find.odin:160` | missing | `ui/app/timeline_view.zig:1271` No current/total, capped count or no-match label. | S | hit index |
| Previous / Shift+Enter | `src/gui/app_diff_find.odin:180` | missing | `ui/app/timeline_view.zig:1271` No backward search step. | S | hit index |
| Next / Enter | `src/gui/app_diff_find.odin:181` | missing | `ui/app/timeline_view.zig:1271` No forward search step. | S | hit index |
| × / Esc | `src/gui/app_diff_find.odin:182` | missing | `ui/app/timeline_view.zig:1271` No find bar to dismiss. | S | search field |

### Worker — tab and empty states

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Read-only worker | `src/gui/app_center.odin:125` | done | `ui/app/app.zig:765` Shows Runs on its own and returns before drawing Main’s composer or request card. | S | none |
| Worker transcript | `src/gui/app_workers.odin:594` | missing | `ui/app/app.zig:763` Shows worker ID and state, not the worker’s messages, tools or history. | M | worker subscription |
| Worker footer | `src/gui/app_statusrow.odin:86` | partial | `ui/app/app.zig:767` Displays run state; no worker model, tokens, context or cost row. | M | worker stats |
| Worker unavailable | `src/gui/app_workers.odin:343` | missing | `ui/app/app.zig:763` No unavailable-worker explanation. | S | worker model |
| Queued / held | `src/gui/app_workers.odin:345` | partial | `ui/app/app.zig:766` Raw state can say queued; no session/global slot reason or extra capacity. | S | scheduler limits |
| Loading | `src/gui/app_workers.odin:356` | missing | `ui/app/app.zig:763` No pending-transcript state. | S | worker transcript |
| Starting | `src/gui/app_workers.odin:358` | missing | `ui/app/app.zig:763` No distinct starting-before-transcript state. | S | worker transcript |
| Read error | `src/gui/app_workers.odin:360` | missing | `ui/app/app.zig:763` No transcript error or reason. | S | worker transcript |
| Empty session | `src/gui/app_workers.odin:362` | missing | `ui/app/app.zig:763` No empty worker conversation guidance. | S | worker transcript |
| Missing transcript | `src/gui/app_workers.odin:364` | missing | `ui/app/app.zig:763` No missing-history state. | S | worker transcript |

### Worker — actions, references and agent cards

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Copy worker ID / Oracle session | `src/gui/app_ctxmenu.odin:151` | missing | `ui/app/diff_view.zig:409` Worker menu only pins or unpins the tab. | S | clipboard |
| Cite worker | `src/gui/app_ctxmenu.odin:152` | missing | `ui/app/diff_view.zig:409` No cite action or disabled-draft reason. | S | composer reference |
| Ask worker | `src/gui/app_ctxmenu.odin:153` | missing | `ui/app/diff_view.zig:409` No ask action or unavailable reason. | M | worker messaging |
| Change model | `src/gui/app_worker_model.odin:53` | missing | `ui/app/diff_view.zig:409` No worker-scoped picker. | M | worker settings |
| Change thinking level | `src/gui/app_worker_model.odin:106` | missing | `ui/app/diff_view.zig:409` No worker-level selection. | S | worker settings |
| Apply change | `src/gui/app_worker_model.odin:163` | missing | `ui/app/diff_view.zig:409` No Apply button with unchanged / applying states. | S | worker settings |
| Apply failed | `src/gui/app_worker_model.odin:219` | missing | `ui/app/diff_view.zig:409` No inline scheduler error in a worker picker. | S | worker settings |
| Resume paused worker | `src/gui/app_worker_model.odin:177` | missing | `ui/app/diff_view.zig:409` No resume action using the saved prompt. | S | resume intent |
| Dismiss worker | `src/gui/app_workers.odin:748` | partial | `ui/app/worker_tabs.zig:119` Closing removes the tab, not the worker from the list for that run. | S | dismissal model |
| Dismiss all workers | `src/gui/app_workers.odin:756` | missing | `ui/app/worker_tabs.zig:119` No owner-wide dismissal. | S | dismissal model |
| Worker chips | `src/gui/app_worker_refs.odin:231` | missing | `ui/app/timeline_view.zig:2303` Inline chips handle code and paths, not resolved worker IDs. | M | worker reference resolver |
| Hover worker reference | `src/gui/app_worker_refs.odin:249` | missing | `ui/app/timeline_view.zig:2303` No objective/status tooltip on a worker token. | S | worker reference resolver |
| Click worker reference | `src/gui/app_worker_refs.odin:255` | missing | `ui/app/timeline_view.zig:2316` Chip click checks diff paths, not a worker-tab target. | S | worker reference resolver |
| Current activity | `src/gui/app_worker_activity.odin:55` | partial | `ui/app/app.zig:766` Shows lifecycle state; no phase-specific retry, approval or current operation. | M | activity events |
| Worker card | `src/gui/app_sidebar_card.odin:20` | missing | `ui/app/worker_tabs.zig:24` ID label rather than objective, progress, result and stats. | M | worker metadata |
| Oracle card | `src/gui/app_sidebar_card.odin:57` | missing | `ui/app/app.zig:763` No card with resident session stats, failure details or unnamed/no-activity fallback. | M | Oracle session model |
| Supervisor card | `src/gui/app_worker_metadata.odin:12` | missing | `ui/app/worker_tabs.zig:38` Tab icon color follows state, not supervisor role or card details. | S | role metadata |
| Needs-you card | `src/gui/app_sidebar_card.odin:47` | missing | `ui/app/app.zig:766` No cleanup reason or click-for-cleanup footer. | S | cleanup model |

### Worker request bar and oracle

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Back to Main from read-only worker bar | `src/gui/app_dialogs.odin:226` | missing | `ui/app/app.zig:923` No worker-bar dispatch with Back action; ordinary worker/session tabs are separate. | S | worker view ownership |
| Answer Main's pending request from worker view | `src/gui/app_dialogs.odin:236` | missing | `ui/app/link.zig:484` Drops events outside current session; no pending Main answer affordance in worker view. Odin's button closes worker view to answer, not the reverse. | M | cross-session request projection |
| Start background oracle for busy parent's worker calls | `src/gui/app_oracle.odin:131` | missing | `ui/app/link.zig:495` No oracle-event handler or side-session start intent. | L | oracle event and fork |
| Validate imported seed/source/generation | `src/gui/app_oracle.odin:79` | missing | `ui/app/link.zig:495` No oracle acknowledgment or stale-generation rejection. | M | oracle lifecycle |
| Retry rejected, dead or timed-out child and report exhaustion | `src/gui/app_oracle.odin:102` | missing | `ui/app/link.zig:495` No deadline, bounded retries or failure notice for oracle startup. | M | oracle lifecycle |
| Retire idle oracle or cancel when parent switches/ends | `src/gui/app_oracle.odin:165` | missing | `ui/app/link.zig:495` No oracle release, return-to-parent or side-session cleanup. | M | oracle lifecycle |

### Side conversation and worker plan shortcuts

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| /btw before first saved session | `src/gui/app_btw.odin:55` | missing | `ui/app/diff_view.zig:539` Disabled launcher, no first-session error. | S | side-session lifecycle |
| Return from /btw | `src/gui/app_btw.odin:80` | missing | `ui/app/diff_view.zig:533` No side conversation or parent switch. | S | side-session lifecycle |
| Left / Right | `src/gui/app_plan_popup.odin:354` | missing | `ui/app/app.zig:763` No keyboard plan navigation. | S | worker plan popup |
| Popup × | `src/gui/app_plan_popup.odin:377` | missing | `ui/app/app.zig:763` No close control. | S | worker plan popup |
| Reveal active step | `src/gui/app_plan_popup.odin:392` | missing | `ui/app/app.zig:763` No per-plan scroll reset or assigned-step highlight. | S | worker plan model |

### Cleanup

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open waiting worker | `src/gui/app_cleanup.odin:130` | missing | `ui/app/app.zig:763` No cleanup detail in worker view. | S | worker cleanup intent and preview |
| Open project-wide waiting list | `src/gui/app_cleanup.odin:155` | missing | `ui/app/app.zig:763` No project cleanup panel. | S | worker cleanup intent and preview |
| Keep files / Enter | `src/gui/app_cleanup.odin:320` | missing | `ui/app/app.zig:763` No keep action. | S | worker cleanup intent and preview |
| Retry cleanup | `src/gui/app_cleanup.odin:321` | missing | `ui/app/app.zig:763` No retry action. | S | worker cleanup intent and preview |
| Request discard | `src/gui/app_cleanup.odin:322` | missing | `ui/app/app.zig:763` No confirmation or preview request. | S | worker cleanup intent and preview |
| Reading preview | `src/gui/app_cleanup.odin:251` | missing | `ui/app/app.zig:763` No loading notice. | S | worker cleanup intent and preview |
| Preview failed | `src/gui/app_cleanup.odin:252` | missing | `ui/app/app.zig:763` No error reason or disabled confirmation. | S | worker cleanup intent and preview |
| Nothing to discard | `src/gui/app_cleanup.odin:253` | missing | `ui/app/app.zig:763` No empty preview. | S | worker cleanup intent and preview |
| Preview discarded trees | `src/gui/app_cleanup.odin:255` | missing | `ui/app/app.zig:763` No path / branch list. | S | worker cleanup intent and preview |
| Cancel confirmation / Enter | `src/gui/app_cleanup.odin:314` | missing | `ui/app/app.zig:763` No safe default in discard confirmation. | S | worker cleanup intent and preview |
| Confirm discard | `src/gui/app_cleanup.odin:315` | missing | `ui/app/app.zig:763` No readiness-gated destructive action. | S | worker cleanup intent and preview |
| Working | `src/gui/app_cleanup.odin:265` | missing | `ui/app/app.zig:763` No pending action indicator. | S | worker cleanup intent and preview |
| Dismiss outside while idle | `src/gui/app_cleanup.odin:272` | missing | `ui/app/app.zig:763` No modal dismissal guard. | S | worker cleanup intent and preview |
| Retry all | `src/gui/app_cleanup.odin:329` | missing | `ui/app/app.zig:763` No batch retry. | S | worker cleanup intent and preview |
| Keep all / Enter | `src/gui/app_cleanup.odin:330` | missing | `ui/app/app.zig:763` No batch keep. | S | worker cleanup intent and preview |
| Resolution feedback | `src/gui/app_cleanup.odin:201` | missing | `ui/app/app.zig:763` No per-worker failure or success toast. | S | worker cleanup intent and preview |

### Plans — tab and chat

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| No plan | `src/gui/app_plan.odin:230` | missing | `ui/app/diff_view.zig:539` No empty-plan guidance. | S | plan read model |
| Copy Markdown | `src/gui/app_plan.odin:241` | missing | `ui/app/diff_view.zig:539` No copy action or copied notice. | S | plan read model |
| Export Markdown | `src/gui/app_plan.odin:245` | missing | `ui/app/diff_view.zig:539` No export action or resulting path notice. | S | plan read model |
| Export failed | `src/gui/app_plan.odin:247` | missing | `ui/app/diff_view.zig:539` No export-error display. | S | plan read model |
| Progress and state | `src/gui/app_plan.odin:260` | missing | `ui/app/diff_view.zig:539` No plan header or completion counts. | M | plan read model |
| Progress guidance | `src/gui/app_plan.odin:270` | missing | `ui/app/diff_view.zig:539` No guidance or optional summary. | S | plan read model |
| Step list | `src/gui/app_plan.odin:272` | missing | `ui/app/diff_view.zig:539` No step-state and assignment rows. | S | plan read model |
| Select another project plan | `src/gui/app_plan.odin:292` | missing | `ui/app/diff_view.zig:539` No switch or refresh on selection. | S | plan read model |
| Unknown plan / no open plan | `src/gui/app_plan.odin:118` | missing | `ui/app/app.zig:810` No corresponding command error. | S | plan read model |

### Plans — worker popup

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open worker plan popup | `src/gui/app_plan_popup.odin:296` | missing | `ui/app/app.zig:763` No worker-plan card. | S | worker plan model |
| Step hover details | `src/gui/app_plan_popup.odin:136` | missing | `ui/app/app.zig:763` No expanded step tooltip. | S | worker plan model |
| Loading / unavailable | `src/gui/app_plan_popup.odin:168` | missing | `ui/app/app.zig:763` No pending or unavailable-plan notice. | S | worker plan model |
| No own plan | `src/gui/app_plan_popup.odin:186` | missing | `ui/app/app.zig:763` No fallback to worker title, task or untracked explanation. | S | worker plan model |
| Previous plan | `src/gui/app_plan_popup.odin:347` | missing | `ui/app/app.zig:763` No previous-plan button or oldest boundary. | S | worker plan model |
| Next plan | `src/gui/app_plan_popup.odin:348` | missing | `ui/app/app.zig:763` No next-plan button or newest boundary. | S | worker plan model |
| Dismiss outside | `src/gui/app_plan_popup.odin:326` | missing | `ui/app/app.zig:763` No plan popup to dismiss. | S | worker plan model |

### Diff — header and file sections

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| All session changes | `src/gui/app_diff.odin:394` | missing | `ui/app/diff_view.zig:580` The Changes button discards its result; it cannot select a source. | M | session edits |
| Last turn | `src/gui/app_diff.odin:398` | missing | `ui/app/diff_view.zig:580` No last-turn selection. | S | turn index |
| Pick turn by prompt | `src/gui/app_diff.odin:414` | missing | `ui/app/diff_view.zig:580` No turn submenu. | M | turn index |
| Uncommitted source | `src/gui/app_diff.odin:395` | missing | `ui/app/diff_view.zig:580` No worktree source action. | M | working-tree patch |
| Read-only base picker | `src/gui/app_diff.odin:525` | partial | `ui/app/diff_view.zig:657` Shows the supplied base or HEAD; no Auto or branch menu. | M | branch names |
| Narrow header | `src/gui/app_panel.odin:364` | done | `ui/app/diff_view.zig:647` Uses “vs” in place of the wide arrow. | S | branch labels |
| Stale / refreshing indicator | `src/gui/app_panel.odin:386` | missing | `ui/app/diff_view.zig:594` Static refresh icon; no stale badge or loading state. | S | refresh state |
| Refresh | `src/gui/app_panel.odin:387` | missing | `ui/app/diff_view.zig:594` The button result is discarded. | M | patch retrieval |
| Collapse / expand all | `src/gui/app_panel.odin:397` | partial | `ui/app/diff_view.zig:598` Changes section flags, not visibility of patch bodies. | S | patch rows |
| Stacked view | `src/gui/app_panel.odin:411` | partial | `ui/app/diff_view.zig:610` Selects the segment but draws no stacked hunks. | M | patch rows |
| Split view | `src/gui/app_panel.odin:411` | partial | `ui/app/diff_view.zig:613` Selects the segment but draws no before/after columns. | M | paired patch rows |
| Wrap | `src/gui/app_panel.odin:419` | partial | `ui/app/diff_view.zig:617` Toggles a flag; there are no code lines to reflow. | S | patch layout |
| Whitespace | `src/gui/app_panel.odin:425` | partial | `ui/app/diff_view.zig:620` Toggles a flag without filtering a patch or disabling unavailable sources. | M | patch retrieval |
| Hide / show tests | `src/gui/app_panel.odin:433` | missing | `ui/app/diff_view.zig:623` No tests filter in the toolbar. | S | file classification |
| Toggle file tree | `src/gui/app_panel.odin:440` | done | `ui/app/diff_view.zig:623` The toggle controls whether the side list is drawn. | S | file list |
| Empty source | `src/gui/app_panel.odin:237` | missing | `ui/app/diff_view.zig:661` Empty list has no explanation for an empty transcript or worktree. | S | patch source |
| Truncated patch warning | `src/gui/app_panel.odin:228` | missing | `ui/app/diff_view.zig:661` No truncation notice. | S | patch source |
| File headers and +/- counts | `src/gui/app_diff.odin:853` | partial | `ui/app/diff_view.zig:701` Folder and filename are styled separately; totals come from supplied records, not the selected source. | S | live file list |
| Toggle file section | `src/gui/app_diff.odin:908` | partial | `ui/app/diff_view.zig:738` Arrow state changes, but there is no body. | M | patch rows |
| Copy path | `src/gui/app_diff.odin:900` | done | `ui/app/diff_view.zig:715` Copies the full stored path and schedules the checkmark timeout. | S | clipboard |
| Open file | `src/gui/app_diff.odin:884` | missing | `ui/app/diff_view.zig:724` Consumes the click to avoid toggling the row; opens nothing. | M | file tab |
| Expand skipped context | `src/gui/app_diff.odin:975` | missing | `ui/app/diff_view.zig:661` File list has no gap rows. | M | context lines |
| Fold / unfold folders | `src/gui/app_panel.odin:579` | missing | `ui/app/diff_view.zig:743` Flat path list has no folder or fold-all control. | S | directory nodes |
| Jump from tree | `src/gui/app_panel.odin:656` | missing | `ui/app/diff_view.zig:743` No selectable tree row or scroll-to-section action. | S | section offsets |
| Patch syntax colors | `src/gui/app_diff_ts.odin:252` | missing | `ui/app/diff_view.zig:661` The pane draws file headers only; inline timeline diffs are not this view. | M | highlighted patch rows |

### Diff — selection and find

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Pick lines | `src/gui/app_diff_sel.odin:129` | missing | `ui/app/diff_view.zig:661` No number gutter, drag range, Shift-extension or click-to-deselect. | M | patch rows |
| Clear range | `src/gui/app_diff_sel.odin:240` | missing | `ui/app/diff_view.zig:661` No selection toolbar ×. | S | line selection |
| Add to prompt action | `src/gui/app_diff_sel.odin:216` | missing | `ui/app/diff_view.zig:661` No comment editor opened in Add mode. | S | line selection |
| Prompt now action | `src/gui/app_diff_sel.odin:218` | missing | `ui/app/diff_view.zig:661` No comment editor opened in Send mode. | S | line selection |
| Cancel / Esc | `src/gui/app_diff_sel.odin:290` | missing | `ui/app/diff_view.zig:661` No comment draft to dismiss back to selection. | S | comment editor |
| Insert line token | `src/gui/app_diff_sel.odin:297` | missing | `ui/app/diff_view.zig:661` No Add action or primary Cmd+Enter to append selected lines and comment. | M | composer token |
| Send selected lines | `src/gui/app_diff_sel.odin:296` | missing | `ui/app/diff_view.zig:661` No send/queue action, nonempty-comment guard or preservation after refusal. | M | composer dispatch |
| Sent reference chip / hover | `src/gui/app_diff_sel.odin:23` | missing | `ui/app/timeline_view.zig:663` Message layout does not resolve a diff envelope into a chip and line preview. | M | reference decoder |
| Drag-select text | `src/gui/app_diff_text.odin:140` | missing | `ui/app/diff_view.zig:661` No per-side text hit testing or selection. | M | patch text layout |
| Double-click word | `src/gui/app_diff_text.odin:148` | missing | `ui/app/diff_view.zig:661` No word selection. | S | patch text layout |
| Triple-click line | `src/gui/app_diff_text.odin:144` | missing | `ui/app/diff_view.zig:661` No line selection. | S | patch text layout |
| Cmd+C / Esc | `src/gui/app_diff_text.odin:133` | missing | `ui/app/diff_view.zig:661` No selected patch text to copy without numbers or clear. | S | text selection |
| Right-click Copy | `src/gui/app_diff_text.odin:189` | missing | `ui/app/diff_view.zig:661` No selection context menu. | S | text selection |
| Cmd+F | `src/gui/app_diff_find.odin:37` | missing | `ui/app/diff_view.zig:661` No scoped find bar. | M | patch text |
| Highlight hits | `src/gui/app_diff_find.odin:89` | missing | `ui/app/diff_view.zig:661` No matched patch spans. | S | hit index |
| Match count / none | `src/gui/app_diff_find.odin:160` | missing | `ui/app/diff_view.zig:661` No current/total, capped count or no-match state. | S | hit index |
| Previous / Shift+Enter | `src/gui/app_diff_find.odin:180` | missing | `ui/app/diff_view.zig:661` No backward match navigation. | S | hit index |
| Next / Enter | `src/gui/app_diff_find.odin:181` | missing | `ui/app/diff_view.zig:661` No forward match navigation. | S | hit index |
| Close / Esc | `src/gui/app_diff_find.odin:182` | missing | `ui/app/diff_view.zig:661` No diff search to dismiss. | S | find bar |
| Worker changes | `src/gui/app_worker_diff.odin:55` | missing | `ui/app/app.zig:763` Active worker shows name and state, not edits scoped to that run. | M | worker edit feed |
| Worker source context | `src/gui/app_panel.odin:497` | missing | `ui/app/diff_view.zig:580` No worker transcript, read-only or shared-worktree explanation. | S | worker edit feed |

### Files — project tree

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Refresh | `src/gui/app_files.odin:267` | missing | `ui/app/diff_view.zig:539` No listing refresh. | S | project file listing |
| Filter paths | `src/gui/app_files.odin:285` | missing | `ui/app/diff_view.zig:539` No tree filter field. | S | project file listing |
| Loading | `src/gui/app_files.odin:288` | missing | `ui/app/diff_view.zig:539` No pending-list notice. | S | project file listing |
| Empty project | `src/gui/app_files.odin:311` | missing | `ui/app/diff_view.zig:539` No empty-project notice. | S | project file listing |
| No matches | `src/gui/app_files.odin:311` | missing | `ui/app/diff_view.zig:539` No filtered-empty notice. | S | project file listing |
| Expand / collapse folder | `src/gui/app_files.odin:330` | missing | `ui/app/diff_view.zig:539` No folder disclosure. | S | project file listing |
| Up / Down | `src/gui/app_files.odin:342` | missing | `ui/app/diff_view.zig:539` No tree cursor. | S | project file listing |
| Right | `src/gui/app_files.odin:348` | missing | `ui/app/diff_view.zig:539` No expand-or-select-child navigation. | S | project file listing |
| Left | `src/gui/app_files.odin:353` | missing | `ui/app/diff_view.zig:539` No collapse-or-select-parent navigation. | S | project file listing |
| Enter | `src/gui/app_files.odin:358` | missing | `ui/app/diff_view.zig:539` Cannot activate a row or open the best filter match. | S | project file listing |
| Esc | `src/gui/app_files.odin:361` | missing | `ui/app/diff_view.zig:539` No tree focus to release. | S | project file listing |
| Open file from context menu | `src/gui/app_files.odin:207` | missing | `ui/app/diff_view.zig:539` No per-document tab. | S | project file listing |
| Copy absolute path | `src/gui/app_files.odin:208` | missing | `ui/app/diff_view.zig:539` No file context menu. | S | project file listing |
| Copy relative path | `src/gui/app_files.odin:209` | missing | `ui/app/diff_view.zig:539` No project-relative clipboard action. | S | project file listing |
| Reveal in file manager | `src/gui/app_files.odin:210` | missing | `ui/app/diff_view.zig:539` No system reveal action. | S | project file listing |
| Mention in prompt | `src/gui/app_files.odin:211` | missing | `ui/app/diff_view.zig:539` No tree-to-composer action. | S | project file listing |
| Drag path to prompt | `src/gui/app_files.odin:436` | missing | `ui/app/diff_view.zig:539` No draggable tree row. | S | project file listing |

### Files — document tab

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Close document | `src/gui/app_files.odin:143` | missing | `ui/app/diff_view.zig:539` No document lifetime or tab close. | S | file read and document layout |
| Copy path from header | `src/gui/app_files.odin:510` | missing | `ui/app/diff_view.zig:539` No document header. | S | file read and document layout |
| Markdown source / preview | `src/gui/app_files.odin:518` | missing | `ui/app/diff_view.zig:539` No document preview switch. | S | file read and document layout |
| Missing file | `src/gui/app_files.odin:530` | missing | `ui/app/diff_view.zig:539` No missing-file notice. | S | file read and document layout |
| Binary file | `src/gui/app_files.odin:531` | missing | `ui/app/diff_view.zig:539` No binary-size notice. | S | file read and document layout |
| Truncated file | `src/gui/app_files.odin:541` | missing | `ui/app/diff_view.zig:539` No retained-size / total-size notice. | S | file read and document layout |
| Image document | `src/gui/app_files.odin:549` | missing | `ui/app/diff_view.zig:539` No file image preview. | S | file read and document layout |
| Unreadable image | `src/gui/app_files.odin:554` | missing | `ui/app/diff_view.zig:539` No decode-failure notice. | S | file read and document layout |
| Numbered source and syntax spans | `src/gui/app_files.odin:572` | missing | `ui/app/diff_view.zig:539` No document text viewport. | S | file read and document layout |
| Select lines for prompt | `src/gui/app_files.odin:657` | missing | `ui/app/diff_view.zig:539` No selectable gutter or comment box. | S | file read and document layout |
| Find in document | `src/gui/app_files.odin:737` | missing | `ui/app/diff_view.zig:539` No scoped search, hit count, previous, next or close controls. | S | file read and document layout |
| Drag text selection | `src/gui/app_files.odin:742` | missing | `ui/app/diff_view.zig:539` No source-text selection or autoscroll. | S | file read and document layout |
| Double-click word | `src/gui/app_files.odin:755` | missing | `ui/app/diff_view.zig:539` No word selection. | S | file read and document layout |
| Triple-click line | `src/gui/app_files.odin:751` | missing | `ui/app/diff_view.zig:539` No line selection. | S | file read and document layout |
| Cmd+C / Esc | `src/gui/app_files.odin:742` | missing | `ui/app/diff_view.zig:539` No document selection to copy or clear. | S | file read and document layout |
| Indent guides | `src/gui/app_files.odin:831` | missing | `ui/app/diff_view.zig:539` No source indentation guides. | S | file read and document layout |
| Mark matching identifiers | `src/gui/app_files.odin:848` | missing | `ui/app/diff_view.zig:539` No caret or word overlays. | S | file read and document layout |

### Chat images

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Collect chat images | `src/gui/app_images.odin:151` | missing | `ui/app/diff_view.zig:539` No user, tool or assistant image target dispatch. | S | image source and viewer |
| Show inline from image menu | `src/gui/app_images.odin:254` | missing | `ui/app/diff_view.zig:539` No per-message inline visibility. | S | image source and viewer |
| Hide inline (×) | `src/gui/app_images.odin:588` | missing | `ui/app/diff_view.zig:539` No thumbnail dismiss control. | S | image source and viewer |
| Unreadable thumbnail | `src/gui/app_images.odin:572` | missing | `ui/app/diff_view.zig:539` No inline decode-error label. | S | image source and viewer |
| Click image caption | `src/gui/app_images.odin:608` | missing | `ui/app/diff_view.zig:539` No jump to first occurrence. | S | image source and viewer |
| Open image in tab | `src/gui/app_images.odin:277` | missing | `ui/app/diff_view.zig:539` Image launcher is disabled; no image context action opens a tab. | S | image source and viewer |
| Close image tab | `src/gui/app_images.odin:307` | missing | `ui/app/diff_view.zig:539` No image tab close or selection fallback. | S | image source and viewer |
| Unreadable tab image | `src/gui/app_images.odin:618` | missing | `ui/app/diff_view.zig:539` No panel fallback when bytes cannot be loaded. | S | image source and viewer |
| Zoom around pointer | `src/gui/app_images.odin:612` | missing | `ui/app/diff_view.zig:539` No wheel zoom. | S | image source and viewer |
| Drag to pan | `src/gui/app_images.odin:651` | missing | `ui/app/diff_view.zig:539` No panning surface. | S | image source and viewer |
| Double-click to fit | `src/gui/app_images.odin:648` | missing | `ui/app/diff_view.zig:539` No scale reset gesture. | S | image source and viewer |
| Fit button | `src/gui/app_images.odin:677` | missing | `ui/app/diff_view.zig:539` No fit control. | S | image source and viewer |
| Jump to source message | `src/gui/app_images.odin:690` | missing | `ui/app/diff_view.zig:539` No clickable origin caption. | S | image source and viewer |

### Terminal

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Open login shell per tab | `src/gui/app_term.odin:248` | missing | `ui/app/diff_view.zig:539` Terminal launcher is disabled; composer shell commands do not allocate an interactive tab. | L | PTY and VT grid |
| Close terminal | `src/gui/app_term.odin:84` | missing | `ui/app/diff_view.zig:539` No per-tab PTY teardown. | S | PTY and VT grid |
| Run command in terminal | `src/gui/app_term.odin:98` | missing | `ui/app/diff_view.zig:539` No terminal tab creation and deferred paste/Enter. | S | PTY and VT grid |
| Shell unavailable | `src/gui/app_term.odin:270` | missing | `ui/app/diff_view.zig:539` No shell-start fallback surface. | S | PTY and VT grid |
| Resize terminal | `src/gui/app_term.odin:275` | missing | `ui/app/diff_view.zig:539` No cell-to-PTY resize. | S | PTY and VT grid |
| Focus shell by click | `src/gui/app_term.odin:303` | missing | `ui/app/diff_view.zig:539` No terminal key focus. | S | PTY and VT grid |
| Yield input to overlays | `src/gui/app_term.odin:218` | missing | `ui/app/diff_view.zig:539` No terminal input routing. | S | PTY and VT grid |
| Type into shell | `src/gui/app_term.odin:185` | missing | `ui/app/diff_view.zig:539` No VT text or modified-key dispatch. | S | PTY and VT grid |
| Navigation and function keys | `src/gui/app_term.odin:223` | missing | `ui/app/diff_view.zig:539` No terminal Escape, arrows, page keys or F-key encoding. | S | PTY and VT grid |
| Paste | `src/gui/app_term.odin:201` | missing | `ui/app/diff_view.zig:539` No terminal paste. | S | PTY and VT grid |
| Cmd+C | `src/gui/app_term.odin:202` | missing | `ui/app/diff_view.zig:539` No copy of selected terminal cells. | S | PTY and VT grid |
| Drag-select cells | `src/gui/app_term.odin:315` | missing | `ui/app/diff_view.zig:539` No grid selection. | S | PTY and VT grid |
| Double-click word | `src/gui/app_term.odin:307` | missing | `ui/app/diff_view.zig:539` No word selection. | S | PTY and VT grid |
| Typing returns to prompt | `src/gui/app_term.odin:211` | missing | `ui/app/diff_view.zig:539` No scrollback offset to reset. | S | PTY and VT grid |
| Wheel scrollback | `src/gui/app_term.odin:325` | missing | `ui/app/diff_view.zig:539` No history viewport. | S | PTY and VT grid |
| Wheel in alternate screen | `src/gui/app_term.odin:331` | missing | `ui/app/diff_view.zig:539` No mouse-wheel forwarding or arrow fallback. | S | PTY and VT grid |
| Process exit | `src/gui/app_term.odin:342` | missing | `ui/app/diff_view.zig:539` No exit-code line in retained grid. | S | PTY and VT grid |
| Paint terminal | `src/gui/app_term.odin:362` | missing | `ui/app/diff_view.zig:539` No VT cell grid, colors or cursor. | S | PTY and VT grid |

## Status, notifications and diagnostics

### Status row — contents and actions

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Format string | `src/gui/app_statusrow.odin:387` | missing | `ui/app/status.zig:281` Fixed widget order; no parsed fields, literals, separators or fill slots. | M | status format |
| Context ring and counts | `src/gui/app_ctxmeter.odin:37` | partial | `ui/app/status.zig:397` Shows a fixed ◔ glyph and measured percentage/used/window; glyph is not a progress ring. | S | context paint |
| Click context | `src/gui/app_statusrow.odin:184` | missing | `ui/app/status.zig:315` Token label has no hit target or stats popup. | S | context popup |
| Compress | `src/gui/app_ctxmeter.odin:95` | missing | `ui/app/status.zig:315` No context popup button to send the compression command. | S | compression intent |
| Compact now | `src/gui/app_ctxmeter.odin:107` | missing | `ui/app/status.zig:315` No compact action or busy-disabled tooltip. | S | compaction intent |
| Input tokens | `src/gui/app_statusrow.odin:196` | done | `ui/app/status.zig:318` Prints positive input count with ↑. | S | session stats |
| Output tokens | `src/gui/app_statusrow.odin:197` | done | `ui/app/status.zig:318` Prints positive output count with ↓. | S | session stats |
| Cost | `src/gui/app_statusrow.odin:193` | partial | `ui/app/status.zig:328` Prints a positive dollar cost; no estimate/split hover or known-zero display. | S | cost details |
| Cache read / write | `src/gui/app_statusrow.odin:199` | missing | `ui/app/status.zig:317` Count loop covers input/output only. | S | cache token stats |
| Model in status | `src/gui/app_statusrow.odin:227` | missing | `ui/app/status.zig:274` Model is available elsewhere but not a field in the status renderer. | S | status format |
| Thinking in status | `src/gui/app_statusrow.odin:230` | missing | `ui/app/status.zig:274` No configurable thinking-level field. | S | status format |
| Skills button | `src/gui/app_statusrow.odin:244` | done | `ui/app/status.zig:343` Shows loaded count; click toggles the skills popup. | S | skills list |
| Open the status ellipsis menu | `src/gui/app_statusrow.odin:267` | missing | `ui/app/status.zig:333` Static ellipsis, not a button. | S | status menu |
| More → Skills | `src/gui/app_statusrow.odin:731` | missing | `ui/app/status.zig:333` No More tab or disabled-empty tooltip; separate Skills button exists. | S | More menu |
| More → Plugins | `src/gui/app_statusrow.odin:714` | missing | `ui/app/status.zig:333` No Plugins tab from the status row. | S | More menu |
| More → Payload | `src/gui/app_statusrow.odin:727` | missing | `ui/app/status.zig:333` No last-request payload action. | S | More menu |
| More → Profiler | `src/gui/app_statusrow.odin:723` | missing | `ui/app/status.zig:333` No profiler action. | S | More menu |
| Dismiss More | `src/gui/app_statusrow.odin:696` | missing | `ui/app/status.zig:333` No menu for outside click or Esc to close. | S | More menu |
| Extension status fields | `src/gui/app_statusrow.odin:279` | missing | `ui/app/status.zig:274` No named slots, labels or meters. | M | extension slots |
| Right-click hide field | `src/gui/app_statusrow.odin:293` | missing | `ui/app/status.zig:274` No per-slot hide or retained preference. | S | extension slots |
| Severity-colored status notice | `src/gui/app_statusrow.odin:300` | missing | `ui/app/status.zig:299` A no-key warning is not an extension notice. | S | extension notices |
| Open build log from error | `src/gui/app_statusrow.odin:313` | missing | `ui/app/status.zig:299` No clickable error text. | S | error metadata |
| Animate busy spinner while focused | `docs/design/zig-port/14-tui.md:407` | done | `ui/app/status.zig:289` Draws and schedules the next glyph only while work is running and the window is focused. | S | frame clock |

### More bar and popovers

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Plugins subscription setup | `src/gui/app_plugins.odin:35` | missing | `ui/app/status.zig:333` No hover/key tooltip, click or keyboard selection opening provider setup. | S | provider settings route |
| Last request payload | `src/gui/app_payload.odin:44` | missing | `ui/app/status.zig:333` No fetch on opening, token/cache breakdown, pinned/dynamic/pending segments, grouped scrolling list, no-request/empty state or Escape/outside close. | M | last request segments |

### Usage row and provider popover

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Quota windows and balances | `src/gui/app_statusrow.odin:203` | partial | `ui/app/status.zig:349` Optional weekly bar/percent only; no live source (status.zig:195), window filter, multi-window percentages, stale fade or remaining-credit warning. | M | quota feed |
| Direct ChatGPT management | `src/gui/app_usage.odin:90` | missing | `ui/app/status.zig:349` No direct-account link to chatgpt.com/settings/usage, manage explanation or click from chip/popover; filtered fields should not become links. | S | account source and URL opener |
| Hover, traverse gap, leave | `src/gui/app_usage.odin:421` | missing | `ui/app/status.zig:352` Weekly indicator has no hover anchor or provider details; no keep-open region across the gap. | S | popup layout |
| Refresh and reuse cache | `src/gui/app_usage.odin:450` | missing | `ui/app/status.zig:195` No click-to-refresh, focus/age polling, source-specific cached last result or separation on account switch. | M | provider usage service |
| Usage detail | `src/gui/app_usage.odin:468` | missing | `ui/app/status.zig:349` No provider name, age, per-window label, used bar, elapsed marker, ahead/on/under pace, reset countdown or low/out balance line. | M | normalized usage windows |
| Empty, stale and failed reads | `src/gui/app_usage.odin:247` | missing | `ui/app/status.zig:195` No no-login/no-answer/HTTP failure line or last-good data on failure; no 429/5xx limited state with retry countdown or soon fallback. | M | error and retry timestamps |

### Desktop notifications

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Flash window until focused | `src/gui/app_dialogs.odin:525` | missing | `ui/app/app.zig:955` Focus events update the row; no window-attention dispatch. | M | Desktop attention API |
| Send OS notification in system mode | `src/gui/app_dialogs.odin:531` | missing | `ui/app/app.zig:358` Updates session state without posting a desktop notification. | M | Desktop notification backend |
| Suppress alerts on initial observation | `src/gui/app_dialogs.odin:568` | missing | `ui/app/app.zig:358` No first-observation state for an alert watcher. | S | Per-session watcher |
| Announce newly requested input | `src/gui/app_dialogs.odin:603` | missing | `ui/app/app.zig:358` No alert with the dialog title and project. | S | Per-session watcher |
| Announce failure immediately | `src/gui/app_dialogs.odin:604` | missing | `ui/app/app.zig:358` No failure attention event. | S | Per-session watcher |
| Announce completed run once after grace period | `src/gui/app_dialogs.odin:581` | missing | `ui/app/app.zig:358` No delayed completion timer. | M | Per-session watcher |
| Cancel completion notice when work resumes | `src/gui/app_dialogs.odin:584` | missing | `ui/app/app.zig:358` No pending announcement to cancel. | S | Completion timer |
| Suppress completion alert for stop or agent exit | `src/gui/app_dialogs.odin:572` | missing | `ui/app/app.zig:358` No notification transition filter. | S | Per-session watcher |

### Notifications — toasts

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Stack notices; evict oldest at capacity | `src/gui/app_toasts.odin:75` | done | `ui/app/toasts.zig:79` removes the oldest before appending the fifth. | S | none |
| Expire error toast | `src/gui/app_toasts.odin:89` | done | `ui/app/toasts.zig:90` sets an eight-second deadline. | S | Frame clock |
| Repeat same error | `src/gui/app_toasts.odin:90` | done | `b2f8973` The last matching failure keeps its place and extends its deadline. `ui/app/screens_test.zig:1425–1451`. | S | Toast queue |
| Hold stack while hovered | `src/gui/app_toasts.odin:167` | done | `ui/app/toasts.zig:160` extends expiry before removing expired items. | S | Pointer hit testing |
| Copy error and acknowledge copy | `src/gui/app_toasts.odin:206` | done | `ui/app/toasts.zig:211` copies the text and sets Copied. | S | Clipboard |
| Dismiss an individual toast | `src/gui/app_toasts.odin:199` | done | `ui/app/toasts.zig:219` routes the close button to removal by index. | S | none |
| Informational toast without an action | `src/gui/app_toasts.odin:103` | done | `b2f8973` A fresh information or warning notice gets a close button and no action. `ui/app/screens_test.zig:1453–1504`. | S | Info kind |
| Notify at launch about unseen crashes | `src/gui/app_toasts.odin:108` | missing | `ui/app/toasts.zig:38` has no crash notice with count and newest log path. | M | Crash-log discovery |
| Open Storage from disk warning | `src/gui/app_toasts.odin:139` | partial | `ui/app/app.zig:645` discards the toast action; See what takes it has no destination. | M | Storage screen |
| Undo hiding a session | `src/gui/app_toasts.odin:123` | missing | `ui/app/toasts.zig:38` has no undo kind carrying a session reference. | M | Sidebar session visibility |
| Undo trashing a session | `src/gui/app_toasts.odin:124` | missing | `ui/app/toasts.zig:38` has no restore-from-trash action. | M | Session trash |
| Undo hiding a project | `src/gui/app_toasts.odin:125` | missing | `ui/app/toasts.zig:38` has no project visibility action. | M | Hidden projects |
| Reopen closed session from toast | `src/gui/app_toasts.odin:132` | missing | `ui/app/toasts.zig:38` has no undo action retaining the closed session. | M | Session reopen |
| Cmd+Z invokes latest eligible undo | `src/gui/app_toasts.odin:146` | missing | `ui/app/toasts.zig:38` has no undoable toast or focus-aware keyboard dispatch. | S | Undo actions |
| Produce low-space toast from live disk observations | `src/gui/app_disk.odin:23` | partial | `ui/app/toasts.zig:102` Thresholds and rearming work for supplied values; the only GUI call found is fixture input at ui/gui/main.zig:429, not a live disk poll. | M | Host free-space sampler |
| Route live errors to the toast stack | `src/gui/app_toasts.odin:81` | done | `b2f8973` A fresh failed message or error notice in the open session reaches the copyable toast. Snapshot, stale and other-session events do not. `ui/app/screens_test.zig:1506–1552`. | S | Error event routing |
| Warn when a run loses its prompt cache | `src/gui/app_spend_watch.odin:47` | missing | `ui/app/toasts.zig:38` No informational toast triggered by repeated rewrites. | M | cache history |
| Warn about a worker cost outlier | `src/gui/app_spend_watch.odin:69` | missing | `ui/app/toasts.zig:38` Live stats do not compare worker cost to its peers and warn. | M | worker costs |
| Warn when weekly quota will run out before reset | `src/gui/app_spend_watch.odin:83` | missing | `ui/app/status.zig:349` The weekly bar has no burn-rate warning. | S | quota windows |
| Notify about an available release | `src/gui/app_update.odin:55` | missing | `ui/app/toasts.zig:38` No release notice from an opt-in version check. | S | update endpoint |

### Notifications — gating and toast details

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Suppress foreground alerts while the current session is visible | `src/gui/app_dialogs.odin:524` | missing | `ui/app/app.zig:955` records window focus but does not arbitrate current versus background session alerts. | S | Desktop alert watcher |
| Rate-limit system notifications to one per second | `src/gui/app_dialogs.odin:526` | missing | `ui/app/app.zig:358` stores session status without a desktop notification clock. | S | Desktop alert watcher |
| Keep toast stack clear of input controls | `src/gui/app_toasts.odin:175` | partial | `ui/app/toasts.zig:142` anchors the layer bottom-right without moving it above overlapping controls. | S | Layout bounds |
| Read full clipped error on hover | `src/gui/app_toasts.odin:209` | missing | `ui/app/toasts.zig:198` renders a clipped label with no full-text tooltip. | S | Tooltip |
| Identify dismiss button on hover | `src/gui/app_toasts.odin:197` | missing | `ui/app/toasts.zig:219` marks a close icon but supplies no Dismiss tooltip. | S | Tooltip |

### Profiler: modal

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Modal access | `src/gui/app_profiler.odin:462` | missing | `ui/app/app.zig:550` No trapped Tab group, Escape, backdrop or close-button dismissal. | M | profiler snapshot |
| Refresh | `src/gui/app_profiler.odin:495` | missing | `ui/app/app.zig:550` No snapshot refresh or busy guard. | M | profiler snapshot |
| Live | `src/gui/app_profiler.odin:501` | missing | `ui/app/app.zig:550` No persisted live refresh toggle or last-updated time. | M | profiler snapshot |
| Fit | `src/gui/app_profiler.odin:511` | missing | `ui/app/app.zig:550` No reset to the full time interval. | M | profiler snapshot |
| Loading, source notes and empty | `src/gui/app_profiler.odin:520` | missing | `ui/app/app.zig:550` No computing state, missing-input explanation or empty timeline. | M | profiler snapshot |
| Summary tiles | `src/gui/app_profiler.odin:603` | missing | `ui/app/app.zig:550` No totals aggregated across runs. | M | profiler snapshot |

### Profiler: timeline and details

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Turn strip | `src/gui/app_profiler.odin:680` | missing | `ui/app/app.zig:550` No drag-to-fit turn range or per-bucket hover statistics. | M | profiler timeline |
| Zoom and pan | `src/gui/app_profiler.odin:555` | missing | `ui/app/app.zig:550` No pointer-centered wheel zoom, horizontal wheel pan or drag pan. | M | profiler timeline |
| Inspect time and zones | `src/gui/app_profiler.odin:579` | missing | `ui/app/app.zig:550` No crosshair clock, hover details or click-to-pin selection. | M | profiler timeline |
| Lane tree | `src/gui/app_profiler.odin:799` | missing | `ui/app/app.zig:550` No wheel scroll over names, fold descendants or click to focus. | M | profiler timeline |
| Plan, turn and tool zones | `src/gui/app_profiler.odin:850` | missing | `ui/app/app.zig:550` No interactive timeline tracks. | M | profiler timeline |
| Context plot | `src/gui/app_profiler.odin:912` | missing | `ui/app/app.zig:550` No focused-run plot or no-samples state. | M | profiler timeline |
| Statistics tabs | `src/gui/app_profiler.odin:990` | missing | `ui/app/app.zig:550` No Tools, Runs or Audit views. | M | profiler timeline |
| Sort and scroll | `src/gui/app_profiler.odin:1028` | missing | `ui/app/app.zig:550` No sortable column headers or scrollable statistics rows. | M | profiler timeline |
| Tool highlight | `src/gui/app_profiler.odin:1070` | missing | `ui/app/app.zig:550` No row action to toggle highlighting matching zones. | M | profiler timeline |
| Focus run | `src/gui/app_profiler.odin:1073` | missing | `ui/app/app.zig:550` No row action to unfold ancestors, scroll to the lane and fit its time span. | M | profiler timeline |
| Zone detail | `src/gui/app_profiler.odin:1119` | missing | `ui/app/app.zig:550` No information pane for selection or hover. | M | profiler timeline |
| Audit | `src/gui/app_profiler.odin:1148` | missing | `ui/app/app.zig:550` No scrollable per-run token, cache, growth and break metrics or cause summaries. | M | profiler timeline |

## Settings

### Settings — navigation and reset

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Select a settings page | `src/gui/app_settings_nav.odin:336` | missing | `ui/app/palette.zig:483` Lists setting keys, not grouped page buttons or narrow icon rail. | M | Page registry |
| Focus search with / | `src/gui/app_settings_nav.odin:237` | missing | `ui/app/palette.zig:483` No page navigation search field to focus. | S | Navigation search |
| Tab to navigation search | `src/gui/app_settings_nav.odin:291` | missing | `ui/app/palette.zig:483` No tab stop for a page-search field. | S | Focus order |
| Search page, section and row titles | `src/gui/app_settings_nav.odin:222` | partial | `ui/app/palette.zig:497` Filters schema rows, not page and section locations. | M | Settings index |
| Move among search results with Down/Up | `src/gui/app_settings_nav.odin:253` | partial | `ui/app/palette.zig:967` Moves through filtered keys only. | S | Settings index |
| Enter or click a result to jump to its row | `src/gui/app_settings_nav.odin:256` | partial | `ui/app/palette.zig:967` Opens a key editor; no page scroll or highlight. | M | Row anchors |
| Hover clipped result to see full title and page | `src/gui/app_settings_nav.odin:309` | missing | `ui/app/palette.zig:483` Schema rows have no page attribution. | S | Settings index |
| No search hits | `src/gui/app_settings_nav.odin:298` | partial | `ui/app/palette.zig:833` Shows No match for keys, not page-search results. | S | Settings index |
| Escape clears query, then releases search focus | `src/gui/app_settings_nav.odin:244` | missing | `ui/app/palette.zig:967` Escape closes or backs out instead. | S | Search focus |
| Close settings by button | `src/gui/app_settings.odin:311` | missing | `ui/app/palette.zig:196` Opens a settings level, not a page with a Close control. | S | Settings shell |
| Escape closes nested selector before Settings | `src/gui/app_settings.odin:269` | partial | `ui/app/palette.zig:967` Escape backs out of key selection, not a nested page field. | S | Settings shell |
| Yield settings to an incoming agent dialog | `src/gui/app_settings.odin:260` | missing | `ui/app/palette.zig:196` No settings page to dismiss for the waiting request. | S | Modal arbitration |
| Reset one modified row to default | `src/gui/app_settings.odin:128` | missing | `ui/app/palette.zig:483` Rows open editors without a dirty-row revert control. | M | Defaults and scope |
| Offer restore only when settings differ | `src/gui/app_settings.odin:310` | missing | `ui/app/palette.zig:483` No changed-settings comparison. | M | Default diff |
| Preview what Restore will change | `src/gui/app_settings_nav.odin:450` | missing | `ui/app/palette.zig:483` No list of affected values. | S | Default diff |
| Cancel restore (button or Escape) | `src/gui/app_settings_nav.odin:452` | missing | `ui/app/palette.zig:483` No restore confirmation. | S | Restore dialog |
| Confirm restore defaults | `src/gui/app_settings_nav.odin:453` | missing | `ui/app/palette.zig:483` No batch reset operation. | M | Scoped writes |
| Show Settings in the whole window | `src/gui/app_settings.odin:311` | missing | `ui/app/palette.zig:483` The settings level lists editable schema keys inside the palette. It does not replace the window with Settings. | L | settings shell |

### Settings — page state

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Resume each page at its last scroll position | `src/gui/app_settings.odin:349` | missing | `ui/app/palette.zig:483` renders a flat settings-key list, not independently scrolled pages. | S | Page state |
| Keep last valid settings and surface a malformed external edit once | `src/gui/app_settings_file.odin:116` | missing | `ui/app/status.zig:241` consumes setting values, not a parse diagnostic tied to the changed global file. | M | Host settings diagnostics |

### Settings — fields and narrow layout

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Stack controls beneath long labels at narrow widths | `src/gui/app_settings.odin:57` | missing | `ui/app/palette.zig:483` produces key rows, not responsive page controls. | S | Settings page layout |
| Reveal a clipped row title on hover | `src/gui/app_settings.odin:79` | missing | `ui/app/palette.zig:483` supplies key/value rows without the page-title tooltip. | S | Settings page layout |
| Activate a focused choice field and filter its options | `src/gui/app_settings.odin:216` | partial | `ui/app/palette.zig:682` opens key choices and accepts typed filtering, but not as a tab-reachable anchored field. | S | Choice field |
| Keep open selector on screen, flipping above its field if needed | `src/gui/app_settings.odin:242` | missing | `ui/app/palette.zig:682` pushes a choice level rather than positioning a field menu. | S | Choice field |
| Drop a selector when its field leaves the layout | `src/gui/app_settings.odin:235` | missing | `ui/app/palette.zig:682` has no anchored field lifecycle. | S | Choice field |

### Settings — General

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Choose launch folder or Git root for next launch | `src/gui/app_settings.odin:405` | missing | `ui/app/palette.zig:483` No startup-folder selector or restart note. | M | Launch preference |
| Prefer codemode | `src/gui/app_settings.odin:409` | partial | `ui/app/status.zig:88` Boolean is editable; no General row reset. | S | Settings shell |
| Streamed codemode | `src/gui/app_settings.odin:415` | partial | `ui/app/status.zig:83` Offers on/reads/off; no environment override note or row reset. | S | Settings shell |
| Select off, flash or system notifications | `src/gui/app_settings.odin:421` | missing | `ui/app/palette.zig:483` No host attention-mode selector or environment override note. | M | Desktop notifications |
| Choose off/on/prefer for asking questions | `src/gui/app_settings.odin:426` | missing | `ui/app/palette.zig:483` No dedicated ask-preference control; security mode is distinct. | S | Ask preference |
| Set default thinking level | `src/gui/app_thinking_levels.odin:114` | partial | `ui/app/status.zig:58` Has a thinking key, not the global per-page default/reset control. | S | Scoped defaults |
| Choose search tool | `src/gui/app_search.odin:129` | partial | `ui/app/status.zig:104` Offers fff, rg and builtin, without the General-page installer or reset. | S | Settings shell |
| Display search library version and installed/shipped/missing source | `src/gui/app_search.odin:142` | missing | `ui/app/palette.zig:483` No runtime probe row. | M | Search library probe |
| Check for new search library | `src/gui/app_search.odin:145` | missing | `ui/app/palette.zig:483` No check action or busy guard. | M | Release lookup |
| Install available search library | `src/gui/app_search.odin:144` | missing | `ui/app/palette.zig:483` No version-specific Install action. | M | Installer |
| Restore previous library | `src/gui/app_search.odin:148` | missing | `ui/app/palette.zig:483` No rollback action. | M | Installed version history |
| Show release lookup or install error | `src/gui/app_search.odin:105` | missing | `ui/app/palette.zig:483` No operation result notice. | S | Installer result |
| Show no release found | `src/gui/app_search.odin:106` | missing | `ui/app/palette.zig:483` No empty release state. | S | Release lookup |
| Display current versus available release | `src/gui/app_search.odin:110` | missing | `ui/app/palette.zig:483` No version comparison result. | S | Release lookup |
| Warn about nightly release | `src/gui/app_search.odin:150` | missing | `ui/app/palette.zig:483` No nightly marker. | S | Release metadata |

### Settings — Appearance

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Choose comfortable, wide or full chat width | `src/gui/app_settings.odin:440` | missing | `ui/app/palette.zig:483` No width preference control. | S | Settings page |
| Show or hide timeline outline | `src/gui/app_settings.odin:444` | missing | `ui/app/palette.zig:483` No outline visibility preference. | S | Settings page |
| Adjust interface scale in 5% steps | `src/gui/app_settings.odin:450` | partial | `ui/app/palette.zig:483` Font scaling exists as a launch option, not a live stepper. | S | Settings page |
| Adjust contrast in 10% steps | `src/gui/app_settings.odin:454` | missing | `ui/app/palette.zig:483` No contrast stepper. | S | Settings page |
| Reduce motion | `src/gui/app_settings.odin:458` | partial | `ui/app/palette.zig:483` Host supports reduced motion at launch, not a live preference. | S | Settings page |
| Choose interface theme | `src/gui/app_themes.odin:152` | partial | `ui/app/palette.zig:282` Built-in interface presets are available; file themes and independent selection are not. | M | Theme catalog |
| Choose independent code theme | `src/gui/app_themes.odin:153` | missing | `ui/app/status.zig:109` One theme key, not a second code-theme selector. | M | Theme catalog |
| Report a missing saved theme | `src/gui/app_themes.odin:133` | missing | `ui/app/status.zig:109` No missing-theme label naming the fallback. | M | Theme catalog |
| Show theme directory | `src/gui/app_themes.odin:155` | missing | `ui/app/palette.zig:483` No directory row. | M | Theme catalog |
| Reload theme files | `src/gui/app_themes.odin:159` | missing | `ui/app/palette.zig:483` No reload action or disabled Loading state. | M | Theme catalog |
| Show invalid theme diagnostics | `src/gui/app_themes.odin:164` | missing | `ui/app/palette.zig:483` No file, line, column and field diagnostic list. | M | Theme catalog |
| Choose UI font family or system default | `src/gui/app_fonts.odin:39` | missing | `ui/app/palette.zig:483` No family selector. | S | Font preferences |
| Step UI font size | `src/gui/app_fonts.odin:45` | missing | `ui/app/palette.zig:483` No independent UI size stepper. | S | Font preferences |
| Choose fixed-width code family or system mono | `src/gui/app_fonts.odin:49` | missing | `ui/app/palette.zig:483` No monospace family picker. | S | Font preferences |
| Step code font size | `src/gui/app_fonts.odin:55` | missing | `ui/app/palette.zig:483` No independent code size stepper. | S | Font preferences |
| Warn when a saved font cannot be found | `src/gui/app_fonts.odin:96` | missing | `ui/app/palette.zig:483` No missing-family warning while rendering with fallback. | S | Font preferences |
| Scale all spacing | `src/gui/app_spacing.odin:67` | missing | `ui/app/palette.zig:483` No percentage slider. | S | Layout metrics |
| Adjust message gap | `src/gui/app_spacing.odin:50` | missing | `ui/app/palette.zig:483` No message-gap stepper. | S | Layout metrics |
| Adjust reply gap | `src/gui/app_spacing.odin:52` | missing | `ui/app/palette.zig:483` No reply-gap stepper. | S | Layout metrics |
| Adjust run gap | `src/gui/app_spacing.odin:53` | missing | `ui/app/palette.zig:483` No run-gap stepper. | S | Layout metrics |
| Adjust tool-row gap | `src/gui/app_spacing.odin:54` | missing | `ui/app/palette.zig:483` No tool-row gap stepper. | S | Layout metrics |
| Adjust notice gap | `src/gui/app_spacing.odin:55` | missing | `ui/app/palette.zig:483` No notice-gap stepper. | S | Layout metrics |
| Adjust queue gap | `src/gui/app_spacing.odin:56` | missing | `ui/app/palette.zig:483` No queue-gap stepper. | S | Layout metrics |
| Adjust worker row height | `src/gui/app_spacing.odin:81` | missing | `ui/app/palette.zig:483` No worker-height stepper. | S | Layout metrics |

### Settings — Chat

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Change default image folding | `src/gui/app_settings.odin:470` | missing | `ui/app/palette.zig:483` No image-display default control that resets prior overrides. | S | Settings page |
| Change default line wrapping | `src/gui/app_settings.odin:476` | missing | `ui/app/palette.zig:483` No wrap preference that also invalidates old block overrides. | S | Settings page |
| Reverse tab wheel direction | `src/gui/app_settings.odin:482` | missing | `ui/app/palette.zig:483` No wheel-direction preference. | S | Settings page |
| Place worker bar above or below | `src/gui/app_settings.odin:485` | missing | `ui/app/palette.zig:483` No placement toggle. | S | Settings page |
| Choose Enter or Cmd+Enter to send | `src/gui/app_settings.odin:490` | missing | `ui/app/palette.zig:483` No send-key preference row. | S | Settings page |
| Edit a trigger symbol | `src/gui/app_settings.odin:505` | missing | `ui/app/palette.zig:483` No trigger map editor. | S | Settings page |
| Map trigger to off, files, commands, skills or shell | `src/gui/app_settings.odin:509` | missing | `ui/app/palette.zig:483` No trigger action selector. | S | Settings page |
| Flag invalid trigger symbols | `src/gui/app_settings.odin:515` | missing | `ui/app/palette.zig:483` No validation message for an invalid trigger row. | S | Settings page |
| Restore default triggers | `src/gui/app_settings.odin:520` | missing | `ui/app/palette.zig:483` No trigger-map reset action. | S | Settings page |

### Settings — Keyboard

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Look up general keyboard shortcuts | `src/gui/app_settings_nav.odin:475` | missing | `ui/app/palette.zig:483` No shortcut reference with keycaps. | S | Settings page |
| Look up session shortcuts (including Cmd+N and Cmd+Shift+T for btw) | `src/gui/app_settings_nav.odin:476` | missing | `ui/app/palette.zig:483` No session shortcut reference. | S | Settings page |
| Look up current send, steer and newline bindings | `src/gui/app_settings_nav.odin:467` | missing | `ui/app/palette.zig:483` No reference that changes with the send-key setting. | S | Settings page |

### Settings — Status Bar

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Edit default status format | `src/gui/app_statusrow.odin:541` | missing | `ui/app/status.zig:274` Renderer has fixed fields; no format editor. | M | Format grammar |
| Set project format or inherit | `src/gui/app_statusrow.odin:585` | missing | `ui/app/status.zig:274` No project override field. | M | Scoped format |
| Set model format or inherit | `src/gui/app_statusrow.odin:587` | missing | `ui/app/status.zig:274` No model override field. | M | Scoped format |
| Explain why model field is unavailable | `src/gui/app_statusrow.odin:589` | missing | `ui/app/status.zig:274` No no-model hint. | S | Format editor |
| Reject invalid format without replacing saved value | `src/gui/app_statusrow.odin:516` | missing | `ui/app/status.zig:274` No format parser or validation in the fixed row. | M | Format grammar |
| Preview last-focused or effective format | `src/gui/app_statusrow.odin:549` | missing | `ui/app/status.zig:274` No preview calling the live renderer. | M | Format renderer |
| Show empty preview placeholder | `src/gui/app_statusrow.odin:551` | missing | `ui/app/status.zig:274` No empty preview state. | S | Format preview |
| Insert a field into the last-focused editor | `src/gui/app_statusrow.odin:570` | missing | `ui/app/status.zig:274` No clickable field reference. | S | Format editor |
| Remove another project’s saved override | `src/gui/app_statusrow.odin:586` | missing | `ui/app/status.zig:274` No project override list or removal. | S | Scoped format |
| Remove another model’s saved override | `src/gui/app_statusrow.odin:590` | missing | `ui/app/status.zig:274` No model override list or removal. | S | Scoped format |
| Restore a hidden status item | `src/gui/app_settings.odin:612` | missing | `ui/app/status.zig:274` No hidden-item list or Show action. | S | Visibility preferences |
| No hidden status items | `src/gui/app_settings.odin:607` | missing | `ui/app/status.zig:274` No empty-state message for hidden items. | S | Visibility preferences |

### Settings — Context

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Compact at | `src/gui/app_context_settings.odin:45` | missing | `ui/app/palette.zig:483` No global threshold picker or reset to the model default. | S | compaction policy |
| Keep after compaction | `src/gui/app_context_settings.odin:49` | missing | `ui/app/palette.zig:483` No retention picker or reset to 15K. | S | compaction policy |

### Settings — Providers

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Connected / Add groups, credential location note, none connected / all connected | `src/gui/app_providers.odin:666` | missing | `ui/app/palette.zig:542` emits setting keys, not provider groups or empty states. | M | Provider inventory |
| Source/status: unknown/loading, account plan/email, shell variable, saved token/key/grant or custom names | `src/gui/app_providers.odin:685` | missing | `ui/app/link.zig:280` obtains models, not credential provenance/status. | M | Redacted account status |
| Connect or manage a provider | `src/gui/app_providers.odin:705` | missing | `ui/app/palette.zig:66` has no provider detail/edit level. | M | Forms, secret input |
| Back out of the provider form | `src/gui/app_providers.odin:705` | missing | `ui/app/palette.zig:66` has no provider detail/edit level. | M | Forms, secret input |
| Tab between credential fields without exposing secrets | `src/gui/app_providers.odin:705` | missing | `ui/app/palette.zig:66` has no provider detail/edit level. | M | Forms, secret input |
| Refresh models for connected OpenAI API, ChatGPT, Codex and both Z.ai endpoints; in-flight label and retry | `src/gui/app_providers.odin:755` | partial | `ui/app/link.zig:280` reads the host catalog, no per-account refresh action or progress. | M | Host discovery |
| Z.ai API vs Coding Plan keys; unavailable discovery warning, published GLM fallback/plan caveat | `src/gui/app_provider_catalogs.odin:28` | missing | `ui/app/palette.zig:975` advises typing a model ID when none listed, not endpoint-specific recovery. | S | Discovery status |
| Inspect Claude Code login or missing CLI | `src/gui/app_providers.odin:765` | missing | `ui/app/palette.zig:542` has neither setup action. | M | Host CLI status, terminal, clipboard |
| Run the token setup command | `src/gui/app_providers.odin:765` | missing | `ui/app/palette.zig:542` has neither setup action. | M | Host CLI status, terminal, clipboard |
| Copy the token setup command | `src/gui/app_providers.odin:765` | missing | `ui/app/palette.zig:542` has neither setup action. | M | Host CLI status, terminal, clipboard |
| Verify and save a Claude Code token | `src/gui/app_providers.odin:776` | missing | `ui/app/link.zig:319` writes ordinary settings, not verified credentials. | M | Credential verification |
| Remove a saved Claude Code token | `src/gui/app_providers.odin:776` | missing | `ui/app/link.zig:319` writes ordinary settings, not verified credentials. | M | Credential verification |
| Native Claude subscription: recognize subscription login (not API login), or paste token; account catalog with fallback, discard stale-account result | `src/gui/app_providers.odin:355` | partial | `ui/app/link.zig:280` displays returned host models; no account setup/status for this route. | M | Host account identity, catalog |

### Settings — Providers: connection flows

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Start ChatGPT browser sign-in | `src/gui/app_providers.odin:790` | missing | `ui/app/palette.zig:542` lists scalar settings, no OAuth actions. | L | Host authorization jobs, browser |
| Start Codex browser sign-in | `src/gui/app_providers.odin:790` | missing | `ui/app/palette.zig:542` lists scalar settings, no OAuth actions. | L | Host authorization jobs, browser |
| Cancel an in-flight sign-in | `src/gui/app_providers.odin:790` | missing | `ui/app/palette.zig:542` lists scalar settings, no OAuth actions. | L | Host authorization jobs, browser |
| Sign out a saved grant | `src/gui/app_providers.odin:790` | missing | `ui/app/palette.zig:542` lists scalar settings, no OAuth actions. | L | Host authorization jobs, browser |
| OAuth callback port busy, invalid callback, denial/state mismatch, timeout, exchange/no-token error; signed-in confirmation | `src/gui/app_providers.odin:191` | missing | `ui/app/link.zig:325` reports setting-write failure, not callback results. | M | OAuth job results |
| Expiring grants: independent refresh, re-read on success; show reconnect message on failure | `src/gui/app_providers.odin:381` | missing | `ui/app/link.zig:295` reads settings, not grant status. | M | Grant lifecycle |
| Verify and save a provider key | `src/gui/app_providers.odin:814` | missing | `ui/app/schema.zig:121` creates ordinary setting editors, no credential verification/removal. | M | Credential service |
| Save a provider key without verification | `src/gui/app_providers.odin:814` | missing | `ui/app/schema.zig:121` creates ordinary setting editors, no credential verification/removal. | M | Credential service |
| Remove a saved provider key | `src/gui/app_providers.odin:814` | missing | `ui/app/schema.zig:121` creates ordinary setting editors, no credential verification/removal. | M | Credential service |
| Test and save a custom endpoint | `src/gui/app_providers.odin:837` | missing | `ui/app/palette.zig:557` accepts typed provider/model, not a configured endpoint. | L | Host custom provider store |
| Remove a custom endpoint by ID | `src/gui/app_providers.odin:837` | missing | `ui/app/palette.zig:557` accepts typed provider/model, not a configured endpoint. | L | Host custom provider store |
| Checking, saved/unchecked, removed and save-failed messages (path/reason); refresh catalog after successful write | `src/gui/app_providers.odin:431` | missing | `ui/app/link.zig:325` handles a scalar write, not a credential job or its result. | M | Host mutation result and catalog invalidation |

### Settings — Models

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Choose/reset global startup model or Last used | `src/gui/app_settings_models.odin:51` | partial | `ui/app/link.zig:280` supplies model choices; settings model choice is not a global startup-default selector. | M | Global startup policy |
| Choose/reset project model to Use global | `src/gui/app_settings_models.odin:60` | missing | `ui/app/schema.zig:122` selects one write scope, not a project override/inheritance picker. | M | Project model override |
| Reopen with saved model vs default; reset toggle | `src/gui/app_settings_models.odin:69` | missing | `ui/app/palette.zig:542` has no reopen policy control. | S | Startup policy |
| Fallback model / None; keep an unlisted current value selectable, including when list is empty | `src/gui/app_settings_models.odin:72` | partial | `ui/app/palette.zig:557` supports typed unlisted model IDs; no fallback selector/reset or saved fallback row. | M | Fallback policy, catalog |
| Update the price table and report coverage or failure | `src/gui/app_model_prices.odin:93` | missing | `ui/app/palette.zig:542` has no price update action/status. | M | Host price refresh job |
| Cancel a price update | `src/gui/app_model_prices.odin:93` | missing | `ui/app/palette.zig:542` has no price update action/status. | M | Host price refresh job |
| Global All tools / Codemode; reset, explain environment override | `src/gui/app_settings_models.odin:90` | partial | `ui/app/status.zig:63` offers both tools_mode values; no dedicated global default/reset or override note. | S | Scope/provenance |
| Override tool policy for a configured model | `src/gui/app_settings_models.odin:118` | missing | `ui/app/schema.zig:124` stores one entry per setting key; no per-model override table or Add selector. | M | Model-keyed policy |
| Add another model to the override list | `src/gui/app_settings_models.odin:118` | missing | `ui/app/schema.zig:124` stores one entry per setting key; no per-model override table or Add selector. | M | Model-keyed policy |

### Settings — Security

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Select global security default | `src/gui/app_settings.odin:533` | partial | `ui/app/status.zig:53` Mode is selectable, but there is no default-mode page with its description. | M | Scoped settings |
| Set global sandbox default | `src/gui/app_settings.odin:541` | partial | `ui/app/status.zig:68` Sandbox key exists; the global policy row and reset do not. | S | Scoped settings |
| Choose global sandbox network policy | `src/gui/app_settings.odin:547` | partial | `ui/app/status.zig:73` Network choices exist, without the conditional global control. | S | Scoped settings |
| Choose global sandbox shell policy | `src/gui/app_settings.odin:552` | partial | `ui/app/status.zig:78` Shell choices exist, without the conditional global control. | S | Scoped settings |
| Set or inherit project sandbox enablement | `src/gui/app_sandbox.odin:185` | partial | `ui/app/status.zig:68` Edits a value; no project/inherit control. | M | Scoped writes |
| Set or inherit project network policy | `src/gui/app_sandbox.odin:185` | partial | `ui/app/status.zig:73` No project network override row or reset to inherit. | M | Scoped writes |
| Set or inherit project shell policy | `src/gui/app_sandbox.odin:185` | partial | `ui/app/status.zig:78` No project shell override row or reset to inherit. | M | Scoped writes |
| Set or inherit session sandbox enablement | `src/gui/app_sandbox.odin:185` | partial | `ui/app/status.zig:68` Has on/off but no explicit inherit choice. | S | Scoped writes |
| Set or inherit session network policy | `src/gui/app_sandbox.odin:185` | partial | `ui/app/status.zig:73` Has network values but no explicit inherit choice. | S | Scoped writes |
| Set or inherit session shell policy | `src/gui/app_sandbox.odin:185` | partial | `ui/app/status.zig:78` Has shell values but no explicit inherit choice. | S | Scoped writes |
| Inspect effective sandbox/network and their source layers | `src/gui/app_sandbox.odin:193` | missing | `ui/app/palette.zig:483` Key rows do not explain the resolved policy and contributing layers. | S | Layer resolution |
| Inspect effective shell policy and its source | `src/gui/app_sandbox.odin:195` | missing | `ui/app/palette.zig:483` No resolved shell policy explanation. | S | Layer resolution |
| Revoke a project secret grant | `src/gui/app_sandbox.odin:199` | missing | `ui/app/palette.zig:483` No project grant inventory or revoke action. | M | Grant API |
| Revoke a session secret grant | `src/gui/app_sandbox.odin:199` | missing | `ui/app/palette.zig:483` No session grant inventory or revoke action. | M | Grant API |
| Silence full-access emphasis | `src/gui/app_settings.odin:557` | missing | `ui/app/palette.zig:483` No quiet-mode toggle for the full-access highlight. | S | Mode display |
| Adjust full-access highlight duration | `src/gui/app_settings.odin:561` | missing | `ui/app/palette.zig:483` No bounded seconds stepper. | S | Mode display |
| Read hard locks and warning | `src/gui/app_settings.odin:567` | missing | `ui/app/palette.zig:483` No explanatory lock list. | S | Security page |

### Settings — Workers: limits and defaults

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Global concurrency limit | `src/gui/app_settings_workers.odin:123` | missing | `ui/app/schema.zig:121` dispatches scalar editors; no three limit selectors with default/off-step behavior. | M | Host worker limits |
| Session concurrency limit | `src/gui/app_settings_workers.odin:123` | missing | `ui/app/schema.zig:121` dispatches scalar editors; no three limit selectors with default/off-step behavior. | M | Host worker limits |
| Extra worker allowance, including zero | `src/gui/app_settings_workers.odin:123` | missing | `ui/app/schema.zig:121` dispatches scalar editors; no three limit selectors with default/off-step behavior. | M | Host worker limits |
| Quota confirmation threshold: Off or percent; reset/default marker | `src/gui/app_settings_workers.odin:126` | missing | `ui/app/palette.zig:542` has no worker quota selector. | S | Host quota policy |
| Cleanup delay: never, immediately or seconds; reset | `src/gui/app_settings_workers.odin:146` | missing | `ui/app/palette.zig:542` has no worker cleanup selector. | S | Cleanup policy |
| Quit with workers: ask, stop, keep; reset | `src/gui/app_settings_workers.odin:162` | missing | `ui/app/palette.zig:542` has no worker quit policy control. | S | Shutdown policy |
| Worker thinking: inherit effective project/general value and source, choose level, retain unknown current value, reset | `src/gui/app_thinking_levels.odin:186` | partial | `ui/app/status.zig:58` exposes request thinking levels, not the workers' override/inheritance row. | M | Scoped thinking policy |
| Prewalk before first edit: toggle/reset | `src/gui/app_settings_workers.odin:170` | missing | `ui/app/palette.zig:542` has no prewalk control. | S | Worker defaults |

### Settings — Workers: profiles and routing

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Select global profile | `src/gui/app_settings_workers.odin:178` | missing | `ui/app/link.zig:126` lists running workers, not profile choices or their scope. | M | Profile list, scoped assignment |
| Override project profile or inherit global | `src/gui/app_settings_workers.odin:178` | missing | `ui/app/link.zig:126` lists running workers, not profile choices or their scope. | M | Profile list, scoped assignment |
| Override session profile or inherit project | `src/gui/app_settings_workers.odin:178` | missing | `ui/app/link.zig:126` lists running workers, not profile choices or their scope. | M | Profile list, scoped assignment |
| Select a profile to edit | `src/gui/app_settings_workers.odin:206` | missing | `ui/app/palette.zig:66` has no profiles level or copy action. | M | Profile CRUD |
| Copy a profile and select the duplicate | `src/gui/app_settings_workers.odin:206` | missing | `ui/app/palette.zig:66` has no profiles level or copy action. | M | Profile CRUD |
| Rename a profile inline (Enter or Esc) | `src/gui/app_settings_workers.odin:227` | missing | `ui/app/palette.zig:66` has no profile name editor or delete guard. | M | Profile CRUD |
| Delete a profile with confirmation; keep the last profile | `src/gui/app_settings_workers.odin:227` | missing | `ui/app/palette.zig:66` has no profile name editor or delete guard. | M | Profile CRUD |
| Set primary model by role | `src/gui/app_settings_workers.odin:398` | missing | `ui/app/palette.zig:557` edits a session model, not a role route. | M | Profile routing, catalog |
| Set fallback model for a non-main role | `src/gui/app_settings_workers.odin:398` | missing | `ui/app/palette.zig:557` edits a session model, not a role route. | M | Profile routing, catalog |
| Choose automatic or manual fallback | `src/gui/app_settings_workers.odin:282` | missing | `ui/app/link.zig:131` loads worker tabs, not route decisions or account usage. | L | Route resolver, quota snapshot |
| Inspect role, account, route and quota | `src/gui/app_settings_workers.odin:282` | missing | `ui/app/link.zig:131` loads worker tabs, not route decisions or account usage. | L | Route resolver, quota snapshot |

### Settings — Skills: session defaults

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Choose scope | `src/gui/app_settings.odin:656` | missing | `ui/app/palette.zig:483` No global or current-project selector. | S | scoped skill defaults |
| Override inherited list | `src/gui/app_settings.odin:662` | missing | `ui/app/palette.zig:483` No project-specific list toggle. | S | scoped skill defaults |
| Preserve unavailable choices | `src/gui/app_settings.odin:673` | missing | `ui/app/palette.zig:483` No listing of selected skills absent from discovery. | S | scoped skill defaults |
| Empty list | `src/gui/app_settings.odin:674` | missing | `ui/app/palette.zig:483` No empty state for the session defaults list. | S | scoped skill defaults |
| Auto-load skill | `src/gui/app_settings.odin:679` | missing | `ui/app/palette.zig:483` No per-skill persistent toggle for future sessions. | S | scoped skill defaults |

### Settings — Skills: sources

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Add source | `src/gui/app_skills.odin:199` | missing | `ui/app/palette.zig:483` No single-line source field, Enter submission or Add button. | S | source manager |
| Cancel job | `src/gui/app_skills.odin:214` | missing | `ui/app/palette.zig:483` No busy-state cancellation action. | S | source manager |
| Job feedback | `src/gui/app_skills.odin:216` | missing | `ui/app/palette.zig:483` No completion or failure note, or no-sources state. | S | source manager |
| Source inventory | `src/gui/app_skills.odin:228` | missing | `ui/app/palette.zig:483` No local path or Git origin, update available, current or failed state. | S | source manager |
| Update source | `src/gui/app_skills.odin:240` | missing | `ui/app/palette.zig:483` No action on a source with an available update. | S | source manager |
| Remove source | `src/gui/app_skills.odin:242` | missing | `ui/app/palette.zig:483` No per-source removal action. | S | source manager |
| Show or hide group | `src/gui/app_skills.odin:246` | missing | `ui/app/palette.zig:483` No group disclosure or member count. | S | source manager |
| Enable group | `src/gui/app_skills.odin:247` | missing | `ui/app/palette.zig:483` No group-wide enable switch. | S | source manager |
| Enable member | `src/gui/app_skills.odin:255` | missing | `ui/app/palette.zig:483` No individual member switch. | S | source manager |
| Check all | `src/gui/app_skills.odin:265` | missing | `ui/app/palette.zig:483` No update check across Git sources. | S | source manager |
| Update all | `src/gui/app_skills.odin:266` | missing | `ui/app/palette.zig:483` No bulk update when multiple updates exist. | S | source manager |

### Settings — Plugins

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| List plugins for this project | `docs/design/zig-port/14-tui.md:432` | missing | `ui/app/link.zig:287` Fetches the settings schema, not plugin IDs, runtimes, versions and errors in native and Lua groups. | M | plugin/list |
| Install a file from the system dialog | `docs/design/zig-port/15-gui.md:188` | missing | `ui/app/palette.zig:483` No Plugins screen or file picker that submits the chosen host path. | M | SDL file dialog and plugin/install |
| Install a folder from the system dialog | `docs/design/zig-port/15-gui.md:189` | missing | `ui/app/palette.zig:483` No directory pick that sends the chosen path. | M | SDL folder dialog and plugin/install |
| Drop a file or folder to install | `docs/design/zig-port/15-gui.md:190` | missing | `ui/app/app.zig:550` No manager drop target. A dropped path must go to the same install flow. | M | SDL drop and plugin/install |
| Keep the path and show an install refusal | `docs/design/zig-port/14-tui.md:435` | missing | `ui/app/link.zig:160` No install intent or result view. A failed settings write is a different operation. | S | install result |
| Confirm replacement on conflict | `docs/design/zig-port/14-tui.md:435` | missing | `ui/app/app.zig:550` No replace prompt, safe cancel or retry with replace enabled. | M | install conflict result |
| Enable a project plugin | `docs/design/zig-port/14-tui.md:437` | missing | `ui/app/link.zig:160` No enable action for a plugin row. | S | plugin/enable |
| Warn before first native enable | `docs/design/zig-port/14-tui.md:437` | missing | `ui/app/app.zig:550` No confirmation that native code runs with server process rights. | S | plugin runtime and consent state |
| Disable a project plugin | `docs/design/zig-port/14-tui.md:437` | missing | `ui/app/link.zig:160` No disable action for an enabled row. The shell sandbox switch is unrelated. | S | plugin/disable |
| Confirm removal | `docs/design/zig-port/14-tui.md:438` | missing | `ui/app/app.zig:550` No Delete confirmation, cancel or remove action. | M | plugin/remove |
| Reload inventory after a mutation | `docs/design/zig-port/14-tui.md:439` | missing | `ui/app/link.zig:287` No list refresh after install, replace, enable, disable or remove. | S | plugin/list |
| Inspect plugin policy and failures | `src/gui/app_settings_plugins.odin:19` | missing | `ui/app/palette.zig:483` No plugin roles, trust, execution state or sandbox-off warning. | S | plugin inspection |
| Restore sandbox for a plugin | `src/gui/app_settings_plugins.odin:27` | missing | `ui/app/status.zig:68` The agent sandbox value is not a plugin policy control. | S | per-plugin policy |
| Confirm turning off a plugin sandbox | `src/gui/app_settings_plugins.odin:38` | missing | `ui/app/app.zig:550` No per-plugin confirmation or cancel action. This policy is distinct from enabling native code. | S | per-plugin policy |

### Settings — Checks

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Show user/project config paths, check IDs/commands and missing executable warning; toggle each check | `src/gui/app_settings_checks.odin:18` | missing | `ui/app/palette.zig:542` lists setting keys, not a merged check inventory. | M | Host check inventory and flags |
| Toggle formatting for enabled checks with a format command; show command, hide row otherwise | `src/gui/app_settings_checks.odin:31` | missing | `ui/app/schema.zig:121` has no per-check format control. | S | Check flags |
| LSP server ID/command, missing executable, enabled switch. Empty check/server groups leave headings only; failed write reports config path and error | `src/gui/app_settings_checks.odin:36` | missing | `ui/app/link.zig:325` handles generic settings/write, not check/server flag writes and diagnostics. | M | Server inventory, config mutation |

### Settings — Projects

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Override project thinking or inherit | `src/gui/app_thinking_levels.odin:163` | partial | `ui/app/status.zig:58` Thinking values exist, but no project-specific override/inherit control. | S | Settings page |
| Place new projects last | `src/gui/app_settings.odin:578` | missing | `ui/app/palette.zig:483` No project ordering preference. | S | Settings page |
| No hidden projects | `src/gui/app_settings.odin:582` | missing | `ui/app/palette.zig:483` No hidden-project list or empty message. | S | Settings page |
| Unhide a listed project | `src/gui/app_settings.odin:587` | missing | `ui/app/palette.zig:483` No restore control for a hidden project. | S | Settings page |

### Settings — Storage

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Session and paste sizes | `src/gui/app_storage.odin:124` | missing | `ui/app/palette.zig:483` No per-category size or unavailable state. | S | disk inventory |
| Show on disk | `src/gui/app_storage.odin:127` | missing | `ui/app/palette.zig:483` No reveal action for either existing path. | S | disk inventory |
| Delete pastes | `src/gui/app_storage.odin:126` | missing | `ui/app/palette.zig:483` No delete action for nonempty paste storage. | S | disk inventory |
| Refresh | `src/gui/app_storage.odin:132` | missing | `ui/app/palette.zig:483` No rescan of sizes and worktrees. | S | disk inventory |
| Scanning and empty tree list | `src/gui/app_storage.odin:59` | missing | `ui/app/palette.zig:483` Neither state is rendered. | S | disk inventory |
| Worktree inventory | `src/gui/app_storage.odin:89` | missing | `ui/app/palette.zig:483` No path, lifecycle, size or keep indicator. | S | disk inventory |
| Remove one | `src/gui/app_storage.odin:92` | missing | `ui/app/palette.zig:483` No removal control for an eligible tree. | S | disk inventory |
| Remove all finished | `src/gui/app_storage.odin:75` | missing | `ui/app/palette.zig:483` No count and total size, confirmation, Remove or Cancel. | S | disk inventory |

### Settings — Voice

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Scan local speech resources; local-processing note; missing engine vs no installed models warning (stop before selectors) | `src/gui/app_settings_mic.odin:32` | missing | `ui/app/palette.zig:542` has no local voice inventory or availability state. | M | Client speech engine/discovery |
| Pick local model by name and size; Tab/click to open, filter and choose; changing model clears language, close picker if model disappears | `src/gui/app_settings_mic.odin:125` | missing | `ui/app/palette.zig:66` model level is for agent models, not speech models. | M | Speech model catalog, preferences |
| Language selector only for supporting models; Auto or supported language names, highlight saved code; dismiss without change | `src/gui/app_settings_mic.odin:111` | missing | `ui/app/palette.zig:542` does not derive languages from a speech model. | S | Model capabilities |

### Settings — Advanced

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Tree-sitter | `src/gui/app_settings.odin:627` | missing | `ui/app/palette.zig:483` No syntax parser toggle or row reset. | S | display preferences |
| Automatic grammars | `src/gui/app_settings.odin:630` | missing | `ui/app/palette.zig:483` No grammar acquisition toggle or reset. | S | display preferences |
| Vertical sync | `src/gui/app_settings.odin:633` | missing | `ui/app/palette.zig:483` No display sync toggle or reset. | S | display preferences |
| Update checks | `src/gui/app_settings.odin:636` | missing | `ui/app/palette.zig:483` No toggle, reset, URL or missing-URL note. | S | display preferences |

### Settings — Advanced: diagnostics

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Recent errors | `src/gui/app_toasts.odin:224` | missing | `ui/app/palette.zig:483` No newest-first error list, empty state or copy action for each message. | S | error history |

### Settings — About

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Inspect executable, version and build details | `src/gui/app_settings_nav.odin:508` | missing | `ui/app/palette.zig:483` No About build row. | S | Settings page |
| Inspect state directory | `src/gui/app_settings_nav.odin:509` | missing | `ui/app/palette.zig:483` No state-directory row. | S | Settings page |
| Reveal state directory | `src/gui/app_settings_nav.odin:510` | missing | `ui/app/palette.zig:483` No reveal-in-file-manager action. | S | Settings page |
| Read component license credits | `src/gui/app_settings_nav.odin:513` | missing | `ui/app/palette.zig:483` No licenses section. | S | Settings page |
| Inspect grammar versions, licenses and sources by install status | `src/gui/app_settings_nav.odin:523` | missing | `ui/app/palette.zig:483` No installed/available license inventory or unknown-license fallback. | S | Settings page |
| No grammars in a license group | `src/gui/app_settings_nav.odin:526` | missing | `ui/app/palette.zig:483` No empty-group label. | S | Settings page |

## Shared UI and renderer

### Shared controls and input

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Clay frame, nested IDs and flex layout | `src/ui/clay.odin:95` | done | `ui/ymui/context.zig:753` One immediate context builds the tree; Clay measures before command dispatch. | M | Clay |
| Call-site IDs and loop keys (G1) | `docs/design/zig-port/15-gui.md:40` | done | `ui/ymui/context.zig:312` Mixes scope, source and key; detects duplicate IDs in one frame. | S | element declarations |
| Point/cell spacing and size tokens | `src/ymui/layout.odin:51` | done | `ui/ymui/metrics.zig:154` The same controls take cell or pixel metrics; includes borders, radii and line height. | S | renderer metrics |
| Button, label and icon activation | `src/ymui/components.odin:195` | done | `ui/ymui/element.zig:332` Shared hit state drives pointer/keyboard activation and disabled styling; icon buttons use the same path. | S | input match |
| Selectable list item | `src/ymui/components.odin:212` | done | `ui/ymui/component.zig:108` Item uses shared style, activation and selected state. | S | input match |
| Toggle | `src/ymui/components.odin:229` | done | `ui/ymui/component.zig:144` Click or keyboard changes the bound value. | S | focus |
| Segmented choice | `src/ymui/components.odin:245` | done | `ui/ymui/kit/segmented.zig:109` Segments support selection and arrow navigation. | S | focus |
| Spacing and dividers | `src/ymui/components.odin:217` | done | `ui/ymui/component.zig:38` Spacer and divider use the active metrics. | S | renderer metrics |
| Slider: click track or drag knob | `src/ui/clay_widgets.odin:33` | missing | `ui/ymui/root.zig:53` Toggle and segmented controls are exported; no bounded stepped slider. | S | capture and styling |
| State style refinements | `src/ymui/style.odin:52` | done | `ui/ymui/style.zig:57` Resolves visual state and style tokens before opening the element. | S | theme tokens |
| Hover color after layout moves the control | `src/ui/clay_late.odin:41` | missing | `ui/ymui/element.zig:276` Interaction resolves hover with the previous box; no late look pass for this frame’s box. | M | Clay end pass |
| Ordered event list and consumed events (G2) | `docs/design/zig-port/15-gui.md:50` | done | `ui/ymui/context.zig:479` Match separates focus, capture, clip and higher layers; handle marks the event and names the source. | M | input translation |
| Synthetic focus before press (G3) | `docs/design/zig-port/15-gui.md:66` | done | `ui/ymui/context.zig:517` Taking pointer focus leaves the press for a different control. | S | ordered events |
| Pointer capture (G4) | `docs/design/zig-port/15-gui.md:73` | done | `ui/ymui/component_test.zig:402` A text-selection drag continues outside the field. Not an element transfer. | S | context capture |
| Element drag between targets | `src/gui/app_sidebar.odin:671` | missing | `ui/ymui/context.zig:539` Capture gives events to one ID. There is no typed drag payload, receiving target, insertion preview or drop commit. SDL file drops are external input. | M | capture and hit tests |
| Tab groups, traps and focus return | `src/ymui/focus.odin:113` | done | `ui/ymui/focus.zig:121` Tab and reverse Tab order groups; the current modal traps focus and a disappearing stop restores it. | S | focus registry |
| Keyboard-only focus ring and activation | `src/ymui/focus.odin:81` | done | `ui/ymui/context.zig:556` Tab shows the ring; Enter or Space activates a non-field stop. | S | focus registry |
| Deferred popup stacking | `src/ymui/deferred.odin:17` | done | `ui/ymui/layer.zig:95` Floats draw above their opener by priority; modal backdrop and focus trap available. | S | Clay floats |
| Input occlusion | `src/ymui/occlude.odin:11` | done | `ui/ymui/context.zig:497` Higher-layer boxes reject lower-layer hit tests; new layers can suppress opener-frame presses. | S | layer registry |
| Reusable menu keyboard highlight | `src/ui/menu.odin:27` | partial | `ui/app/palette.zig:662` Screens handle navigation individually. No shared hover-to-key handoff, wrapping and reveal policy for all menus. | M | popup selection model |
| Filterable dropdown control | `src/ui/dropdown.odin:64` | partial | `ui/app/palette.zig:625` Has filtered palette rows, not a reusable opener/selection/tooltip/focus-return control. | M | menu and text input |
| Tooltip arbitration and delay | `src/ymui/tooltip.odin:23` | missing | `ui/ymui/layer.zig:30` There is a tooltip z-level, not a request/show API. No delayed winner, warm sweep, keyboard-lit row, pressed mute or edge-aware bubble. | M | timer and layers; yw_a742d49821744ca1 |
| Popup drop shadow | `src/ui/clay_fx.odin:123` | missing | `ui/ymui/layer.zig:151` Card data has fill, border and radius; no shadow is sent to the painter. | M | pixel effects |
| Window-edge popup placement | `src/ymui/tooltip.odin:86` | partial | `ui/ymui/layer.zig:74` Fixed attachment points exist; no general choose-side-and-clamp pass when a card would leave the window. | S | solved rectangles |
| Wheel scrolling and reveal | `src/ui/widgets.odin:208` | done | `ui/ymui/scroll.zig:99` Retains fractional wheel deltas and returns the visible row range; keyboard reveal tracks selection. | S | scroll state |
| Hover scrollbar | `src/ui/ui.odin:372` | missing | `ui/ymui/scroll.zig:155` Scroll list closes without painting a proportional thumb on hover. | S | scroll metrics |
| Unicode line and word breaks | `src/ui/segment.odin:13` | partial | `ui/ymui/text_wrap.zig:215` Grapheme-aware wrapping and word navigation exist; use selected ranges/rules rather than full Unicode break data. | M | text segmentation |
| IME preedit and commit | `src/ui/edit.odin:466` | done | `ui/ymui/text_input.zig:597` Keeps composition separate from the buffer, blocks edit keys during preedit, accepts commit. SDL caret rectangle at `ui/gui/window.zig:589`. | M | SDL text input |

### Shared state, frame loop and painter

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Element state lifetime/type (G8) | `src/ymui/retained.odin:37` | done | `ui/ymui/state.zig:76` A bounded slot store checks type on lookup and sweeps unused state; no widgets are retained. | S | element ID |
| Reusable row Layout_Cache | `src/ymui/retained.odin:149` | missing | `ui/app/timeline_view.zig:15` Timeline has its own revision, width and measurement cache. There is no shared generation-keyed layout cache for other views. | M | generation and width keys |
| Retained view replay | `src/ymui/view.odin:108` | missing | `ui/ymui/renderer.zig:90` Rebuilds the screen before painting. Tile reuse is not replay of commands, boxes, tab stops and wakes for an unchanged view. | L | dirty-generation and input invalidation |
| View replay compare mode | `src/ymui/view.odin:327` | missing | `ui/gui/cache_oracle.zig:1` Full/cached pixel checks compare painter paths, not declared vs replayed views or focus order. | M | retained view replay |
| On-demand frames and deadlines | `src/ui/ui.odin:392` | done | `ui/gui/main.zig:637` Builds for input, a host change, intent or deadline. With no deadline, SDL can wait indefinitely. | M | SDL/host wake |
| Refresh with source and trace switch (G5) | `docs/design/zig-port/15-gui.md:79` | partial | `ui/ymui/context.zig:658` Records the source and can log refresh/wake; normal GUI options do not expose the log switch. | S | GUI options |
| Timed animation and reduced motion (G6) | `docs/design/zig-port/15-gui.md:88` | done | `ui/ymui/animation.zig:74` ID-keyed easing/fades request frames only while active; reduced motion takes the endpoint. | S | typed element state |
| One-shot timer (G7) | `docs/design/zig-port/15-gui.md:100` | done | `ui/ymui/animation.zig:127` Wake at the deadline; the due check fires once. | S | typed element state |
| Decorative animation pacing | `src/ymui/pacing.odin:20` | partial | `ui/ymui/renderer.zig:41` Refresh has a 16 ms interval; no separate shared 33 ms decorative step vs interactive animation. | S | frame schedule |
| Unfocused stream throttle | `src/ymui/pacing.odin:11` | missing | `ui/gui/main.zig:653` Host input can request the next frame immediately; no throttle floor keyed to window focus. | M | window focus and stream scheduling |
| Suppress frames while minimized/hidden | `src/gui/main.odin:583` | missing | `ui/gui/input.zig:160` Native window events do not set a hidden/owed-frame gate; the scripted hide flag is not that gate. | S | window visibility |
| Hover-edge-only redraw | `src/ui/ui.odin:401` | missing | `ui/gui/input.zig:184` Mouse motion becomes an input event even when the hover target did not change. | S | hover regions and capture |
| Worker thread wakes the UI | `src/gui/wake_sdl.odin:8` | done | `ui/gui/window.zig:715` A socket watcher signals SDL on supported hosts. Wait multiplexes socket, input and deadline. | S | wire socket handle |
| Action icons | `src/ui/icons.odin:272` | partial | `ui/gui/icon.zig:4` Live controls map a subset of action glyphs; names accepted by headless scripts are not proof of live controls. | S | bundled icon assets |
| File-type badges | `src/ui/file_icons.odin:28` | done | `ui/gui/file_layers.zig:6` Extension/type selects a layered color glyph, painted from the atlas. | S | file icon map and atlas |
| Native CJK, symbol and emoji fallback on macOS | `src/paint/fontlist_darwin.odin:96` | done | `ui/gui/system_font_test.zig:4` Native window initializes system faces (`ui/gui/window.zig:138`); the atlas test covers 日, ⌘, 😀 and one joined emoji. | M | CoreText |
| Font fallback off macOS | `docs/design/zig-port/15-gui.md:152` | partial | `ui/gui/system_font.zig:2` The native backend is macOS-only. Others keep bundled faces and the missing-glyph path. | L | safe native font backend |
| Reusable shapes and gradients | `src/ui/clay_fx.odin:71` | partial | `ui/ymui/command.zig:316` Rects, rounded joins and borders draw; custom command has no geometry and its GUI handler is empty. | M | typed shape commands |
| Subtree opacity | `src/ui/clay_fx.odin:45` | missing | `ui/gui/paint.zig:538` Overlay commands do not apply group alpha. | M | compositing |
| Tile reuse | `src/gui/app_blit_check.odin:23` | done | `ui/gui/damage.zig:20` Compares ordered tile streams and reuses clean output; reset and expose are separate paths. | L | persistent render target |
| Scroll blit of unchanged region | `src/paint/scroll.odin:271` | missing | `ui/gui/damage.zig:59` Damage grid compares at the same screen coordinates; it does not shift a region by the scroll delta. | L | clip and scroll hints |

### Gallery, headless checks and diagnostics

| Feature | Reference | Status | Evidence and remaining work | Size | Dependency |
|---|---|---|---|---|---|
| Tag, click, type and settle (G9) | `docs/design/zig-port/15-gui.md:113` | done | `ui/ymui/testing.zig:313` Resolves tags in the last layout, injects ordered events and bounds settle frames. | S | testing renderer |
| Shared gallery in cells and pixels | `docs/design/ui-gpui.md:44` | done | `ui/ymui/gallery.zig:68` Builds controls, editor, items and layers; `ui/ymui/conformance.zig:76` checks the scripted gallery trace. | M | both metric sets |
| Semantic roles (G11 groundwork) | `docs/design/zig-port/15-gui.md:129` | partial | `ui/ymui/command.zig:265` Interactive controls carry roles; names derive from child text. No accessible action bridge or full platform node tree (later). | L | native accessibility backend |
| Element tree capture and structural diff (G10) | `docs/design/zig-port/15-gui.md:121` | missing | `ui/ymui/testing.zig:410` Dump records render commands; GUI diff compares pixels. Neither serializes the element tree with source, box and state. | M | frame instrumentation |
| Scripted user and fake agent | `src/gui/app_headless.odin:617` | partial | `ui/gui/headless_run.zig:1467` Asserts outgoing commands and drives a real app frame. Unsupported script words fail explicitly (`ui/gui/headless.zig:361`); not a reference-host compatibility target. | L | typed script runner |
| Headless screenshot | `src/gui/app_headless.odin:1259` | done | `ui/gui/headless_run.zig:1186` Reads actual offscreen pixels. PNG diff can highlight differences with a tolerance. | S | SDL software target |
| Interactive serve/control of headless GUI | `src/gui/app_serve.odin:143` | missing | `ui/gui/main.zig:159` Accepts a headless script path, not a long-lived script-control listener. | M | headless command transport |
| Frame reasons and F1 overlay | `src/gui/app_input.odin:296` | partial | `ui/gui/frame_stats.zig:11` Can log input, deadline, host and intent reasons and timing zones. No F1 on-screen counters. | S | debug overlay |
| Scroll benchmark | `src/gui/app_bench.odin:16` | partial | `ui/gui/frame_stats.zig:39` Frame timing, allocations and paint counters exist; not the built-in fixed scroll workload on the open session. | S | scripted driver |
| Cached paint correctness check | `src/gui/app_blit_check.odin:23` | partial | `ui/gui/cache_oracle.zig:175` Tests compare real paint paths on selected scenes; no switch to verify every displayed frame. | S | full/cached render targets |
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
| Shared UI and renderer | 1405–1479 | 32 || **Total** | | **891** |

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
starts and stops the visual feedback, not just the animation. At `10cd629` the host does
not implement `vcs/diff` (`docs/wire.md:174`); a clickable Refresh is not a refresh.
The microphone needs a recording state, a document needs a successful read or a visible
error, and a citation needs a resolved target. Use the Zig host contract only.

Close a row with its feature commit and a passing testing-renderer case or headless script.
Keep unresolved dependencies in the evidence column. Check the affected visual regions;
do not change a visual baseline to cover a regression.
