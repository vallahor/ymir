# TUI and CLI Design (`ymir`)

Status: design, 2026-12-10. No code changes yet.

Decisions in force:

- **Lesson 368:** `ymir` with no arguments opens the interactive TUI; with arguments it runs as a CLI and exits. All clients talk to `ymir-server` only through the JSON-RPC wire (`server/src/wire/methods.zig`).
- **Lesson 369:** The desktop GUI moves to `../ymir-gui` (`ymir-gui`). The `ymir` repository keeps `ymir-server`, the `ymir` TUI/CLI binary (`ui/tui/`), and what the TUI needs. A parallel design lane (`yw_a0fd8415c61bed42`) decides which `ui/ymui/` modules remain in this repository; this document does not plan `ui/ymui/` file moves and only lists the exact surface the TUI needs (Section 3).
- **Lesson 370:** Starting `ymir` in a folder opens a session for that project (the folder is the project root). The user can reopen earlier sessions of that project through a resume picker (`/resume` and `--resume` / `-r`), continue the newest session with `--continue` / `-c`, or attach to a specific session with `--session <id>`.
- **Lesson 363 (`docs/design/access-simple.md`, section 1.13):** User shell lines (`!cmd` and `!!cmd` via `command/exec`) are local-session-owner only and run without agent access checks; output entering model context (`!cmd`) passes `secret_mask`.
- **Default theme:** The TUI defaults to **Targino** (`ui/ymui/themes.zig`), superseding the earlier `terminal`-default note in `docs/lessons/decisions/tui-default-theme-is-terminal.md`. `terminal` (inherited ANSI palette) and all other presets plus user JSON themes stay selectable.

Current baseline gaps verified in source:

- `ui/tui/app.zig` (621 lines) unconditionally resumes the latest session (`start`, `:179-189`), drops all incoming server requests (`.request => continue` at `:247`), hardcodes `.mode = .queue` on submit (`:347`), has only 4 exact-match slash commands (`:25-31`), and lacks editor kill/yank/undo, `Ctrl+G`, `/`, `@`, and `!` handling.
- `ui/tui/main.zig:199` intercepts `Ctrl+C` via `tui.renderer.is_quit` before `App.input` runs, and installs as `ymir-tui` (`build.zig:1200`) rather than `ymir`.
- `ui/tui/screen.zig:23-37` hardcodes 4 monochrome SGR styles (`normal`, `bold`, `dim`, `code`) and ignores the configured theme.

---

## 1. Session Flow

### 1.1 Project discovery and registration for `cwd`

Every `ymir` invocation resolves the target project root strictly through the host wire protocol (never opening `project.db` or `session.db` directly in the client):

1. **Resolve working folder:** Compute `cwd = discover.real_folder(io, folder_or_dot)` (`ui/client/discover.zig`) so symlinks and relative segments normalize to a canonical absolute path.
2. **Connect or start host:** Call `discover.connect_or_start(&client, io, socket_path, .{ .server_path = server_path, .args = &.{ "--project", cwd } })` (`ui/client/discover.zig`). The host socket lives in `$YMIR_STATE_DIR/run/host/server.sock` (or `~/.ymir/run/host/server.sock`).
3. **Handshake:** Send `initialize` and `initialized` (`server/src/wire/methods.zig:57-58`). Read `hello.host.projects` (`[]wire.ProjectRef`).
4. **Match or register project:**
   - Call `discover.project_of(io, host.projects, cwd)` (`ui/client/discover.zig:80-94`) to match the deepest already-registered project containing `cwd`.
   - If matched, target `.project = found.id` and pass `.cwd = cwd` on session creation.
   - If not matched (the host was already running for other projects), pass `.root = cwd` (and `.cwd = cwd`) on the first `project/sessions`, `session/create`, or `session/subscribe` request. On the host, `handle_request` (`server/src/host/host.zig:1322-1328`) runs `register_root(h, root)` (`server/src/host/host.zig:2019-2039`) before method dispatch: it resolves `paths.project_root` (walking up to `.git`, or using `cwd` itself when no `.git` exists), rejects `$HOME` and `$YMIR_STATE_DIR` (`project.check_root`), creates `<root>/.ymir/local/project.json` on first visit (`project.resolve(..., create = true)`), and registers the project id in `h.projects`.

### 1.2 Startup session selection (`ymir`, `-c`, `-r`, `--session`)

All session lifecycle actions use existing methods in `server/src/wire/methods.zig`. **No new wire method is required.**

| Invocation | Wire sequence after `initialize` / `initialized` | Behavior |
|---|---|---|
| `ymir` (default, no session flag) | `session/create` (`{ project \| root, cwd }`) -> `session/subscribe` (`{ session, snapshot: "full" }`) -> `session/read` -> `settings/read` | Opens a fresh session for `cwd`'s project. Settings, model catalog, `/` commands, and `@` search work immediately because a live session id exists. |
| `ymir -c` / `ymir --continue` | `project/sessions` (`{ project \| root, limit: 50 }`) -> select first row where `parent == null` -> `session/subscribe` (`snapshot: "full"`) -> `session/read` -> `settings/read` | Reopens the newest top-level session of this project (`project/sessions` sorts by `last_active DESC, id DESC` and omits `b_`/`o_` side sessions). If the project has zero sessions, creates a new session via `session/create` and shows a brief notice (`No previous session; started new session`). |
| `ymir -r` / `ymir --resume` | `project/sessions` (`{ project \| root, limit: 50 }`) -> render Resume Picker overlay; on `Enter` -> `session/subscribe` (`snapshot: "full"`) -> `session/read` -> `settings/read` | Starts directly in the interactive resume picker without creating a throwaway session. Pressing `n` starts a new session (`session/create`); pressing `Esc` exits with code 0 when no session is open. |
| `ymir --session <id>` | `session/subscribe` (`{ session: id, root: cwd, snapshot: "full" }`) -> `session/read` -> `settings/read` | Attaches directly to `<id>` (passing `root` registers `cwd`'s project if the host has not loaded it yet). If the host returns `not_found`, exits non-zero with a clear stderr message. |
| `ymir --no-session` (CLI/one-shot) | `session/create` -> turn -> `session/close` -> `x-ymir/session/trash` | Runs an ephemeral one-shot turn and removes the session from active listings on exit without adding a new wire method. |

Switching sessions inside a running TUI (`/resume` or `/new`):

- Calls `session/unsubscribe` on the previous session id (`server/src/wire/methods.zig:62`), then `session/subscribe` (`snapshot: "full"`), `session/read`, and `settings/read` on the target session.
- Resets `Screen.exported`, increments `App.session_serial`, clears local draft/overlays, and hydrates `Timeline`, `Status`, `queue/list`, and open requests from the new snapshot.

### 1.3 Resume picker (`/resume` and `--resume` / `-r`)

- **Data source:** `project/sessions` (`server/src/wire/methods.zig:69`), paginated with `limit = 50` and cursor `before = prev.next` as the user scrolls past the loaded page. Top-level sessions (`parent == null`) show by default; side sessions (`b_`, `o_`) are already excluded by `server/src/host/session_index.zig:16`.
- **Sort order:** Newest activity first (`last_active DESC`, tie-break `id DESC` — already enforced by `server/src/host/session_index.zig:323-326`).
- **Row layout (3 columns + status badge):**
  1. **Title:** `summary.title` (trimmed to available width; falls back to `summary.id` if empty, since `session_index.zig:352` already falls back to the first user message when untitled). Prefix/badge marks active lock/run state (`●` when `status == .running`, `lock` when `held_outside`).
  2. **Time:** Relative age formatted from `summary.last_active` RFC3339 timestamp (`now`, `4m`, `2h`, `3d`, or `YYYY-MM-DD` when older than 30 days).
  3. **Size:** Compact human size (`12 KB`, `1.4 MB`) or event count when file size is unavailable.
- **Additive wire payload change (no new method):** `SessionSummary` (`server/src/wire/protocol.zig:1764-1774`, `ui/client/wire.zig:365-374`) currently omits size. Add two optional, `omit_empty`-safe fields:
  - `size_bytes: ?u64 = null`: populated in `server/src/host/session_index.zig:serve` from `stat` of `session.db` (right where `session_module.db_path` is already constructed at `:573`).
  - `events: ?i64 = null`: populated from the existing `session.last_seq` column in `project.db` (`shared/schema.zig:75`, zero schema change).
  Existing clients ignore unknown optional fields; the TUI renders `size_bytes` (e.g. `48 KB`) with `events` as fallback if talking to an older host.
- **Keyboard interactions inside the picker:**
  - Printable characters filter rows client-side (case-insensitive substring/fuzzy match over title and id).
  - `Up` / `Down` (and `Ctrl+P` / `Ctrl+N`), `PageUp` / `PageDown` move selection and trigger next-page `project/sessions` fetch near the bottom.
  - `Enter` opens the selected session (`session/unsubscribe` old -> `session/subscribe` + `session/read`).
  - `Ctrl+R` opens an inline rename prompt and calls `session/update` (`{ session, title }`).
  - `Ctrl+D` / `Delete` asks inline confirm (`y`/`n`), then calls `x-ymir/session/trash` (`{ session, project | root }`) and removes the row.
  - `Esc` closes the picker (returning to the current session, or exiting if launched via `--resume` with no session open).

---

## 2. Feature Design (Items 1–9 and Item 10)

Every wire method named below exists in `server/src/wire/methods.zig`. Only three backward-compatible payload extensions on existing methods are required across the entire track (`SessionSummary.size_bytes`/`events` in Slice 1; `context/compact` optional `instructions` and `session/fork` `before_item` implementation in Slice 10).

### 2.1 Item 1 — Unified `ymir` binary and CLI routing

- **Single binary (`build.zig`, `ui/tui/main.zig`):** Install `ui/tui/main.zig` as `bin/ymir` (replacing the `ymir-tui` artifact name and retiring the print-only `ui/print_main.zig` stub once `ymir-gui` moves out under lesson 369).
- **Dispatch contract (lesson 368 + lesson 370 + `release-cli-contract` decision):**
  1. `-h` / `--help` (before `--`): print concise synopsis of callable commands/flags to **stdout**, exit `0`. Usage errors print to **stderr**, exit `2`.
  2. `-v` / `--version`: print one line `ymir <version> build <build_id>` to **stdout**, exit `0`.
  3. **Subcommands** (first non-flag token matching known subcommand):
     - `usage`: handled in-process by `ui/tui/usage_cli.zig`.
     - `vault`, `mcp`, `pool`, `plugin`, `update`, `script`: exec/spawn `ymir-server` next to self (`discover.server_next_to_self`) with inherited stdio and forward its exit code.
     - `auth`: reserved slot in the command enum; routes cleanly once the auth subcommand lands (or prints a clear not-yet-available error until then).
  4. **CLI one-shot mode** (exits without opening TUI): triggered when any of these holds:
     - `-p` / `--print` is passed;
     - a positional prompt string or `@file` argument is passed (and does not match a subcommand);
     - `--list-models` is passed;
     - stdin or stdout is not a TTY (auto-print mode).
  5. **Interactive TUI mode:** triggered when stdout/stdin are TTYs and no prompt, `-p`, `--list-models`, or subcommand is given. Accepts startup flags: `-c`/`--continue`, `-r`/`--resume`, `--session <id>`, `--fork <id>`, `--dir <path>`, `--model <spec>`, `--thinking <level>`, `--theme <name>`, `--mode <mode>`.
  6. Developer diagnostic flags (`--inspect-events`, `--gallery`, `--bench`) stay gated behind explicit double-dash flags and out of the default user synopsis (or drop `--gallery`/`--bench` if `yw_a0fd8415c61bed42` removes `ymui.gallery`).
- **Wire methods:** None added; inherits `oneshot`/`usage_cli`/TUI wire calls.
- **Files touched:** `build.zig`, `ui/tui/main.zig`, `ui/tui/cli.zig` (new argument parser shared by TUI and one-shot), `ui/print_main.zig` (removed once `ymir` installs from `ui/tui/main.zig`).

### 2.2 Item 2 — CLI flags and one-shot ergonomics

Extend `ui/tui/oneshot.zig` and `ui/tui/cli.zig`:

- **Prompt sources:**
  - `-p [PROMPT]` / `--print [PROMPT]`, bare positional prompt (`ymir "fix tests"`), and `--` end-of-flags marker.
  - **Piped stdin combined with prompt:** when stdin is not a TTY, read stdin (bounded) automatically. If a prompt argument is also given, prepend the piped stdin block to the prompt (`<stdin>\n\n<prompt>`). Keep `-p -` working identically.
  - **`@file` / `@image` CLI arguments:** tokens starting with `@` (before `--`) resolve relative to `cwd`. Regular text files are attached as fenced/labeled file context; supported image extensions (`.png`, `.jpg`, `.jpeg`, `.webp`, `.gif`) are base64-encoded into `wire.Input.images` (`ui/client/wire.zig:591-599`). Missing/unreadable paths fail fast with exit `2` before starting a turn.
- **Model & thinking flags (both CLI and TUI launch):**
  - `--model <spec>`: accepts exact `provider/id`, fuzzy substring match against `model/list`, and optional `:<thinking>` suffix (e.g. `--model sonnet:high`). Ambiguous fuzzy matches exit `2` with the top candidates listed.
  - `--thinking <level>`: writes `thinking` via `settings/write` (`off | low | medium | high | adaptive`).
  - `--list-models [query]`: connects/starts host, creates or reuses a project context, calls `model/list`, filters by optional `[query]`, prints `provider/id`, context window, and efforts to stdout, exits `0`.
- **Session & output flags:**
  - `-c` / `--continue`, `-r` / `--resume` (error in non-TTY print mode), `--session <id>`, `--no-session`, `--dir <path>`, `--output-format text|json|stream-json`, `--mode <mode>`, `--max-cost <usd>`, `--theme <name>`.
- **Wire methods:** `initialize`, `initialized`, `project/sessions`, `session/create`, `session/subscribe`, `session/read`, `session/close`, `x-ymir/session/trash`, `model/list`, `settings/write`, `turn/start`, `turn/interrupt`, `session/stats`, `subagents/list`, `subagents/cancel`, `request/respond`.
- **Files touched:** `ui/tui/cli.zig`, `ui/tui/oneshot.zig`, `ui/tui/oneshot_test.zig`, `ui/tui/main.zig`, `ui/tui/model_match.zig` (small deterministic fuzzy matcher over `[]wire.ModelInfo`).

### 2.3 Item 3 — Interactive approval and dialog requests

Fixes the correctness blocker at `ui/tui/app.zig:247` (`.request => continue`) and handles `.host_closing`:

- **State model in `App`:**
  - Keep a bounded FIFO queue of open `wire.Request` entries (`OPEN_REQUESTS_MAX = 16`).
  - Populate from three paths so reconnects and live streams stay consistent:
    1. Incoming `.request` messages from `client.poll_message` (`request/approval` and `request/dialog`).
    2. `snapshot.open_requests` on `session/subscribe` (`App.open`).
    3. `request.opened` events in `Timeline` (deduplicated by `request.request` id).
  - Remove entries on `request.resolved` events (if another client answered the same request, the TUI card closes automatically without stale prompts).
  - On `.host_closing`: set notice `"Host is shutting down"`, flush frame, and exit loop cleanly.
- **Rendering (`ui/tui/screen.zig`):** Render the head pending request as a distinct bordered card directly above the composer (displacing nothing in primary scrollback).
  - **Approval kinds** (`.tool`, `.command`, `.file_change`): show `title`/`kind`, `reason`, and only the buttons present in `request.available_decisions` (`once`, `session`, `project`, `deny`, `cancel`). Highlight the active choice; accept `Left`/`Right`/`Tab` + `Enter` or direct mnemonics (`y` = `once`, `s` = `session`, `p` = `project`, `n` = `deny`, `Esc` = `cancel` or `deny` if `cancel` is absent).
  - **Dialog kinds** (`.select`, `.confirm`, `.input`, `.editor`):
    - `.select`: scrollable option list (`Up`/`Down`, `Enter` submits chosen option string, `Esc` cancels).
    - `.confirm`: `Yes` / `No` toggle (`y`/`n`/`Enter`, `Esc` cancels).
    - `.input`: inline single-line input seeded from `request.default`, `Enter` submits string, `Esc` cancels.
    - `.editor`: multi-line input (supports `Ctrl+G` external editor), `Ctrl+Enter` / `Alt+Enter` or confirm action submits, `Esc` cancels.
- **Wire response:** Call `request/respond` (`server/src/wire/methods.zig:115`) with `{ session, request: req.request, decision }` — decision name string for approvals (`wire.ApprovalDecision`), or `wire.DialogResult{ .value = ..., .cancelled = ... }` for dialogs.
- **Wire methods:** `request/approval` (server -> client), `request/dialog` (server -> client), `request/respond` (client -> server), plus `request.opened` / `request.resolved` events.
- **Files touched:** `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.

### 2.4 Item 4 — Multi-line editor ergonomics and external editor (`Ctrl+G`)

Extract `Editor` out of `ui/tui/app.zig:39-83` into `ui/tui/editor.zig`:

- **Cursor & multi-line navigation:**
  - `Ctrl+A` / `Home` (current logical line start), `Ctrl+E` / `End` (current logical line end).
  - `Alt+Left` / `Alt+B` and `Alt+Right` / `Alt+F` (UTF-8 aware word movement).
  - `Up` / `Down`: move vertically across lines within a multi-line buffer; trigger prompt history recall (`App.recall`) only when already on the first (for `Up`) or last (for `Down`) line.
  - `Shift+Enter` and `Ctrl+J`: insert `\n`.
- **Kill/yank ring & undo:**
  - `Ctrl+W` / `Alt+Backspace`: kill previous word into ring.
  - `Alt+D`: kill next word into ring.
  - `Ctrl+U`: kill from line start to cursor; `Ctrl+K`: kill from cursor to line end.
  - `Ctrl+Y`: yank top of kill ring; `Alt+Y` immediately after yank cycles the ring (bounded, 16 entries).
  - `Ctrl+-` / `Ctrl+_`: bounded undo stack (32 snapshots, coalesced per edit run).
- **Terminal lifecycle keys:**
  - Remove the unconditional `tui.renderer.is_quit` exit at `ui/tui/main.zig:199` so `App.input` owns `Ctrl+C` semantics:
    1. If an overlay/popup/usage panel is open -> close it.
    2. Else if editor is non-empty -> clear editor and show notice `"Cleared input (Ctrl+C again to exit)"`.
    3. Else if a turn or command is busy -> send `turn/interrupt` (or `command/interrupt`) on first press; a second `Ctrl+C` within 2 seconds exits cleanly.
    4. Else -> exit cleanly (code 0).
  - `Ctrl+D`: exit cleanly when editor is empty and no overlay is open; otherwise forward-delete one grapheme.
  - `Ctrl+Z`: restore terminal and raise `SIGTSTP` via `tui.tty.stop_process()` (`ui/tui/tty.zig:216`); on `SIGCONT`, re-enter raw mode and trigger a full redraw.
- **External editor (`Ctrl+G`):**
  - Resolve command order: `external_editor` setting -> `$VISUAL` -> `$EDITOR` -> `vi`.
  - Write current editor text to a private `0600` temp file (`$YMIR_SCRATCH` or `$TMPDIR`, `.md` suffix for editor highlighting).
  - Suspend terminal mode (`Tty.close()` / leave raw mode), run child process with inherited stdin/stdout/stderr, wait for exit, read back up to `PROMPT_BYTES_MAX` bytes, delete temp file, reopen raw terminal, force full screen redraw.
  - Non-zero editor exit leaves the previous draft intact and shows a notice.
- **Wire methods:** `turn/interrupt`, `command/interrupt` (on `Ctrl+C` while busy).
- **Files touched:** `ui/tui/editor.zig` (new), `ui/tui/editor_test.zig` (new), `ui/tui/app.zig`, `ui/tui/main.zig`, `ui/tui/tty.zig` (helper for child handoff), `ui/tui/input.zig` (verify `Ctrl+_`/`Ctrl+-`/`Ctrl+J`/`Alt+B`/`Alt+F`/`Alt+D`/`Alt+Backspace` mapping), `ui/tui/app_screen_test.zig`.

### 2.5 Item 5 — `/` slash autocomplete popup, core commands, and `/skill:name`

- **Command registry:** On `App.open` (and after `/reload`), call `commands/list` (`server/src/wire/methods.zig:80`) to obtain server commands (`CommandsListResult.commands`) and skills (`CommandsListResult.skills`). Merge with TUI built-in commands (closed enum, `std.StaticStringMap`):
  - Session & navigation: `/new`, `/resume`, `/fork`, `/clone`, `/name <title>`, `/session`, `/export [path]`, `/compact [instructions]`, `/quit`.
  - Configuration & control: `/model [query]`, `/thinking [level]`, `/mode [mode]`, `/settings`, `/theme [name]`, `/reload`, `/undo [args]`, `/copy`, `/hotkeys`, `/login`, `/logout`.
  - Skills: every `SkillInfo` from `commands/list` exposed as `/skill:<name>` with its `description` and active indicator (per `docs/lessons/decisions/skills-menu-gui-as-the-reference-tui-keeps-skill-name.md`).
- **Popup behavior (`ui/tui/popup.zig`):**
  - Opens automatically when the editor starts with `/` and the cursor is in the command token (before the first space/newline).
  - Case-insensitive prefix-first then substring filter; renders up to 8 visible rows above the composer (`command`, `description`, active badge).
  - `Up` / `Down` navigate, `Tab` completes token into editor, `Enter` executes zero-arg commands or completes with trailing space for argument-taking commands (or executes directly if arguments are already typed), `Esc` dismisses popup without clearing text.
- **Wire dispatch per command:**
  - `/new` -> `session/create` + `open`
  - `/resume` -> open Resume Picker (`project/sessions`)
  - `/name <title>` -> `session/update` (`{ session, title }`)
  - `/session` -> `session/stats` + `session/read`, rendered as an inline notice/card (session id, project, turns, tokens, context %, cost)
  - `/copy` -> copy latest assistant text to terminal clipboard via OSC 52 (`tty.copy_clipboard`, already tested in `ui/tui/tty_test.zig:351`)
  - `/export [path]` -> `session/export` (writes Markdown to given path or `<cwd>/session-<id>.md` and reports path)
  - `/undo [args]` -> `files/undo` (or pass `/undo ...` to `turn/start` for `force`/`redo` runner parsing)
  - `/mode [name]` -> `settings/write` `mode` (or show current mode)
  - `/reload` -> `x-ymir/settings/reload` + re-fetch `commands/list`, `model/list`, `settings/read`, and re-apply TUI theme
  - `/skill:<name> [args]` -> submit through `turn/start` (server handles `/skill:` dispatch at `server/src/runner/runner.zig:5741-5746`; toggling persistent skill state uses `skills/set`)
  - `/login` / `/logout` -> interactive provider picker over `x-ymir/providers/list`, setting/clearing keys via `x-ymir/providers/key` and browser/code sign-in via `x-ymir/providers/signin`
  - `/hotkeys` -> overlay listing active TUI keybindings
  - `/quit` -> clean exit
- **Wire methods:** `commands/list`, `skills/set`, `session/create`, `project/sessions`, `session/update`, `session/stats`, `session/export`, `files/undo`, `settings/write`, `settings/read`, `x-ymir/settings/reload`, `model/list`, `x-ymir/providers/list`, `x-ymir/providers/key`, `x-ymir/providers/signin`, `turn/start`.
- **Files touched:** `ui/tui/popup.zig` (new shared popup list widget state/render), `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.

### 2.6 Item 6 — Steer vs follow-up queue and dequeue

Fixes the hardcoded `.mode = .queue` at `ui/tui/app.zig:347`:

- **Submit semantics:**
  - When idle (`!app.busy`): `Enter` sends `turn/start` with `.mode = .steer` (or `null`, which the server defaults to `.steer` at `server/src/runner/runner.zig:5790`).
  - When busy (`app.busy`):
    - `Enter` sends `turn/start` with `.mode = .queue` (follow-up, delivered after the active turn completes).
    - `Alt+Enter` sends `turn/start` with `.mode = .steer` (injected after the current tool batch).
  - Newline remains `Shift+Enter` and `Ctrl+J` (and `Alt+Enter` when idle, so non-Kitty terminals still have an ergonomic newline when not steering a busy turn).
- **Queue visibility & dequeue:**
  - On `App.open`, call `queue/list` (`server/src/wire/methods.zig:75`) to seed `App.queue`.
  - Handle `queue.updated` events in `App.update_status` (`ui/tui/app.zig:271-329`) to keep `App.queue` synchronized live.
  - Render a compact queue strip above the composer when `App.queue.len > 0` showing up to 3 queued entries with `[steer]` / `[follow-up]` tags and `+N more` count.
  - `Alt+Up`: if `App.queue` is non-empty, call `queue/clear` (`server/src/wire/methods.zig:77`) (or `queue/cancel` for the last entry) and restore the withdrawn text into `App.editor` so the user can edit or discard it.
- **Wire methods:** `turn/start` (`.mode = .steer | .queue`), `queue/list`, `queue/cancel`, `queue/clear`, plus `queue.updated` event.
- **Files touched:** `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.

### 2.7 Item 7 — `@file` fuzzy picker and `!shell` / `!!shell` inline execution

#### `@file` fuzzy picker

- **Wire-only search (user decision `client-file-search-runs-in-the-server-over-the-wire.md`):** The TUI never scans the filesystem itself.
- **Trigger & flow:**
  - Typing `@` at index 0 or after whitespace opens the file picker popup. Characters typed after `@` (up to 256 bytes, stopping at whitespace) query `x-ymir/files/find` (`server/src/wire/methods.zig:145`, `{ session, query, limit: 25 }`), debounced by ~40 ms or per idle tick so fast typing never floods the socket.
  - The server ranks project paths via `fff` -> `rg` -> builtin walk and returns `paths` + `backend`.
  - If the token contains `:` (`@path:sym`), query `x-ymir/symbols/find` (`server/src/wire/methods.zig:147`) for symbol completion inside that file.
  - `Up`/`Down` select, `Tab` or `Enter` replaces the `@query` token with `@<chosen_path> ` (quoting if the path contains spaces), `Esc` closes the popup keeping typed text.

#### `!shell` and `!!shell` inline execution (local-owner only)

- **Dispatch in `App.submit`:**
  - Leading `!!<cmd>` (trimmed command non-empty): send `command/exec` (`server/src/wire/methods.zig:78`) with `{ session, command: cmd, exclude: true }`. Output streams in the transcript and is **excluded** from model context.
  - Leading `!<cmd>` (trimmed command non-empty): send `command/exec` with `{ session, command: cmd, exclude: false }`. Output streams in the transcript and **enters** model context (masked by `secret_mask` on the server).
- **Access boundary (`docs/design/access-simple.md`, section 1.13):**
  - User shell lines (`!` and `!!`) are allowed **only for the local session owner**; the server enforces the local-owner guard unconditionally on `command/exec`. A non-local/shared client receives `forbidden`, which the TUI displays in the notice bar without crashing or retrying.
  - The TUI never sends the deprecated `x-ymir/bypass` field (retired by the access track); `!` and `!!` differ only in `exclude`.
- **Live output & interrupt:**
  - `Timeline` already tracks `.command` rows (`ui/client/timeline.zig:870-876`) with `command`, streaming `output` deltas, and `exit` status.
  - `Screen` renders `.command` rows with `$ <cmd>` header (plus `[excluded]` dim badge when `exclude` is true), streaming output, and exit code badge.
  - While a `.command` row is `.running`, `Esc` sends `command/interrupt` (`server/src/wire/methods.zig:79`, `{ session, item: active_command_id }`).
- **Wire methods:** `x-ymir/files/find`, `x-ymir/symbols/find`, `command/exec`, `command/interrupt`.
- **Files touched:** `ui/tui/app.zig`, `ui/tui/popup.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.

### 2.8 Item 8 — Quick keys and transcript UX

Single-keystroke controls over existing wire methods and local view state:

| Key | Action | Wire / Local effect |
|---|---|---|
| `Ctrl+L` | Fuzzy model selector overlay | Calls `model/list`, filters by provider/id/name, `Enter` calls `settings/write` (`key: "model"`) |
| `Ctrl+P` / `Shift+Ctrl+P` | Cycle next / previous model | Cycles `App.models` (fetching `model/list` if empty), calls `settings/write` (`key: "model"`) |
| `Shift+Tab` | Cycle thinking effort | Advances through `status.thinking_options()` (`off -> low -> medium -> high -> adaptive`), calls `settings/write` (`key: "thinking"`) |
| `Ctrl+O` | Toggle tool output fold | Local view flag (`App.tools_collapsed`, default `true`): collapsed renders 1-line `✓ tool subject`; expanded renders tool body/patch |
| `Ctrl+T` | Toggle thinking blocks | Local view flag (`App.hide_thinking`, seeded from `hide_thinking` setting) |
| `Ctrl+X` | Copy last assistant reply | Copies newest `.assistant_message` body via OSC 52 (`tty.copy_clipboard`) and shows notice |
| `F3` | Provider usage panel | Preserves existing `ProviderUsage` toggle (`x-ymir/usage`) |

Minimal settings additions in `server/src/settings/table.zig` (read on `settings/read`, writable via `settings/write`, documented in `docs/configuration.md`):

- `external_editor` (string, default `""`, scopes global/project/session)
- `hide_thinking` (bool, default `false`, scopes global/project/session)
- `quiet_startup` (bool, default `false`, scopes global/project/session)

- **Wire methods:** `model/list`, `settings/read`, `settings/write`.
- **Files touched:** `server/src/settings/table.zig`, `docs/configuration.md`, `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/input.zig` (ensure `Shift+Ctrl+P`, `Ctrl+O`, `Ctrl+T`, `Ctrl+X`, `Ctrl+L` decode cleanly), `ui/tui/app_screen_test.zig`.

### 2.9 Item 9 — Themes in live `screen.zig` (Targino default)

Replaces the 4 monochrome SGR styles (`ui/tui/screen.zig:23-37`):

- **Default palette:** **Targino** (`ui/ymui/themes.zig:581-646`, Option A colors):
  - Canvas / background: `#121112`; raised / popup / card surface: `#191319`; border: `#382536`; focused border: `#715569`.
  - Primary text: `#a98d92`; strong / headings: `#c2adb0`; muted / footer / timestamps: `#8d817e`; faint / disabled: `#5d595d`.
  - Accent / user label / active badge: `#995464`; tool label: `#c58d5d`; success: `#82af5f`; warning: `#af7c55`; danger / failed tool: `#d98592`; selection fill: `#291c28`.
- **Semantic TUI style table (`ui/tui/theme.zig`, new):**
  - Maps `ymui.command.Theme` (or `ymui.themes.Preset`) to a closed `Role` enum (`text`, `strong`, `muted`, `accent`, `tool`, `success`, `warning`, `danger`, `code`, `surface`, `selection`, `border`, `diff_add`, `diff_remove`) producing `cells.Style` values (`fg`, `bg`, `mods`).
  - Converts `ymui.command.Rgba` -> `cells.Color` and passes every color through `diff.resolve_color(color, depth)` (`ui/tui/diff.zig:186`) using `diff.depth_from_environment(NO_COLOR, COLORTERM, TERM, TERM_PROGRAM)` and `YMIR_TUI_COLORS` override (`truecolor`, `ansi256`, `ansi16`, `none`).
  - Under `terminal` preset, `TERMINAL_DEFAULT` maps to `cells.Color.default` so the terminal emulator's own background/foreground stay untouched and selections use reverse video.
  - Under `NO_COLOR`, all colors resolve to default while bold/dim/underline/reverse structural attributes stay intact.
- **Rendering pipeline:** `Screen` formats `cells.Style` SGR sequences (reusing `diff.zig` SGR writer helpers) for both primary-scrollback spooled lines and live bottom-pane/overlay rows, so cell-grid tests can assert exact foreground/background RGB or ANSI indices per cell via `ghostty-vt`.
- **Selection & custom JSON themes:**
  - Read `theme` from `settings/read` (and update live on `settings.updated` events); `--theme <name>` overrides for the current run.
  - Unset `theme` resolves to `targino` in the TUI (update `server/src/settings/table.zig:625` effect text and `docs/configuration.md` to match).
  - Support all built-in presets (`targino`, `terminal`, `catppuccin_*`, etc.) plus user JSON theme files from `~/.ymir/themes/*.json` (and `<project>/.ymir/themes/*.json`), selectable via `/theme [name]` or `/settings` (`settings/write` `theme`).
- **Wire methods:** `settings/read`, `settings/write` (`key: "theme"`), `settings.updated` event.
- **Files touched:** `ui/tui/theme.zig` (new), `ui/tui/screen.zig`, `ui/tui/app.zig`, `ui/tui/main.zig`, `server/src/settings/table.zig`, `docs/configuration.md`, `ui/tui/app_screen_test.zig`.

### 2.10 Item 10 — Fork from earlier message (`before_item`) and `/compact [instructions]`

Completes the core session workflow items without introducing a full session DAG:

- **`session/fork` with `before_item` (`server/src/host/work.zig:666-735`):**
  - Lift the refusal at `server/src/host/work.zig:689-695` for non-empty `before_item`.
  - In the fork worker (`fork_run`), after copying `session.db`, locate the earliest event `seq` of `before_item` in `event` / `item` tables; if not found, return `not_found`. Delete events and derived rows at `>= seq`, recompute `meta` / `last_seq`, and record `parent = { session, item: before_item }`.
  - Keep `through_turn` returning `invalid_params` until needed, or resolve it via the same cutoff helper if trivial.
  - TUI `/fork`: opens a picker over `.user_message` rows in `App.timeline` (newest first, showing message preview and turn index). Selecting a row calls `session/fork` (`{ session, before_item: row.id }`), switches to the forked session via `App.open`, and pre-fills `App.editor` with the selected message's text so the user can edit and resend immediately.
  - TUI `/clone`: calls `session/fork` (`{ session }`, no `before_item`) and switches to the full copy.
  - CLI `--fork <session_id>`: calls `session/fork` (`{ session: id, root: cwd }`) and opens the new fork in TUI (or runs the CLI prompt against it).
- **`/compact [instructions]` (`server/src/wire/protocol.zig`, `server/src/runner/runner.zig:5577-5606`):**
  - Extend `context/compact` request params with optional `instructions: ?[]const u8 = null` (`CompactParams`, wire-compatible superset of `MutateParams`).
  - Pass `instructions` into `runner.agent.compact(arena, instructions)` so the compaction summarizer appends the user's focus instructions to its compaction prompt.
  - TUI `/compact [instructions]` parses any trailing text after `/compact ` and forwards it as `instructions`.
- **Wire methods:** `session/fork` (existing, implementing `before_item`), `context/compact` (existing, adding optional `instructions`), `session/unsubscribe`, `session/subscribe`, `session/read`, `session/stats`.
- **Files touched:** `server/src/host/work.zig`, `server/src/host/host_test.zig`, `server/src/wire/protocol.zig`, `server/src/runner/runner.zig`, `server/src/agent/fold.zig`, `server/src/runner/runner_test.zig`, `ui/client/wire.zig`, `ui/tui/app.zig`, `ui/tui/popup.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig`.

---

## 3. What the TUI Needs from `ymui` and `ui/app` (Lesson 369 Boundary)

Parallel lane `yw_a0fd8415c61bed42` owns the GUI split and decides where shared modules live. This track does **not** plan moves of `ui/ymui/` or `ui/app/`; it records the exact dependency surface `ui/tui/` imports today and needs after this design:

### From `ui/ymui/`

1. **`ymui.event` (`ui/ymui/event.zig`):** `Key`, `KeyCode`, `KeyAction`, `Modifiers`, `EventList`, `Data`, `Paste`, `Span`, `Mouse`, `Point`. Used by `ui/tui/input.zig`, `ui/tui/app.zig`, `ui/tui/renderer.zig`, `ui/tui/main.zig`.
2. **`ymui.markdown` (`ui/ymui/markdown.zig`, currently re-exported at `ui/app/root.zig:10`):** `Lines` and `Inline` streaming Markdown tokenizer. Used by `ui/tui/screen.zig`.
3. **`ymui.themes` + color/theme structs (`ui/ymui/themes.zig`, `ui/ymui/themes/*.zig`, `Rgba` and `Theme` from `ui/ymui/command.zig`):** `ThemeId`, `Preset`, `TARGINO`, `TERMINAL`, built-in presets, `parse`, `semantic_colors`. Used by `ui/tui/paint.zig` and Slice 9 (`ui/tui/theme.zig`, `ui/tui/screen.zig`).
4. **Not needed by the live chat TUI:** Clay layout (`clay.c`/`clay.zig`), GUI kit widgets (`ui/ymui/kit/*`), charts, docks, popovers, and `ui/ymui/gallery*.zig`. Only the standalone `--gallery` / `--bench` diagnostic modes in `ui/tui/main.zig` and `ui/tui/paint_test.zig` touch `ymui.Context` / `ymui.gallery` / `ymui.command.CommandList`; the live `App` + `Screen` loop does not use them.

### From `ui/app/` (currently imported via `@import("ymir_app")`)

1. **`status` (`ui/app/layouts/status/status.zig`):** `Status`, `MODE_SETTING`, `THINKING_SETTING`, `SETTINGS`, `thinking_options`, `context_percent`, `model_chip_name`.
2. **`subagent_activity` (`ui/app/pages/chat/subagents/subagent_activity.zig`):** `workflow_line`, `WorkflowState`, `NOW_BYTES_MAX`.
3. **`ProviderUsage` (`ui/app/ProviderUsage.zig`):** `F3` provider usage polling and formatting.
4. **User JSON theme parser:** A lightweight loader for `~/.ymir/themes/*.json` (schema subset of `ui/app/pages/settings/WindowThemes.zig` without GUI window/split state).

### From `ui/client/` and `ghostty-vt`

- `ui/client/` (`Client`, `wire`, `discover`, `timeline`, `provider_usage`, `time`) stays in `ymir` as the shared wire client.
- `ghostty-vt` stays in `ymir` for VT input parsing, Unicode grapheme width, and headless cell-grid verification in tests.

---

## 4. Testing Strategy (Cell-Grid Frame Tests)

Every TUI slice ships with at least one deterministic **cell-grid frame test** modeled on `ui/tui/app_screen_test.zig` and `ui/tui/cells_test.zig`:

- **Harness:** Spawn the TUI (or drive `App` + `Screen` against a fake JSON-RPC peer socket / PTY), feed keystrokes and scripted wire replies/events, pipe emitted terminal bytes into `ghostty-vt`'s terminal model (`vt.Terminal`), and assert:
  1. **Grid text** (`terminal.plainString`): exact visible lines, columns, overlay rows, badges, and cursor placement at both `80x24` and `120x40`.
  2. **Grid styles/colors** (for Slice 9 and highlight states): inspect `vt.Terminal` cell foreground/background RGB and attributes across `truecolor`, `ansi256`, `ansi16`, and `NO_COLOR`.
  3. **Wire contract:** assert exact outbound JSON-RPC methods and parameters received by the fake peer (`project/sessions`, `session/create`, `request/respond`, `turn/start` mode, `command/exec` `exclude`, `session/fork` `before_item`, etc.).
- Server-side slices (Slices 1, 8, 9, 10) also add focused `test_server` tests for host/runner/settings behavior.

---

## 5. Implementation Slices (In Order, Each Green Alone)

Each slice leaves `zig build check` and its named tests green on its own commit. **Slice 1 is the session flow.**

| # | Slice | Wire methods used | Files touched | Cell-grid / unit test | Exact check command |
|---:|---|---|---|---|---|
| **1** | **Session flow & `/resume` picker** (`cwd` project discovery/registration, new-session default, `-c`/`--continue`, `-r`/`--resume`, `--session <id>`, `SessionSummary` `size_bytes`/`events`, interactive `/resume` picker with title/time/size newest-first, rename, trash) | `initialize`, `initialized`, `project/sessions`, `session/create`, `session/subscribe`, `session/unsubscribe`, `session/read`, `session/update`, `settings/read`, `x-ymir/session/trash` | `server/src/wire/protocol.zig`, `server/src/host/session_index.zig`, `server/src/host/host_test.zig`, `ui/client/wire.zig`, `ui/tui/main.zig`, `ui/tui/app.zig`, `ui/tui/popup.zig` (new), `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig` | `app_screen_test.zig`: 80x24 cell-grid test verifying default new session, `-c` continuing latest, `-r` and `/resume` rendering newest-first `title \| time \| size` rows, filtering, `Enter` switch (`session/unsubscribe` + `session/subscribe`), `Ctrl+R` rename, and `Ctrl+D` trash; `host_test.zig`: `project/sessions` populates `size_bytes` and `events`. | `zig build check && zig build test_server -Dfilter="project/sessions" && zig build ui_test -Dfilter="tui session"` |
| **2** | **Unified `ymir` binary & CLI flags** (Items 1 & 2: `ymir` entrypoint, no args = TUI, args = CLI, `-h`/`-v`, subcommand routing, positional prompt, auto-print on non-TTY, piped stdin + prompt, `@file`/`@image` args, fuzzy `--model` + `:thinking`, `--thinking`, `--list-models`, `--no-session`) | `initialize`, `initialized`, `project/sessions`, `session/create`, `session/subscribe`, `session/read`, `session/close`, `x-ymir/session/trash`, `model/list`, `settings/write`, `turn/start`, `turn/interrupt`, `session/stats`, `subagents/list`, `subagents/cancel`, `request/respond` | `build.zig`, `ui/tui/cli.zig` (new), `ui/tui/model_match.zig` (new), `ui/tui/main.zig`, `ui/tui/oneshot.zig`, `ui/tui/oneshot_test.zig`, `ui/tui/app_screen_test.zig`, `ui/print_main.zig` (retire when `ymir` installs from `ui/tui/main.zig`) | `oneshot_test.zig`: CLI parse & real-host tests for positional prompt, piped stdin + prompt, `@file`/`@image`, fuzzy `--model id:high`, `--list-models`, `--no-session`, `-h` (stdout, exit 0), `-v` (one line), bad flag (stderr, exit 2), subcommand dispatch; `app_screen_test.zig`: 80x24 cell-grid test verifying `ymir --model ... --thinking ...` opens TUI with applied settings in footer. | `zig build check && zig build ui_test -Dfilter="oneshot" && zig build ui_test -Dfilter="tui cli"` |
| **3** | **Approvals & dialog requests** (Item 3: handle `.request` and `.host_closing` in `read_host`, open-request queue, all 7 `RequestKind` cards, `request/respond`, multi-client `request.resolved` dismiss) | `request/approval`, `request/dialog`, `request/respond`, `request.opened`, `request.resolved` | `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig` | `app_screen_test.zig`: 80x24 cell-grid test driving `request/approval` (verifying only server `available_decisions` render, `y`/`n`/`Esc` sends `request/respond`), `request/dialog` (`.select`, `.confirm`, `.input`), remote `request.resolved` dismissing the card, and `.host_closing` clean exit. | `zig build check && zig build ui_test -Dfilter="tui request"` |
| **4** | **Multi-line editor ergonomics & `Ctrl+G`** (Item 4: `editor.zig`, `Ctrl+A/E`, word move, `Ctrl+W`/`Alt+Backspace`/`Alt+D`/`Ctrl+U`/`Ctrl+K`/`Ctrl+Y`/`Alt+Y`, undo, `Ctrl+C` clear-then-exit, `Ctrl+D`, `Ctrl+Z` suspend, `Ctrl+G` `$VISUAL`/`$EDITOR`) | `turn/interrupt`, `command/interrupt` | `ui/tui/editor.zig` (new), `ui/tui/editor_test.zig` (new), `ui/tui/input.zig`, `ui/tui/tty.zig`, `ui/tui/main.zig`, `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig` | `editor_test.zig`: unit tests for UTF-8 word movement, kill/yank ring, undo, multi-line vertical nav; `app_screen_test.zig`: 80x24 cell-grid test for multi-line wrap, `Ctrl+W`/`Ctrl+U`/`Ctrl+Y`, `Ctrl+C` clearing draft before exit, `Ctrl+D` exit on empty, and `Ctrl+G` with fake `$EDITOR` script replacing draft and redrawing cleanly. | `zig build check && zig build ui_test -Dfilter="tui editor"` |
| **5** | **`/` autocomplete popup, core slash commands & `/skill:name`** (Item 5: `commands/list` hydration, fuzzy `/` popup, built-ins + server commands + `/skill:<name>`, `/name`, `/session`, `/export`, `/copy` OSC 52, `/undo`, `/mode`, `/reload`, `/hotkeys`, `/login`, `/logout`, `/quit`) | `commands/list`, `skills/set`, `session/create`, `session/update`, `session/stats`, `session/export`, `files/undo`, `settings/write`, `x-ymir/settings/reload`, `x-ymir/providers/list`, `x-ymir/providers/key`, `x-ymir/providers/signin`, `turn/start` | `ui/tui/popup.zig`, `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig` | `app_screen_test.zig`: 80x24 cell-grid test typing `/`, filtering to `/skill:<name>` and `/name`, `Tab` completion, executing `/name`, `/session`, `/copy` (verifying OSC 52 output), `/reload`, and `/skill:foo` dispatch. | `zig build check && zig build ui_test -Dfilter="tui slash"` |
| **6** | **Steer vs follow-up queue & dequeue** (Item 6: fix hardcoded `.queue`, `Enter` = `.queue`, `Alt+Enter` = `.steer` while busy, `queue/list` + `queue.updated` strip, `Alt+Up` dequeue to editor) | `turn/start`, `queue/list`, `queue/cancel`, `queue/clear` | `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig` | `app_screen_test.zig`: 80x24 cell-grid test while turn is busy verifying `Enter` sends `.mode = .queue`, `Alt+Enter` sends `.mode = .steer`, queue strip renders `[steer]`/`[follow-up]` badges, and `Alt+Up` calls `queue/clear` and restores text into the composer. | `zig build check && zig build ui_test -Dfilter="tui queue"` |
| **7** | **`@file` fuzzy picker & `!shell` / `!!shell`** (Item 7: `@` popup via `x-ymir/files/find` + `@path:sym` via `x-ymir/symbols/find`; `!cmd` `exclude: false` and `!!cmd` `exclude: true` via `command/exec`, local-owner only, `Esc` -> `command/interrupt`) | `x-ymir/files/find`, `x-ymir/symbols/find`, `command/exec`, `command/interrupt` | `ui/tui/app.zig`, `ui/tui/popup.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig` | `app_screen_test.zig`: 80x24 cell-grid test typing `@main` -> popup from `x-ymir/files/find` -> `Enter` inserts `@ui/tui/main.zig `; typing `!echo hi` (`exclude: false`) and `!!ls` (`exclude: true`) with streaming `.command` cell output, `Esc` sending `command/interrupt`, and non-local `forbidden` reply rendering as notice. | `zig build check && zig build ui_test -Dfilter="tui mention_shell"` |
| **8** | **Quick keys & transcript UX** (Item 8: `Ctrl+L` fuzzy model picker, `Ctrl+P`/`Shift+Ctrl+P` model cycle, `Shift+Tab` thinking cycle, `Ctrl+O` tool collapse, `Ctrl+T` thinking toggle, `Ctrl+X` copy, plus `external_editor`, `hide_thinking`, `quiet_startup` settings) | `model/list`, `settings/read`, `settings/write` | `server/src/settings/table.zig`, `docs/configuration.md`, `ui/tui/input.zig`, `ui/tui/app.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig` | `app_screen_test.zig`: 80x24 cell-grid test exercising `Ctrl+L` fuzzy filter, `Ctrl+P` cycle, `Shift+Tab` thinking cycle, `Ctrl+O` collapsing/expanding tool output rows, `Ctrl+T` hiding/showing thinking rows, and `Ctrl+X` OSC 52 copy; `test_server`: settings doc & schema test. | `zig build check && zig build test_server -Dfilter="settings" && zig build ui_test -Dfilter="tui keys"` |
| **9** | **Themes in live `screen.zig` (Targino default)** (Item 9: replace 4 monochrome styles with `theme.zig`, Targino default, `terminal` + built-in presets + `~/.ymir/themes/*.json`, `/theme` & `--theme`, color depth adaptation) | `settings/read`, `settings/write` (`theme`) | `ui/tui/theme.zig` (new), `ui/tui/screen.zig`, `ui/tui/app.zig`, `ui/tui/main.zig`, `server/src/settings/table.zig`, `docs/configuration.md`, `ui/tui/app_screen_test.zig` | `app_screen_test.zig`: 80x24 cell-grid style test asserting Targino RGB values (`#121112` bg, `#a98d92` text, `#995464` accent, `#c58d5d` tool) in `truecolor`, ANSI-256/16 degradation, `NO_COLOR` strip, `terminal` default-color cells, and live `/theme` switch via `settings/write`. | `zig build check && zig build test_server -Dfilter="settings" && zig build ui_test -Dfilter="tui theme"` |
| **10** | **Fork from earlier message & `/compact [instructions]`** (Item 10: `session/fork` `before_item` truncation on host, `/fork` picker + `/clone` + `--fork <id>`, `context/compact` optional `instructions` on runner + `/compact [instructions]`) | `session/fork`, `context/compact`, `session/unsubscribe`, `session/subscribe`, `session/read`, `session/stats` | `server/src/host/work.zig`, `server/src/host/host_test.zig`, `server/src/wire/protocol.zig`, `server/src/runner/runner.zig`, `server/src/agent/fold.zig`, `server/src/runner/runner_test.zig`, `ui/client/wire.zig`, `ui/tui/app.zig`, `ui/tui/popup.zig`, `ui/tui/screen.zig`, `ui/tui/app_screen_test.zig` | `host_test.zig`: `session/fork` with `before_item` truncates copied DB before item and rejects unknown item id; `runner_test.zig`: `context/compact` forwards `instructions` into compaction prompt; `app_screen_test.zig`: 80x24 cell-grid test for `/fork` picking an earlier user turn, switching session, and pre-filling the editor, plus `/compact focus on auth`. | `zig build check && zig build test_server -Dfilter="fork" && zig build test_server -Dfilter="compact" && zig build ui_test -Dfilter="tui fork_compact"` |

---

## 6. Open Questions

1. **Subdirectory of a Git repo vs exact `cwd` as project root:** Today `server/src/host/host.zig:2025` calls `paths.project_root`, which walks up to the nearest `.git` directory (falling back to `cwd` when no `.git` exists). Should `ymir` started in `/monorepo/pkg-a` keep sharing the Git root's project and session list (with session `cwd = /monorepo/pkg-a`), or should a flag/mode bind the project root strictly to `cwd`?
2. **Starting `ymir` directly in `$HOME`:** `project.check_root` (`server/src/host/host.zig:2027`) currently refuses `$HOME` and `$YMIR_STATE_DIR` as project roots. Should `ymir` in `$HOME` continue to fail with a clear hint (`run ymir inside a project folder`), or should `$HOME` map to a dedicated scratch/home project?
3. **Empty untouched sessions in `/resume`:** Creating a session eagerly on `ymir` start lets `settings/read`, `model/list`, `commands/list`, and `x-ymir/files/find` work before turn 1. If the user opens `ymir` and exits immediately with zero turns, should the host omit 0-turn sessions from `project/sessions` (or trash them on `session/close`), so `/resume` never accumulates empty rows?
4. **Size column preference in `/resume`:** `SessionSummary.size_bytes` (formatted as `48 KB` / `1.2 MB`, one `stat` of `session.db`) and `SessionSummary.events` (`last_seq` already in `project.db`) require zero SQLite schema changes. Is `size_bytes` (`48 KB`) preferred as the default `size` column, or should we show turn/message count (which would require caching a count in `project.db` or opening each `session.db`)?
5. **Targino background on translucent terminals:** Targino specifies `#121112` background and `#191319` raised surfaces. Should the TUI paint `#121112` across the full viewport (matching the desktop Targino look) or paint only raised cards/popups/footer while leaving primary-scrollback chat lines on the terminal's default background?
6. **Binary rename sequencing with `../ymir-gui`:** Installing `ui/tui/main.zig` as `bin/ymir` conflicts with `build.zig:1665` (`install_gui`) while `-Dgui` still lives in this repository. Confirm whether Slice 2 lands after the GUI split removes `install_gui` from `build.zig`, or whether `build.zig` renames the legacy `-Dgui` artifact to `ymir-gui` first so Slice 2 can land independently.
