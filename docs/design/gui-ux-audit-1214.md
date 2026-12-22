# Ymir Zig GUI — UI/UX & Feature-Completeness Audit

Scope: `ui/ymui/`, `ui/app/`, `ui/gui/` compared against `previous native GUI (`src/gui/`)` and desktop UI/UX fundamentals.  
*Excluded from P0–P2 specs (already in flight): diff scrollbar drag, prompt wheel+scrollbar, retry banner above `...`, mic HUD inline layout, code fence header spacing, `SKILL_BASELINE_SQL` prefilter.*

---

## 1. Design System & Visual Polish Gaps

| Area | Location | Defect |
|---|---|---|
| **Bordered keycap/chip padding** | [key_hint.zig](ui/ymui/kit/key_hint.zig#L40-L48) | Uses `.padding_x = .xs` (2 px) with `.overlay_border = true` (1 px border drawn inside), leaving 1 px clearance between the border and monospace glyphs. |
| **Duplicate keycap implementation** | [settings_keyboard.zig](ui/app/pages/settings/settings_keyboard.zig#L106-L114) | Re-implements a bespoke `keycap()` with `.bg(.input)`, `.border(.hairline)`, `.px(.sm)` instead of sharing `kit/KeyHint` (`.bg(.raised)`, `.border(.thin)`, `.padding_x = .xs`). |
| **Pill badge horizontal crowding** | [badge.zig](ui/ymui/kit/badge.zig#L57-L66), [tag.zig](ui/ymui/kit/tag.zig#L160-L173) | `Badge` combines `.radius = .pill` (16 px) on an 18 px control with `.padding_x = .sm` (4 px), causing text to crowd the semicircular end-caps. `Tag` also uses `.sm` (4 px) with `.overlay_border = true` (3 px inner clearance) and `.gap = .xs` (2 px) to its close button. |
| **Button icon-to-label gap & compact padding** | [button.zig](ui/ymui/kit/button.zig#L196-L222) | `.compact` (18 px) and `.default` (22 px) buttons use `control_pad = .sm` (4 px) and `.gap = .xs` (2 px) between leading icon and text, making icon+label buttons visually cramped. |
| **Density-dependent field radius** | [metrics.zig](ui/ymui/metrics.zig#L306), [metrics.zig](ui/ymui/metrics.zig#L336-L339) | `Radius.field` converts 4 physical px via `pixel_padding(4)` (= 2 logical px on 2× displays), whereas `.chip` (`4 * scale`), `.checkbox` (`3 * scale`), and `.round` (`6 * scale`) scale in logical px. |
| **Style state & radius token drift** | [style.zig](ui/ymui/style.zig#L207-L263), [style.zig](ui/ymui/style.zig#L273-L316) | (a) `.input` has no `.hover` border feedback; (b) `.chip` has no `.active` pressed state; (c) `.check` uses `.radius = .chip` (4 px) instead of the defined `.checkbox` (3 px); (d) `.toggle_track_look` uses `.bubble` (10 px) instead of `.pill`; (e) `.danger` disabled text uses `.muted` at 50% opacity (`text_opacity = 128`), dropping contrast on dark themes. |
| **Markdown table presentation** | [markdown.zig](ui/ymui/kit/markdown.zig#L1086-L1180), [markdown.zig](ui/ymui/kit/markdown.zig#L3120-L3196) | (a) Header row has no distinct fill tint (identical `.surface` as body); (b) header cells render raw text with `.bold` instead of calling `draw_inline`, so inline `` `code` `` in headers displays literal backticks; (c) cells add `TABLE_PAD_X` only on the left (no right padding before `overflow_x_hidden()`); (d) floating copy bar (`draw_table_copy_bar`) has flat `.surface` fill with no border/radius and obscures the rightmost header cell on hover; (e) wide tables have no horizontal scroll wrapper. |
| **Tight `.xs` card padding** | [diff_body.zig](ui/app/pages/diff/diff_body.zig#L681), [diff_find.zig](ui/app/pages/diff/diff_find.zig#L256) | Selection comment card (`draw_selection_card`) and diff find bar use `.padding = .xs` (2 px), leaving borders tight against inner controls. |

---

## 2. Scroll & Pointer / Keyboard Interaction Gaps

1. **Files viewer vertical scrollbar shadowed by text selection (P0)** — [files_view.zig](ui/app/pages/files/files_view.zig#L892-L941): `files.body.input_file(ctx, list, ...)` runs at L892 on the full `list` rect (including `vbar_gutter`) and consumes left-mouse press before `VerticalBar.drag` runs at L938. Clicking/dragging the vertical scrollbar starts text selection instead of scrolling.
2. **Markdown Document code fence horizontal scrollbar non-draggable & conflicts with selection (P0)** — [markdown.zig](ui/ymui/kit/markdown.zig#L2960-L3083): `draw_doc_fence` (used by `MarkdownPreview`, `PlanView`, `PlanPopup`, `RichBlockView`) draws `OverlayBar` (`code_hbar`) at L3081, but **never calls `OverlayBar.drag(...)`** and **never calls `doc.selection.add_skip(bar_id)`**. Dragging the thumb does nothing and initiates text selection.
3. **Multiline `kit/TextField` lacks vertical wheel scroll & scrollbar indicator (P1)** — [text_field.zig](ui/ymui/kit/text_field.zig#L711), [text_field.zig](ui/ymui/kit/text_field.zig#L1632): Only `scroll_x` exists for single-line fields. Multiline fields (settings inputs, dialog notes, ask-card custom answers, queue editor, diff comment boxes) cannot be scrolled with the mouse wheel and show no scrollbar when content exceeds field height.
4. **Inner container wheel scroll-chaining at boundaries (P1)** — [timeline_view.zig](ui/app/pages/chat/timeline/timeline_view.zig#L2049-L2053) (`scroll_outputs`) and [ScrollArea.zig](ui/ymui/kit/ScrollArea.zig#L277-L285): When an inner tool-output box or nested `ScrollArea` reaches its top or bottom bound, it leaves the wheel event unhandled. Momentum scrolling immediately yanks the outer timeline/page away.
5. **No built-in overflow scroll in `kit/Dialog` or `kit/Popover` (P1)** — [dialog.zig](ui/ymui/kit/dialog.zig), [popover.zig](ui/ymui/kit/popover.zig): Neither primitive provides automatic vertical scroll or a scrollbar when body content exceeds viewport/modal height; callers that do not wrap manually clip silently on smaller windows.
6. **Kit `Split` divider hit target & cursor feedback (P2)** — [split.zig](ui/ymui/split.zig#L90), [split.zig](ui/ymui/split.zig#L140-L152): Unlike `frame_layout.zig` (which sets `ctx.extras.pointer = .resize_horizontal/.resize_vertical` and widens the grip), `ymui/split.zig` uses a 4 px divider hit target and never sets the resize pointer cursor on hover/drag.
7. **Option-held timestamp flash without hold debounce (P2)** — [timeline_view.zig](ui/app/pages/chat/timeline/timeline_view.zig#L8808-L8812): `ctx.mods.alt` immediately displays every message timestamp on any `Option+key` chord (e.g., `Option+Left`/`Option+Backspace`), whereas previous `app_msg_actions.odin` debounces by 400 ms (`ALT_TIMES_MS`) so quick editing chords never flicker timestamps.

---

## 3. Feature Parity & Completeness Gaps (Previous Native GUI vs Zig GUI)

| Feature | Previous Native GUI | Zig GUI Status | Gap |
|---|---|---|---|
| **Session "Export as Markdown"** | `app_session_export.odin` (90L) | [ctx_menu.zig](ui/app/layouts/overlays/ctx_menu.zig#L336-L337) emits `.export_session` | **Dead UI**: menu item is shown in GUI with tooltip, but `.export_session` is handled nowhere in `ui/app/` or `ui/gui/` (only `ui/tui/app.zig`). |
| **Composer context menu Attach / Dictate** | `app_field_menu.odin` + `app_attach.odin` + `app_mic.odin` | [field_menu.zig](ui/app/layouts/overlays/field_menu.zig#L175) | **Dead/disabled UI**: `.attach` and `.dictate` are permanently disabled (`unreachable`), despite both image attachment and dictation being implemented in GUI. |
| **Dictation shortcut & push-to-talk (`⌘⇧D`)** | `app_mic.odin` (`MIC_HOLD_MS = 400`) | [settings_keyboard.zig](ui/app/pages/settings/settings_keyboard.zig#L51), [ctx_menu.zig](ui/app/layouts/overlays/ctx_menu.zig#L99), [app.zig](ui/app/app.zig#L8596) | **Unbound shortcut**: advertised in Keyboard settings and tooltip, but `⌘⇧D` is not bound anywhere; no push-to-talk hold-vs-tap state machine. |
| **Dictation streaming, warm model, & duration cap** | `app_mic.odin` (371L) | [Microphone.zig](ui/gui/Microphone.zig#L13), [Microphone.zig](ui/gui/Microphone.zig#L107-L118) | Hard 30 s sample buffer cap (`SAMPLES_MAX = 30 * RATE`); decodes only after stop (no live interim preview at composer caret); reloads local speech model from disk on every recording instead of keeping it warm for idle timeout. |
| **Per-session Files view persistence** | `app_panel_keep.odin` (`Panel_Keep`, `Screen_Keep`) | [app.zig](ui/app/app.zig#L828-L845) | `SessionPanelKeep.FileKeep` only stores `{ len, bytes, shown }` (path + tab visibility). Switching sessions loses Files viewer vertical/horizontal scroll offset, active line, find query, and tree fold state. |
| **Cross-session message deep links** | `app_msg_actions.odin:22` (`ymir://session/<id>#<entry>`) | [timeline_view.zig](ui/app/pages/chat/timeline/timeline_view.zig#L8855-L8858) | `Copy link` generates `ymir://message/<id>` without the session ID, so links cannot resolve across sessions. |
| **Opt-in Update Check runner** | `app_update.odin` (75L) | [SettingsPages.zig](ui/app/pages/settings/SettingsPages.zig#L900), [state_bridge.zig](ui/gui/state_bridge.zig#L162) | Setting toggle and `update_url` are persisted, but no background check runner exists in `ui/gui/` (toggle is a no-op). |
| **Session Profiler & Audit modal** | `app_profiler.odin` (1238L) | [state.zig](ui/app/state/state.zig#L195) (`profiler_live` dead field), [popup_test.zig](ui/app/layouts/overlays/popup_test.zig#L2450) | Completely absent from `status_more` / `ui/app/`: no run/turn timeline lanes, context-growth chart, per-tool stats, or cache-break / repeat-read audit tab. |
| **Scratch folder size warning** | `app_scratch.odin` (77L) | None in `ui/gui/` | No periodic background check of project `.ymir/local/tmp/` against threshold (`2 GiB`) with one-shot warning toast. |
| **Diff intraline highlights / side-by-side mode** | `app_diff.odin` / desktop diff fundamentals | [diff_view.zig](ui/app/pages/diff/diff_view.zig) | Unified diff only; no intraline/word-level change highlight spans or optional side-by-side split view toggle. |

*(Verified as already at parity in Zig GUI: "New since HH:MM" unseen divider, per-session diff/git panel keep, message footer Copy + Copy turn as Markdown + Retry + Fork, Markdown table CSV/MD copy, file reveal & indent guides, usage page, warm sessions, terminal tabs, subagent tabs/diffs, theme presets.)*

---

## 4. Prioritized Implementation Specs

### P0 — Broken Interactions & Dead Visible Controls

#### P0.1 — Fix Files Viewer Vertical Scrollbar Drag-vs-Selection Conflict
- **Target**: [ui/app/pages/files/files_view.zig](ui/app/pages/files/files_view.zig#L866-L945)
- **Behavior**: Run `ymui.scroll.VerticalBar.drag(&files.vbar_grab, ctx, vbar_id, visible, &vbar)` **before** `files.body.input_file(ctx, list, ...)` (right after `OverlayBar.drag` at L886), and restrict `files.body.input_file` hit-testing to `hbar_box` (which already subtracts `vbar_gutter`) so pointer presses inside the vertical scrollbar gutter never initiate text selection.
- **Invariants**: Left-press on `vbar_id` captures `vbar_id` and consumes the event; left-drag on `vbar_id` updates `files.body.first` clamped to `0 .. count -| visible_rows` without mutating `files.body.selection`.
- **Edge cases**: Small files (`count <= visible_rows`, `vbar_gutter == 0`); dragging pointer horizontally out of the gutter while captured must stay captured until mouse release; find bar overlay above `list` still takes precedence.
- **QA**: Add unit test in `files_view.zig` pressing & dragging `file_vbar` thumb and asserting `files.body.first > 0` and `files.body.selection.empty()`.

#### P0.2 — Wire Horizontal Scrollbar Drag & Selection-Skip in `kit.Markdown.Document` Code Fences
- **Target**: [ui/ymui/kit/markdown.zig](ui/ymui/kit/markdown.zig#L2955-L3086)
- **Behavior**:
  1. Add `hbar_grab: f32 = 0` field to `Document` (or per-doc drag state).
  2. In `draw_doc_fence`, when `!wrapped` and `card_target` is non-null, call `doc.selection.add_skip(bar_id)` and `OverlayBar.drag(&doc.hbar_grab, ctx, bar_id, target.box, &hbar)` **before** emitting code line selection runs, writing the clamped `hbar.offset` back to `gop.value_ptr.offset`.
- **Invariants**: Dragging `code_hbar` in `PlanView`, `PlanPopup`, `MarkdownPreview`, or `RichBlockView` scrolls the fence horizontally without creating or clearing document text selection.
- **Edge cases**: Multiple unwrapped code fences in one document (each fence's `bar_id` is scoped under its `card` id, so `ctx.capture == bar_id` isolates drags cleanly); toggling wrap removes `doc.code_scrolls` entry and releases capture.
- **QA**: Unit test in `markdown_preview_test.zig` or `plan_view_test.zig`: render an unwrapped wide code fence, drag `code_hbar` right by 40 px, assert `scroll.offset > 0` and empty selection.

#### P0.3 — Wire Dead UI Controls: Session "Export as Markdown" & Composer Context Menu "Attach / Dictate"
- **Targets**: [ui/app/app.zig](ui/app/app.zig), [ui/gui/main.zig](ui/gui/main.zig), [ui/app/layouts/overlays/field_menu.zig](ui/app/layouts/overlays/field_menu.zig#L155-L185), [ui/app/pages/chat/composer/composer.zig](ui/app/pages/chat/composer/composer.zig)
- **Behavior**:
  1. Handle `ctx_menu.Action.export_session` in `App`: emit an export intent with the targeted `session_id`; `ui/gui/main.zig` writes `<Downloads or state_dir>/ymir-session-<id>.md` using the existing transcript/markdown serializer and pushes a success toast with path (or error toast on failure).
  2. In `field_menu.zig`, enable `.attach` when image attachments are supported (`pixel` mode) and `.dictate` when `composer.voice != .off`; return explicit action flags to `composer.zig` / `App` that trigger the file-picker attachment flow and `composer.mic_clicked = true` respectively.
- **Invariants**: No visible, enabled context-menu item may be a no-op; `.dictate` disables only when `composer.voice == .off` or currently transcribing.
- **QA**: Update `field_menu_test.zig` to verify `.attach` and `.dictate` fire their intents; add headless test clicking `Export as Markdown` on a session row and asserting toast + written `.md` file.

#### P0.4 — Bind Advertised `⌘⇧D` Dictation Shortcut (Tap-to-Toggle + Hold-to-Talk)
- **Targets**: [ui/app/app.zig](ui/app/app.zig#L8589-L8605), [ui/app/pages/chat/composer/composer.zig](ui/app/pages/chat/composer/composer.zig), [ui/gui/window.zig](ui/gui/window.zig) (key-release propagation if not already forwarded)
- **Behavior**:
  1. Match `Cmd+Shift+D` (`key.mods.is_command() and key.mods.shift and (codepoint == 'd' or codepoint == 'D')`) on press (ignoring key repeat): if `voice == .idle`, set `mic_clicked = true` and record `mic_key_down_ms = ctx.now_ms`; if `voice == .recording`, stop recording (`mic_clicked = true`).
  2. On key release of `D` (or modifier release while `mic_key_down_ms != 0`): if `ctx.now_ms - mic_key_down_ms >= 400` and `voice == .recording`, stop recording (push-to-talk); if `< 400`, keep recording (tap-to-toggle). Clear `mic_key_down_ms = 0`.
- **Invariants**: `⌘D` (without Shift) continues to toggle the right panel; `⌘⇧D` never triggers right-panel toggle; key auto-repeat never stops a held push-to-talk recording.
- **QA**: Unit test covering tap (`< 400 ms` keeps recording), second tap (stops), and hold (`>= 400 ms` release stops).

---

### P1 — Core UX, Visual Polish, & Parity Gaps

#### P1.1 — Markdown Table Visual & Inline-Formatting Overhaul
- **Target**: [ui/ymui/kit/markdown.zig](ui/ymui/kit/markdown.zig#L1086-L1185), [ui/ymui/kit/markdown.zig](ui/ymui/kit/markdown.zig#L3088-L3210)
- **Behavior**:
  1. Give the header row (`head == true`) a distinct `.raised` background fill and a subtle bottom divider rule.
  2. Render header cells through `draw_inline_role(..., .bold, ...)` instead of raw text labels so `` `inline code` ``, links, and formatting render cleanly in table headers.
  3. Add symmetric right-side `Gap.w(rich.TABLE_PAD_X * scale)` (or `padding_x` on `cell_box`) so text/chips never kiss the vertical grid rule.
  4. Style `draw_table_copy_bar` as a floating pill/chip cluster (`.bg(.raised)`, `.border(.thin)`, `.radius(.chip)`, inset by `sm`) and shift it clear of header text or fade behind it on hover.
  5. When `grid.total > available_width`, wrap the table card in a horizontally scrollable container with `OverlayBar` (`table_hbar`, with `doc.selection.add_skip` + `OverlayBar.drag`).
- **QA**: Visual capture + layout test verifying header `` `code` `` renders as a code chip (no raw backticks), header row fill differs from body row fill, and wide 8-column table scrolls horizontally without crushing columns.

#### P1.2 — Multiline `kit/TextField` Vertical Wheel Scrolling & Scrollbar
- **Target**: [ui/ymui/kit/text_field.zig](ui/ymui/kit/text_field.zig)
- **Behavior**:
  1. Add `scroll_y: f32 = 0` and `vbar_grab: f32 = 0` to `EditState`.
  2. When `options.multiline` and `content_height > view_height`:
     - Handle vertical wheel events over the field rect (`wheel_pixels`), consuming the event while scrolling (and at boundaries per P1.3).
     - Auto-scroll `scroll_y` to keep the caret line visible on typing, arrow navigation, and paste.
     - Draw `ymui.scroll.VerticalBar` on the right edge (reserving gutter width from text wrap width) and run `VerticalBar.drag` before text-selection mouse press.
- **Invariants**: Single-line fields (`multiline == false`) retain existing `scroll_x` behavior unchanged.
- **QA**: Unit test in `text_field_test.zig`: 20-line text in a 5-line multiline field scrolls via wheel and scrollbar drag, caret typing at line 20 keeps line 20 inside clip rect.

#### P1.3 — Prevent Inner Wheel Scroll-Chaining at Boundaries
- **Targets**: [ui/app/pages/chat/timeline/timeline_view.zig](ui/app/pages/chat/timeline/timeline_view.zig#L2024-L2063), [ui/ymui/kit/ScrollArea.zig](ui/ymui/kit/ScrollArea.zig#L274-L285)
- **Behavior**:
  1. Add a short momentum-latch (`last_scroll_ms: u64`, e.g., 250 ms) on inner scroll containers (`OutputScroll` and `ScrollArea.State`).
  2. When a wheel event arrives over an inner container that has overflow (`hidden > 0` / `limit > 0`) and is already at its boundary: if `ctx.now_ms - last_scroll_ms < 250`, **consume the event** (`ctx.handle(event)`) instead of chaining to the outer container. Only after a pause (`>= 250 ms`) without inner movement does a fresh wheel gesture chain outward.
- **Invariants**: Scrolling inside a tool output box or nested `ScrollArea` never accidentally scrolls the outer timeline during trackpad inertia; a deliberate new scroll after pausing still scrolls the outer timeline.
- **QA**: Unit test sending consecutive wheel-down events past the bottom of an `OutputBox` within 50 ms and asserting the outer timeline scroll offset remains unchanged; sending another wheel-down after `+300 ms` scrolls the outer timeline.

#### P1.4 — Design-System Token Cleanup (Chips, Keycaps, Buttons, Style States)
- **Targets**: [ui/ymui/kit/key_hint.zig](ui/ymui/kit/key_hint.zig), [ui/app/pages/settings/settings_keyboard.zig](ui/app/pages/settings/settings_keyboard.zig), [ui/ymui/kit/badge.zig](ui/ymui/kit/badge.zig), [ui/ymui/kit/tag.zig](ui/ymui/kit/tag.zig), [ui/ymui/kit/button.zig](ui/ymui/kit/button.zig), [ui/ymui/style.zig](ui/ymui/style.zig), [ui/ymui/metrics.zig](ui/ymui/metrics.zig)
- **Behavior**:
  1. `KeyHint`: change `.padding_x` from `.xs` (2 px) to `.sm` (4 px) in pixel mode; replace bespoke `keycap()` in `settings_keyboard.zig` with `kit.KeyHint`.
  2. `Badge` (`.pill`): change `.padding_x` from `.sm` (4 px) to `.md` (8 px) so text clears the rounded end-caps; `Tag`: change `.padding_x` to `.md` (or `.toolbar_pad` = 6 px) and `.gap` to `.sm` (4 px).
  3. `Button`: change icon-to-label `.gap` from `.xs` (2 px) to `.sm` (4 px) and `.default` `control_pad` to `.toolbar_pad` (6 px).
  4. `style.zig`: add `.hover = .{ .border = .border_focus }` to `.input`; add `.active = .{ .fill = .selection }` to `.chip`; change `.check.radius` to `.checkbox`; change `.toggle_track_look.radius` to `.pill`; raise `.danger` disabled text opacity from `128` to `180` (or `.faint` at full opacity).
  5. `metrics.zig`: scale `Radius.field` as `4 * scale` in logical pixels (matching `.chip`) rather than `pixel_padding(4)`.
- **QA**: Run `zig build check`, `ui/ymui` gallery & style tests, and headless visual snapshots for Settings -> Keyboard, Status bar chips, and Components gallery.

#### P1.5 — Per-Session Persistence for Files View State
- **Targets**: [ui/app/app.zig](ui/app/app.zig#L828-L845), [ui/app/pages/files/files_view.zig](ui/app/pages/files/files_view.zig)
- **Behavior**: Extend `SessionPanelKeep.FileKeep` to store `first_row: u32`, `scroll_x: f32`, `active_line: ?u32`, `find_shown: bool`, and `find_query` (bounded buffer). Save on `save_session_panel_keep()` and restore on `restore_session_panel_keep()` when the restored file matches.
- **Invariants**: Switching from Session A (viewing `foo.zig` at line 420) to Session B and back to Session A restores `foo.zig` at line 420 and its horizontal scroll offset.
- **QA**: Add test in `subagent_tab_test.zig` (alongside existing session panel keep tests) asserting `files.body.first` and `files.scroll_x` round-trip across session switches.

#### P1.6 — Overflow Scrolling in `kit/Dialog` and `kit/Popover`
- **Targets**: [ui/ymui/kit/dialog.zig](ui/ymui/kit/dialog.zig), [ui/ymui/kit/popover.zig](ui/ymui/kit/popover.zig)
- **Behavior**: Add an opt-in (default-on for `Dialog` body) scrollable body viewport capped to `modal_max.height` minus header/footer chrome (clamped to `window.height - 2 * xxl`), displaying a `VerticalBar` and handling wheel/key scroll only when content exceeds available height.
- **QA**: Test rendering a `Dialog` with tall body in a 640×480 frame: header and footer remain pinned and clickable, body scrolls via wheel and scrollbar.

---

### P2 — Feature Completeness & Polish

#### P2.1 — Dictation Engine Lifecycle, Live Preview, & Uncapped Recording
- **Targets**: [ui/gui/Microphone.zig](ui/gui/Microphone.zig), [ui/gui/sherpa.zig](ui/gui/sherpa.zig), [ui/app/pages/chat/composer/composer.zig](ui/app/pages/chat/composer/composer.zig)
- **Behavior**:
  1. Replace the fixed 30 s `SAMPLES_MAX` cap with a growable ring/list bounded at 5 minutes (with a soft warning toast at 4:45).
  2. Cache the loaded local speech recognizer instance across recordings with a 10-minute idle unload timer so repeated dictations start without model-load latency.
  3. Stream periodic interim transcript snapshots into `composer` as faint ghost text at the caret while recording, committing final text as a single undoable insert on stop.
- **QA**: Mock-audio unit test verifying >30 s recording succeeds, second recording skips model reload, and interim text clears cleanly on Escape cancel.

#### P2.2 — Session Profiler & Audit Modal
- **Targets**: New `ui/app/pages/profiler/profiler_view.zig`, wired into [ui/app/layouts/status/status_more.zig](ui/app/layouts/status/status_more.zig) and [ui/app/app.zig](ui/app/app.zig)
- **Behavior**: Implement the read-only Profiler modal (matching `state.profiler_live` already in [state.zig](ui/app/state/state.zig#L195)):
  - Summary KPIs + turn range brush strip.
  - Zoomable/pannable lane timeline (main run + nested subagent runs, tool call zones, plan markers).
  - Context-tokens-over-time plot and per-tool / per-run statistics table.
  - Audit tab highlighting cache breaks, context growth spikes, repeated file reads, and zero-progress turns.
- **QA**: Headless fixture test opening Profiler from `...` bar, switching between Timeline and Audit tabs, and verifying Refresh + Escape close.

#### P2.3 — Cross-Session Deep Links, Option-Hold Debounce, & `Split` Cursor Polish
- **Targets**: [ui/app/pages/chat/timeline/timeline_view.zig](ui/app/pages/chat/timeline/timeline_view.zig#L8808-L8865), [ui/ymui/split.zig](ui/ymui/split.zig#L90-L152)
- **Behavior**:
  1. Format `Copy link` as `ymir://session/<session_id>#<entry_id>` when a session ID is active, and support jumping to `#<entry_id>` when opening a session link.
  2. Track `alt_held_since_ms` in `timeline_view.zig` and reveal all message timestamps only after `Option` is held continuously for `>= 400 ms` without another key press.
  3. In `ymui/split.zig`, widen the interactive hit target to `8 * scale` (while keeping the visual rule 1–2 px) and set `ctx.extras.pointer = if (horizontal) .resize_horizontal else .resize_vertical` on hover/drag.
- **QA**: Unit tests for link format, 400 ms debounce (no flash at 100 ms, shown at 450 ms), and `split.zig` pointer cursor state on hover.

#### P2.4 — Background Update Check & Scratch Directory Size Warning
- **Targets**: New `ui/gui/UpdateCheck.zig` and `ui/gui/ScratchWatch.zig`, wired into [ui/gui/main.zig](ui/gui/main.zig)
- **Behavior**:
  1. When `client_settings.update_check` is enabled and build version is not `"dev"`, perform one background check per run against `update_url` and emit an info toast if a newer version is available.
  2. Every 10 minutes on a background worker, check open projects' `.ymir/local/tmp/` size; when `>= 2 GiB`, emit a one-shot warning toast (re-armed only after size drops below threshold).
- **QA**: Unit tests with mock version payload (dev build skipped, newer version emits toast once) and temp directory size threshold test.

---

### Verification Note
- **Read-only audit**: no files were edited; compile/test steps were not executed because the working tree contains in-flight changes from another lane.