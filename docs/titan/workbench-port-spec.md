# Ymir Desktop GUI — Titan L3 Porting, Behavior & Model-Contract Specification

Authoritative specification for porting the validated Desktop Workbench UX, client GUI state machines, host wire contracts, and Codemode-to-UI model teaching rules into `ui/ymui/titan/`, `ui/client/`, `ui/app/`, and `server/`.

- **Companion documents:** [docs/titan/architecture.md](architecture.md), [docs/titan/design-system.md](design-system.md), [docs/titan/page-migration.md](page-migration.md), [docs/titan/routes.md](routes.md), [docs/architecture/model-text.md](../architecture/model-text.md), [docs/skills/rich-blocks.md](../skills/rich-blocks.md).
- **Tracked backlog items:** `#3344` (progressive Codemode execution), `#3359` (Utility Surfaces Modal/Tab), `#3360` (3-zone Status Bar customizer), `#3399` (`ask_user` number input mode + direct typing), `#3400` (Workflows host RPCs & Studio), `#3401` (Codemode Model-Channel vs UI-Channel separation & model teaching), and settings `.zon` unification (Global/Project/Local/Session settings in `.zon` files; SQLite reserved strictly for queryable operational data such as sessions, turns, runs, workflows, backlog, lessons, and usage).

---

## 1. Visual Design System & Theme Parity (`ui/ymui/`)

All visual decisions must live in Titan tokens and primitives (`ui/ymui/themes.zig`, `ui/ymui/metrics.zig`, `ui/ymui/titan/`), never as per-page hardcoded hex values or ad-hoc wrappers.

### 1.1 Semantic Token & Theme Rules
- **Canonical themes:** `Targino Dark` (default), `Classic Dark`, and `Ymir Light`. Every preset must define the complete semantic token set (surfaces, ink hierarchy, selection, accent, soft/border pairs, diff gutters, status strip, context ring, gauge tracks/ticks, popovers, badges, buttons, and chips).
- **Color policy invariants:**
  - **No green active toggles:** active switches use theme-appropriate plum-slate / blue-slate track with warm ivory / white knob (`--toggle-on-*`).
  - **No bright pink on structure or danger:** section titles, table `#id` cells (calm slate-blue `--ink-id`), primary buttons, and destructive text never use neon/bright pink. Destructive actions use warm coral-red (`danger` role, never solid primary fill with inline danger override).
  - **Primary button shortcut badges (`.kbd`):** must define an explicit high-contrast foreground token (`btn_primary_kbd_fg`: light ink on dark, pure white `#ffffff` on Light) so shortcut hints stay legible across all 3 themes.
  - **Eager / tool badges:** use theme-scoped `tool_soft` / `tool_border` rather than fixed Targino amber RGBA (prevents cyan-on-amber clashes in `Classic Dark`).
  - **Pixel GUI running indicator:** never draw braille terminal spinners in pixel GUI mode (`ui/app/layouts/status/status.zig`).

### 1.2 Unified Component Contracts
- **Unified Inline Chips (`Tag` / `mention_chips`):**
  - All 10+ `ChipKind`s (`image`, `file`, `symbol`, `diff`, `paste`, `quote`, `subagent`, `workflow`, `secret`, `text`, plus `forge` and `session`) share one visual primitive (`22px` compact height, `7px` radius, proportional UI font, ellipsis truncation, `12px` semantic-colored icon).
  - Image chips display the real filename (e.g. `Screenshot ….png`), never a generic `Image #1` placeholder when metadata exists.
  - Eager symbol mentions (`@path:Symbol@`) render an `@` micro-badge with `"Eager · Source requested"` / `"Source included"` tooltip; deferred mentions display `"Deferred · Read on demand; no source loaded"`.
  - Invalid or unresolved mentions render an explicit `failed` state (danger badge tokens + `!` indicator + `"Lookup failed"` tooltip) without swallowing surrounding prose.
- **Diff Tab = Read-Only Review & Exact File Header Layout:**
  - The **Diff** tab is strictly read-only (review, compare, line-range comments/prompts); **all staging/unstaging/discarding actions belong exclusively in the Git tab**.
  - File header layout: `[chevron] [lang icon] [dir/filename] [Copy path] [View file]  {spacer}  [+add ~mod -del]` — no middle checkmark (`✓`) and no stage/discard controls in Diff.
  - **Diff Source Dropdown (`Changes ▾`):** flat subtle trigger (transparent background when open), `PopoverList` surface, active row shows left **circle-check icon** with **transparent background** (hover-only row fill).
- **Z-index & Focus / Scroll Hygiene:**
  - Strict elevation layers: Popovers < Modals/Palettes < Action Toasts < Image Lightbox < Context Menus < Tooltips. Toasts emitted inside Settings/Modals must never render behind the modal scrim; dropdown popovers must never float over open modals.
  - Single unified keyboard focus ring (`:focus-visible` / keyboard focus state), never shown on mouse click.
  - Scroll containment on every independent scroll pane (sidebar, timeline, right dock, settings nav/body, usage, profiler, workflows, trackers, `/btw`).
  - Strict `Escape` dismissal order (topmost layer wins, and once consumed by a local handler it must not bubble to lower layers):
    1. Image Lightbox
    2. Inline Code Comment modal
    3. Command Palette
    4. Chart / Mermaid pickers & Dock `+` / Model / Policy / Codemode-expand / Diff-source / Status / More / Update popovers
    5. Utility Modal (Settings / Usage / Profiler)
    6. Timeline Find (`⌘F`)
    7. Missing Grammar install card
    8. `/btw` drawer
    9. Active code line-range selection
  - Hover-triggered popovers (Status Strip, Update Ready) must never restart their hide timer on every `mousemove` event; they must close cleanly on mouse leave, outside click, window blur, and visibility change.

---

## 2. Client GUI Behavior & State Machines (`ui/client/` & `ui/app/`)

### 2.1 Shared Composer, Mentions & Search Engine
Reference implementations: `ui/app/pages/chat/composer/mention.zig`, `ui/app/pages/chat/composer/mention_chips.zig`, `ui/app/pages/chat/composer/context_block.zig`, `ui/app/pages/chat/composer/slash_menu.zig`.

- **Code fence & inline span protection:** A single shared scanner skips fenced code blocks (`` ``` `` and `~~~`, requiring closing width >= opening width) and inline backtick spans for both trigger detection and timeline chip rendering. Mentions inside code stay literal.
- **Supported trigger & chip forms:**
  - `@path` and `@"path with spaces"` (auto-quoted when path contains whitespace; Windows drive letters like `C:/...` are kept inside the path).
  - `@path:Symbol`, `@path:Parent.method`, chained `@path:sym1:sym2` (deferred by default).
  - `@path:Symbol@` (eager source inclusion).
  - `@path:$kind` supporting all 13 canonical kinds (`$functions`, `$methods`, `$structs`, `$enums`, `$types`, `$constants`, `$variables`, `$unions`, `$interfaces`, `$classes`, `$macros`, `$modules`, `$sections`) plus canonical aliases (`fn`, `func`, `funcs`, `def`, `proc`, `procs`, `procedure`, `procedures`, `const`, `consts`, `classes`, and singular/plural forms).
  - `@:Symbol` (project-wide symbol search; shows `"Repository"` when unresolved).
  - `@subagent:yw_*` and `‹agent:yw_*›` (roster-validated `yw_` IDs; never falls through into file-symbol lookup).
  - `@ymir:<session>` (cross-session reference chip).
  - `@secret:` / `@vault:` producing masked `ymir_cred_<hex>` tokens rendered as `secret:abc123…cdef`.
  - `#<n>` PR / Issue search and chips.
  - `/workflow:<name>`, `/skill:<name>`, and `$<skill>` anywhere after start/whitespace without hijacking prose as a standalone slash command.
  - `[Image #N]` and `[Context #N]` (`paste`, `diff`, `quote`, `file`, `text` inferred from attached context blocks).
- **Autocomplete interaction invariants:**
  1. **Eager `@` completion:** typing a trailing `@` on a symbol selector closes the popup so `Enter` sends the eager mention cleanly (never silently strips `@` back to deferred).
  2. **File selection continuity:** accepting a file row inserts `@path` **without** a trailing space so immediately typing `:` transitions into symbol search for that file.
  3. **Mid-token replacement:** applying a suggestion replaces `[token_start, token_end]` (to whitespace/backtick/closing quote), never `[token_start, caret]`, preventing duplicated suffixes.
  4. **Zero-row popups:** an open popup with 0 matches immediately closes and never swallows `ArrowUp`, `ArrowDown`, `Enter`, or `Escape`.
  5. **Sticky `Escape`:** pressing `Escape` dismisses the popup for the current mention span until the caret leaves or edits a new trigger.
  6. **Keyboard eager & a11y:** popup exposes listbox/option semantics (`aria-activedescendant`, `aria-selected`); `Alt+Enter` inserts the eager `@` variant directly from keyboard; `Backspace` at the right edge of a complete chip token deletes the token atomically.
  7. **Trailing punctuation validation:** mentions tokenize to whitespace/backtick; invalid trailing punctuation (e.g. `@file:sym,`) or unknown selectors render the `failed` (`Lookup failed`) chip state.

### 2.2 Multi-Session Concurrency, Steer, Queue & Pending-Edit Integrity
Reference implementation: `ui/app/pages/chat/composer/queue.zig`.

- **Per-session turn isolation:** Active turns, streaming timers, and cancellation tokens are keyed strictly by `session_id`, never a single global slot. Concurrent turns in two sessions must never interfere.
- **Lossless attachment propagation:** Every send path — normal send, mid-turn Steer (`⌘⇧Enter`), Queue (`Enter` while busy), `Send now` promotion, automatic queue drain, and code-selection prompt — must preserve full `images`, `imagesFolded`, and `contexts` (paste/diff/quote payloads). Paste chips must never degrade to literal `[Pasted N lines]` strings with dropped content.
- **Race-free auto-drain:** When a turn completes, auto-drain must **not** splice the next pending item before a transition delay; it must re-check `!session.running && session.pending.len > 0` at the exact instant the next turn starts so stopping or steering during the transition never drops a queued message.
- **Session-bound pending edit:** Editing a pending steer/queue item stores `{ session_id, index, item_snapshot (with images & contexts), saved_draft, saved_chips }`. Saving or cancelling always writes back to `session_id` with images/contexts intact and restores `saved_draft` + `saved_chips`. Switching sessions while editing automatically cancels and restores the original item in its owning session.
- **Busy code-selection prompts & Hub session creation:**
  - Submitting a code-selection prompt (`Add comment` / `Prompt`) while the active session is running must append it to the session queue (with accurate `"Queued"` feedback) instead of dropping it.
  - Submitting from the Home Hub Composer must create and open a new session scoped to the selected `hubProject`, never route the prompt into an unrelated previously open session.

### 2.3 `Ask User` Card — Direct Numeric Input & Model Control (`#3399`)
Reference files: `server/src/runner/ask_card.zig`, `ui/client/ask.zig`, `ui/app/pages/chat/ask/ask_card.zig`.

- **Problem:** `ask_card.zig:draw_number` currently draws only `− [label] + [min – max]`. Users cannot type numbers directly, and models cannot distinguish bounded tuning ranges (where a slider is great) from exact values like ports, token budgets, prices, or counts (where typing directly is vastly faster).
- **Required schema extension (`kind = "number"`):**
  - Add optional `input: enum { slider, input, both } = .both` on `Question` in `server/src/runner/ask_card.zig` and `ui/client/ask.zig`.
  - Add optional `presets: []const f64 = &.{}` (up to 6 quick-pick chips, e.g. `[3000, 5173, 8080, 9090]`).
- **Required GUI behavior (`ui/app/pages/chat/ask/ask_card.zig`):**
  - `input == .both` (default when bounded `min..max` is small): slider + `−`/`+` steppers + **editable numeric text box** (two-way synced with slider, clamped to `[min, max]` on commit).
  - `input == .input`: direct numeric text input with unit label + optional `presets` chips + optional `−`/`+` steppers (no slider).
  - `input == .slider`: slider + steppers + readout (still click-to-type accessible via keyboard digits).
  - Never expose internal source filenames or line numbers in user-facing question descriptions.

### 2.4 Progressive Live Codemode Execution (`#3344`)
- **Required UX timeline progression:**
  1. `Thinking` streams first.
  2. `Codemode` card opens immediately in `Running` state showing the Lua script header/summary.
  3. Individual calls inside the script (`symbols`, `read`, `grep`, `edit` + inline diff, `check`, `tests`, `run`) appear **incrementally** inside `Ran (N)` as each call starts/finishes — never held until the entire script returns.
  4. `Output` (Structured view / Raw `fx2` toggle) populates on script completion.
  5. Assistant prose + rich blocks stream, followed by the final `Changes` summary.
- **Inline Lua error cards:** syntax-highlighted Lua lines (including table-call `fn{...}` syntax), inline error badge (`L:C`), aligned caret diagnostic, and clear `did_not_run` / `resume{run=...}` indicator.

### 2.5 Utility Surfaces (`#3359`) & 3-Zone Status Bar Customizer (`#3360`)
- **Utility Surfaces (`#3359`):** Settings, Usage Intelligence, and Session DB Profiler open as **centered Modals by default**, with 1-click Expand to Center Tab (`⤢`) and Pop back into Modal (`⤡`), synced with `#centerTabsBar` and persisted via `Settings -> General -> utility_surface` (`modal` | `tab`). Settings search preserves focus and scroll offset across re-renders; no duplicate inner `< Back` buttons or dead-end links.
- **Status Bar Customizer (`#3360`, target `ui/app/pages/settings/status_format_setting.zig`):**
  - Live WYSIWYG preview strip mounted above a miniature Composer edge, syncing immediately with the real status bar.
  - 1-click presets: `Default` (`ui/app/layouts/status/status_format.zig:DEFAULT`), `Compact`, `Minimal`, `Full`, `Hidden`.
  - 3-zone (`Left` / `Center` / `Right`) drag-and-drop + keyboard move (`‹`/`›`) + remove (`×`), separator toggle (`Space` | `· Dot`), widget palette, and collapsible bidirectional `Advanced · Format Template` with caret token insertion.

### 2.6 Interactive Charts & Timeline Find
- **Interactive Charts (`ui/app/pages/chat/timeline/rich_block_view.zig`):** All chart types support hover tooltips positioned cleanly inside the card bounds with clamping, active element highlight, vertical crosshair + snap-to-point halo on `area`/`line` series (full-column hit targets, not tiny 4px dots), and synchronized footer readout. Chart/Mermaid switcher menus dismiss on outside click and `Escape`.
- **Timeline Find (`⌘F`):** Must query actual user & assistant message wrappers consistently and highlight/scroll matches cleanly.

---

## 3. End-to-End Workflows Flow & Host Wire Contract (`#3400`)

### 3.1 Current Friction Map (Audit Summary)
Today `server/src/workflow/` has a complete durable `.zon` workflow engine (`zon_workflow.zig`, `project_workflows.zig`, `runtime.zig`, `journal.zig`, `bundled.zig` with 15 Tier-3 workflows), while `ui/client/` and `ui/app/` only expose `WorkflowInfo` in `commands/list`, `/workflow:<name>` prompt chips (`server/src/workflow/prompt_chips.zig`), and a read-only `workflow_opening.zig` header:

| Lifecycle Stage | Current Friction | Target State (`#3400`) |
|---|---|---|
| **1. Discover** | Only visible as flat autocomplete strings in `/workflow:`; no args, tags, tier, or description preview. | Visual **Workflow Catalog** grouped by tier (`Project` > `User` > `Bundled`) showing tags, inputs schema, stages summary, and 1-click Run/Clone. |
| **2. Create / Edit** | Manual `.zon` file editing or asking an LLM to write `.zon`; no live syntax/schema validation in GUI. | **Workflow `.zon` Builder** (split Graph ↔ `.zon` source) with live `std.zon.parse` validation (`ignore_unknown_fields = false`), stage palette (`.agent`, `.check`, `.gate`, `.parallel`, `.loop`), defaults/skills/budget editor, and save to Project or User tier. |
| **3. Launch** | `/workflow:<name>` only injects `<workflow_directive>` text and burns a full LLM turn just to invoke `workflow.start{}`. | Direct host RPC `workflow/start` from UI (typed args form + optional context chips) **and** seamless `/workflow:<name>` composition when mixing natural-language prompts with workflows. |
| **4. Monitor** | `SubagentWorkflow` only reports flat `{name, step, verb, state, reason}`; no graph topology, parallel branches, loop iteration, or stage artifacts. | Structured `WorkflowGraphSnapshot` wire payload (`stages[]`, `edges[]`, `active_stage`, `iteration`, `max_revisions`, `branches[]`, `pending_gate`, `artifacts[]`, `cost_usd`, `elapsed_ms`) powering interactive Live Run graph + actor stream. |
| **5. Intervene / Recover** | Pausing, resuming, approving a `.gate`, patching args, cancelling, or cleaning worktrees requires Codemode calls. | First-class UI controls wired to host RPCs: Approve/Reject Gate (`decide`), Steer/Message stage agent, Pause/Resume, Patch & Retry, Cancel, and Worktree Cleanup. |

### 3.2 Required Host Wire RPCs (`docs/wire.md` & `ui/client/wire.zig`)
- `workflow/catalog` — returns full 3-tier catalog (`name`, `tier`, `path`, `description`, `when`, `tags`, `args_schema`, `stages_summary`, `parse_error?`).
- `workflow/get` — returns raw `.zon` source + parsed graph AST for inspection or editing.
- `workflow/validate` — parses `.zon` natively on host (`zon_workflow.zig`) without running; returns structured diagnostics (`line`, `col`, `field`, `message`).
- `workflow/save` — writes validated `.zon` to `<workspace>/.ymir/workflows/<name>.zon` or `~/.ymir/workflows/<name>.zon` (never overwrites bundled Tier-3; clone-to-project/user instead).
- `workflow/start` — launches a named or inline `.zon` workflow directly from GUI with typed `args`, `model`/`effort` overrides, and context refs; returns `run_id`.
- `workflow/control` — typed enum action (`pause`, `resume`, `cancel`, `patch`, `cleanup`) on a workflow `run_id`.
- Event extension: `workflow.updated` (or enriched `SubagentInfo.workflow`) carrying stage states, parallel branch progress, loop counts, and pending gate payloads.

---

## 4. Separating Model Channel vs UI Channel & Teaching Models (`#3401`)

### 4.1 The Two-Channel Principle
A core architectural rule in Ymir is that **what a model needs to reason efficiently** is NOT identical to **what a human needs rendered in the GUI**:

| Dimension | Model Channel (`fx2` / TOON) | UI Channel (Typed Wire Events & Rich Blocks) |
|---|---|---|
| **Consumer** | LLM context window (`docs/architecture/model-text.md`) | Human timeline, diffs, charts, progress cards (`ui/app/`) |
| **Optimization goal** | Correctness > low token density > scan speed | Legibility, progressive feedback, interactivity, zero noise |
| **Lifecycle** | Returned once when a Codemode script completes | Streamed **progressively** as each call starts/finishes (`#3344`) |
| **Format** | Compact `fx2`/TOON summaries, counts, narrow slices | Structured JSON/wire payloads (`tool_call` progress, inline diffs, `AskCard`, `WorkflowGraphSnapshot`, validated `chart`/`plot`/`table`/`mermaid` fences) |
| **Anti-pattern** | Dumping huge logs or UI styling hints into `return{}` | Making the GUI scrape `fx2` text to guess diffs, tables, or progress |

### 4.2 What Must Be Separated in Codemode (`server/src/codemode/` & `server/src/host/`)
1. **Progressive per-call UI events (`#3344`):** As the Lua VM executes calls (`read`, `grep`, `symbols`, `edit`, `check`, `tests`, `run`, `workflow.*`), emit typed host events carrying structured UI metadata (file path, line range, unified diff hunk, match counts, test pass/fail/failures, exit code, duration `ms`) while the model still receives only the script's final `return {...}` formatted in `fx2`.
2. **Optional UI-only display emission (`ui.display` or rich fences):**
   - Keep `return {...}` strictly for data the **model** needs on the next turn.
   - For data meant for the **human** (charts, plots, structured comparison tables, architecture diagrams), use validated closed Markdown fences in the assistant's reply (` ```chart `, ` ```plot `, ` ```table `, ` ```mermaid `) parsed natively by `ui/app/pages/chat/timeline/rich_block.zig` and `ui/app/pages/chat/timeline/mermaid.zig`.
   - When a script produces large visual telemetry (e.g. benchmark tables or latency series), allow returning compact summary stats to the model while emitting a clean fenced rich block in the reply — never pasting raw unformatted JSON walls into prose.
3. **Structured `ask_user` widget hints (`#3399`):** Keep question semantics structured (`kind`, `input`, `min`, `max`, `step`, `unit`, `presets`, `options[].preview`, `options[].recommended`) so the GUI renders the right control without parsing prose.

### 4.3 Exactly What to Teach Models (`server/src/prompts/` & `.agents/skills/`)
Audit of `server/src/prompts/codemode.zon`, `server/src/prompts/codemode.zig`, and `server/src/agent/prompt.zig` revealed three concrete teaching gaps where the GUI already has (or is gaining) capabilities that models are never told about:

1. **Rich Blocks (`docs/skills/rich-blocks.md` → active skill + 1-line system pointer):**
   - Install/expose `rich-blocks` in `.agents/skills/` (sourced from `docs/skills/rich-blocks.md`) and add a 1-line pointer in the main assistant prompt:
     - *When to use:* emit closed ` ```chart ` (`line`, `area`, `bar`, `scatter`, `pie`, `sparkline`, `histogram`, `heatmap`), ` ```plot `, ` ```table `, or ` ```mermaid ` fences when presenting time series, benchmark comparisons, distributions, matrices, multi-column metrics, or system/workflow diagrams.
     - *When NOT to use:* never emit a chart or JSON table for trivial 1–3 item bullet lists or simple status replies.
     - *Schema hygiene:* valid strict JSON inside closed fences; load `skill{load="rich-blocks"}` before emitting complex `plot`/`heatmap`/`table` specs so decode errors stay at zero.
2. **Complete `ask_user` schema in `server/src/prompts/codemode.zon` & `signature("ask_user")`:**
   - Replace the minimal `ask_user{questions={{question,options}}}->str` hint with the real capability summary:
     - `kind`: `"choice"` (default), `"confirm"`, `"number"`, `"rank"`, `"text"`.
     - For `kind="number"`: specify `min`, `max`, `step`, `unit`, `default`, optional `presets={...}`, and **`input="slider"|"input"|"both"`** — explicitly teaching models: use `"both"` / `"slider"` for short bounded tuning ranges (e.g. `0..600 ms`, `0..100%`), and use **`"input"`** (with optional `presets`) whenever typing an exact number is better (ports, token budgets, USD caps, IDs, counts).
     - For `kind="choice"`: mark the best option with `recommended=true` and attach `preview` when comparing code/config options.
3. **Codemode Return & Delegation Discipline (`server/src/prompts/codemode.zon`):**
   - **Return only decision data:** `return {...}` is the model's own memory — cap/aggregate with `:agg()`, `:count()`, `:limit(15)`, never dump unbounded raw output when the human UI already receives per-call progress cards.
   - **Workflows:** always check `workflow.catalog{}` before authoring; load `skill{load="workflow-authoring"}` before writing `.zon`; never poll running workflows (wait for pushed completion mail or `workflow.wait{}`).
   - **Never leak internals in UI copy:** never place internal `.zig` paths, line numbers, or issue tracker tags in user-facing labels/prompts unless the user asked for code citations.

---

## 5. Phased Porting Plan & Acceptance Criteria

Every slice must keep `zig build check_clients -Dui=gui` (and `zig build check -Dui=none` for server slices) green during iteration, run affected narrow `-Dfilter` tests once after final edits, and pass `zig build diff_lint -Dbase=<base>`, `zig fmt`, `zig build doc_check`, and `zig build titan_index` before merge.

| Slice | Scope & Owned Paths | Acceptance Criteria |
|---|---|---|
| **Slice 1: Tokens, Chips & Diff Menu** | `ui/ymui/themes.zig`, `ui/ymui/titan/content/tag.zig`, `ui/app/pages/diff/diff_view.zig` | All 3 themes (`Targino Dark`, `Classic Dark`, `Ymir Light`) pass contrast & zero-hardcoded-hex checks; Diff `Changes ▾` matches flat trigger + circle-check active row + hover-only highlight; unified `Tag` renders all `ChipKind`s including `Eager` and `Lookup failed`; zero green toggles or bright pink danger buttons. |
| **Slice 2: Composer `@` Mentions, Queue & `AskCard` (`#3399`)** | `server/src/runner/ask_card.zig`, `ui/client/ask.zig`, `ui/app/pages/chat/ask/ask_card.zig`, `ui/app/pages/chat/composer/` | `ask_user` `kind="number"` supports `input` (`slider`/`input`/`both`), direct typing, and `presets` with unit + headless GUI tests; all `@` mention edge cases (`F-05.1`..`F-05.12`) and lossless queue/steer/pending-edit invariants (`F-06.1`..`F-06.6`) verified. |
| **Slice 3: Progressive Codemode (`#3344`) & Model Teaching (`#3401`)** | `server/src/codemode/`, `server/src/host/`, `server/src/prompts/`, `.agents/skills/rich-blocks/`, `ui/app/pages/chat/timeline/` | Per-call progressive events stream live in `Codemode` cards; `rich-blocks` skill + updated `ask_user` prompt contract active; golden tests (`server/src/runner/codemode_text_golden_test.zig`, `bench request: `) pass; chart hover tooltips & crosshairs verified in `rich_block_view.zig`. |
| **Slice 4: Utility Surfaces (`#3359`) & Status Bar Customizer (`#3360`)** | `ui/app/pages/settings/`, `ui/app/layouts/status/`, `ui/app/pages/usage/`, `ui/app/pages/profiler/` | Modal-first Settings/Usage/Profiler with 1-click Expand↔Pop and `utility_surface` setting; WYSIWYG 3-zone Status Bar customizer with 5 presets + bidirectional template editor synced to `status_format.zig`. |
| **Slice 5: Workflows Wire RPCs & Studio (`#3400`)** | `server/src/host/`, `server/src/workflow/`, `ui/client/wire.zig`, `ui/app/pages/workflows/`, `docs/wire.md` | All 6 workflow RPCs + `WorkflowGraphSnapshot` implemented and documented in `docs/wire.md`; user can discover, author/validate `.zon`, launch directly, approve gates, pause/resume/cancel, and inspect stage transcripts entirely from the GUI. |

### Global Release Gate Checklist
- Every user flow in the QA matrix (`F-01` through `F-14`: Startup/Grammars, Hub, Sidebar/Subagents/Pins, Composer, `@` Mentions/Chips, Steer/Queue/Multi-session, Timeline/Progressive Codemode/Charts, Inline Diff/Code Comments, Status Strip, Right Dock, Utility Surfaces/15 Settings tabs, Workflows/PRs/Issues/`/btw`, Command Palette/Keyboard/A11y/3 Themes, Error Recovery/Persistence) passes in real headless GUI runs (`YMIR_HEADLESS_REAL=1`).
- `zig build verify_table -Dbase=<base>`, `zig build doc_check`, `zig build titan_index`, `zig build diff_lint -Dbase=<base>`, and full test suite pass once at merge into `main`.
