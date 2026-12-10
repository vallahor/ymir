# Making `ymir-tui` Usable as a Daily Driver

Status: design, 2026-12-10. Baseline commit: `66614de6d` (TUI Slice 1, session flow and `/resume`, merged).

This document plans the work needed to make `ymir-tui` a daily driver now, ahead of the remaining CLI and binary-rename slices in `docs/design/tui-cli.md`. Every feature talks to `ymir-server` only through the JSON-RPC wire (`server/src/wire/methods.zig`, `docs/api/schema-v1.json`).

**Reference-app scope:** One reference app is installed on this machine and was read directly for transcript blocks, tool rows, diffs, editor framing, footer, dialogs, notices, and render scheduling. A second open-source terminal agent (Go/TS) was searched for via `which -a`, Homebrew, npm, bun, pnpm, and local bin directories and is not installed on this machine; this document uses the installed reference app only.

---

## 1. Gap Table (Observed at `66614de6d`)

| # | User observation (2026-12-10) | `ymir-tui` now (`file:line`) | Reference app | Fix |
|---|---|---|---|---|
| 1 | Plain `"You: ..."` / `"Assistant: ..."` lines; no block per message, no role color, no borders, no vertical spacing. | `ui/tui/screen.zig:263-274` writes bold `"You: "` / `"Assistant: "` inline with `.normal` body and a single `newline()`. `screen.zig:203-224` ignores `markdown.zig` headings, lists, links, quotes, rules, and tables. | Distinct user message block with raised tinted background (`userMessageBg`), 1-row padding/spacer, and OSC 133 zones; assistant block renders full Markdown (headings, bullets, links, quotes, rules, tables) with clean vertical rhythm. | Render user messages as padded Targino `#191319` cards with left accent bar (`#995464`) and 1-row spacing; render assistant messages with full `ui/client/markdown.zig` block/inline support and role typography. |
| 2 | Inline code shows as solid pink-background blocks on every identifier, hurting readability. | `ui/tui/screen.zig:36,189` maps `.code` to SGR `\x1b[7m` (reverse video), inverting the terminal's foreground/background on every backtick span. | Markdown theme styles inline code with foreground color only (`mdCode`), no inverse background. | Replace `\x1b[7m` with a foreground-only Targino code tint (warm muted/amber ink, optional subtle dark fill only inside fenced code blocks, never reverse video). |
| 3 | One-line tool rows (`✓ codemode local cmd = [=[`, `✓ bash ...`, `× bash ...`); no output, no expand, no duration, shows raw first script line instead of what it did; no syntax highlight or diffs. | `ui/tui/screen.zig:275-289` prints only `✓`/`✗`/`…` + `row.title` + first line of `row.subject`. Ignores `RowView.block`, `body`, `patch`, `body_code`, `block_code`, `patch_code`, `detail.tool.parent`/`depth`/`duration_ms`, and `lua_display`, even though `ui/client/timeline.zig:135-171,282-318,775-875` already parses all of them from `x-ymir/highlight` (`server/src/wire/protocol.zig:245-319`) and `x-ymir/nested`. | Framed tool boxes (`toolPendingBg`/`toolSuccessBg`/`toolErrorBg`) with summary header, elapsed `durationMs`, preview truncated to N lines + `... (N more lines, Ctrl+O to expand)`, colored unified/word diffs with line numbers, and syntax-highlighted code. | Render codemode cards with summary (call count, outcome, duration), syntax-highlighted Lua script (collapsed to 4 lines, expandable), indented nested child calls (`depth > 0`) with icons/outcomes, highlighted read output, colored unified diffs (`patch` + `patch_code` spans on top), command output tail + exit badge, and failed output body in `danger_text` (`docs/lessons/decisions/a-failed-tool-s-output-body-is-danger-text-not-danger.md`). |
| 4 | `bash`, `read`, `git_state` ran next to `codemode`; user expects codemode on. | **Two causes:** (a) In the observed session (`antigravity/gemini-4-neon`), the backend already enforces codemode-only (`server/src/backend/products.zig:201,224`, `session.zig:1383,1465`); `bash`, `read`, `git_state` are **nested calls** (`parent = <codemode id>`, `depth = 1`) linked by `ui/client/timeline.zig:849-855`, but `ui/tui/screen.zig:244-289` ignores `parent`/`depth` and prints them flat as top-level peers. (b) On native providers, `server/src/settings/table.zig:364-371` defaults `tools_mode` to `"codemode"` (decision `codemode-is-always-the-default-tools-mode-for-every-provider.md`), and `server/src/runner/process.zig:1499,3984,4254,4345` pushes `tools_mode_of(...)` on `Models.select`; however, `server/src/agent/tools.zig:30` puts `.all` first and `server/src/agent/agent.zig:193,541` still defaults `Config.tools_mode` and `sent_tools_mode` to `.all`, while `ui/tui/app.zig:704-710` never reads `tools_mode` (only `"thinking"`, `"mode"`). *(Workspace DB `setting`/`run_summary` had 0 rows; `~/.ymir/settings.json` is lock-protected from direct shell reads, so runtime truth comes from `settings/read`.)* | Single clear tool surface per mode, never duplicating nested internals as peer rows. | (1) Default `agent.Config.tools_mode` and `sent_tools_mode` (`server/src/agent/agent.zig:193,541`) to `.codemode` so no native path can fall back to `.all`. (2) Include `"tools_mode"` in `App.read_settings` (`ui/tui/app.zig:707`) and show a warning badge in the footer only if overridden to `all`. (3) Nest `depth > 0` rows under their parent `codemode` block in `screen.zig`. |
| 5 | `"Notice: Interrupted"` in bare grey with nothing else. | `ui/tui/screen.zig:290-295` renders `.notice`, `.compaction`, `.request` as dim `"Notice: "` text and ignores `row.detail.notice.level` (`info`/`warning`/`error`). | Colored notice boxes with rule/border and severity color (`warning` yellow, `error` red, `info` accent). | Render notices as bordered/ruled cards colored by `wire.NoticeLevel`: `.warning` in Targino `#af7c55`, `.error` in `#d98592`, `.info` in `#995464`/`#7e706c`, with explicit interruption/recovery hint. |
| 6 | Footer shows `nvim \| gemini-4-neon · high \| full \| $? \| idle`, then `F3: usage` and `wk 26%`; missing cwd, git branch, tokens/context %, cost (`$?`), provider. | `ui/tui/main.zig:165` passes `basename(cwd)` instead of full `cwd`. `ui/tui/screen.zig:517-549` omits tokens, context window, provider (stripped by `status.zig:306` `model_chip_name()`), and git branch (`vcs/status` has `.served = .none` in `server/src/wire/methods.zig:119`). `screen.zig:525-528` prints `"$?"` whenever `stats.cost == null` (unpriced/subscription or 0-turn). | Two-line dim footer: line 1 = `~/path (branch)`; line 2 = `↑in ↓out Rcache $cost 0.0%/1.0M (auto)` left-aligned and `(provider) model • effort` right-aligned; line 3 = compact usage/extension statuses. | Pass full `cwd` (contract `$HOME` to `~`), wire `vcs/status` on the runner for git branch, render 2-line Targino `#191319` footer with `↑in ↓out Rcache`, `pct%/window` (warning >70%, danger >90%), `$0.00`/`(sub)` instead of `$?`, `(provider) model · effort`, inline usage meters (`wk 26%`), and live subagent count. |
| 7 | Bare `>` prompt line with no box. | `ui/tui/screen.zig:301-324` draws `"> "` directly on the terminal with no border, padding, or status frame. | Framed editor with top/bottom horizontal rules (`─`), busy spinner embedded in top border, overflow indicator (`↑ N more`), and focus-colored rule. | Frame the composer with top/bottom Targino borders (`#382536`, focused `#715569`), embedded working status in the top rule while busy, overflow counter, and key hint line beneath. |
| 8 | No way to open settings, change model, log in, or see keys; no autocomplete, no helper. | `ui/tui/app.zig:102-115` hardcodes 5 exact-match commands (`/settings`, `/new`, `/resume`, `/quit`, `/compact`) with no `/` popup, no key hint line, no `/model`, no `/login`, no `/help`. `app.zig:704-811` limits `/settings` to 3 unsearchable fields (`model`, `effort`, `mode`). | `/` fuzzy autocomplete with descriptions, `@` file picker, searchable `/model` + `Ctrl+L`/`Ctrl+P`, grouped `/settings`, `/login` OAuth + API key dialog, `/hotkeys`, and visible key hints. | Add fuzzy `/` popup hydrated from `commands/list` + built-ins, persistent key-hint line + `?`/`/help` overlay, `/model` (`Ctrl+L`), searchable `/settings` (`settings/schema` + `settings/read`/`write`), and `/login` (`x-ymir/providers/list`, `key`, `signin`). |
| 9 | Streaming feels choppy compared to the reference app. | **Measured on `66614de6d` (Debug, 60 token deltas):** `10 rows @ 80x24`: avg **186 us** (p95 245 us), **1,724 B/frame**, **60/60 `\x1b[2J` clears**; `50 rows @ 80x24`: avg **588 us** (p95 680 us), **1,862 B/frame**, **60/60 clears**; `200 rows @ 120x40`: avg **2,166 us** (p95 2,450 us, max 2,774 us), **3,564 B/frame**, **60/60 clears**. `screen.zig:234-258,643` re-wraps the entire history and wipes the screen on every delta; `main.zig:248-277` draws every wakeup with no coalescing, bypassing `ui/tui/cells.zig` + `ui/tui/diff.zig`. | 16 ms coalesced render timer for streaming deltas (`scheduleRender`), immediate preemptive render on user input (`requestImmediateRender`), component-level cached lines, and differential line updates inside synchronized output (`?2026h`/`?2026l`) with zero full-screen clears. | Switch `screen.zig` onto existing `cells.Buffer` + `diff.diff` (keeping primary scrollback spooling for settled lines), cache wrapped lines per `(row, revision, width)` via `Timeline.changes_since`, and coalesce streaming draws at 16 ms with immediate redraw on input. |

---

## 2. Baseline (Daily Terminal Agent Checklist)

Every baseline capability shipped by the reference app, with `ymir-tui`'s current state at `66614de6d` and the target slice:

| Capability | `ymir-tui` state (`file:line`) | Wire / server readiness | Target slice |
|---|---|---|---|
| Codemode as default tool mode | **Partial** — `settings/table.zig:367` defaults `"codemode"`, but `agent.zig:193,541` defaults `.all`, `app.zig:707` never reads `tools_mode`, and `screen.zig:244-289` flattens nested calls | Ready (`settings/read`, `item.parent`) | **U1** (default + read) & **U2** (nesting) |
| Slash command list with fuzzy autocomplete & descriptions | **Missing** — 5 exact-match commands only (`ui/tui/app.zig:102-115`), no popup | Ready (`commands/list`) | **U1** |
| Key help (`?` / `/help`) and visible hint line | **Missing** — no hint line, no help view (`ui/tui/screen.zig:517-658`) | Local TUI | **U1** |
| Transcript message blocks with role styling & readable inline code | **Partial** — monochrome `You:`/`Assistant:`, `\x1b[7m` reverse-video inline code (`ui/tui/screen.zig:25-39,180-274`) | Ready (`Timeline`, `markdown.zig`) | **U2** |
| Syntax highlighting (codemode script, read output, diffs, fenced code, nested calls) | **Missing** — `Timeline` parses `x-ymir/highlight` into `body_code`/`block_code`/`patch_code` (`ui/client/timeline.zig:773,868,1402`), `screen.zig` ignores all spans | Ready (`protocol.zig:245-319`, 40 `HighlightRole`s) | **U2** |
| Tool output expand/collapse & duration | **Missing** — 1-line summary only (`ui/tui/screen.zig:275-289`); ignores `duration_ms`, `body`, `block`, `parent` | Ready (`ToolCallData.duration_ms`, `x-ymir/nested`) | **U2** |
| Diffs of edits & writes (colored unified diff + line numbers + highlight) | **Missing** — `Timeline.RowView.patch` and `patch_code` unused in `screen.zig` | Ready (`result.patch`, `details.patch`, `x-ymir/highlight`) | **U2** |
| Theme (Targino default, `terminal` fallback, color depth) | **Missing** — 4 monochrome SGR styles (`ui/tui/screen.zig:25-39`); `ui/tui/diff.zig:48` already has `depth_from_environment` | Ready (`settings/read` `"theme"`) | **U2** |
| Notices with severity framing | **Partial** — bare dim `"Notice: "` (`ui/tui/screen.zig:290-295`), ignores `NoticeLevel` | Ready (`wire.NoticeLevel`) | **U2** |
| Footer (cwd, branch, tokens/ctx %, cost, provider/model/effort, usage, subagent count) | **Partial** — `screen.zig:517-549` lacks full `cwd`, branch, provider, tokens, window; prints `$?` | Ready except `vcs/status` (`.served = .none` at `methods.zig:119`) | **U2** |
| Status of subagents (live strip, `/subagents` list, transcript view, actions, notices, roles) | **Partial** — `app.zig:336,441` tracks only 1 `workflow` line (`workflow_text()`); ignores all other subagents, diffs, roles, and controls | Ready (`subagents/list`, `pause`/`resume`/`cancel`/`discard`/`set_model`, `SubagentInfo`) | **U3** |
| Streaming fluidity (differential redraw, row cache, frame pacing) | **Missing** — full-history re-wrap + `\x1b[2J` clear on every delta (`ui/tui/screen.zig:234-258,643`) | Local TUI (`cells.zig`, `diff.zig` already exist) | **U4** |
| Model and provider picker (`/model`, `Ctrl+L`, `Ctrl+P`, `Shift+Tab`) | **Partial** — buried in unsearchable `/settings` tab (`ui/tui/app.zig:712-811`) | Ready (`model/list`, `settings/write`) | **U5** |
| Settings dialog (`/settings` with search, all keys, scopes) | **Partial** — 3 keys only, session scope only (`ui/tui/app.zig:110-115,797`) | Ready (`settings/schema`, `settings/read`, `settings/write`) | **U5** |
| Login / auth flow (`/login`, `/logout`, API key + OAuth) | **Missing** — no TUI auth UI | Ready (`x-ymir/providers/list`, `key`, `signin`) | **U5** |
| Permission / approval & dialog prompts (`request/approval`, `request/dialog`) | **Missing** — `ui/tui/app.zig:370` silently drops `.request` and `.host_closing` | Ready (`request/approval`, `request/dialog`, `request/respond`) | **U6** |
| Interrupt and queue / steer (`Esc`, `Enter` steer, `Alt+Enter` queue, `Alt+Up` dequeue) | **Partial** — `Esc` interrupts (`app.zig:564`), but `app.zig:471` hardcodes `.mode = .queue` with no queue strip or dequeue | Ready (`turn/start` `.steer`/`.queue`, `queue/list`, `queue/clear`) | **U6** |
| History (`Up`/`Down`) and multi-line framed editor (`Ctrl+W/U/K/A/E`, `Ctrl+G`, `Ctrl+C`/`D`) | **Partial** — basic insert/backspace/arrows/history (`ui/tui/app.zig:117-200,495-522`), bare `>`, no kill/yank/undo/`Ctrl+G`, `main.zig:253` hard-exits on `Ctrl+C` | Local TUI | **U2** (frame) & **U7** (ergonomics) |
| `@file` and `@folder` completion | **Missing** — no `@` trigger in `ui/tui/app.zig` | Ready (`x-ymir/files/find`, `x-ymir/symbols/find`) | **U7** |
| Paste of long text and images | **Partial** — bracketed text paste inserts raw bytes (`app.zig:530`), no long-paste collapse, no image paste | Ready (`turn/start` `images`, `ClientCapabilities.images`) | **U7** |
| Copy of a message or code block | **Missing** — `renderer.copy_clipboard` (OSC 52) exists (`ui/tui/renderer.zig:90`), unwired in `App` | Local TUI | **U7** |
| Session list, new, rename, trash | **Done** — Slice 1 merged at `66614de6d` (`/resume`, `-r`, `-c`, `--session`, `Ctrl+R`, `Ctrl+D`, `/new`) | Ready | Done (`66614de6d`) |
| Transcript scroll and search (`PgUp`/`PgDn`, `Ctrl+F`, `n`/`N`) | **Partial** — `PgUp`/`PgDn` shifts `page_offset` (`app.zig:590`), no search, no jump-to-bottom indicator | Local TUI | **U8** |
| `!shell` / `!!shell` inline execution | **Missing** — sent as plain prompt (`ui/tui/app.zig:468`) | Ready (`command/exec`, `command/interrupt`) | **U8** |
| Session `/fork`, `/clone`, `/compact [instructions]` | **Partial** — bare `/compact` works (`app.zig:481`); no instructions arg, no `/fork` (`before_item`) | Needs `before_item` in `server/src/host/work.zig` & `instructions` on `context/compact` | **U8** |

---

## 3. Implementation Slices (User-Value Order, One Lane Each)

Every slice writes **red-first** cell-grid tests in `ui/tui/app_screen_test.zig` (driving the real `ymir-tui` binary over a PTY into `ghostty-vt`'s `vt.Terminal` against a fake JSON-RPC peer, **no sleeps** — event-driven waits via `wait_for_text_event` / `poll`), plus unit tests where noted.

### Slice U1 — Codemode Default, `/` Fuzzy Autocomplete, Key Hint Line, and `/help`

Biggest immediate unlock: guarantees codemode is on, gives discoverable `/` commands with descriptions, and shows the key map.

- **Codemode default & visibility:**
  - Change `sent_tools_mode` and `Config.tools_mode` defaults from `.all` to `.codemode` in `server/src/agent/agent.zig:193,541` (matching `server/src/settings/table.zig:367` and decision `codemode-is-always-the-default-tools-mode-for-every-provider.md`). Update `agent.zig` tests that implicitly relied on `.all` to set `.all` explicitly.
  - Extend `App.read_settings` (`ui/tui/app.zig:707`) to request `"tools_mode"` and `"theme"` alongside `"thinking"` and `"mode"`. If effective `tools_mode` is `"all"`, show a dim/warning `tools:all` chip in the footer so overrides are unmistakable.
- **Slash command popup (`ui/tui/popup.zig`, `ui/tui/app.zig`, `ui/tui/screen.zig`):**
  - On `App.open`, call `commands/list` (`server/src/wire/methods.zig:81`) to hydrate server commands and `/skill:<name>` entries, merged with built-in TUI commands (`/help`, `/settings`, `/model`, `/login`, `/logout`, `/subagents`, `/resume`, `/new`, `/compact`, `/fork`, `/copy`, `/quit`), each with a short description.
  - Typing `/` at index 0 opens an inline fuzzy-filtered popup right above the composer showing `/name  description` (up to 8 visible rows, scroll indicator). `Up`/`Down` move selection, `Tab` completes into the editor, `Enter` executes the selected command, `Esc` dismisses.
- **Key hint line & `/help` (`?` on empty editor):**
  - Render a persistent dim hint line directly below the prompt: `/ commands · ? help · Ctrl+O tools · Ctrl+L model · Ctrl+S subagents · F3 usage`.
  - Typing `?` on an empty prompt or running `/help` opens a scrollable keymap overlay listing all bindings grouped by Editor, Navigation, Overlays, and Session (`Esc` or `q` closes).
- **Wire methods:** `settings/read`, `commands/list`.
- **Files:** `server/src/agent/agent.zig`, `ui/tui/popup.zig`, `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.
- **Tests (red first):**
  - `server`: `agent.Config{}` defaults `tools_mode == .codemode`; native session without overrides offers `codemode` alone.
  - `app_screen_test.zig` (`80x24` & `120x40`): typing `/` opens fuzzy popup with descriptions from `commands/list` + built-ins, typing `he` filters to `/help`, `Enter` opens keymap overlay, `Esc` closes; hint line visible on idle; `tools_mode: "all"` renders `tools:all` badge.
- **Done check:** `zig build check && zig build test_server -Dfilter="tools mode" && zig build ui_test -Dfilter="tui u1"`

### Slice U2 — Transcript Blocks, Syntax-Highlighted Tool Rows & Diffs, Notices, Targino Theme, and Full Footer

Transforms visual readability and exposes the syntax highlights, nested calls, diffs, and session stats the server already sends.

- **Framed editor box (visual chrome in `ui/tui/screen.zig`):**
  - Replace bare `> ` (`ui/tui/screen.zig:301-324`) with top and bottom horizontal rules (`─`) in Targino border `#382536` (focused `#715569`), embedding a busy spinner/status in the top rule while `app.busy`, and an `↑ N more` overflow indicator when the draft exceeds `PROMPT_ROWS_MAX`. (Full readline/kill-yank/undo/`Ctrl+G` ergonomics follow in U7.)
- **Targino theme & 40-role syntax palette (`ui/tui/theme.zig`, new):**
  - Self-contained TUI theme module (no `ui/ymui` dependency after the GUI split at `889184ac1`).
  - **Targino default** (paints cards, popups, and footer; leaves primary-scrollback assistant prose on terminal default or canvas `#121112` per `terminal` vs `targino` — see Open Question 3): raised card/popup/footer `#191319`, border `#382536`, focused border `#715569`, text `#a98d92`, strong `#c2adb0`, muted `#7e706c`, faint `#5d595d`, accent `#995464`, tool `#c58d5d`, success `#82af5f`, warning `#af7c55`, danger `#d98592`, `danger_text` (40% mix of `danger` over `muted` per decision 2026-12-02), diff add bg `#14221d` / gutter `#1a563f`, diff remove bg `#2e151b` / gutter `#9d2640`, line numbers `#493441`.
  - Map all **40 `wire.HighlightRole`** values (`server/src/wire/protocol.zig:245-286`) across all 5 `HighlightField`s (`args.code`, `output`, `result.patch`, `x-ymir/nested`, `text`) to Targino's tree-sitter hex palette (from pre-split `889184ac1~1:ui/ymui/themes.zig:635-675`), with `terminal` ANSI-16 fallback and `diff.resolve_color` downsampling (`truecolor` / `palette_256` / `palette_16` / `none` for `NO_COLOR`).
- **Transcript message blocks & readable inline code:**
  - **User message:** raised `#191319` card with left accent bar `▎` (`#995464`), 1-row top/bottom breathing room.
  - **Assistant message:** full `ui/client/markdown.zig` rendering: headings (`strong`/accent), bullets & task lists (`- [x]`), blockquotes (`│` in muted), horizontal rules, tables, links (OSC 8 + underlined accent), **inline code** in foreground-only tint (no `\x1b[7m`), and **fenced code blocks** on `#191319` surface with `RowView.body_code` (`field: "text"`) syntax highlight spans.
- **Tool rows, codemode cards, diffs, and expand/collapse (`Ctrl+O`):**
  - Group nested calls (`row.detail.tool.parent != .none`, `depth > 0`) under their enclosing `codemode` call rather than drawing them as flat siblings.
  - **Codemode card:** header shows status icon (`✓` green / `✗` red / `…` amber), `codemode`, call summary (`3 calls · read, edit, bash` or `lua_display`), and elapsed duration (`142ms` / `2.4s` from `duration_ms` or live `now_ms - started_ms`). Body renders the Lua script (`RowView.block`) with `block_code` (`args.code`) highlight spans (collapsed to 4 lines + `… (+N lines, Ctrl+O to expand)`), followed by each nested child call (`├─ ✓ read nvim-pack-lock.json 12ms`, `└─ ✗ bash git rev-parse ...`).
  - **Read output:** collapsed to first 6 lines (expandable via `Ctrl+O`) with `body_code` (`output`) highlight spans.
  - **Edit / write diffs:** render `RowView.patch` (and nested `details.patch`) as colored unified diffs with old/new line numbers, `+`/`-` gutters, diff background tint (`#14221d`/`#2e151b`), and `patch_code` (`result.patch` / `x-ymir/nested`) syntax highlight spans composited on top.
  - **Command output (`bash` / `!cmd`):** command header, exit badge (`exit 0` green, `exit N` danger), last 6 lines of output (expandable). Failed tool output bodies use `danger_text`; `✗` and `exit N` keep `danger`.
- **Notices:** render `.notice` and `.compaction` rows as ruled cards colored by `wire.NoticeLevel` (`.warning` amber `#af7c55`, `.error` danger `#d98592`, `.info` muted/accent), e.g. `── Interrupted ──` with actionable hint (`Send a message or /resume`).
- **Footer + `vcs/status`:**
  - Pass full `cwd` into `App.init` (`ui/tui/main.zig:165`), formatted with `~` contraction.
  - Wire `vcs/status` in `server/src/runner/runner.zig` and set `.served = .runner` in `server/src/wire/methods.zig:119` (reusing the runner's existing git helper to return `VcsStatusResult { kind, branch }`; called on `App.open` and after `turn.completed`).
  - Two-line `#191319` footer: Line 1 = `~/path/to/cwd (branch)` + mode/sandbox/override chips; Line 2 = `↑in ↓out Rcache  $cost  pct%/window  wk 26%` on left and `(provider) model · effort` on right. Show `$0.00` (or `(sub)` when subscription-priced / `cost_accounting.unknown > 0`), never `$?`. Color context % warning >70%, danger >90%.
- **Wire methods:** `session/read`, `session/stats`, `vcs/status` (newly served by runner), `x-ymir/usage`, `item.*` (`x-ymir/highlight`, `x-ymir/nested`).
- **Files:** `server/src/wire/methods.zig`, `server/src/runner/runner.zig`, `ui/client/wire.zig`, `ui/tui/theme.zig` (new), `ui/tui/main.zig`, `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.
- **Tests (red first):**
  - `test_server`: `vcs/status` returns git branch for a repo session.
  - `app_screen_test.zig` (`80x24` & `120x40`, checking both grid text and `vt.Terminal` cell RGB/SGR):
    1. User card `#191319` bg + accent bar; assistant inline code has no reverse-video (`!inverse`) and distinct fg RGB; fenced code block applies `body_code` `HighlightRole` RGB colors.
    2. Codemode script renders highlighted Lua collapsed to 4 lines, nests `depth = 1` `read`/`edit`/`bash` children underneath (not as flat siblings), shows call count + duration, and `Ctrl+O` expands/collapses.
    3. Read tool output applies `output` highlight spans; edit/write tool renders colored unified diff with line numbers, add/remove backgrounds, and `patch_code` fg spans on top; command shows exit badge + tail; failed tool body uses `danger_text` RGB while `✗` uses `danger`.
    4. Warning/error/info notices render ruled colored boxes.
    5. Framed editor renders top/bottom borders (with busy indicator when running); footer renders `~/... (branch)`, `(provider) model · effort`, tokens + `pct%/window`, `$0.13` / `(sub)` (no `$?`), and `wk 26%` meter; `NO_COLOR=1` strips RGB while keeping bold/dim structure.
- **Done check:** `zig build check && zig build test_server -Dfilter="vcs/status" && zig build ui_test -Dfilter="tui u2"`

### Slice U3 — Subagents Strip, `/subagents` Manager, Read-Only Transcript, and Notices

Placed right after U2 so multi-agent runs are visible and controllable without leaving the terminal.

- **Reference-app note:** The installed reference app has no native subagent or run-tree UI (only generic extension status lines in its footer and single-session tree branching). Ymir's host already tracks the full run tree and serves every field via `SubagentInfo` (`server/src/wire/protocol.zig:597-662`).
- **Live subagent tracking (`ui/tui/app.zig`):**
  - Call `subagents/list` on `App.open` (in addition to `snapshot.subagents`) and keep an ordered table of `SubagentInfo` updated live from `subagent.updated` events (replacing the single-workflow-only buffer at `app.zig:336,441`).
  - Keep a footer count chip when any child runs exist (e.g. `2 running · 1 done` or `1 needs you` in warning color when `needs_you == true`).
- **(1) Compact live strip (visible in chat without leaving the composer):**
  - Above the composer (below the chat viewport), render up to 4 live subagent rows when any child is running/paused/needs_you (with `+N more · Ctrl+S` overflow):
    `● <name> [<role>] · <state> · <age> · <model>/<effort> · <running_tool or activity> · +<diff_add>/-<diff_del>`
  - **Role visibility:** explicitly badge `reviewer`, `design`, `consultant`, `orchestrator`, `workflow`, and `specialist` from `SubagentInfo.role` (never collapsing `reviewer` to worker, per decision `a-run-s-role-is-stored-and-checked-reviewers-are-never-worke.md`).
- **(2) `/subagents` / `Ctrl+S` overlay + read-only transcript view:**
  - Lists all runs of the current session, **live first**, indented by `depth`/`parent_id`, with name, role badge, state, age, model/effort, token/cost usage, and `+add/-del` diff stat.
  - `Enter`: opens a read-only transcript viewer for that subagent's `session` id (`session/subscribe` `{ snapshot: "full" }` + `session/read`, rendered with the exact same Slice U2 block/highlight renderer, header banner `Viewing <name> [<role>] (read-only) · Esc back`); `Esc` calls `session/unsubscribe` on the child and returns to the parent session with draft intact.
  - Wire actions directly from the list (or viewer): `c` = `subagents/cancel`, `p` = `subagents/pause`, `r` = `subagents/resume`, `d` = `subagents/discard` (on finished runs), `m` = send a message/steer to a live subagent via `turn/start` on its `session` id (note: `mail/send` is `.served = .none` in `methods.zig:102`; see Open Question 2).
- **(3) Transcript completion notice:**
  - When `subagent.updated` transitions a tracked child from live to terminal (`done`, `failed`, `cancelled`), append a local ruled notice row to the parent timeline summarizing `<name> [<role>] <state> (<age>, +add/-del): <first line of result or error>`.
- **Wire methods:** `subagents/list`, `subagents/pause`, `subagents/resume`, `subagents/cancel`, `subagents/discard`, `subagents/set_model`, `session/subscribe`, `session/unsubscribe`, `session/read`, `turn/start`, event `subagent.updated`.
- **Files:** `ui/tui/app.zig`, `ui/tui/popup.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.
- **Tests (red first):**
  - `app_screen_test.zig` (`80x24` & `120x40`): live strip shows running `worker` and `reviewer`/`design` roles with age, model/effort, active tool, and `+12/-3`; footer shows live count; `Ctrl+S` / `/subagents` opens live-first list; `Enter` subscribes to child session and renders its highlighted transcript read-only; `Esc` unsubscribes and returns; `c` sends `subagents/cancel`; `m` sends `turn/start` to child session; terminal `subagent.updated` emits transcript completion notice with result line.
- **Done check:** `zig build check && zig build ui_test -Dfilter="tui u3"`

### Slice U4 — Streaming Fluidity (Differential Cell-Buffer Renderer, Row Cache, and Frame Pacing)

Eliminates full-screen `\x1b[2J` flicker and O(history) per-delta layout work measured in Section 1.

- **Differential rendering via existing `cells.Buffer` + `diff.diff` (`ui/tui/screen.zig`, `ui/tui/main.zig`):**
  - Replace `Screen.draw`'s raw string `CLEAR` + full rewrite (`screen.zig:623-658`) with a persistent back/front `cells.Buffer` pair rendered through `diff.diff` (`ui/tui/diff.zig:1-466`) inside `SYNC_BEGIN`/`SYNC_END`.
  - Preserve primary-scrollback spooling: settled rows pushed above the viewport still spool cleanly via LF before painting the live viewport diff, with zero `\x1b[2J` wipes during streaming.
- **Per-row wrapped-line cache (`ui/tui/screen.zig`):**
  - Cache laid-out rows keyed by `(row.index, row_revision, viewport_width, expanded_flag)`, invalidating only rows reported by `Timeline.changes_since` (`ui/client/timeline.zig:258`) or on resize / expand toggle.
  - Completed messages and tool cards do zero Markdown or grapheme-width work while a new assistant reply streams.
- **Frame pacing (`ui/tui/main.zig`):**
  - Coalesce streaming host events (`item.delta`, `item.updated`) into a 16 ms (~60 fps) render budget using `renderer.wait` timeout; preempt immediately on any keyboard/paste/resize event so typing latency stays sub-millisecond.
- **Files:** `ui/tui/screen.zig`, `ui/tui/main.zig`, `ui/tui/app_screen_test.zig`.
- **Tests (red first):**
  - Unit/perf test in `ui/tui/screen.zig`: 200-row session streaming 60 deltas emits **0 `\x1b[2J` clears**, average bytes/frame drops below 300 B (down from 3,564 B), and p95 frame time drops below 300 us in Debug (down from 2,450 us).
  - `app_screen_test.zig`: streaming 40 deltas updates the cell grid cleanly with zero screen-clear artifacts and immediate keystroke echo during active streaming.
- **Done check:** `zig build check && zig build ui_test -Dfilter="tui u4"`

### Slice U5 — `/settings`, `/model`, and `/login` Dialogs + Quick Model/Effort Keys

Gives full control over models, providers, auth, and all server settings without leaving the TUI.

- **`/model` (`Ctrl+L`) + quick keys (`Ctrl+P` / `Shift+Ctrl+P`, `Shift+Tab`):**
  - Searchable fuzzy picker over `model/list` showing `(provider) model_id`, context window, pricing/subscription tag, and active marker; `Enter` calls `settings/write` (`key: "model"`).
  - `Ctrl+P` / `Shift+Ctrl+P` cycles models; `Shift+Tab` cycles `status.thinking_options()` via `settings/write` (`key: "thinking"`).
- **`/settings` dialog:**
  - Hydrate schema + current values from `settings/schema` and `settings/read` (`model`, `thinking`, `mode`, `tools_mode`, `theme`, `sandbox`, `hide_thinking`, `external_editor`, `quiet_startup`).
  - Fuzzy search box, grouped rows showing current value and winning scope (`session` / `project` / `global`), `Tab` toggles target write scope, `Enter` cycles choice or opens submenu and writes via `settings/write`.
- **`/login` & `/logout` dialogs:**
  - Fetch provider status via `x-ymir/providers/list` (key set, OAuth active, source).
  - Choosing a provider offers: (a) API key entry (masked input -> `x-ymir/providers/key`) or (b) browser OAuth sign-in (`x-ymir/providers/signin`) showing clickable OSC 8 URL, copy-URL key (`c`), and paste-code fallback for headless/SSH terminals.
  - `/logout <provider>` clears the key/sign-in via `x-ymir/providers/key` / `x-ymir/providers/signin` sign-out.
- **Wire methods:** `model/list`, `settings/schema`, `settings/read`, `settings/write`, `x-ymir/providers/list`, `x-ymir/providers/key`, `x-ymir/providers/signin`.
- **Files:** `ui/tui/popup.zig`, `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/input.zig`, `ui/tui/app_screen_test.zig`.
- **Tests (red first):**
  - `app_screen_test.zig` (`80x24`): `Ctrl+L` filters models and applies selection via `settings/write`; `Shift+Tab` cycles effort; `/settings` searches `"tools_mode"`, toggles scope, and writes; `/login` lists providers, sets a masked API key (`x-ymir/providers/key` without echoing secret bytes to cells), and drives `x-ymir/providers/signin` URL + cancel.
- **Done check:** `zig build check && zig build ui_test -Dfilter="tui u5"`

### Slice U6 — Approvals & Dialog Requests, and Steer vs. Follow-Up Queue

Fixes the two remaining live-agent interaction blockers: dropped approval requests and broken steering while busy.

- **Approvals & dialog requests (`ui/tui/app.zig:370`, `ui/tui/screen.zig`):**
  - Stop dropping `.request` and `.host_closing` in `App.read_host`. Advertise `requests` capability in `initialize`.
  - Maintain a FIFO queue of open server requests (seeded from `snapshot.requests`, kept in sync via `request.opened` and `request.resolved`).
  - Render framed cards for all 7 `wire.RequestKind` variants: approvals (`tool`, `command`, `file_change` — showing only server `available_decisions`, mapped to `y` once / `s` session / `p` project / `n` deny / `Esc` cancel) and dialogs (`select`, `confirm`, `input`, `editor`), replying via `request/respond`. Dismiss automatically if another client resolves the request. Exit cleanly on `.host_closing`.
- **Steer vs. follow-up queue (`ui/tui/app.zig:471`, `ui/tui/screen.zig`):**
  - Fix hardcoded `.mode = .queue`: while `app.busy`, `Enter` sends `.mode = .steer` and `Alt+Enter` sends `.mode = .queue`.
  - Seed `App.queue` via `queue/list` on open and update live on `queue.updated`. Render a compact `[steer]` / `[follow-up]` queue strip above the composer. `Alt+Up` calls `queue/clear` (or `queue/cancel` for tail) and restores text into the editor.
- **Wire methods:** `request/approval`, `request/dialog`, `request/respond`, `turn/start`, `queue/list`, `queue/cancel`, `queue/clear`.
- **Files:** `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.
- **Tests (red first):**
  - `app_screen_test.zig` (`80x24`): incoming `request/approval` renders card with server decisions and `y` sends `request/respond` (`once`); remote `request.resolved` dismisses card; while busy, `Enter` sends `.mode = .steer`, `Alt+Enter` sends `.mode = .queue`, queue strip renders both, and `Alt+Up` calls `queue/clear` and restores text to composer.
- **Done check:** `zig build check && zig build ui_test -Dfilter="tui u6"`

### Slice U7 — Framed Multi-Line Editor, `@file`/`@folder` Completion, Paste Collapse & Images, and Copy

Brings composer editing and clipboard workflows to daily-driver parity.

- **Multi-line editor ergonomics (`ui/tui/editor.zig`, new; `ui/tui/main.zig`, `ui/tui/screen.zig`):**
  - Extract `App.Editor` into `editor.zig` with UTF-8 word movement (`Alt+Left/Right`), `Ctrl+A/E`, kill/yank ring (`Ctrl+W`, `Alt+Backspace`, `Alt+D`, `Ctrl+U`, `Ctrl+K`, `Ctrl+Y`, `Alt+Y`), undo (`Ctrl+-`), and multi-line vertical navigation inside the framed editor box from U2.
  - Move `Ctrl+C` handling from `main.zig:253` into `App.input`: clear non-empty draft or interrupt busy turn first; exit only on double `Ctrl+C` or empty idle prompt (`Ctrl+D` exits on empty). Add `Ctrl+G` external `$VISUAL`/`$EDITOR` round-trip.
- **`@file` and `@folder` fuzzy completion (`ui/tui/popup.zig`, `ui/tui/app.zig`):**
  - Typing `@` at index 0 or after whitespace queries `x-ymir/files/find` (and `x-ymir/symbols/find` on `@path:sym`), showing ranked files and folders in a fuzzy popup; `Tab`/`Enter` inserts `@<path> `.
- **Long-paste collapse, images, and OSC 52 copy:**
  - Collapse pasted blocks >10 lines or >1,000 chars into `[Pasted N lines]` markers in the editor while preserving full payload on submit. Support clipboard image attachment (`ClientCapabilities.images = true`, `turn/start` `images`) with `[Image #1]` chip.
  - Wire `Ctrl+X` and `/copy` to copy the latest assistant reply (or focused code block) via `renderer.copy_clipboard` (OSC 52) with confirmation notice.
- **Wire methods:** `x-ymir/files/find`, `x-ymir/symbols/find`, `turn/start` (`images`).
- **Files:** `ui/tui/editor.zig` (new), `ui/tui/editor_test.zig` (new), `ui/tui/popup.zig`, `ui/tui/main.zig`, `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.
- **Tests (red first):**
  - `editor_test.zig`: UTF-8 word jump, kill/yank ring, undo, long-paste marker expansion.
  - `app_screen_test.zig` (`80x24`): framed editor borders + `Ctrl+C` clearing draft before exit + `Ctrl+G` with fake editor; `@main` opens `x-ymir/files/find` popup and inserts `@ui/tui/main.zig `; `Ctrl+X` emits OSC 52 clipboard sequence.
- **Done check:** `zig build check && zig build ui_test -Dfilter="tui u7"`

### Slice U8 — Transcript Scroll & Search, `!shell` / `!!shell`, `/fork`, and `/compact [instructions]`

Completes the remaining daily-driver navigation and session commands.

- **Transcript scroll & search (`ui/tui/app.zig`, `ui/tui/screen.zig`):**
  - Add `Ctrl+F` transcript search bar with incremental match highlighting across rendered rows, `n`/`N` jump between matches, match counter (`2/7`), and a bottom `↓ Jump to latest` indicator whenever `page_offset > 0`.
- **`!shell` and `!!shell` inline execution (local-owner only, decision 363):**
  - Leading `!cmd` calls `command/exec` (`exclude: false`); `!!cmd` calls `command/exec` (`exclude: true`). `Esc` while running calls `command/interrupt`. `forbidden` renders as an error notice.
- **`/fork`, `/clone`, and `/compact [instructions]`:**
  - Implement `before_item` cutoff in `server/src/host/work.zig` (`session/fork`) and optional `instructions` on `context/compact` (`server/src/wire/protocol.zig`, `server/src/runner/runner.zig`, `server/src/agent/fold.zig`).
  - Wire TUI `/fork` (picker over user messages -> fork + prefill editor), `/clone`, and `/compact [instructions]`.
- **Wire methods:** `command/exec`, `command/interrupt`, `session/fork`, `context/compact`.
- **Files:** `server/src/host/work.zig`, `server/src/wire/protocol.zig`, `server/src/runner/runner.zig`, `server/src/agent/fold.zig`, `ui/tui/app.zig`, `ui/tui/popup.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.
- **Tests (red first):**
  - `test_server`: `session/fork` with `before_item`; `context/compact` forwarding `instructions`.
  - `app_screen_test.zig` (`80x24`): `Ctrl+F` finds matches across scrollback and jumps with `n`/`N`; `!echo hi` (`exclude: false`) and `!!ls` (`exclude: true`) render command cards and `Esc` sends `command/interrupt`; `/fork` forks at chosen user message and prefills editor.
- **Done check:** `zig build check && zig build test_server -Dfilter="before_item" && zig build ui_test -Dfilter="tui u8"`

---

## 4. Relationship to `docs/design/tui-cli.md`

`docs/design/tui-usable.md` reorders and expands `docs/design/tui-cli.md` so interactive usability lands before CLI flag unification:

| `tui-cli.md` slice | Disposition |
|---|---|
| **Slice 1** (Session flow & `/resume`) | **Already merged** at `66614de6d`. Kept as-is. |
| **Slice 2** (Unified `ymir` binary & CLI flags) | **Deferred until after U1–U5** (or run in parallel once U1 lands). Unifying `ymir` vs `ymir-tui` does not fix interactive usability; keep `tui-cli.md` Slice 2 intact as the CLI follow-on. |
| **Slice 3** (Approvals & dialogs) | **Moved to U6** (grouped with steer/queue). |
| **Slice 4** (Multi-line editor & `Ctrl+G`) | **Moved to U7** (expanded with framed borders, long-paste collapse, images, copy). |
| **Slice 5** (`/` popup, slash commands, `/login`) | **Split and promoted:** `/` fuzzy popup + `/help` + hint line promoted to **U1**; `/login`/`/logout` placed in **U5**. |
| **Slice 6** (Steer vs. follow-up queue) | **Moved to U6** (paired with approvals). |
| **Slice 7** (`@file` picker & `!shell`) | **Split:** `@file`/`@folder` in **U7**; `!shell`/`!!shell` in **U8**. |
| **Slice 8** (Quick keys & transcript UX) | **Split and promoted:** `Ctrl+O` tool expand/collapse promoted to **U2**; `Ctrl+L`/`Ctrl+P`/`Shift+Tab` in **U5**; `Ctrl+X` copy in **U7**. |
| **Slice 9** (Themes in live `screen.zig`) | **Promoted to U2** (expanded with all 40 `HighlightRole` syntax colors, unified diffs, and self-contained `ui/tui/theme.zig` after the `ui/ymui` GUI split). |
| **Slice 10** (`/fork` & `/compact [instructions]`) | **Moved to U8** (paired with transcript search and `!shell`). |
| **New (not in `tui-cli.md`)** | Codemode default guard (**U1**), syntax highlight + nested codemode cards + unified diffs + full footer (**U2**), subagents live strip + `/subagents` manager (**U3**), and streaming differential renderer + row cache + frame pacing (**U4**). |

---

## 5. Open Questions (With Recommended Answers)

1. **Git branch in the footer (`vcs/status` currently `.served = .none` in `server/src/wire/methods.zig:119`):** Should U2 wire `vcs/status` on the runner (returning `{ kind, branch }` without file-status scanning when fast) or include `branch` in `SessionReadResult`?
   - **Recommendation:** Wire `vcs/status` on the runner (25 lines reusing the existing git helper, cached per turn/head mtime) so it satisfies the existing v1 schema (`VcsStatusResult`) with zero schema churn.
2. **Sending a message to a running subagent from `/subagents` (`mail/send` is `.served = .none` at `server/src/wire/methods.zig:102`):** Should `m` in U3 send `turn/start` (`mode: .steer`) on the subagent's `session` id, or implement `mail/send` on the host first?
   - **Recommendation:** Use `turn/start` (`.mode = .steer`) on the subagent's `session` id in U3 (already served by the wire today), and disable `m` with a dim hint if the subagent is terminal. Upgrade to `mail/send` later only if multi-hop mail semantics are needed from the TUI.
3. **Targino background painting (`#121112` full viewport vs. cards/popups/footer only):** Targino defines `#121112` canvas and `#191319` raised surfaces. Should `targino` paint `#121112` behind assistant prose too, or paint only cards (user messages, tool boxes, code blocks, notices), popups, and the footer while leaving assistant prose on the terminal's default background?
   - **Recommendation:** Paint cards, code blocks, popups, and the footer (`#191319`) and leave plain assistant prose on the terminal's default background (so translucent terminals and primary scrollback stay clean), matching the decision noted for Slice U2. Offer `theme = "terminal"` for pure inherited ANSI-16.
4. **Default collapse height for codemode scripts and tool outputs:** How many lines should show collapsed before `Ctrl+O` expands?
   - **Recommendation:** 4 lines for codemode Lua scripts (enough to see the intent without dominating a 24-row terminal), 6 lines for read/command outputs, and up to 12 lines for unified diffs (first hunk visible by default), all expandable globally with `Ctrl+O`.
5. **Cost display when pricing is unknown or subscription-backed (`$?` in the screenshot):** What should replace `$?`?
   - **Recommendation:** Show `$0.00` before the first turn, `$X.XX` when priced, and `(sub)` (or `$X.XX (sub)` when mixed with paid subagents via `tree_cost`) when `cost_accounting.unknown > 0` on subscription backends; never render `$?`.
6. **Headless / SSH OAuth in `/login` (U5):** `x-ymir/providers/signin` currently launches a local browser PKCE flow (`server/src/runner/chatgpt_signin.zig`). Should U5 add paste-code fallback on the server or keep U5 TUI-only over existing `x-ymir/providers/signin`?
   - **Recommendation:** Keep U5 focused on the TUI `/login` dialog over existing `x-ymir/providers/list`, `key`, and `signin` (showing the sign-in URL with copy support for remote opening), and track server-side device/paste-code OAuth generalization in a dedicated auth lane.
