//! The timeline screen: the client's timeline model as text lines in a ymui scroll list. User
//! and agent messages show their text (agent text with the markdown subset of `markdown.zig`:
//! headings, list items, code blocks, inline code, bold text and links); a tool call, a
//! command or a file change is one line with its status, a nested call indented under its
//! parent, and Enter opens its output below it. A write, an edit or a codemode call with a patch
//! shows it right under its line: removed lines on red, added lines on green, hunk headers dim,
//! and for a script the path of each file before its lines; the first
//! `PATCH_LINES_COLLAPSED` lines until Enter. A nested call under a parent that shows the patch
//! shows no diff of its own. An edit call with no patch (an older server) and a file change
//! show their diff the same way, the first `BLOCK_LINES_COLLAPSED` lines until Enter. A closed
//! codemode or bash call shows its input's first line and "+N lines" for the others; open, the
//! whole input is a code block with Copy and Wrap. The code spans the server sends for a text (a
//! script, a read's output, a patch, a fenced code block) color its parts in the theme's
//! colors of their roles; a text with no spans shows plain.
//!
//! The lines of each row are cached, keyed by the row's revision in the timeline, its open state,
//! whether its parent shows the patch, the width and the measure's generation (a new density or
//! font measures the same text to another width). The timeline's change log names the rows
//! that changed, so a frame lays out only those rows (a streamed delta shows in the next frame),
//! and a sum of the line counts of the rows before each row maps the scroll offset to its row:
//! a frame with no change draws only the rows in view, whatever the length of the timeline.
//!
//! Message text, markdown paragraphs, headings and list items, and an agent's error wrap at
//! spaces to the timeline's width (`ymui.text_wrap`); a list item's later lines hang under its
//! text. Code blocks, diffs, scripts and tool output do not wrap: a line wider than the
//! timeline is cut at its edge, so columns stay in place and a line stays one line. Left and
//! Right move these lines of the cursor's row sideways by `SHIFT_STEP_COLUMNS` when the frame
//! draws them (the cached lines do not change); a view starts at a grapheme, and the offset
//! stops when the longest of them in view ends at the edge. Another row under the cursor starts
//! at the left again. A width change wraps every message again. `c` copies the text of the
//! cursor's row, without the breaks of the wrap.
//! The sideways wheel over the list (a horizontal wheel, a trackpad swipe, Shift with the
//! wheel) moves these lines too: a wheel unit is one Left or Right.
//!
//! The pointer: a press on a line puts the cursor on its row; a press on a tool row's line, on
//! or on its chevron, or a double press on its other lines, opens or closes the row's output;
//! a press on the count of a diff's hidden lines shows them, and the row stays closed. The wheel scrolls the list.

const std = @import("std");
const titan = @import("titan");
const kit = titan.components;
const elements = titan.elements;
const Element = elements.Element;
const div = elements.div;
const ymir_client = @import("ymir_client");
const app_file = @import("../../../app.zig");
const Images = @import("../../../services/Images.zig");
const ImagePipeline = @import("../../../services/ImagePipeline.zig");
const mermaid = @import("mermaid.zig");
const diff_view = @import("../../diff/diff_view.zig");
const DiffView = diff_view.DiffView;
const mention_file = @import("../composer/mention.zig");
const plan_view = @import("../../plan/plan_view.zig");
const Spacing = @import("../../../layouts/shell/spacing.zig");
const find_file = @import("timeline_find.zig");
const Marks = find_file.Marks;
const Selection = @import("timeline_selection.zig");
const SelectionPosition = Selection.Position;
pub const Find = find_file.Find;
const markdown = titan.markdown;
const PathCache = @import("../../../state/PathCache.zig");
const rich_block = @import("rich_block.zig");
const rich_view = @import("rich_block_view.zig");
const ask = @import("../ask/ask.zig");
const prompt_footer = @import("../composer/prompt_footer.zig");
const turn_card = @import("turn_card.zig");
const turn_fold = @import("turn_fold.zig");
const tool_row = @import("tool_row.zig");
const timeline_layout = @import("timeline_layout.zig");
const timeline_rail = @import("timeline_rail.zig");
const inline_diff_comment = @import("inline_diff_comment.zig");
pub const ChatWidthMode = timeline_layout.ChatWidthMode;
pub const InlineDiffCommentEvent = inline_diff_comment.CommentEvent;
pub const InboxAction = struct {
    row: u32,
    kind: kit.AgentInboxCard.Action,
};
const sidebar = @import("../../../layouts/sidebar/sidebar.zig");
const inline_chip = @import("../composer/inline_chip.zig");
const mention_chips = @import("../composer/mention_chips.zig");
const context_block = @import("../composer/context_block.zig");
const ctx_menu = @import("../../../layouts/overlays/ctx_menu.zig");
const builtin = @import("builtin");

const wire = ymir_client.wire;
const timeline_file = ymir_client.timeline;
const lua_format = ymir_client.lua_format;
const script_card = ymir_client.script_card;
const text_wrap = titan.text_wrap;
const Allocator = std.mem.Allocator;
const MeasureText = titan.context.MeasureText;
const Context = titan.Context;
const ColorToken = titan.command.ColorToken;
const Timeline = timeline_file.Timeline;
const RowView = timeline_file.RowView;
const CodeSpan = timeline_file.CodeSpan;
const CodeRole = titan.command.CodeRole;

/// The open scripts whose display the view keeps decoded; past this limit the older half is
/// evicted by `last_use` while keeping recently viewed and on-screen rows.
pub const LUA_DISPLAYS_MAX: u32 = 256;

/// Bounded capacity of cached markdown table grids; past this limit the older half is evicted by
/// `last_use` while keeping recently viewed and on-screen tables.
pub const GRIDS_CACHE_MAX: u32 = 512;

/// The code blocks whose sideways scroll the view keeps. Past it the older half goes by
/// `last_use`, blocks at their start first: they draw the same with no entry. A window shows a
/// few dozen blocks; the rest are blocks the user scrolled past.
pub const CODE_SCROLLS_MAX: u32 = 512;

/// The sessions whose seen row count the view keeps for the unseen divider; past it the least
/// recently seen session goes. One entry per opened session, so it covers months of work.
pub const SESSION_SEEN_MAX: u32 = 256;

/// The sideways scroll of a code block and its last draw (`View.next_cache_tick`).
pub const CodeScrollEntry = struct { scroll: markdown.CodeScroll = .{}, last_use: u64 = 0 };

/// The eviction order of a code scroll: blocks at their start before scrolled ones (they draw
/// the same with no entry), then the least recently drawn.
fn code_scroll_rank(entry: CodeScrollEntry) u64 {
    const scrolled_bit: u64 = 1 << 63;
    assert(entry.last_use < scrolled_bit);
    const scrolled: u64 = if (entry.scroll.offset != 0) scrolled_bit else 0;
    return scrolled | entry.last_use;
}

/// A script as the view draws it, made once for each source and owned by the view.
const CopyPart = enum { row, code, output };
const CopyRequest = struct { row: u32, part: CopyPart };

/// The actions in the title rows of an open script, from left to right.
const ScriptAction = enum {
    wrap,
    copy,
    all,

    /// The label; `on`: the action is in effect, and its label names the way back.
    fn caption(action: ScriptAction, on: bool) []const u8 {
        return switch (action) {
            .wrap => if (on) "No wrap" else "Wrap",
            .copy => if (on) "Copied" else "Copy",
            .all => if (on) "Show less" else "Show all",
        };
    }
    /// In pixel mode, Wrap and Copy show icon-only (labels live in hover tooltips);
    /// Show all / Show less keeps its visible text label, and Copy briefly flashes "Copied".
    /// Cell mode (TUI) always keeps text labels.
    fn shows_caption(action: ScriptAction, pixel: bool, on: bool) bool {
        return !pixel or action == .all or (action == .copy and on);
    }

    fn icon(action: ScriptAction, on: bool) titan.command.Icon {
        return switch (action) {
            .wrap => .wrap,
            .copy => if (on) .check else .copy,
            .all => if (on) .chevron_up else .chevron_down,
        };
    }

    fn key_text(action: ScriptAction, section: Section) []const u8 {
        return switch (action) {
            .wrap => "W",
            .copy => if (section == .code) "S" else "C",
            .all => "A",
        };
    }

    /// The name for a tooltip and a screen reader: it says what the action acts on.
    fn name(action: ScriptAction, section: Section, on: bool) []const u8 {
        const code = section == .code;
        return switch (action) {
            .wrap => if (on) "Do not wrap code and output" else "Wrap code and output",
            .copy => if (code) "Copy code" else "Copy output",
            .all => if (on)
                (if (code) "Show less code" else "Show less output")
            else
                (if (code) "Show all code" else "Show all output"),
        };
    }

    fn tag(action: ScriptAction, section: Section) []const u8 {
        return switch (action) {
            .wrap => "output_wrap",
            .copy => if (section == .code) "code_copy" else "output_copy",
            .all => if (section == .code) "code_all" else "output_all",
        };
    }
};

const LuaShown = struct {
    script: lua_format.Script,
    /// The line of the source that the call's error names; 0: none.
    error_line: u32,
    /// The statement of that line, in each form.
    failed: std.enums.EnumArray(lua_format.Form, ?lua_format.Range),
    last_use: u64 = 0,

    fn deinit(shown: *LuaShown, gpa: Allocator) void {
        shown.script.deinit(gpa);
        shown.* = undefined;
    }
};
const Error = app_file.Error;
const KeyCommand = app_file.KeyCommand;
const assert = std.debug.assert;

/// The lines of one timeline, and of one row; more do not show.
pub const LINES_MAX: u32 = 1 << 20;
/// The bytes of one drawn line; a longer line shows its start.
pub const LINE_BYTES_MAX: u32 = 1024;
/// The drawn lines of one frame that tell how far their sideways scroll goes.
const WIDE_LINES_MAX: u32 = 128;
/// The block lines a closed tool row shows (an edit's diff); Enter shows the rest.
pub const BLOCK_LINES_COLLAPSED: u32 = 8;
/// The patch lines a closed tool row shows; Enter shows the rest.
pub const PATCH_LINES_COLLAPSED: u32 = 24;
/// The parts of one code line; the rest of the line is one plain part.
pub const CODE_PARTS_MAX: u32 = 64;
/// The inline parts of one markdown line; the rest of the line is one plain part. A line is a
/// whole paragraph, and a long answer has hundreds of code and bold spans in one.
pub const INLINE_SPANS_MAX: u32 = 1024;
/// The laid-out lines a session switch keeps for the next session; past it the switch frees
/// them, so a large session left for a small one does not stay resident. A line is about
/// 44 bytes: 16 Ki lines (about 700 KiB) hold a few hundred answers; a larger session grows
/// the list again as it lays out.
pub const VIEW_LINES_KEPT: u32 = 16 * 1024;
/// The per-row entries (`rows`, `line_starts`) a session switch keeps for the next session.
pub const VIEW_ROWS_KEPT: u32 = 1024;
/// The stale lines of the wrap cache before it starts again, if they are half of it.
pub const WRAP_STALE_MIN: u32 = 4096;
/// Visible rows laid out above and below the viewport on a width change or scroll into stale rows.
pub const WIDTH_OVERSCAN_ROWS: u32 = 8;
/// Offscreen stale-width rows settled per idle frame when no monotonic clock is present.
const WIDTH_SETTLE_BATCH: u32 = 16;
/// Viewport heights immediately below and above the current view settled before distant rows.
pub const TL_WARM_VIEWS: f32 = 2;
/// Per-frame time budget (in milliseconds) for offscreen margin and cache-fill work once the
/// visible viewport is covered.
pub const TL_FILL_MS: u64 = 4;
/// Per-frame offscreen fill budget in nanoseconds.
pub const TL_FILL_NS: u64 = TL_FILL_MS * std.time.ns_per_ms;
/// The bytes of a code block's Run command; a longer one does not run.
pub const RUN_BYTES_MAX: u32 = 4096;
/// The bytes `c` copies of a row; a longer text copies its start.
pub const COPY_BYTES_MAX: u32 = 1 << 18;
/// The columns one Left or Right moves the cursor row's blocks sideways.
pub const SHIFT_STEP_COLUMNS: u32 = 8;
/// The output lines an open script shows until Show all: the end of the output, as the
/// reference's box of TOOL_OUT_MAX_H (320 logical px, src/gui/app_tools.odin:24) starts at its
/// end; at the 20 px mono line that is 16 lines.
pub const OUTPUT_LINES_SHOWN: u32 = 16;
/// The `start` of the fence key that marks a script's output as copied.
const OUTPUT_COPY_START: u32 = std.math.maxInt(u32);
/// The `start` of the `code_scrolls` key of a tool's output: its sideways scroll.
const OUTPUT_SCROLL_START: u32 = std.math.maxInt(u32);
/// The output boxes of one frame that the wheel can scroll.
const OUTPUT_BOXES_MAX = 32;
/// Drawn `.work` and `.turn_fold` headers of one frame kept for direct hit-testing.
const FOLD_TARGETS_MAX = 64;
/// The wrapped lines of one table cell that show; a row is as tall as its tallest cell.
const TABLE_CELL_LINES_MAX = 64;

/// The body lines of a closed automatic notice part. reference: src/gui/app_notices.odin:73
const NOTICE_BODY_LINES = 3;

comptime {
    // `RowLines.notice_open` keeps one bit per part.
    std.debug.assert(timeline_layout.NOTICE_PARTS_MAX <= 32);
}

/// The x of a notice's header text and body after its icon: a Small line and the tool row
/// gap in pixels (logical 16 + 2), two cells in a terminal.
/// reference: src/gui/app_notices.odin:51 (x := left + lh + gap(a, .Tool_Row))
fn notice_indent(pixel_scale: f32) f32 {
    if (pixel_scale == 0) return 2;
    return (16 + 2) * pixel_scale;
}
/// Logical px that one notch of the sideways wheel moves a block (src/gui/app_input.odin:10).
const WHEEL_PX: f32 = 40;

/// How far the user scrolled a tall output up from its end, in lines (`.cell`) and continuous
/// pixels (`.pixel`); `hidden`: the lines above the shown ones at the end.
const OutputScroll = struct {
    back: u32 = 0,
    hidden: u32 = 0,
    back_px: f32 = 0,
    pitch: f32 = 0,
    peek: ?Line = null,

    fn sync_pitch(scroll: *OutputScroll, pitch: f32) void {
        if (pitch <= 0) return;
        const max_px = @as(f32, @floatFromInt(scroll.hidden)) * pitch;
        if (scroll.pitch <= 0) {
            scroll.back_px = @as(f32, @floatFromInt(scroll.back)) * pitch;
        } else if (scroll.pitch != pitch) {
            scroll.back_px *= pitch / scroll.pitch;
        }
        scroll.pitch = pitch;
        scroll.back_px = std.math.clamp(scroll.back_px, 0, max_px);
    }

    fn back_lines(scroll: OutputScroll, pitch: f32, density: f32) u32 {
        if (scroll.hidden == 0 or pitch <= 0 or scroll.pitch <= 0) return scroll.back;
        const max_px = @as(f32, @floatFromInt(scroll.hidden)) * pitch;
        const snapped = titan.scroll.snap_pixel(std.math.clamp(scroll.back_px, 0, max_px), density);
        const from_top = @max(@as(f32, 0), max_px - snapped);
        const raw_top: u32 = @intFromFloat(@floor(from_top / pitch));
        const top_line: u32 = @min(scroll.hidden, raw_top);
        return scroll.hidden - top_line;
    }

    fn sub_px(scroll: OutputScroll, pitch: f32, density: f32) f32 {
        if (scroll.hidden == 0 or pitch <= 0 or scroll.pitch <= 0) return 0;
        const max_px = @as(f32, @floatFromInt(scroll.hidden)) * pitch;
        const snapped = titan.scroll.snap_pixel(std.math.clamp(scroll.back_px, 0, max_px), density);
        const from_top = @max(@as(f32, 0), max_px - snapped);
        const top_line: f32 = @floatFromInt(scroll.hidden - scroll.back);
        const residual = from_top - top_line * pitch;
        if (residual <= 0 or residual >= pitch) return 0;
        return titan.scroll.snap_pixel(residual, density);
    }
};
const OutputBox = struct {
    id: titan.Id,
    thumb: titan.Id,
    row: u32,
    // A Script's last nested call owns the cached lines for the Script output.
    cache_row: u32,
};
const FoldTarget = struct {
    id: titan.Id,
    row: u32,
    kind: enum(u8) { work, turn_fold },
};
const OUTPUT_TRACK_INSET: f32 = 4;

/// A part of an open script row after its code (lessons 126 and 132).
/// The parts of an open script, and the named result of another tool.
/// `files`, `commands` and `returned` are the lines of the summary of a script; `raw` is the
/// button that shows its code and its output.
pub const Section = enum(u8) { calls, code, output, result, files, commands, returned, raw };

pub const LineKind = enum(u8) {
    /// The space before a message.
    blank,
    user,
    text,
    code,
    /// A markdown heading or list item of an agent message.
    heading,
    list,
    rule,
    language,
    quote,
    table_head,
    table_body,
    rich_block,
    rich_failure,
    mermaid_diagram,
    work,
    /// The one line of a tool call, a command or a file change.
    tool,
    /// A line of an open call's output.
    output,
    /// The first line of another item (reasoning, a notice, mail).
    note,
    /// An agent message's error.
    failure,
    /// A line of a diff block: `+`, `-`, or another line (a unified diff's header or context).
    diff_add,
    diff_remove,
    diff_context,
    /// A hunk header or a `\` note of a patch.
    diff_meta,
    /// The path of a file of a script's patch.
    patch_path,
    /// Header bar above a multi-file bulk inline diff (`.cm-bulk-bar`, `HTML 14988-15036`).
    bulk_diff_bar,
    /// How many block lines a closed row hides, in `len`.
    more,
    /// The head of the card at the end of a turn that changed files (`turn_card`).
    card_head,
    /// A row of that card's folder tree: the node at `start`.
    card_node,
    /// The title of a section of an open script (`Line.section`; the call count in `len`).
    section,
    /// The line of a call of a script: a dot in the color of its state, its verb and subject.
    nested,
    /// Copy, Show all and Wrap under a tool's output (`len` 1: the output is longer than it
    /// shows).
    output_bar,
    /// A tool's empty output.
    no_output,
    /// The last output line of a folded running tool.
    last_line,
    /// Transient live progress status line of a running tool (`tool_execution_status`).
    tool_status,
    /// Why a closed script failed, in one line.
    script_reason,
    /// A line of the statement that failed, under the reason of a closed script.
    script_code,
    /// A question line of an expanded `ask_user` row (`ask_pairs_block`).
    ask_question,
    /// An answer line of an expanded `ask_user` row (`ask_pairs_block`).
    ask_answer,
    /// Under a cut part of an open script, the button that shows its rest: the earlier calls, or
    /// the other lines of the code (`Line.section`).
    section_rest,
    /// Stepped fold buttons under a long user bubble (`Show less` / `Show more` / full).
    user_fold,
    /// Compact automatic notice / mail row (`x-ymir/notice`): the icon and header of a part.
    auto_notice,
    /// A wrapped line of a notice part's body: its piece of the parsed body.
    auto_notice_body,
    /// "Show more" / "Show less" under a notice part's body longer than `NOTICE_BODY_LINES`.
    auto_notice_more,
    /// Expandable raw error details under a condensed notice row (`Details` / `Hide details`).
    notice_details,
    /// Finished-turn fold header above the turn's final answer (`Show Work · <dur>`).
    turn_fold,
    /// Settled turn with only a blank assistant reply (`(empty response)`).
    empty_response,
};

/// A line: its row, and its part of the row's body (of its extra for `failure`, of its block
/// for a block line).
pub const Line = struct {
    row: u32,
    kind: LineKind,
    start: u32 = 0,
    len: u32 = 0,
    /// The first line of its row.
    first: bool = false,
    /// A part of the row's patch, not of its block.
    patch: bool = false,
    /// A `language` or `code` line of an open tool row's input (`input_of`), not of its body.
    input: bool = false,
    /// An input line sliced from the script's layout (`View.lua_displays`).
    display: bool = false,
    /// A wrapped line (`user`, `text`, `heading`, `list`, `failure`): its piece of the
    /// line's content (the text, the heading's text, or the list item's text after its
    /// marker), as offsets in the content.
    piece_start: u32 = 0,
    piece_end: u32 = 0,
    /// A wrapped line after the first piece of its line.
    continued: bool = false,
    /// The last line of a script's preview, when the statement goes on after it; or a section of
    /// an open script that has more lines than its limit.
    more: bool = false,
    /// A pixel-mode user bubble's `cite_chip` row replacing the first `> ...` blockquote.
    cite: bool = false,
    /// A pixel-mode user bubble's line that shows a chip: it takes `chip_line`.
    chip: bool = false,
    heading_level: u8 = 0,
    section: Section = .calls,
    fence_icon: titan.command.FileIcon = .default,
    cell_width: f32 = 0,
    /// A table row in pixels: the lines of its tallest wrapped cell.
    table_lines: u16 = 0,
    table_columns: u8 = 0,
    /// Source offset of the opening fence or the table header.
    block_start: u32 = 0,
    rich: union(enum) {
        none,
        block: struct { info: rich_block.Info, index: u8 },
        failure: struct { info: rich_block.Info, reason: rich_block.Reason },
    } = .none,
};

/// What the wrap of a message needs.
pub const Layout = struct {
    measure: MeasureText,
    /// The width of the timeline in the frame's unit.
    width: f32,
    /// The width of the mark of a user line and the gap after it.
    user_mark: f32,
    pixel_scale: f32 = 0,
    density: f32 = 1,
    /// The project folder: the card paths are relative to it.
    root: []const u8 = "",
    /// Default output wrap setting (`settings.wrap_lines`); per-row toggles override it.
    wrap_lines: bool = false,
    /// Pixel body line height and vertical inner bubble edge for stepped user message folding.
    body_line: f32 = 21.5,
    chip_line: f32 = 24,
    bubble_inner: f32 = 8,
    /// The answers of `x-ymir/fs/exists`: a path span is a file chip only when its file
    /// exists. Null: every path span is a file chip.
    paths: ?*const PathCache = null,
    /// `DrawOptions.live`.
    live: bool = false,
    /// Pixel metrics for enhanced code block line-number gutter wrapping.
    gutter_space_md: f32 = 0,
    gutter_gap_sm: f32 = 0,
};

/// The cached lines of a row: `count` lines from `start` of `View.cached`, and what they come
/// from. A row lays out again when one of these changes.
const RowLines = struct {
    /// The row's revision in the timeline.
    revision: u32 = 0,
    /// Width generation (`View.width_gen`) at which this row's lines were laid out.
    width_gen: u32 = 0,
    /// Monotonic cache tick when this row was last drawn or laid out.
    last_use: u64 = 0,
    rich_hash: ?u64 = null,
    fence_changed: bool = false,
    bubble_text_width: f32 = 0,
    start: u32 = 0,
    count: u32 = 0,
    /// The row's output shows.
    open: bool = false,
    /// A reasoning row: its open lines are a muted thought with no message footer.
    thought: bool = false,
    /// The parent row shows the patch: the row shows no diff.
    covered: bool = false,
    /// The row has a patch: its nested rows show no diff.
    patch: bool = false,
    /// The lines are set.
    laid: bool = false,
    foldable: bool = false,
    /// The row shows no lines: an assistant item with no prose between tool batches in the
    /// same turn, or a call of a script that the script does not list.
    empty_message: bool = false,
    empty_response: bool = false,
    /// A user message steered into the running turn: a "Steer" tag over its bubble.
    steer: bool = false,
    /// A user message with attached images and no inline "[Image #n]" marker: chips over it.
    image_chips: bool = false,
    /// Stepped user fold state cached for this row.
    user_open: bool = false,
    /// The parts of an automatic notice that show their whole body, a bit per part.
    notice_open: u32 = 0,
    user_more: u8 = 0,
    user_cut: bool = false,
    user_can_full: bool = false,
    /// The height of all the lines of the bubble, without its edges.
    user_text_height: f32 = 0,
    /// Notice raw-error `Details` open state cached for this row.
    details_open: bool = false,
    /// Dismissed error/warning notice state cached for this row.
    dismissed: bool = false,
    /// The row ends a turn that changed files: the turn's card follows its lines.
    card: bool = false,
    /// What the lines take from the other rows of a script (`View.script_key`).
    script: u64 = 0,
    /// The Show all and Wrap of the row's output (`View.output_flags`).
    output: u8 = 0,
    /// A fold of the card changed: the row lays out again.
    card_changed: bool = false,
    group: timeline_file.RowIndex = .none,
    tools: u32 = 0,
    /// The group's shell commands (`ran N commands` in its caption).
    commands: u32 = 0,
    running: u32 = 0,
    failed: u32 = 0,
    failed_only: bool = false,
};

/// What the last frame did, in rows: the cost of a frame depends on these, not on the length
/// of the timeline.
pub const FrameStats = struct {
    /// The rows whose cache the frame checked against the row.
    rows_checked: u32 = 0,
    /// The rows the frame laid out again (wrapped a message, read a tool row's lines).
    rows_laid_out: u32 = 0,
    /// The rows the frame drew a line of.
    rows_drawn: u32 = 0,
};

/// No row checks its cache in the next frame.
const CHECK_NONE: u32 = std.math.maxInt(u32);

/// A choice per row of the timeline, by row index.
const RowSet = std.bit_set.Static(timeline_file.ROWS_MAX);

/// Moves each row of `set` down by `added` rows (`View.prepend_rows`).
fn shift_set(set: *RowSet, added: u32) void {
    var moved: RowSet = .empty;
    var rows = set.iterator(.{});
    while (rows.next()) |row| {
        if (row + added < timeline_file.ROWS_MAX) moved.set(row + added);
    }
    set.* = moved;
}

/// Moves each row key of `map` down by `added` rows (`View.prepend_rows`).
fn shift_map(
    comptime K: type,
    comptime V: type,
    gpa: Allocator,
    map: *std.hash_map.Auto(K, V),
    added: u32,
) Allocator.Error!void {
    var moved: std.hash_map.Auto(K, V) = .empty;
    try moved.ensureTotalCapacity(gpa, map.count());
    var entries = map.iterator();
    while (entries.next()) |entry| {
        moved.putAssumeCapacityNoClobber(entry.key_ptr.* + added, entry.value_ptr.*);
    }
    map.deinit(gpa);
    map.* = moved;
}

/// Moves the row of each block key of `map` down by `added` rows (`View.prepend_rows`).
fn shift_blocks(
    comptime V: type,
    gpa: Allocator,
    map: *std.hash_map.Auto(BlockKey, V),
    added: u32,
) Allocator.Error!void {
    var moved: std.hash_map.Auto(BlockKey, V) = .empty;
    try moved.ensureTotalCapacity(gpa, map.count());
    var entries = map.iterator();
    while (entries.next()) |entry| {
        const key: BlockKey = .{ .row = entry.key_ptr.row + added, .start = entry.key_ptr.start };
        moved.putAssumeCapacityNoClobber(key, entry.value_ptr.*);
    }
    map.deinit(gpa);
    map.* = moved;
}

/// Stable scroll anchor across session switches and `.auto` tail reloads.
pub const ScrollAnchor = struct {
    /// Stable `row_open_key` of the top visible row; 0 when unanchored.
    item_id: u64 = 0,
    /// Rows from the row of `item_id` to the top visible row, which can have no id of its own.
    row_delta: i32 = 0,
    /// Line offset within the top visible row (from `line_starts[row]`).
    line_offset: u32 = 0,
    /// The lines of that row at `wrap_width`: another width keeps the place in its text.
    row_lines: u32 = 0,
    wrap_width: f32 = 0,
    /// The pixels of the top line above the view.
    top_px: f32 = 0,
    /// When the item of the row came: it finds the nearest row after the item is gone.
    at_s: ?i64 = null,
    /// True when the viewport is following the tail of the timeline.
    follow_tail: bool = true,
};

/// The read of older pages until the row of `scroll_anchor` is there.
pub const AnchorSeek = struct {
    since_ms: u64,
    /// The time since which no page came; null: the next frame starts it.
    quiet_since_ms: ?u64 = null,
    /// Not null: the nearest loaded row shows while the pages still load, and this is the place
    /// that the view goes to when its row comes, if the user did not touch the list.
    kept: ?ScrollAnchor = null,
    pages: u32 = 0,
    /// When a frame can ask for a page again: the reply sets it to 0.
    ask_at_ms: u64 = 0,
    /// The last automatic retry failed.
    failed: bool = false,

    /// Why the kept row cannot show although the session can still have it.
    pub const LostPlace = enum { read_failed, too_far };

    /// The most pages that one return reads.
    pub const PAGES_MAX: u32 = 64;
    /// No more pages when the timeline holds this much text.
    const BYTES_MAX: usize = 32 << 20;
    /// A shorter read shows no hint: it would only flash.
    const HINT_MS: u64 = 150;
    /// After this time with no page the loaded rows show.
    pub const SHOW_MS: u64 = 3000;
    /// A page in flight is asked for again after this time: a request can be lost. While the
    /// nearest rows show, after `SHOW_MS`.
    const ASK_MS: u64 = 250;
};

/// Per-row expanded/fold/script-show flags keyed by stable item id (`row_open_key`).
const RowFlags = bitpack struct(u16) {
    open: bool = false,
    groups_open: bool = false,
    groups_touched: bool = false,
    calls_open: bool = false,
    output_closed: bool = false,
    output_full: bool = false,
    output_wrap: bool = false,
    output_wrap_set: bool = false,
    diff_full: bool = false,
    notice_details_open: bool = false,
    code_closed: bool = false,
    code_full: bool = false,
    calls_full: bool = false,
    script_summary: bool = false,
    script_raw: bool = false,
    _pad: u1 = 0,

    fn is_empty(flags: RowFlags) bool {
        return @as(u16, @bitCast(flags)) == 0;
    }

    fn merge(a: RowFlags, b: RowFlags) RowFlags {
        return @bitCast(@as(u16, @bitCast(a)) | @as(u16, @bitCast(b)));
    }
};

/// User choices only. Never retain a transcript or a layout cache with a closed tab.
pub const Choices = struct {
    query: @FieldType(Find, "query") = undefined,
    len: u32 = 0,
    shown: bool = false,
    has_vbar: bool = false,
    away: bool = false,
    /// The user scrolled up from the end: the view stays put, also less than `FOLLOW_NEAR` away.
    released: bool = false,
    last_first: u32 = 0,
    scroll_anchor: ScrollAnchor = .{},
    cursor: ?u32 = null,
    cursor_id: u64 = 0,
    cursor_pointed: bool = false,
    shift: u32 = 0,
    shift_px: f32 = 0,
    rows_seen: u32 = 0,
    working_since_ms: ?u64 = null,
    working_turn_hash: u64 = 0,
    open: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    row_flags_by_id: std.hash_map.Auto(u64, RowFlags) = .empty,
    flags_toggled: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    last_row_ids: std.ArrayList(u64) = .empty,
    groups_open: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    groups_touched: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    turn_folds_open: turn_fold.OpenSet = .empty,
    turn_fold_ids: std.hash_map.Auto(u64, void) = .empty,
    last_turn_ids: std.ArrayList(u64) = .empty,
    calls_open: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    code_closed: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    code_full: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    calls_full: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// The scripts that a press opened to their summary, and those of them that also show the
    /// code and the output (`disclosure`).
    script_summary: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    script_raw: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    output_closed: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    output_full: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    output_wrap: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    output_wrap_set: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    diff_full: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    notice_details_open: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    dismissed_notices: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    user_folds: timeline_layout.UserFoldState = .{},
    notice_open: std.hash_map.Auto(u32, u32) = .empty,
    card_folds: std.hash_map.Auto(u64, bool) = .empty,
    fence_wrap: std.hash_map.Auto(BlockKey, bool) = .empty,
    mermaid_source: std.hash_map.Auto(BlockKey, bool) = .empty,
    output_scrolls: std.hash_map.Auto(u32, OutputScroll) = .empty,
    code_scrolls: std.hash_map.Auto(BlockKey, CodeScrollEntry) = .empty,
    bulk_diff_open: std.hash_map.Auto(BlockKey, bool) = .empty,
    pub fn exchange(choices: *Choices, view: *View) void {
        // The place of the user, not the row that shows until it is loaded.
        if (view.seek) |seek| {
            if (seek.kept) |kept| view.go_to_anchor(kept);
            view.seek = null;
        }
        inline for (@typeInfo(Choices).@"struct".field_names) |name| {
            const live = if (@hasField(View, name))
                &@field(view, name)
            else
                &@field(view.find, name);
            std.mem.swap(@FieldType(Choices, name), &@field(choices, name), live);
        }
        view.fx2_heights_key = 0;
        view.script_raw_epoch +%= 1;
        view.notice_card_heights_key = 0;
        view.notice_card_epoch +%= 1;
        view.inline_diff_sel.reset();
    }

    pub fn deinit(choices: *Choices, gpa: Allocator) void {
        choices.row_flags_by_id.deinit(gpa);
        choices.last_row_ids.deinit(gpa);
        choices.turn_fold_ids.deinit(gpa);
        choices.last_turn_ids.deinit(gpa);
        choices.user_folds.deinit(gpa);
        choices.notice_open.deinit(gpa);
        choices.card_folds.deinit(gpa);
        choices.fence_wrap.deinit(gpa);
        choices.mermaid_source.deinit(gpa);
        choices.output_scrolls.deinit(gpa);
        choices.code_scrolls.deinit(gpa);
        choices.bulk_diff_open.deinit(gpa);
    }
};

/// Bounded zero-allocation replay cache of `Selection.Run` and skip IDs emitted by Layer 3
/// cached turns so `selection.input_with_skips` sees exact text runs and chip skips on every frame.
const TurnSelCache = struct {
    const SLOTS = 128;
    const RUNS_CAP = 1024;
    const SKIPS_CAP = 256;

    const Slot = struct {
        id: titan.Id = .none,
        version: u64 = 0,
        run_start: u16 = 0,
        run_len: u16 = 0,
        skip_start: u16 = 0,
        skip_len: u16 = 0,
    };

    slots: [SLOTS]Slot = @splat(.{}),
    runs: [RUNS_CAP]Selection.Run = undefined,
    skips: [SKIPS_CAP]titan.Id = undefined,
    next_slot: u16 = 0,
    run_cursor: u16 = 0,
    skip_cursor: u16 = 0,

    fn reset(c: *TurnSelCache) void {
        c.slots = @splat(.{});
        c.next_slot = 0;
        c.run_cursor = 0;
        c.skip_cursor = 0;
    }

    fn find(c: *const TurnSelCache, id: titan.Id, version: u64) ?*const Slot {
        for (&c.slots) |*s| {
            if (s.id == id and s.version == version) return s;
        }
        return null;
    }

    fn evict_id(c: *TurnSelCache, id: titan.Id) void {
        for (&c.slots) |*s| {
            if (s.id == id) s.id = .none;
        }
    }

    fn record(
        c: *TurnSelCache,
        id: titan.Id,
        version: u64,
        runs: []const Selection.Run,
        skips: []const titan.Id,
    ) bool {
        if (runs.len > RUNS_CAP / 2 or skips.len > SKIPS_CAP / 2) {
            c.evict_id(id);
            return false;
        }
        const r_len: u16 = @intCast(runs.len);
        const s_len: u16 = @intCast(skips.len);
        if (c.run_cursor + r_len > RUNS_CAP) {
            c.invalidate_run_range(0, r_len);
            c.run_cursor = 0;
        } else {
            c.invalidate_run_range(c.run_cursor, c.run_cursor + r_len);
        }
        if (c.skip_cursor + s_len > SKIPS_CAP) {
            c.invalidate_skip_range(0, s_len);
            c.skip_cursor = 0;
        } else {
            c.invalidate_skip_range(c.skip_cursor, c.skip_cursor + s_len);
        }
        const r_start = c.run_cursor;
        const s_start = c.skip_cursor;
        if (r_len > 0) @memcpy(c.runs[r_start..][0..r_len], runs);
        if (s_len > 0) @memcpy(c.skips[s_start..][0..s_len], skips);
        c.run_cursor = r_start + r_len;
        c.skip_cursor = s_start + s_len;

        // Replace existing slot for this id if present, else overwrite oldest FIFO slot.
        for (&c.slots) |*s| {
            if (s.id == id) {
                s.* = .{
                    .id = id,
                    .version = version,
                    .run_start = r_start,
                    .run_len = r_len,
                    .skip_start = s_start,
                    .skip_len = s_len,
                };
                return true;
            }
        }
        c.slots[c.next_slot] = .{
            .id = id,
            .version = version,
            .run_start = r_start,
            .run_len = r_len,
            .skip_start = s_start,
            .skip_len = s_len,
        };
        c.next_slot = (c.next_slot + 1) % SLOTS;
        return true;
    }

    fn invalidate_run_range(c: *TurnSelCache, start: u16, end: u16) void {
        if (start == end) return;
        for (&c.slots) |*s| {
            if (s.id == .none or s.run_len == 0) continue;
            if (s.run_start < end and s.run_start + s.run_len > start) {
                s.id = .none;
            }
        }
    }

    fn invalidate_skip_range(c: *TurnSelCache, start: u16, end: u16) void {
        if (start == end) return;
        for (&c.slots) |*s| {
            if (s.id == .none or s.skip_len == 0) continue;
            if (s.skip_start < end and s.skip_start + s.skip_len > start) {
                s.id = .none;
            }
        }
    }

    fn replay(c: *const TurnSelCache, sel: *Selection, id: titan.Id, version: u64) void {
        const s = c.find(id, version).?;
        for (c.runs[s.run_start..][0..s.run_len]) |r| sel.add_run(r);
        for (c.skips[s.skip_start..][0..s.skip_len]) |sk| sel.add_skip(sk);
    }
};
pub const View = struct {
    find: Find = .{},
    selection: Selection = .{},
    turn_sel_cache: TurnSelCache = .{},
    /// This frame's ordered selection ends, read once before the lines draw.
    selected: ?struct { SelectionPosition, SelectionPosition } = null,
    /// The row under the cursor; null: the view follows the end.
    cursor: ?u32 = null,
    /// Stable `row_open_key` of `cursor`, for remapping across `.auto` tail reloads.
    cursor_id: u64 = 0,
    /// A press in the text put the cursor: the list does not reveal its row, so the pressed
    /// line stays under the pointer. A key that moves the cursor reveals again.
    cursor_pointed: bool = false,
    /// The rows whose output shows; `set_open` changes it.
    groups_open: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// Groups the user toggled; their turn keeps group rows instead of collapsing on close.
    groups_touched: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// Finished turns whose turn fold the user opened (keyed by 1-based turn).
    turn_folds_open: turn_fold.OpenSet = .empty,
    /// Stable prompt `row_open_key` of finished turns whose fold the user opened.
    turn_fold_ids: std.hash_map.Auto(u64, void) = .empty,
    /// 1-based turn -> prompt `row_open_key` from the previous build (index 0 is unused).
    last_turn_ids: std.ArrayList(u64) = .empty,
    /// Per-row finished-turn fold state (`turn_fold.compute_into`).
    folds: std.ArrayList(turn_fold.Fold) = .empty,
    open: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// Per-row expanded/fold/script-show flags keyed by stable item id (`row_open_key`).
    row_flags_by_id: std.hash_map.Auto(u64, RowFlags) = .empty,
    /// Rows whose flags changed since the last `sync_row_flags`.
    flags_toggled: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// `row_open_key` of each row from the previous `build_with`, for resolving row flags.
    last_row_ids: std.ArrayList(u64) = .empty,
    /// The scripts whose 'Executed calls' or 'Output' section the user closed, the tools
    /// whose whole output shows (Show all), and the tools whose output wraps (Wrap).
    calls_open: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    code_closed: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    code_full: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    calls_full: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// The scripts that a press opened to their summary, and those of them that also show the
    /// code and the output (`disclosure`).
    script_summary: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    script_raw: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    output_closed: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    output_full: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    output_wrap: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// Per-row wrap override was explicitly toggled; unset rows use `wrap_lines` default.
    output_wrap_set: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// The displays of open codemode scripts that the server sent, by row; at most
    /// `LUA_DISPLAYS_MAX`.
    lua_displays: std.hash_map.Auto(u32, LuaShown) = .empty,
    /// Closed tool rows whose whole patch or diff shows: a click on its hidden-line count.
    diff_full: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// Bounded cache of ANSI-parsed, tab-expanded tool outputs (`app_tools.odin:45`).
    tool_outs: tool_row.ToolOuts = .{},
    tool_outs_reset: bool = false,
    /// Subagent index requested by clicking a tool header's subagent link (`tool_subagent_link`).
    open_subagent_index: ?u32 = null,
    /// The width of the cached lines.
    wrap_width: f32 = 0,
    /// The user mark's width of the cached lines: a user line wraps to the width less it.
    user_mark: f32 = 0,
    /// Incremented on a width or user-mark change without discarding cached rows.
    /// Rows with `entry.width_gen != width_gen` keep their previous lines as height estimates
    /// until they enter view or settle in an idle batch.
    width_gen: u32 = 0,
    /// Next row index for distant idle width-settling sweeps; `>= rows.items.len` when settled.
    width_settle_next: u32 = 0,
    /// True between the width-change pass and its immediate `redo_frame` pass.
    width_redo_pending: bool = false,
    /// Monotonic tick for LRU retention across `lua_displays`, `grids`, and `rows`.
    cache_clock: u64 = 0,
    /// `cache_clock` threshold marking entries touched in this frame (protected from eviction).
    frame_cache_mark: u64 = 0,
    /// Per-frame offscreen fill budget in nanoseconds (`TL_FILL_NS` by default).
    fill_budget_ns: u64 = TL_FILL_NS,
    /// Optional monotonic nanosecond clock hook for budget tests; null uses `ctx.now_ns()`.
    fill_clock: ?*const fn (?*anyopaque) u64 = null,
    fill_clock_ctx: ?*anyopaque = null,
    /// The measure generation of the cached lines.
    measure_generation: u32 = 0,
    /// The path cache generation of the cached lines: a new one lays out the file chips again.
    paths_generation: u32 = 0,
    pixel_scale: f32 = 0,
    /// Per row: its cached lines in `cached`.
    rows: std.ArrayList(RowLines) = .empty,
    /// Per row and one more: the lines of the rows before it (saturated at maxInt).
    line_starts: std.ArrayList(u32) = .empty,
    /// `line_starts` is right up to this index.
    starts_valid: u32 = 0,
    /// The lines of the rows, each row's lines in one block.
    cached: std.ArrayList(Line) = .empty,
    /// The lines of `cached` no row names.
    stale: u32 = 0,
    /// The timeline revision the cache matches; null: lay out every row.
    revision: ?u32 = null,
    /// The rows from this one check their cache in the next frame: an open row toggled, or a
    /// row's patch came or went (its nested rows show their diff or not).
    check_from: u32 = CHECK_NONE,
    /// The first row that changed since the last fold pass: the next pass derives the folds
    /// again from the user prompt of its turn. CHECK_NONE: no row changed.
    folds_from: u32 = CHECK_NONE,
    /// The row `add` appends lines to: its first line in `cached`.
    row_start: u32 = 0,
    /// The pieces of one wrap.
    pieces: std.ArrayList(text_wrap.Piece) = .empty,
    /// `c` came: the next frame copies the cursor's row.
    copy_pending: ?CopyRequest = null,
    /// The part of a script that was copied last: its action says so for a short time.
    copied: ?struct { row: u32, part: CopyPart, until_ms: u64 } = null,
    /// The open script under the pointer, as the last frame found it, and as this frame finds it.
    hot_script: ?u32 = null,
    hot_script_next: ?u32 = null,
    /// The area of the open script whose lines draw now.
    script_area: ?struct { script: u32, target: titan.context.Target } = null,
    link_epoch: u64 = 0,
    web_bytes: [markdown.WebUrl.BYTES_MAX + 1]u8 = undefined,
    web_len: u16 = 0,
    source_bytes: [markdown.SourceTarget.PATH_BYTES_MAX]u8 = undefined,
    source_len: u16 = 0,
    source_line: ?u32 = null,
    chat_rich_blocks: bool = true,
    rich_enabled: bool = true,
    rich_cache: rich_view.Cache = .{},
    rich_export_enabled: bool = false,
    rich_export: ?rich_view.ExportRequest = null,
    rich_wheels: rich_view.WheelRouter = .{},
    rich_reset: bool = false,
    rich_count: u32 = 0,
    stats: FrameStats = .{},
    working_since_ms: ?u64 = null,
    working_turn_hash: u64 = 0,
    /// When the announced provider retry fires (`ctx.now_ms`); null: no retry waits.
    retry_until_ms: ?u64 = null,
    /// The `Timeline.retry_rev` that `retry_until_ms` counts down.
    retry_seen: u32 = 0,
    restore_top: bool = false,
    /// When `restore_top` is set by `restore_scroll_anchor`, resolve `scroll_anchor` by item id.
    restore_anchor: bool = false,
    /// The events up to this seq came while another session was open: their prompts do not
    /// move the view to the end.
    caught_up_seq: i64 = 0,
    /// Not null: the row of the kept place is not loaded yet. The frame shows no row, or the
    /// nearest loaded row (`AnchorSeek.kept`).
    seek: ?AnchorSeek = null,
    /// Set when `seek` ended without the kept row; the app shows it and clears it.
    lost_place: ?AnchorSeek.LostPlace = null,
    /// The item id of the nearest row that a `seek` left at the top, with its notice; 0: none.
    /// While that row is at the top, a new snapshot shows no second notice.
    lost_row: u64 = 0,
    /// Next frame ignores stale wheel state left in the shared list scroll slot by another tab.
    scroll_reset: bool = false,
    /// Rows `prepend_rows` put before the first row since the last frame: the next frame
    /// keeps the line at the top of the view on its row.
    prepended: u32 = 0,
    /// The last frame showed the first line.
    at_top: bool = false,
    /// The list came to its first line and the timeline has older items: the app reads the
    /// page before its first row and clears it.
    older_wanted: bool = false,
    /// Relative backoff queued by `note_older_failed` until the next draw arms the timer.
    older_retry_delay_ms: u64 = 0,
    /// Frame clock (`ctx.now_ms`) when the next automatic `session/items` retry fires.
    older_retry_at_ms: ?u64 = null,
    /// Consecutive automatic retries scheduled while staying at the top.
    older_retries: u8 = 0,
    follow_requested: bool = false,
    run_bytes: [RUN_BYTES_MAX]u8 = undefined,
    run_len: u32 = 0,
    /// The user scrolled the list away from its end: a new last line does not pull the view.
    away: bool = false,
    /// The user scrolled up from the end: the view stays put, also less than `FOLLOW_NEAR` away.
    released: bool = false,
    /// The last frame showed the end of the list, also with the keyboard cursor on a row.
    at_tail: bool = false,
    /// The rows of the last frame: a new user message follows the end.
    rows_seen: u32 = 0,
    last_list: titan.Id = .none,
    last_outer: titan.Id = .none,
    last_first: u32 = 0,
    /// Stable viewport anchor (item id, line offset within item, and tail-follow state).
    scroll_anchor: ScrollAnchor = .{},
    /// True while the timeline overflows vertically in pixel mode and reserves the right gutter.
    has_vbar: bool = false,
    /// Full relayout on the immediate redo frame when `has_vbar` flips so no rows stay stale.
    vbar_redo_pending: bool = false,
    drawn_origin: f32 = 0,
    // Sum of measured band heights before pixel_first. A wheel visits only crossed bands.
    pixel_first: u32 = 0,
    pixel_offset: f64 = 0,
    /// Frame metrics with the inventory gaps applied. Wrapping uses the original metrics.
    pixel_chat: titan.metrics.ChatSpacing = .{},
    /// The Small line height in pixels: the pitch of each notice line, 0 before a frame
    /// measured it (reference: src/gui/app_notices.odin:36).
    notice_line: f32 = 0,
    /// The image chips over a user bubble with the gap below them, in pixels.
    image_chips_height: f32 = 0,
    /// Per-block wrap overrides (`markdown.code_wraps(override, wrap_lines)`).
    fence_wrap: std.hash_map.Auto(BlockKey, bool) = .empty,
    /// Per-block horizontal scroll state for unwrapped code blocks, at most `CODE_SCROLLS_MAX`.
    code_scrolls: std.hash_map.Auto(BlockKey, CodeScrollEntry) = .empty,
    /// Per tool row: the vertical scroll of its tall output.
    output_scrolls: std.hash_map.Auto(u32, OutputScroll) = .empty,
    /// The output boxes of the last frame that scroll: a wheel over one moves its lines.
    output_boxes: [OUTPUT_BOXES_MAX]OutputBox = undefined,
    output_box_count: u8 = 0,
    /// Drawn fold headers (`.work` and `.turn_fold`) of the last frame, hit-tested directly.
    fold_targets: [FOLD_TARGETS_MAX]FoldTarget = undefined,
    fold_target_count: u8 = 0,
    fold_targets_overflow: bool = false,
    output_wheel_remainder: f32 = 0,
    output_thumb_grab: f32 = 0,
    vbar_grab: f32 = 0,
    grids: std.hash_map.Auto(BlockKey, Grid) = .empty,
    shift: u32 = 0,
    /// Continuous horizontal scroll offset in logical pixels for `.pixel` mode.
    shift_px: f32 = 0,
    shift_column_px: f32 = 0,
    /// The row that the pointer gave the sideways wheel to; null: the cursor's row.
    wheel_row: ?u32 = null,
    /// The part of a column that the sideways wheel moved but that made no whole column yet.
    shift_remainder: f32 = 0,
    /// The x of the pointer in a held sideways bar thumb, from the thumb's left edge.
    hbar_grab: f32 = 0,
    /// The folds of the turn cards that the user changed, by `turn_card.key`.
    card_folds: std.hash_map.Auto(u64, bool) = .empty,
    open_diff_bytes: [markdown.SourceTarget.PATH_BYTES_MAX]u8 = undefined,
    open_diff_len: u16 = 0,
    open_diff_turn: u32 = 0,
    /// The timeline was busy at the last `build`: its end can end the last row's turn.
    built_busy: bool = false,
    /// Pending quote or Related jump to scroll into view (`app_ask_refs.odin:74`).
    goto_pending: ?Goto = null,
    /// Pulsed byte range of a quoted message (`app_ask_refs.odin:78`, `app_select.odin:30`).
    pulse: ?Pulse = null,
    /// Pending scroll target row (e.g. from image caption / panel "Go to its message").
    goto_target: ?u32 = null,
    /// Stepped fold state for long user messages (`timeline_layout.UserFoldState`).
    user_folds: timeline_layout.UserFoldState = .{},
    /// The open parts of each automatic notice row (`RowLines.notice_open`).
    notice_open: std.hash_map.Auto(u32, u32) = .empty,
    user_fold_clicked: bool = false,
    /// Per-row `Details` / `Hide details` toggle state for condensed error notices.
    notice_details_open: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// Per-row dismissed state for error and extension warning notices.
    dismissed_notices: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    /// Per-fence Mermaid display override: true shows raw source, false/absent shows diagram.
    mermaid_source: std.hash_map.Auto(BlockKey, bool) = .empty,
    /// Cached measured height for rendered inline Mermaid diagrams.
    mermaid_heights: std.hash_map.Auto(BlockKey, f32) = .empty,
    /// Cached measured height for structured `Fx2Output` script rows (zero-drift virtualization).
    fx2_heights: std.hash_map.Auto(u32, f32) = .empty,
    /// Input hash for `fx2_heights` so steady-state frames do zero measurement work.
    fx2_heights_key: u64 = 0,
    /// Monotonic counter bumped when `.script_raw` toggles so `fx2_heights` refreshes immediately.
    script_raw_epoch: u32 = 0,
    /// Optional responsive reading column width override (Comfortable/Wide/Full).
    chat_width_mode: ?timeline_layout.ChatWidthMode = null,
    /// Inline diff line-range drag selection, pill, and code comment modal (`F-08`).
    inline_diff_sel: inline_diff_comment.State = .{},
    /// Collapsible per-file state for multi-file bulk inline diffs (`renderBulkCallDiffs`).
    bulk_diff_open: std.hash_map.Auto(BlockKey, bool) = .empty,
    /// Cached measured heights for `SubagentEventCard` & `AgentInboxCard` rows (zero drift).
    notice_card_heights: std.hash_map.Auto(BlockKey, f32) = .empty,
    notice_card_heights_key: u64 = 0,
    notice_card_epoch: u32 = 0,
    /// Pending Reply / Ack action emitted by `AgentInboxCard` (Wave 3 `app.zig` hook).
    inbox_action: ?InboxAction = null,
    /// Self-contained timeline context menu (image chips and text selection).
    ctx_menu: ctx_menu.CtxMenu = .{},
    user_images_heights: std.hash_map.Auto(u32, f32) = .empty,
    /// The inputs of the last `user_images_heights` measure: a new one measures again.
    user_images_key: u64 = 0,
    /// Pending image path to open in panel when requested from image context menu.
    open_image_bytes: [markdown.SourceTarget.PATH_BYTES_MAX]u8 = undefined,
    open_image_len: u16 = 0,
    /// Pending blockquote citation text from the selection toolbar.
    cite_bytes: [8192]u8 = undefined,
    cite_len: u16 = 0,
    cite_action: CiteAction = .cite,
    /// Recently cited timeline rows keyed by Wyhash of the trimmed blockquote body.
    cite_sources: [16]CiteSource = @splat(.{}),
    cite_source_next: u8 = 0,
    /// 1-based unseen divider row index (`timeline_layout.should_draw_unseen`).
    unseen_at: ?usize = null,
    unseen_since_s: i64 = 0,
    /// The view was at the divider or above it since the divider was set.
    unseen_reached: bool = false,
    loaded_seen_checked: bool = false,
    /// The minimap rail at the left of the column (`timeline_rail.zig`).
    rail: timeline_rail.Rail = .{},
    /// The row that a click on the rail brings to the top in the next frame.
    rail_go: ?u32 = null,
    /// Continuous Option/Alt hold start timestamp (ms) for debounced message timestamps.
    alt_held_since_ms: ?u64 = null,
    /// Set when another key is pressed while Option/Alt is held so chords never flash timestamps.
    alt_cancelled: bool = false,
    /// User prompt row index requested by clicking Retry on a failed turn.
    retry_row: ?u32 = null,
    /// Message requested by clicking Fork here in a message footer.
    fork_request: ?ForkRequest = null,
    /// Set when the user clicks "Set up a provider" inside the empty first-run timeline.
    setup_provider_clicked: bool = false,
    /// Per-session last-seen row counts persisted across `reset()` so background updates show
    session_seen: std.ArrayList(SessionSeen) = .empty,

    pub const ForkRequest = struct {
        row: u32,
        id_bytes: [96]u8 = undefined,
        id_len: u8 = 0,

        pub fn id(self: *const ForkRequest) []const u8 {
            return self.id_bytes[0..self.id_len];
        }

        fn from_row(row: RowView) ForkRequest {
            var req: ForkRequest = .{ .row = row.index };
            const n = @min(row.id.len, req.id_bytes.len);
            @memcpy(req.id_bytes[0..n], row.id[0..n]);
            req.id_len = @intCast(n);
            return req;
        }
    };

    pub const SessionSeen = struct {
        id: [96]u8 = undefined,
        id_len: u8 = 0,
        /// `row_open_key` of the last row seen: a reload can move the window, so an index is stale.
        last_row: u64 = 0,
        at_s: i64 = 0,
        last_use: u64 = 0,

        fn slice(self: *const SessionSeen) []const u8 {
            return self.id[0..self.id_len];
        }
    };

    pub const PULSE_MS: u64 = 2000;

    pub const Pulse = struct {
        row: u32,
        lo: u32,
        hi: u32,
        started_ms: u64,
    };

    pub const Goto = struct {
        row: u32,
        lo: u32,
        hi: u32,
        in_output: bool,
    };

    /// Scrolls the timeline to `row` and pulses `lo..hi` of its text or expanded tool output.
    /// reference: src/gui/app_ask_refs.odin:74 (`ask_goto`)
    pub fn goto(
        view: *View,
        ctx: *Context,
        timeline: *const Timeline,
        row: u32,
        lo: u32,
        hi: u32,
        in_output: bool,
    ) void {
        if (row >= timeline.row_count()) return;
        view.goto_pending = .{ .row = row, .lo = lo, .hi = hi, .in_output = in_output };
        view.away = true;
        view.follow_requested = false;
        view.cursor = null;
        if (hi > lo) {
            view.pulse = .{ .row = row, .lo = lo, .hi = hi, .started_ms = ctx.now_ms };
            ctx.wake_at(ctx.now_ms +| PULSE_MS, @src());
        } else {
            view.pulse = null;
        }
        if (in_output) {
            switch (timeline.row(row).kind) {
                .tool_call, .command => if (view.disclosure(row) != .full) {
                    view.set_open(row, true);
                },
                else => {},
            }
        }
        ctx.refresh(@src());
    }

    /// Jump the timeline to `row` on the next draw.
    /// reference: src/gui/app_images.odin:183 (`img_goto`)
    pub fn goto_row(view: *View, row: u32) void {
        view.goto_target = row;
        view.cursor = row;
        view.away = true;
    }

    pub fn selection_sources(view: *const View, timeline: *const Timeline) Selection.Sources {
        return .{ .view = view, .timeline = timeline };
    }

    pub fn input_source(view: *const View, row: RowView) Selection.Source {
        const shown = view.lua_displays.getPtr(row.index) orelse return .input;
        return if (shown.script.has_layout(is_live(row))) .display else .input;
    }

    pub fn selection_text(view: *const View, row: RowView, source: Selection.Source) ?[]const u8 {
        return switch (source) {
            .body => row.body,
            .output => view.out_text(row.index, row),
            .input => input_of(row),
            .display => if (view.lua_displays.get(row.index)) |shown| shown.script.text else null,
        };
    }

    fn marks_of(view: *const View, ctx: *Context, row: RowView) Marks {
        return view.source_marks(ctx, row, .body);
    }

    fn source_marks(
        view: *const View,
        ctx: *Context,
        row: RowView,
        source: Selection.Source,
    ) Marks {
        const body = view.selection_text(row, source) orelse return .{};
        const body_offsets = source == .body or (source == .output and body.ptr == row.body.ptr);
        var marks: Marks = if (body_offsets) Marks.of(&view.find, row) else .{};
        if (view.selected) |ends| {
            const first, const last = ends;
            const first_row = @backingInt(first.row);
            const last_row = @backingInt(last.row);
            if (row.index >= first_row and row.index <= last_row) {
                const want_src: ?Selection.Source = if (row.index == first_row)
                    first.source
                else if (row.index == last_row)
                    last.source
                else if (row.index < view.folds.items.len and view.folds.items[row.index].hidden)
                    null
                else switch (row.kind) {
                    .user_message, .agent_message => .body,
                    .reasoning => if (view.open.isSet(row.index)) .body else null,
                    .tool_call, .command => if (view.open.isSet(row.index)) .output else null,
                    else => null,
                };
                if (want_src != null and source == want_src.?) {
                    const lo = if (row.index == first_row) first.byte else 0;
                    const hi: u32 = if (row.index == last_row) last.byte else @intCast(body.len);
                    if (lo < hi and hi <= body.len) {
                        marks.body = body;
                        marks.selected = .{ .start = lo, .end = hi };
                    }
                }
            }
        }
        if (view.pulse) |p| {
            if (body_offsets and p.row == row.index and ctx.now_ms -| p.started_ms < PULSE_MS) {
                marks.body = row.body;
                marks.pulse = .{ .row = .of(p.row), .start = p.lo, .end = p.hi };
                ctx.wake_at(p.started_ms +| PULSE_MS, @src());
            }
        }
        return marks;
    }

    /// Resolves a pending `goto` to a wrapped line index after layout.
    fn reveal_goto(view: *View, ctx: *Context, timeline: *const Timeline) ?u32 {
        const target = view.goto_pending orelse return null;
        if (target.row >= timeline.row_count() or target.row >= view.rows.items.len) {
            view.goto_pending = null;
            return null;
        }
        if (target.row < view.folds.items.len and view.folds.items[target.row].hidden) {
            const turn = view.folds.items[target.row].turn;
            if (turn < turn_fold.ROWS_MAX and !view.turn_folds_open.isSet(turn)) {
                view.turn_folds_open.set(turn);
                view.starts_valid = 0;
                ctx.refresh(@src());
                return null;
            }
        }
        if (view.rows.items[target.row].group.get()) |head| {
            if (!view.groups_open.isSet(head)) {
                view.groups_open.set(head);
                view.groups_touched.set(head);
                view.flags_toggled.set(head);
                view.starts_valid = @min(view.starts_valid, head);
                ctx.refresh(@src());
                return null;
            }
        }
        const item = timeline.row(target.row);
        const header: u32 = @intFromBool(view.rows.items[target.row].group.get() == target.row);
        const lines = view.row_lines(target.row);
        for (lines, 0..) |line, i| {
            const bytes = switch (line.kind) {
                .user,
                .text,
                .quote,
                .code,
                .list,
                .heading,
                .output,
                .table_head,
                .table_body,
                => item.body[line.start..][0..line.len],
                else => continue,
            };
            const part = switch (line.kind) {
                .heading => markdown.heading_of(bytes).?.content,
                .list => markdown.list_item_of(bytes).?.content,
                else => bytes,
            };
            const base = part.ptr - item.body.ptr;
            const start = base + line.piece_start;
            const end = base + (if (line.piece_end > 0) line.piece_end else part.len);
            if (start < target.hi and end > target.lo) {
                view.goto_pending = null;
                const at = view.line_starts.items[target.row] +| header +| @as(u32, @intCast(i));
                return if (at < view.line_count()) at else null;
            }
        }
        if (target.in_output and !view.output_full.isSet(target.row)) {
            for (lines) |line| {
                if (line.kind != .output_bar or line.len == 0) continue;
                view.output_full.set(target.row);
                view.flags_toggled.set(target.row);
                view.check_from = @min(view.check_from, target.row);
                ctx.refresh(@src());
                return null;
            }
        }
        view.goto_pending = null;
        const first = view.line_starts.items[target.row] +| header;
        return if (first < view.line_count()) first else null;
    }

    /// A card's Open diff or file row, once after the frame: the turn's number and the file
    /// ("": the whole turn). The view owns the path until the next click.
    pub fn take_open_diff(view: *View) ?struct { turn: u32, path: []const u8 } {
        const turn = view.open_diff_turn;
        if (turn == 0) return null;
        view.open_diff_turn = 0;
        return .{ .turn = turn, .path = view.open_diff_bytes[0..view.open_diff_len] };
    }

    fn request_open_diff(view: *View, turn: u32, path: []const u8) void {
        assert(turn > 0);
        // A longer path opens the whole turn.
        const fits = path.len <= view.open_diff_bytes.len;
        const kept = if (fits) path else "";
        @memcpy(view.open_diff_bytes[0..kept.len], kept);
        view.open_diff_len = @intCast(kept.len);
        view.open_diff_turn = turn;
    }

    fn card_fold(view: *const View, turn: []const u8, path: []const u8, default: bool) bool {
        return view.card_folds.get(turn_card.key(turn, path)) orelse default;
    }

    fn toggle_card(
        view: *View,
        gpa: Allocator,
        row: u32,
        turn: []const u8,
        path: []const u8,
        now: bool,
    ) Allocator.Error!void {
        try view.card_folds.put(gpa, turn_card.key(turn, path), !now);
        view.rows.items[row].card_changed = true;
        view.check_from = @min(view.check_from, row);
    }

    /// Consume once after the frame. The view owns the bytes until the next activation.
    pub fn take_web_url(view: *View) ?[:0]const u8 {
        const len = view.web_len;
        if (len == 0) return null;
        view.web_len = 0;
        return view.web_bytes[0..len :0];
    }

    /// Consume once after drawing the timeline. The view owns the path until the next click.
    pub fn take_source(view: *View) ?markdown.SourceTarget {
        const len = view.source_len;
        if (len == 0) return null;
        view.source_len = 0;
        return .{ .path = view.source_bytes[0..len], .line = view.source_line };
    }

    fn open_web(view: *View, url: markdown.WebUrl) void {
        @memcpy(view.web_bytes[0..url.bytes.len], url.bytes);
        view.web_bytes[url.bytes.len] = 0;
        view.web_len = @intCast(url.bytes.len);
    }

    fn open_source(view: *View, target: markdown.SourceTarget) void {
        std.debug.assert(target.path.len <= view.source_bytes.len);
        @memcpy(view.source_bytes[0..target.path.len], target.path);
        view.source_len = @intCast(target.path.len);
        view.source_line = target.line;
    }

    /// Consumes a pending per-message Fork here request once after the frame.
    pub fn take_fork(view: *View) ?ForkRequest {
        const req = view.fork_request;
        view.fork_request = null;
        return req;
    }

    /// The command of a code block's Run, once after the frame: the app types it into a
    /// terminal.
    pub fn take_run(view: *View) ?[]const u8 {
        const len = view.run_len;
        if (len == 0) return null;
        view.run_len = 0;
        return view.run_bytes[0..len];
    }

    /// Keeps the command of a shell block's text for `take_run`; a longer one does not run.
    fn request_run(view: *View, text: []const u8) void {
        var writer: std.Io.Writer = .fixed(&view.run_bytes);
        markdown.shell_command(text, &writer) catch {
            view.run_len = 0;
            return;
        };
        view.run_len = @intCast(writer.buffered().len);
    }

    pub const CiteAction = enum(u8) { cite, reply, reply_voice };

    pub const CiteRequest = struct {
        body: []const u8,
        action: CiteAction,
    };

    pub fn take_cite(view: *View) ?CiteRequest {
        if (view.cite_len == 0) return null;
        const len = view.cite_len;
        const action = view.cite_action;
        view.cite_len = 0;
        view.cite_action = .cite;
        return .{ .body = view.cite_bytes[0..len], .action = action };
    }

    fn fence_wraps(view: *const View, block: BlockKey, wrap_lines: bool) bool {
        return markdown.code_wraps(view.fence_wrap.get(block), wrap_lines);
    }

    /// Consume once after the frame, before its text is released.
    pub fn take_rich_export(view: *View) ?rich_view.ExportRequest {
        const request = view.rich_export;
        view.rich_export = null;
        return request;
    }

    /// Consumes the subagent tab index requested by clicking a tool row's subagent link.
    pub fn take_open_subagent(view: *View) ?u32 {
        const index = view.open_subagent_index orelse return null;
        view.open_subagent_index = null;
        return index;
    }

    /// Consumes the user prompt row index requested by clicking Retry on a failed turn.
    pub fn take_retry_row(view: *View) ?u32 {
        const row = view.retry_row orelse return null;
        view.retry_row = null;
        return row;
    }

    /// Consumes a click on the empty first-run timeline's "Set up a provider" button.
    pub fn take_setup_provider(view: *View) bool {
        if (!view.setup_provider_clicked) return false;
        view.setup_provider_clicked = false;
        return true;
    }
    /// Whether tool `row` shows its full output ("Show all").
    /// reference: src/gui/app_tools.odin:878-881 (tool_out_full)
    pub fn tool_out_full(view: *const View, row: u32) bool {
        return view.output_full.isSet(row);
    }

    /// Whether tool `row`'s output wraps: its explicit per-row toggle if set, else `default_wrap`.
    /// reference: src/gui/app_tools.odin:871-874 (out_wraps)
    pub fn out_wraps(view: *const View, row: u32, default_wrap: bool) bool {
        if (view.output_wrap_set.isSet(row)) return view.output_wrap.isSet(row);
        return default_wrap;
    }

    /// Ensures `view.tool_outs` holds the prepared plain output for `row` before rendering or
    /// copying cached `.output` line offsets (an older row may have been LRU-evicted after layout).
    fn ensure_tool_out(view: *View, gpa: Allocator, row: RowView) Allocator.Error!void {
        if (row.body.len == 0) return;
        _ = try view.tool_outs.get_or_prepare(
            gpa,
            row.index,
            row.title,
            row.body,
            row.body_code.len == 0,
            if (row.detail == .tool) row.detail.tool.presentation else null,
        );
    }

    /// The prepared plain output text for `row` (ANSI stripped, tabs expanded, bash exit line
    /// removed), falling back to `row.body` if not prepared yet.
    pub fn out_text(view: *const View, row_index: u32, row: RowView) []const u8 {
        if (view.tool_outs.find(row_index)) |prepared| {
            if (prepared.output.raw_prefix and prepared.output.plain_len <= row.body.len) {
                return row.body[0..prepared.output.plain_len];
            }
            return prepared.output.plain;
        }
        return row.body;
    }

    /// Consumes the image path requested by the timeline image context menu.
    pub fn take_open_image(view: *View) ?[]const u8 {
        const len = view.open_image_len;
        if (len == 0) return null;
        view.open_image_len = 0;
        return view.open_image_bytes[0..len];
    }

    pub fn take_user_fold_clicked(view: *View) bool {
        const clicked = view.user_fold_clicked;
        view.user_fold_clicked = false;
        return clicked;
    }

    fn request_open_image(view: *View, path: []const u8) void {
        const n = @min(path.len, view.open_image_bytes.len);
        @memcpy(view.open_image_bytes[0..n], path[0..n]);
        view.open_image_len = @intCast(n);
    }

    fn find_session_seen(view: *View, sid: []const u8) ?*SessionSeen {
        for (view.session_seen.items) |*entry| {
            if (std.mem.eql(u8, entry.slice(), sid)) return entry;
        }
        return null;
    }

    fn record_session_seen(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        sid: []const u8,
        rows_now: u32,
    ) Allocator.Error!void {
        const ts = latest_timestamp_s(timeline, rows_now);
        if (view.find_session_seen(sid)) |entry| {
            entry.last_row = last_row_key(timeline, rows_now);
            if (ts > 0) entry.at_s = ts;
            entry.last_use = view.next_cache_tick();
            return;
        }
        var item: SessionSeen = .{
            .last_row = last_row_key(timeline, rows_now),
            .at_s = ts,
            .last_use = view.next_cache_tick(),
        };
        const n = @min(sid.len, item.id.len);
        @memcpy(item.id[0..n], sid[0..n]);
        item.id_len = @intCast(n);
        if (view.session_seen.items.len < SESSION_SEEN_MAX) {
            try view.session_seen.append(gpa, item);
            return;
        }
        // At the limit the least recently seen session gives its place.
        var oldest: usize = 0;
        for (view.session_seen.items, 0..) |entry, index| {
            if (entry.last_use < view.session_seen.items[oldest].last_use) oldest = index;
        }
        view.session_seen.items[oldest] = item;
    }
    /// Records the session's current row count as seen when leaving it (src/gui/app_unseen.odin:25)
    /// so returning later only marks items added while away instead of jumping back to old rows.
    pub fn mark_session_seen(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        sid: []const u8,
    ) void {
        if (sid.len == 0) return;
        const rows_now = timeline.row_count();
        if (rows_now == 0) return;
        view.record_session_seen(gpa, timeline, sid, rows_now) catch |err| {
            std.log.warn("timeline: mark_session_seen failed: {t}", .{err});
        };
    }

    fn track_session_unseen(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        sid: []const u8,
        rows_now: u32,
    ) Allocator.Error!void {
        if (!view.loaded_seen_checked) {
            if (rows_now == 0) return;
            view.loaded_seen_checked = true;
            if (view.find_session_seen(sid)) |prev| {
                if (first_row_after(timeline, prev.last_row)) |row| {
                    view.unseen_at = @as(usize, row) + 1;
                    view.unseen_since_s = prev.at_s;
                    view.unseen_reached = false;
                    // The rows that came while away are not a prompt sent from this view.
                    view.rows_seen = rows_now;
                    return;
                }
            }
            try view.record_session_seen(gpa, timeline, sid, rows_now);
            return;
        }
        if (view.unseen_at == null) {
            try view.record_session_seen(gpa, timeline, sid, rows_now);
        }
    }

    pub fn deinit(view: *View, gpa: Allocator) void {
        view.rich_cache.clear(gpa);
        view.tool_outs.deinit(gpa);
        view.user_folds.deinit(gpa);
        view.notice_open.deinit(gpa);
        view.user_images_heights.deinit(gpa);
        view.session_seen.deinit(gpa);
        view.rail.users.deinit(gpa);
        view.fence_wrap.deinit(gpa);
        view.mermaid_source.deinit(gpa);
        view.mermaid_heights.deinit(gpa);
        view.fx2_heights.deinit(gpa);
        view.bulk_diff_open.deinit(gpa);
        view.notice_card_heights.deinit(gpa);
        view.code_scrolls.deinit(gpa);
        view.output_scrolls.deinit(gpa);
        view.clear_lua_displays(gpa);
        view.lua_displays.deinit(gpa);
        view.grids.deinit(gpa);
        view.rows.deinit(gpa);
        view.line_starts.deinit(gpa);
        view.cached.deinit(gpa);
        view.pieces.deinit(gpa);
        view.row_flags_by_id.deinit(gpa);
        view.last_row_ids.deinit(gpa);
        view.turn_fold_ids.deinit(gpa);
        view.last_turn_ids.deinit(gpa);
        view.card_folds.deinit(gpa);
        view.folds.deinit(gpa);
        view.* = undefined;
    }

    pub fn reset_content(view: *View) void {
        const seek = view.seek;
        const shown = view.scroll_anchor;
        const lost_row = view.lost_row;
        var choices: Choices = .{};
        choices.exchange(view);
        view.reset();
        choices.exchange(view);
        // The nearest rows show for a place that did not load: they stay, with no new notice.
        if (seek) |early| if (early.kept) |kept| {
            view.go_to_anchor(shown);
            view.seek = .{ .since_ms = early.since_ms, .kept = kept };
        };
        view.lost_row = lost_row;
        view.restore_scroll_anchor();
    }

    /// Re-anchors the shared scroll list after restoring a tab's `Choices`.
    pub fn restore_scroll_anchor(view: *View) void {
        const keep_pos = view.away or view.find.shown or !view.scroll_anchor.follow_tail;
        view.restore_top = keep_pos;
        view.restore_anchor = keep_pos and view.scroll_anchor.item_id != 0;
        if (view.seek) |seek| {
            if (seek.kept == null) view.seek = null;
        } else if (view.restore_anchor and view.scroll_anchor.item_id == view.lost_row) {
            // The notice came already for this row: the rows show while its pages load.
            view.seek = .{ .since_ms = 0, .kept = view.scroll_anchor };
        }
        view.scroll_reset = true;
        if (!keep_pos and (view.cursor == null or view.cursor_pointed)) {
            view.follow_requested = true;
        }
    }

    pub fn reset(view: *View) void {
        view.find = .{};
        view.has_vbar = false;
        view.vbar_redo_pending = false;
        view.selection.reset();
        view.turn_sel_cache.reset();
        view.cursor = null;
        view.cursor_id = 0;
        view.cursor_pointed = false;
        view.last_first = 0;
        view.released = false;
        view.scroll_anchor = .{};
        view.restore_top = false;
        view.restore_anchor = false;
        view.caught_up_seq = 0;
        view.seek = null;
        view.lost_place = null;
        view.lost_row = 0;
        view.fence_wrap.clearRetainingCapacity();
        view.mermaid_source.clearRetainingCapacity();
        view.mermaid_heights.clearRetainingCapacity();
        view.fx2_heights.clearRetainingCapacity();
        view.fx2_heights_key = 0;
        view.inline_diff_sel.reset();
        view.bulk_diff_open.clearRetainingCapacity();
        view.notice_card_heights.clearRetainingCapacity();
        view.notice_card_heights_key = 0;
        view.notice_card_epoch +%= 1;
        view.inbox_action = null;
        view.code_scrolls.clearRetainingCapacity();
        view.output_scrolls.clearRetainingCapacity();
        view.output_box_count = 0;
        view.fold_target_count = 0;
        view.cite_len = 0;
        view.cite_action = .cite;
        view.open = .empty;
        view.flags_toggled = .empty;
        view.row_flags_by_id.clearRetainingCapacity();
        view.last_row_ids.clearRetainingCapacity();
        view.groups_open = .empty;
        view.groups_touched = .empty;
        view.turn_folds_open = .empty;
        view.turn_fold_ids.clearRetainingCapacity();
        view.last_turn_ids.clearRetainingCapacity();
        view.calls_open = .empty;
        view.code_closed = .empty;
        view.code_full = .empty;
        view.calls_full = .empty;
        view.script_summary = .empty;
        view.script_raw = .empty;
        view.script_raw_epoch +%= 1;
        view.copy_pending = null;
        view.copied = null;
        view.hot_script = null;
        view.output_closed = .empty;
        view.output_full = .empty;
        view.output_wrap = .empty;
        view.output_wrap_set = .empty;
        view.diff_full = .empty;
        view.tool_outs_reset = true;
        view.user_folds.clear();
        view.notice_open.clearRetainingCapacity();
        view.notice_details_open = .empty;
        view.dismissed_notices = .empty;
        view.ctx_menu.destroy();
        view.fork_request = null;
        view.user_images_key = 0;
        view.open_image_len = 0;
        view.unseen_at = null;
        view.unseen_since_s = 0;
        view.loaded_seen_checked = false;
        view.open_subagent_index = null;
        view.retry_row = null;
        view.working_since_ms = null;
        view.working_turn_hash = 0;
        view.retry_until_ms = null;
        view.follow_requested = false;
        view.scroll_reset = true;
        view.away = false;
        view.at_tail = false;
        view.at_top = false;
        view.older_wanted = false;
        view.clear_older_retry();
        view.rows_seen = 0;
        view.card_folds.clearRetainingCapacity();
        view.open_diff_turn = 0;
        view.link_epoch +%= 1;
        view.rich_reset = true;
        view.web_len = 0;
        view.source_len = 0;
        view.shift = 0;
        view.wheel_row = null;
        view.shift_px = 0;
        view.shift_remainder = 0;
        view.goto_pending = null;
        view.pulse = null;
        view.goto_target = null;
        view.rail.reset();
        view.rail.forget();
        view.rail_go = null;
        view.last_list = .none;
        view.last_outer = .none;
        view.forget();
    }

    /// `added` rows came before the first row (`Timeline.prepend`): the choices of each row
    /// move with it, every row lays out again, and the next frame keeps the line at the top
    /// of the view on its row. The turn folds the user opened close: they are keyed by a
    /// turn's place, which the new rows change.
    pub fn prepend_rows(view: *View, gpa: Allocator, added: u32) Allocator.Error!void {
        if (view.seek) |*seek| {
            seek.pages += 1;
            seek.ask_at_ms = 0;
            seek.quiet_since_ms = null;
        }
        if (added == 0) return;
        assert(added <= timeline_file.ROWS_MAX);
        if (view.copy_pending) |*request| request.row += added;
        if (view.copied) |*copied| copied.row += added;
        if (view.hot_script) |*script| script.* += added;
        try shift_map(u32, u32, gpa, &view.notice_open, added);
        try shift_map(u32, OutputScroll, gpa, &view.output_scrolls, added);
        try shift_map(u32, LuaShown, gpa, &view.lua_displays, added);
        try shift_map(u32, f32, gpa, &view.user_images_heights, added);
        try shift_map(usize, u8, gpa, &view.user_folds.steps, added);
        try shift_map(usize, void, gpa, &view.user_folds.opened, added);
        try shift_blocks(bool, gpa, &view.fence_wrap, added);
        try shift_blocks(bool, gpa, &view.mermaid_source, added);
        try shift_blocks(f32, gpa, &view.mermaid_heights, added);
        try shift_map(u32, f32, gpa, &view.fx2_heights, added);
        view.fx2_heights_key = 0;
        try shift_blocks(bool, gpa, &view.bulk_diff_open, added);
        try shift_blocks(f32, gpa, &view.notice_card_heights, added);
        view.notice_card_heights_key = 0;
        if (view.inline_diff_sel.active) view.inline_diff_sel.diff_key += added;
        if (view.inbox_action) |*ia| ia.row += added;
        try shift_blocks(CodeScrollEntry, gpa, &view.code_scrolls, added);
        try view.flush_all_row_flags(gpa, null);
        try view.flush_turn_folds(gpa);
        view.last_row_ids.clearRetainingCapacity();
        view.last_turn_ids.clearRetainingCapacity();
        const sets = [_]*RowSet{
            &view.open,                &view.groups_open,       &view.groups_touched,
            &view.calls_open,          &view.output_closed,     &view.output_full,
            &view.code_closed,         &view.code_full,         &view.calls_full,
            &view.output_wrap,         &view.output_wrap_set,   &view.diff_full,
            &view.notice_details_open, &view.dismissed_notices, &view.script_summary,
            &view.script_raw,
        };
        for (sets) |set| shift_set(set, added);
        view.turn_folds_open = .empty;
        if (view.cursor) |row| view.cursor = row + added;
        if (view.wheel_row) |row| view.wheel_row = row + added;
        if (view.retry_row) |row| view.retry_row = row + added;
        if (view.fork_request) |*req| req.row += added;
        if (view.unseen_at) |at| view.unseen_at = at + added;
        for (&view.cite_sources) |*source| source.row += added;
        view.rows_seen += added;
        view.pulse = null;
        view.goto_pending = null;
        view.goto_target = null;
        view.rail_go = null;
        view.output_box_count = 0;
        view.fold_target_count = 0;
        view.fold_targets_overflow = false;
        view.selection.reset();
        view.turn_sel_cache.reset();
        view.tool_outs_reset = true;
        view.rich_reset = true;
        // The list stays: the next frame moves its offset by the lines of the new rows.
        const list = view.last_list;
        view.forget();
        view.last_list = list;
        view.at_top = false;
        view.prepended += added;
    }

    /// First delay before retrying a failed `session/items` read, in milliseconds.
    pub const OLDER_RETRY_BASE_MS: u64 = 1000;
    /// Longest delay between `session/items` retries, in milliseconds.
    pub const OLDER_RETRY_MAX_MS: u64 = 16_000;
    /// Maximum consecutive automatic retries before waiting for a new arrival at the top.
    pub const OLDER_RETRY_LIMIT: u8 = 5;

    /// Records a failed `session/items` call and schedules a bounded exponential retry
    /// up to `OLDER_RETRY_LIMIT` while the list stays at its first line or seeks its kept row.
    pub fn note_older_failed(view: *View) void {
        if (view.seek) |*seek| seek.ask_at_ms = 0;
        if (view.older_retries >= OLDER_RETRY_LIMIT) {
            if (view.seek) |*seek| seek.failed = true;
            view.older_retry_delay_ms = 0;
            view.older_retry_at_ms = null;
            return;
        }
        const shift: u6 = @intCast(@min(view.older_retries, 4));
        view.older_retry_delay_ms = @min(OLDER_RETRY_MAX_MS, OLDER_RETRY_BASE_MS << shift);
        view.older_retry_at_ms = null;
        view.older_retries += 1;
    }

    /// True when no `session/items` retry waits, or when its time came: the wait ends then.
    fn older_retry_ready(view: *View, ctx: *Context) bool {
        if (view.older_retry_delay_ms == 0) return true;
        const target_ms = view.older_retry_at_ms orelse
            (ctx.now_ms +| view.older_retry_delay_ms);
        view.older_retry_at_ms = target_ms;
        if (ctx.now_ms < target_ms) {
            ctx.wake_at(target_ms, @src());
            return false;
        }
        view.older_retry_delay_ms = 0;
        view.older_retry_at_ms = null;
        return true;
    }

    /// Cancels any pending `session/items` retry and resets its backoff counter.
    pub fn clear_older_retry(view: *View) void {
        view.older_retry_delay_ms = 0;
        view.older_retry_at_ms = null;
        view.older_retries = 0;
    }

    /// Frees the laid-out lines past what a session switch keeps. Call it after `reset`: the
    /// lists are empty then.
    pub fn release_lines(view: *View, gpa: Allocator) void {
        assert(view.cached.items.len == 0);
        assert(view.rows.items.len == 0);
        if (view.cached.capacity > VIEW_LINES_KEPT) view.cached.clearAndFree(gpa);
        if (view.rows.capacity > VIEW_ROWS_KEPT) view.rows.clearAndFree(gpa);
        if (view.line_starts.capacity > VIEW_ROWS_KEPT) view.line_starts.clearAndFree(gpa);
    }

    /// Drops the cached lines: each row lays out again.
    fn forget(view: *View) void {
        view.last_list = .none;
        view.last_outer = .none;
        view.fold_target_count = 0;
        view.fold_targets_overflow = false;
        view.pixel_first = 0;
        view.pixel_offset = 0;
        view.rich_count = 0;
        view.rows.clearRetainingCapacity();
        view.folds.clearRetainingCapacity();
        view.line_starts.clearRetainingCapacity();
        view.starts_valid = 0;
        view.cached.clearRetainingCapacity();
        view.grids.clearRetainingCapacity();
        view.stale = 0;
        view.revision = null;
        view.check_from = CHECK_NONE;
        view.width_settle_next = 0;
        view.width_redo_pending = false;
    }

    /// Shows or hides the output of `row` from the next frame. Closed, the row folds its
    /// patch again. A script opens with all its parts: a jump or a search shows a line in them.
    pub fn set_open(view: *View, row: u32, value: bool) void {
        assert(row < timeline_file.ROWS_MAX);
        view.open.setValue(row, value);
        view.script_summary.unset(row);
        if (view.script_raw.isSet(row)) {
            view.script_raw.unset(row);
            view.script_raw_epoch +%= 1;
        }
        view.flags_toggled.set(row);
        if (!value) view.diff_full.unset(row);
        view.check_from = @min(view.check_from, row);
    }

    /// Opens or closes `row` for a press on it. A script opens to its summary; one with nothing
    /// to sum up opens with all its parts.
    fn press_row(view: *View, timeline: *const Timeline, index: u32) void {
        const opens = !view.open.isSet(index);
        view.set_open(index, opens);
        const row = timeline.row(index);
        if (!opens or !is_script(row)) return;
        if (calls_of(timeline, index) > 0) view.calls_open.set(index);
        const facts = script_facts(timeline, row);
        const has_summary = calls_of(timeline, index) > 0 or facts.files.len > 0 or
            facts.commands.len > 0 or facts.returned.len > 0;
        view.script_summary.setValue(index, has_summary);
    }

    /// How much of script `row` shows.
    pub fn disclosure(view: *const View, row: u32) tool_row.ToolDisclosure {
        if (!view.open.isSet(row)) return .compact;
        const is_full = !view.script_summary.isSet(row) or view.script_raw.isSet(row);
        return if (is_full) .full else .summary;
    }

    fn row_open_key(row: RowView) u64 {
        if (row.id.len == 0) return 0;
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&row.kind));
        hasher.update(row.id);
        const h = hasher.final();
        return if (h == 0) 1 else h;
    }

    /// Reads the rows, not `last_row_ids`: a new tail with as many rows leaves those stale.
    fn find_row_by_id(timeline: *const Timeline, item_id: u64) ?u32 {
        if (item_id == 0) return null;
        for (0..timeline.row_count()) |i| {
            const row: u32 = @intCast(i);
            if (row_open_key(timeline.row(row)) == item_id) return row;
        }
        return null;
    }

    /// True when the view goes below the divider after it reached it: the new rows are read.
    fn moved_past_unseen(view: *View, first: u32, divider: u32) bool {
        if (first <= divider) {
            view.unseen_reached = true;
            return false;
        }
        return view.unseen_reached;
    }

    fn last_row_key(timeline: *const Timeline, count: u32) u64 {
        var row = count;
        while (row > 0) {
            row -= 1;
            const row_key = row_open_key(timeline.row(row));
            if (row_key != 0) return row_key;
        }
        return 0;
    }

    /// The first row with an id after the row `item_id`; null when that row is not loaded.
    fn first_row_after(timeline: *const Timeline, item_id: u64) ?u32 {
        const seen = find_row_by_id(timeline, item_id) orelse return null;
        for (seen + 1..timeline.row_count()) |row| {
            if (row_open_key(timeline.row(@intCast(row))) != 0) return @intCast(row);
        }
        return null;
    }

    fn resolve_restore_top(view: *const View, timeline: *const Timeline, count: u32) u32 {
        const line = if (view.restore_anchor) view.anchored_line(timeline) else null;
        return @min(line orelse view.last_first, count - 1);
    }

    /// The key that names `row` in an anchor; 0 for a prompt whose id changes at its reply.
    fn anchor_key(row: RowView) u64 {
        return if (std.mem.eql(u8, row.id, Timeline.PENDING_USER_ID)) 0 else row_open_key(row);
    }

    /// The anchor of `row` at the top of the view: the nearest row with an id names its place.
    fn anchor_at(timeline: *const Timeline, row: u32) ScrollAnchor {
        const count = timeline.row_count();
        assert(row < count);
        const keyed = above: {
            var above = row + 1;
            while (above > 0) {
                above -= 1;
                if (anchor_key(timeline.row(above)) != 0) break :above above;
            }
            for (row + 1..count) |below| {
                if (anchor_key(timeline.row(@intCast(below))) != 0) break :above below;
            }
            return .{};
        };
        return .{
            .item_id = row_open_key(timeline.row(@intCast(keyed))),
            .row_delta = @intCast(@as(i64, row) - @as(i64, @intCast(keyed))),
            .at_s = timeline.row(@intCast(keyed)).at_s,
        };
    }

    /// The top row that `scroll_anchor` keeps; null when its item has no row.
    fn anchored_row(view: *const View, timeline: *const Timeline) ?u32 {
        return anchored_row_of(timeline, view.scroll_anchor);
    }

    fn anchored_row_of(timeline: *const Timeline, anchor: ScrollAnchor) ?u32 {
        const keyed = find_row_by_id(timeline, anchor.item_id) orelse return null;
        const row = @as(i64, keyed) + anchor.row_delta;
        return @intCast(std.math.clamp(row, 0, timeline.row_count() - 1));
    }

    /// The line that `scroll_anchor` keeps at the top; null when its row has no layout.
    fn anchored_line(view: *const View, timeline: *const Timeline) ?u32 {
        const row = view.anchored_row(timeline) orelse return null;
        if (row + 1 >= view.line_starts.items.len) return null;
        const start = view.line_starts.items[row];
        const lines = view.line_starts.items[row + 1] -| start;
        if (lines == 0) return start;
        const anchor = &view.scroll_anchor;
        const offset = if (anchor.wrap_width == view.wrap_width or anchor.row_lines == 0)
            anchor.line_offset
        else
            @as(u64, anchor.line_offset) * lines / anchor.row_lines;
        return start + @as(u32, @intCast(@min(offset, lines - 1)));
    }

    /// A row at the top of the view and the line of it that is there.
    const TopPlace = struct { row: u32, line: u32 };

    /// The place that the last frame showed at the top; null while the view follows the end, or
    /// when the rows or their folds are not those of that frame.
    fn held_top(view: *const View, timeline: *const Timeline) ?TopPlace {
        const is_placed = view.away or (view.key_cursor() and !view.at_tail);
        if (!is_placed or view.follow_requested or view.restore_top) return null;
        if (view.prepended > 0 or view.last_list == .none) return null;
        if (view.starts_valid != view.rows.items.len) return null;
        if (view.last_first >= view.line_count()) return null;
        const row = view.row_of_line(view.last_first);
        if (row >= timeline.row_count()) return null;
        const line = view.last_first - view.line_starts.items[row];
        const now = anchor_at(timeline, row);
        const seen = &view.scroll_anchor;
        if (now.item_id != seen.item_id or now.row_delta != seen.row_delta) return null;
        return .{ .row = row, .line = line };
    }

    /// Moves the list by the lines that rows above `place` got or lost, so that its row stays at
    /// the top. A row that a fold hides gives the place to the next line that shows.
    fn hold_top(view: *View, ctx: *Context, place: TopPlace) Error!void {
        if (place.row + 1 >= view.line_starts.items.len) return;
        const start = view.line_starts.items[place.row];
        const lines = view.line_starts.items[place.row + 1] - start;
        const line = start + @min(place.line, lines -| 1);
        if (line == view.last_first) return;
        const saved = try titan.scroll.ScrollBookmark.save_if_present(ctx, view.last_list) orelse
            return;
        var bookmark = saved;
        bookmark.state.offset = bookmark.state.offset -| view.last_first +| line;
        try bookmark.restore(ctx, view.last_list);
        view.last_first = line;
    }

    /// Asks for older pages until the kept row is loaded; true: this frame has no place to show.
    /// After a failed read, or a long wait, the nearest loaded row shows and the read goes on.
    /// When no page can bring the row, the anchor moves to the nearest loaded row.
    fn seek_anchor(view: *View, ctx: *Context, timeline: *const Timeline) bool {
        const count = timeline.row_count();
        if (view.follow_requested) view.restore_anchor = false;
        const early = if (view.seek) |seek| seek.kept else null;
        const wanted = if (early != null) !view.place_taken(ctx) else view.restore_anchor;
        if (!wanted or count == 0) {
            view.seek = null;
            return false;
        }
        const anchor = early orelse view.scroll_anchor;
        if (anchored_row_of(timeline, anchor) != null) {
            if (early != null) view.go_to_anchor(anchor);
            view.seek = null;
            return false;
        }
        // A new snapshot can start after the row that shows meanwhile.
        if (early != null and view.restore_anchor and view.anchored_row(timeline) == null) {
            view.go_to_anchor(anchor_at(timeline, 0));
        }
        if (view.seek == null) view.seek = .{ .since_ms = ctx.now_ms };
        const seek = &view.seek.?;
        const older = timeline.history_cursor() != null;
        const too_far = seek.pages >= AnchorSeek.PAGES_MAX or
            timeline.store.items.len >= AnchorSeek.BYTES_MAX;
        if (older and !too_far and !seek.failed) {
            if (view.older_retry_ready(ctx)) {
                if (ctx.now_ms >= seek.ask_at_ms) {
                    view.older_wanted = true;
                    const wait_ms = if (early == null) AnchorSeek.ASK_MS else AnchorSeek.SHOW_MS;
                    seek.ask_at_ms = ctx.now_ms +| wait_ms;
                }
                ctx.wake_at(seek.ask_at_ms, @src());
            }
            if (early != null) return false;
            const quiet_since_ms = seek.quiet_since_ms orelse ctx.now_ms;
            seek.quiet_since_ms = quiet_since_ms;
            const show_ms = quiet_since_ms +| AnchorSeek.SHOW_MS;
            if (view.older_retries == 0 and ctx.now_ms < show_ms) {
                const hint_ms = seek.since_ms +| AnchorSeek.HINT_MS;
                ctx.wake_at(if (ctx.now_ms < hint_ms) hint_ms else show_ms, @src());
                return true;
            }
            seek.kept = anchor;
            if (seek.ask_at_ms != 0) seek.ask_at_ms = ctx.now_ms +| AnchorSeek.SHOW_MS;
            view.lost_place = .read_failed;
            view.go_to_anchor(anchor_at(timeline, 0));
            return false;
        }
        // The nearest row shows already, with its reason: no second move.
        if (older and early != null) {
            view.lost_row = view.scroll_anchor.item_id;
            view.seek = null;
            return false;
        }
        if (older) view.lost_place = if (seek.failed) .read_failed else .too_far;
        const nearest = if (older) 0 else nearest: {
            const gone_at = anchor.at_s orelse break :nearest 0;
            for (0..count) |index| {
                const row: u32 = @intCast(index);
                const at_s = timeline.row(row).at_s orelse continue;
                if (at_s >= gone_at) break :nearest row;
            }
            break :nearest count - 1;
        };
        view.go_to_anchor(anchor_at(timeline, nearest));
        if (older) view.lost_row = view.scroll_anchor.item_id;
        view.seek = null;
        return false;
    }

    /// The next layout puts the row of `anchor` at the top.
    fn go_to_anchor(view: *View, anchor: ScrollAnchor) void {
        view.scroll_anchor = anchor;
        view.scroll_anchor.follow_tail = false;
        view.restore_anchor = anchor.item_id != 0;
        view.restore_top = true;
        view.away = true;
    }

    /// True when the user chose another place while the nearest loaded row shows: a wheel or a
    /// press on the list (also one that moves nothing), a jump, or the keyboard cursor.
    fn place_taken(view: *const View, ctx: *Context) bool {
        if (view.follow_requested or view.goto_pending != null or view.goto_target != null or
            view.rail_go != null or view.find.go or view.key_cursor()) return true;
        const box = ctx.box_of(view.last_outer) orelse return false;
        const list: titan.context.Target = .{
            .id = view.last_outer,
            .box = box,
            .layer = ctx.layer,
        };
        for (ctx.frame_events()) |*event| {
            // A press on a notice above the list is not for the list.
            const taken = switch (event.data) {
                .wheel => ctx.match(event, list, @src()),
                .mouse => |mouse| if (mouse.action == .press)
                    ctx.match_point(mouse.position, list)
                else
                    continue,
                else => continue,
            };
            if (taken == .yes) return true;
        }
        return false;
    }

    /// The user put the cursor on a row with the keys: the list stays at that row.
    fn key_cursor(view: *const View) bool {
        return view.cursor != null and !view.cursor_pointed;
    }

    fn read_row_flags(view: *const View, row: u32) RowFlags {
        return .{
            .open = view.open.isSet(row),
            .groups_open = view.groups_open.isSet(row),
            .groups_touched = view.groups_touched.isSet(row),
            .calls_open = view.calls_open.isSet(row),
            .code_closed = view.code_closed.isSet(row),
            .code_full = view.code_full.isSet(row),
            .calls_full = view.calls_full.isSet(row),
            .output_closed = view.output_closed.isSet(row),
            .output_full = view.output_full.isSet(row),
            .output_wrap = view.output_wrap.isSet(row),
            .output_wrap_set = view.output_wrap_set.isSet(row),
            .diff_full = view.diff_full.isSet(row),
            .notice_details_open = view.notice_details_open.isSet(row),
            .script_summary = view.script_summary.isSet(row),
            .script_raw = view.script_raw.isSet(row),
        };
    }

    fn apply_row_flags(view: *View, row: u32, flags: RowFlags) bool {
        const before = view.read_row_flags(row);
        if (before == flags) return false;
        view.open.setValue(row, flags.open);
        view.groups_open.setValue(row, flags.groups_open);
        view.groups_touched.setValue(row, flags.groups_touched);
        view.calls_open.setValue(row, flags.calls_open);
        view.code_closed.setValue(row, flags.code_closed);
        view.code_full.setValue(row, flags.code_full);
        view.calls_full.setValue(row, flags.calls_full);
        view.output_closed.setValue(row, flags.output_closed);
        view.output_full.setValue(row, flags.output_full);
        view.output_wrap.setValue(row, flags.output_wrap);
        view.output_wrap_set.setValue(row, flags.output_wrap_set);
        view.diff_full.setValue(row, flags.diff_full);
        view.notice_details_open.setValue(row, flags.notice_details_open);
        view.script_summary.setValue(row, flags.script_summary);
        if (view.script_raw.isSet(row) != flags.script_raw) {
            view.script_raw.setValue(row, flags.script_raw);
            view.script_raw_epoch +%= 1;
        }
        if (before.groups_open != flags.groups_open or
            before.groups_touched != flags.groups_touched)
        {
            view.starts_valid = @min(view.starts_valid, row);
        }
        return true;
    }

    fn put_row_flags(
        view: *View,
        gpa: Allocator,
        id_key: u64,
        flags: RowFlags,
    ) Allocator.Error!void {
        if (id_key == 0) return;
        if (flags.is_empty()) {
            _ = view.row_flags_by_id.remove(id_key);
        } else {
            try view.row_flags_by_id.put(gpa, id_key, flags);
        }
    }

    fn flush_flags_toggled(
        view: *View,
        gpa: Allocator,
        timeline: ?*const Timeline,
    ) Allocator.Error!void {
        var it = view.flags_toggled.iterator(.{});
        while (it.next()) |idx| {
            const row: u32 = @intCast(idx);
            const id_key: u64 = if (row < view.last_row_ids.items.len and
                view.last_row_ids.items[row] != 0)
                view.last_row_ids.items[row]
            else if (timeline) |tl|
                if (row < tl.row_count()) row_open_key(tl.row(row)) else 0
            else
                0;
            try view.put_row_flags(gpa, id_key, view.read_row_flags(row));
        }
        view.flags_toggled = .empty;
    }

    fn flush_all_row_flags(
        view: *View,
        gpa: Allocator,
        timeline: ?*const Timeline,
    ) Allocator.Error!void {
        const prev_len: u32 = @intCast(view.last_row_ids.items.len);
        if (prev_len > 0) {
            if (view.cursor) |c| {
                if (c < prev_len and view.last_row_ids.items[c] != 0) {
                    view.cursor_id = view.last_row_ids.items[c];
                }
            } else {
                view.cursor_id = 0;
            }
            for (view.last_row_ids.items, 0..) |id_key, i| {
                if (id_key == 0) continue;
                const row: u32 = @intCast(i);
                const cur = view.read_row_flags(row);
                if (!cur.is_empty()) {
                    try view.row_flags_by_id.put(gpa, id_key, cur);
                } else if (view.row_flags_by_id.count() > 0) {
                    _ = view.row_flags_by_id.remove(id_key);
                }
            }
            if (view.flags_toggled.count() > 0) {
                var it = view.flags_toggled.iterator(.{});
                while (it.next()) |idx| {
                    const row: u32 = @intCast(idx);
                    if (row < prev_len) continue;
                    const id_key: u64 = if (timeline) |tl|
                        if (row < tl.row_count()) row_open_key(tl.row(row)) else 0
                    else
                        0;
                    try view.put_row_flags(gpa, id_key, view.read_row_flags(row));
                }
                view.flags_toggled = .empty;
            }
            return;
        }
        if (view.flags_toggled.count() > 0) {
            try view.flush_flags_toggled(gpa, timeline);
        }
        const tl = timeline orelse return;
        const count = tl.row_count();
        if (view.cursor) |c| {
            if (c < count and view.cursor_id == 0) {
                view.cursor_id = row_open_key(tl.row(c));
            }
        }
        const sets = [_]*const RowSet{
            &view.open,                &view.groups_open,     &view.groups_touched,
            &view.calls_open,          &view.output_closed,   &view.output_full,
            &view.code_closed,         &view.code_full,       &view.calls_full,
            &view.output_wrap,         &view.output_wrap_set, &view.diff_full,
            &view.notice_details_open, &view.script_summary,  &view.script_raw,
        };
        for (sets) |set| {
            var it = set.iterator(.{});
            while (it.next()) |idx| {
                const row: u32 = @intCast(idx);
                if (row >= count) break;
                const id_key = row_open_key(tl.row(row));
                if (id_key == 0) continue;
                const existing = view.row_flags_by_id.get(id_key) orelse RowFlags{};
                try view.row_flags_by_id.put(gpa, id_key, existing.merge(view.read_row_flags(row)));
            }
        }
    }

    fn sync_row_flags(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        full_resync: bool,
    ) Allocator.Error!void {
        const count = timeline.row_count();
        if (count == 0) return;
        const prev_len: u32 = @intCast(view.last_row_ids.items.len);
        if (!full_resync and prev_len == count) {
            if (view.flags_toggled.count() > 0) {
                try view.flush_flags_toggled(gpa, timeline);
            }
            if (view.cursor) |c| {
                if (c < prev_len and view.last_row_ids.items[c] != 0) {
                    view.cursor_id = view.last_row_ids.items[c];
                }
            } else {
                view.cursor_id = 0;
            }
            return;
        }
        if (!full_resync and count > prev_len) {
            if (view.flags_toggled.count() > 0) {
                try view.flush_flags_toggled(gpa, timeline);
            }
            if (view.cursor) |c| {
                if (c < prev_len and view.last_row_ids.items[c] != 0) {
                    view.cursor_id = view.last_row_ids.items[c];
                }
            } else {
                view.cursor_id = 0;
            }
            try view.last_row_ids.ensureTotalCapacity(gpa, count);
            for (prev_len..count) |i| {
                const row: u32 = @intCast(i);
                const id_key = row_open_key(timeline.row(row));
                view.last_row_ids.appendAssumeCapacity(id_key);
                const flags = if (id_key != 0)
                    view.row_flags_by_id.get(id_key) orelse RowFlags{}
                else
                    RowFlags{};
                if (view.apply_row_flags(row, flags)) {
                    view.check_from = @min(view.check_from, row);
                }
            }
            return;
        }
        try view.flush_all_row_flags(gpa, timeline);
        try view.last_row_ids.ensureTotalCapacity(gpa, count);
        var remapped_cursor: ?u32 = null;
        var any_changed = false;
        for (0..count) |i| {
            const row: u32 = @intCast(i);
            const id_key = row_open_key(timeline.row(row));
            const was_idless = prev_len == 0 or
                (row < prev_len and view.last_row_ids.items[row] == 0);
            const flags: RowFlags = if (id_key != 0)
                view.row_flags_by_id.get(id_key) orelse RowFlags{}
            else if (was_idless)
                view.read_row_flags(row)
            else
                RowFlags{};
            if (row < view.last_row_ids.items.len) {
                view.last_row_ids.items[row] = id_key;
            } else {
                view.last_row_ids.appendAssumeCapacity(id_key);
            }
            if (view.cursor_id != 0 and id_key == view.cursor_id) remapped_cursor = row;
            if (view.apply_row_flags(row, flags)) any_changed = true;
        }
        view.last_row_ids.items.len = count;
        if (prev_len > count) {
            for (count..prev_len) |i| {
                if (view.apply_row_flags(@intCast(i), .{})) any_changed = true;
            }
        }
        if (view.cursor_id != 0) {
            if (remapped_cursor) |row| {
                view.cursor = row;
            } else {
                view.cursor = null;
                view.cursor_pointed = false;
                view.cursor_id = 0;
            }
        } else if (view.cursor) |row| {
            if (row >= count) {
                view.cursor = null;
                view.cursor_pointed = false;
            }
        }
        if (any_changed) view.check_from = 0;
    }

    fn flush_turn_folds(view: *View, gpa: Allocator) Allocator.Error!void {
        if (view.last_turn_ids.items.len <= 1) return;
        for (1..view.last_turn_ids.items.len) |turn| {
            const anchor_id = view.last_turn_ids.items[turn];
            if (anchor_id == 0) continue;
            if (turn < turn_fold.ROWS_MAX and view.turn_folds_open.isSet(turn)) {
                try view.turn_fold_ids.put(gpa, anchor_id, {});
            } else if (view.turn_fold_ids.count() > 0) {
                _ = view.turn_fold_ids.remove(anchor_id);
            }
        }
    }

    /// Maps the turns from the one of row `from`, 0 or a user prompt, to their prompts.
    fn sync_turn_folds(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        from: u32,
    ) Allocator.Error!void {
        const count = timeline.row_count();
        if (count == 0) return;
        assert(from < count);
        if (from > 0) assert(turn_fold.is_user_prompt(timeline.row(from)));
        const had_prev = view.last_turn_ids.items.len > 1;
        if (had_prev) try view.flush_turn_folds(gpa);
        const old_turns = view.last_turn_ids.items.len;
        if (view.last_turn_ids.items.len == 0) {
            try view.last_turn_ids.append(gpa, 0);
        } else {
            view.last_turn_ids.items[0] = 0;
        }
        // The turns before the one of `from` keep their prompts.
        var turn: u32 = if (from > 0) view.folds.items[from].turn - 1 else 0;
        assert(turn < view.last_turn_ids.items.len);
        for (from..count) |i| {
            const row = timeline.row(@intCast(i));
            if (!turn_fold.is_user_prompt(row)) continue;
            turn += 1;
            const anchor_id = row_open_key(row);
            if (turn < view.last_turn_ids.items.len) {
                view.last_turn_ids.items[turn] = anchor_id;
            } else {
                try view.last_turn_ids.append(gpa, anchor_id);
            }
            if (turn < turn_fold.ROWS_MAX) {
                if (anchor_id != 0) {
                    if (!had_prev and view.turn_folds_open.isSet(turn)) {
                        try view.turn_fold_ids.put(gpa, anchor_id, {});
                    } else {
                        view.turn_folds_open.setValue(turn, view.turn_fold_ids.contains(anchor_id));
                    }
                } else if (had_prev and turn >= old_turns) {
                    view.turn_folds_open.unset(turn);
                }
            }
        }
        view.last_turn_ids.items.len = @as(usize, turn) + 1;
        if (had_prev) {
            const clear_start = @as(usize, turn) + 1;
            if (clear_start < old_turns) {
                for (clear_start..@min(old_turns, turn_fold.ROWS_MAX)) |t| {
                    view.turn_folds_open.unset(t);
                }
            }
        }
    }

    const ScriptFlag = enum {
        calls_open,
        calls_full,
        code_closed,
        code_full,
        output_closed,
        output_full,
        output_wrap,
        script_raw,
    };

    /// Opens or closes a section of script `row`, shows all or less of a tool's output, or
    /// wraps it or not.
    fn toggle_script(view: *View, row: u32, flag: ScriptFlag) void {
        assert(row < timeline_file.ROWS_MAX);
        switch (flag) {
            .calls_open => view.calls_open.toggle(row),
            .calls_full => view.calls_full.toggle(row),
            .code_closed => view.code_closed.toggle(row),
            .code_full => view.code_full.toggle(row),
            .output_closed => view.output_closed.toggle(row),
            .output_full => view.output_full.toggle(row),
            .output_wrap => view.output_wrap.toggle(row),
            .script_raw => {
                view.script_raw.toggle(row);
                view.script_raw_epoch +%= 1;
            },
        }
        view.flags_toggled.set(row);
        view.check_from = @min(view.check_from, row);
    }

    /// Sets the Workbench v2 responsive chat width preset (Comfortable/Wide/Full).
    pub fn set_chat_width_mode(view: *View, mode: ?timeline_layout.ChatWidthMode) void {
        view.chat_width_mode = mode;
    }

    /// Cycles the Workbench v2 responsive chat width preset (`F-07.9`, `⌘\`).
    pub fn cycle_chat_width(view: *View) timeline_layout.ChatWidthMode {
        const cur: timeline_layout.ChatWidthMode = view.chat_width_mode orelse .comfortable;
        const next = cur.next();
        view.chat_width_mode = next;
        return next;
    }

    /// Consumes a pending inline diff comment / quote / copy event (Wave 3 `app.zig` hook).
    pub fn take_inline_diff_comment(view: *View) ?inline_diff_comment.CommentEvent {
        return view.inline_diff_sel.take_event();
    }

    /// Consumes a pending Reply / Ack action from `AgentInboxCard` (Wave 3 `app.zig` hook).
    pub fn take_inbox_action(view: *View) ?InboxAction {
        const act = view.inbox_action orelse return null;
        view.inbox_action = null;
        return act;
    }

    /// Pre-measures exact `Fx2Output` heights for every open structured script row before
    /// virtualized scroll math (`last_top`, `scroll_list_begin`) runs, guaranteeing zero drift.
    fn sync_fx2_heights(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        ctx: *const Context,
        width: f32,
        scale: f32,
    ) Allocator.Error!void {
        const cells = ctx.metrics.unit == .cell;
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&timeline.revision));
        hasher.update(std.mem.asBytes(&width));
        hasher.update(std.mem.asBytes(&scale));
        hasher.update(std.mem.asBytes(&view.script_raw_epoch));
        const cells_b: u8 = @intFromBool(cells);
        hasher.update(&.{cells_b});
        const hkey = hasher.final();
        if (view.fx2_heights_key == hkey) return;
        view.fx2_heights_key = hkey;
        view.fx2_heights.clearRetainingCapacity();
        if (cells) return;
        const row_h = rich.MONO_PITCH * scale;
        const n = timeline.row_count();
        for (0..n) |i| {
            const row_idx: u32 = @intCast(i);
            const row = timeline.row(row_idx);
            if (!is_script(row)) continue;
            if (view.script_raw.isSet(row_idx)) continue;
            if (script_card.output_of(row).len == 0) continue;
            const parsed = kit.Fx2Output.parse(row.body);
            if (!parsed.has_structure()) continue;
            const h = kit.Fx2Output.measure_height(ctx, width, &parsed, row_h);
            try view.fx2_heights.put(gpa, row_idx, h);
        }
    }

    /// Pre-measures exact `SubagentEventCard` / `AgentInboxCard` heights before virtualized scroll
    /// math runs, guaranteeing zero scroll drift.
    fn sync_notice_card_heights(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        ctx: *const Context,
        width: f32,
        scale: f32,
        subagents: []const SubagentRef,
        tz_offset_s: ?i64,
    ) Allocator.Error!void {
        const cells = ctx.metrics.unit == .cell;
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&timeline.revision));
        hasher.update(std.mem.asBytes(&width));
        hasher.update(std.mem.asBytes(&scale));
        hasher.update(std.mem.asBytes(&view.notice_card_epoch));
        const sub_len: usize = subagents.len;
        hasher.update(std.mem.asBytes(&sub_len));
        const cells_b: u8 = @intFromBool(cells);
        hasher.update(&.{cells_b});
        const hkey = hasher.final();
        if (view.notice_card_heights_key == hkey) return;
        view.notice_card_heights_key = hkey;
        view.notice_card_heights.clearRetainingCapacity();
        if (cells) return;
        var wrefs: [64]timeline_layout.SubagentRef = undefined;
        const wn = @min(subagents.len, wrefs.len);
        for (subagents[0..wn], 0..) |w, wi| {
            const lbl = if (w.agent.len > 0) w.agent else w.run_id;
            wrefs[wi] = .{ .id = w.run_id, .label = lbl };
        }
        const n = timeline.row_count();
        for (0..n) |i| {
            const row_idx: u32 = @intCast(i);
            const row = timeline.row(row_idx);
            if (row.kind != .user_message or !row.automatic) continue;
            var parts: [timeline_layout.NOTICE_PARTS_MAX]timeline_layout.NoticePart = undefined;
            const opened = view.notice_open.get(row_idx) orelse 0;
            for (timeline_layout.auto_notice_parts(row.body, &parts), 0..) |part, k| {
                const raw = row.body[part.start..][0..part.len];
                var hbuf: [256]u8 = undefined;
                const parsed = timeline_layout.parse_automatic_notice(raw, wrefs[0..wn], &hbuf);
                const is_open = (opened & (@as(u32, 1) << @intCast(k))) != 0;
                const h: ?f32 = switch (parsed.kind) {
                    .subagent_end, .subagent_failed => blk: {
                        var tbuf: [16]u8 = undefined;
                        var fbuf: [4]kit.SubagentEventCard.Finding = undefined;
                        const built = build_subagent_card_opts(
                            raw,
                            parsed,
                            row.at_s,
                            tz_offset_s,
                            subagents,
                            is_open,
                            width,
                            .{ .number = (@as(u64, row_idx) << 32) | part.start },
                            &tbuf,
                            &fbuf,
                        );
                        break :blk kit.SubagentEventCard.measure_height(ctx, built.opts);
                    },
                    .message => blk: {
                        var tbuf: [16]u8 = undefined;
                        const opts = build_inbox_card_opts(
                            raw,
                            parsed,
                            row.at_s,
                            tz_offset_s,
                            is_open,
                            width,
                            .{ .number = (@as(u64, row_idx) << 32) | part.start },
                            &tbuf,
                        );
                        break :blk kit.AgentInboxCard.measure_height(ctx, opts);
                    },
                    else => null,
                };
                if (h) |card_h| {
                    const nkey: BlockKey = .{ .row = row_idx, .start = part.start };
                    try view.notice_card_heights.put(gpa, nkey, card_h);
                }
            }
        }
    }

    /// The lines that tall output `row` is scrolled up from its end, at most `hidden`.
    fn output_back(view: *View, gpa: Allocator, row: u32, hidden: u32) Allocator.Error!u32 {
        const entry = try view.output_scrolls.getOrPutValue(gpa, row, .{});
        entry.value_ptr.hidden = hidden;
        entry.value_ptr.back = @min(entry.value_ptr.back, hidden);
        if (entry.value_ptr.pitch > 0) {
            const max_px = @as(f32, @floatFromInt(hidden)) * entry.value_ptr.pitch;
            entry.value_ptr.back_px = std.math.clamp(entry.value_ptr.back_px, 0, max_px);
        }
        return entry.value_ptr.back;
    }

    /// Route input against the last frame, before building this frame's output window.
    fn scroll_outputs(view: *View, ctx: *Context) void {
        defer view.output_box_count = 0;
        const unit = ctx.metrics.unit;
        const pitch = rich.MONO_PITCH * rich_scale(ctx);
        for (view.output_boxes[0..view.output_box_count]) |box| {
            const card = ctx.target_of(box.id) orelse continue;
            const scroll = view.output_scrolls.getPtr(box.row) orelse continue;
            if (box.cache_row >= view.rows.items.len) continue;
            if (unit == .pixel) scroll.sync_pitch(pitch);
            const max_px = @as(f32, @floatFromInt(scroll.hidden)) * pitch;
            const Move = struct { back: u32, px_changed: bool };
            for (ctx.frame_events()) |*event| {
                const moved: Move = if (event.data == .wheel) wheel: {
                    const wheel = event.data.wheel;
                    if (!std.math.isFinite(wheel.delta.y) or wheel.delta.y == 0 or
                        !wheel.mods.is_none()) continue;
                    if (scroll.hidden == 0) continue;
                    if (ctx.match(event, card, @src()) != .yes) continue;
                    if (ctx.wheel_latched_elsewhere(box.id, wheel.position)) continue;
                    switch (unit) {
                        .cell => {
                            if ((wheel.delta.y < 0 and scroll.back >= scroll.hidden) or
                                (wheel.delta.y > 0 and scroll.back == 0))
                            {
                                view.output_wheel_remainder = 0;
                                if (ctx.wheel_latched(box.id, wheel.position)) {
                                    ctx.handle(event, @src());
                                }
                                continue;
                            }
                            ctx.latch_wheel(box.id, wheel.position);
                            const rows = titan.scroll.wheel_rows(
                                &view.output_wheel_remainder,
                                wheel.delta.y,
                            );
                            const next = @as(i64, scroll.back) - rows;
                            const clamped: u32 = @intCast(std.math.clamp(next, 0, scroll.hidden));
                            if (clamped != next) view.output_wheel_remainder = 0;
                            break :wheel .{ .back = clamped, .px_changed = false };
                        },
                        .pixel => {
                            if ((wheel.delta.y < 0 and scroll.back_px >= max_px) or
                                (wheel.delta.y > 0 and scroll.back_px <= 0))
                            {
                                if (ctx.wheel_latched(box.id, wheel.position)) {
                                    ctx.handle(event, @src());
                                }
                                continue;
                            }
                            ctx.latch_wheel(box.id, wheel.position);
                            const changed = titan.scroll.wheel_pixels(
                                &scroll.back_px,
                                -wheel.delta.y,
                                pitch,
                                max_px,
                            );
                            const next_back = scroll.back_lines(pitch, ctx.metrics.density);
                            break :wheel .{ .back = next_back, .px_changed = changed };
                        },
                    }
                } else drag: {
                    const thumb = ctx.target_of(box.thumb) orelse continue;
                    if (ctx.match(event, thumb, @src()) != .yes) continue;
                    const y = switch (event.data) {
                        .mouse => |mouse| mouse: {
                            if (mouse.button != .left) continue;
                            switch (mouse.action) {
                                .press => {
                                    ctx.capture_set(box.thumb);
                                    view.output_thumb_grab = mouse.position.y - thumb.box.y;
                                },
                                .release => {
                                    if (ctx.capture != box.thumb) continue;
                                    ctx.capture_release(box.thumb);
                                },
                            }
                            break :mouse mouse.position.y;
                        },
                        .motion => |motion| if (ctx.capture == box.thumb)
                            motion.position.y
                        else
                            continue,
                        else => continue,
                    };
                    const inset = OUTPUT_TRACK_INSET * rich_scale(ctx);
                    const travel = @max(1, card.box.height - 2 * inset - thumb.box.height);
                    const top = y - view.output_thumb_grab - card.box.y - inset;
                    const fraction = std.math.clamp(top / travel, 0, 1);
                    switch (unit) {
                        .cell => {
                            const hidden: f32 = @floatFromInt(scroll.hidden);
                            break :drag .{
                                .back = scroll.hidden -
                                    @as(u32, @intFromFloat(@round(fraction * hidden))),
                                .px_changed = false,
                            };
                        },
                        .pixel => {
                            const next_px = (1 - fraction) * max_px;
                            const changed = next_px != scroll.back_px;
                            scroll.back_px = next_px;
                            break :drag .{
                                .back = scroll.back_lines(pitch, ctx.metrics.density),
                                .px_changed = changed,
                            };
                        },
                    }
                };
                ctx.handle(event, @src());
                if (moved.back == scroll.back and !moved.px_changed) continue;
                if (moved.back != scroll.back) {
                    scroll.back = moved.back;
                    view.check_from = @min(view.check_from, box.cache_row);
                    view.rows.items[box.cache_row].fence_changed = true;
                }
                ctx.refresh(@src());
            }
        }
    }

    fn toggle_output_wrap(view: *View, row: u32, default_wrap: bool) void {
        assert(row < timeline_file.ROWS_MAX);
        const next = !view.out_wraps(row, default_wrap);
        view.output_wrap_set.set(row);
        view.output_wrap.setValue(row, next);
        view.flags_toggled.set(row);
        view.check_from = @min(view.check_from, row);
    }

    fn script_flags(view: *const View, row: u32) [10]u8 {
        return .{
            @intFromBool(view.out_wraps(row, true)),
            @intFromBool(view.open.isSet(row)),
            @intFromBool(view.calls_open.isSet(row)),
            @intFromBool(view.calls_full.isSet(row)),
            @intFromBool(view.code_closed.isSet(row)),
            @intFromBool(view.code_full.isSet(row)),
            @intFromBool(view.output_closed.isSet(row)),
            @intFromBool(view.output_full.isSet(row)),
            @intFromBool(view.script_summary.isSet(row)),
            @intFromBool(view.script_raw.isSet(row)),
        };
    }

    /// Copies `part` of `row`; a script with no output has nothing to copy. The code is the code
    /// that the view shows, and in the formatted view the code as the model wrote it.
    fn copy_row(view: *View, ctx: *Context, row: RowView, part: CopyPart) Error!void {
        if (!is_script(row)) return ctx.copy(copy_text(row));
        if (part == .code) {
            const formatted = view.input_source(row) == .display;
            try ctx.copy(if (formatted) row.subject else input_of(row));
        } else {
            if (script_card.output_of(row).len == 0) return;
            try ctx.copy(copy_text(row));
        }
        view.copied = .{
            .row = row.index,
            .part = if (part == .code) .code else .output,
            .until_ms = ctx.now_ms +| titan.Clipboard.FEEDBACK_MS,
        };
        ctx.refresh(@src());
    }

    /// The script that has the cursor on its line or on one of its calls.
    fn cursor_script(view: *const View, timeline: *const Timeline) ?u32 {
        const index = view.cursor orelse return null;
        if (index >= timeline.row_count()) return null;
        const row = timeline.row(index);
        return if (is_script(row)) index else script_of(timeline, row);
    }

    /// Shows all of open script `script`, its calls too, or its first limits again when no part
    /// of it is cut.
    fn toggle_script_full(view: *View, timeline: *const Timeline, script: u32) void {
        assert(view.open.isSet(script));
        const calls = calls_of(timeline, script);
        var full = calls == 0 or view.calls_open.isSet(script);
        const end = @max(calls_end(timeline, script), script + 1);
        if (end >= view.line_starts.items.len) return;
        for (view.line_starts.items[script]..view.line_starts.items[end]) |index| {
            const line = view.line_at(@intCast(index));
            if (line.row != script or !line.more) continue;
            full = full and switch (line.kind) {
                .section_rest => view.calls_full.isSet(script),
                .section => switch (line.section) {
                    .code => view.code_full.isSet(script),
                    .output => view.output_full.isSet(script),
                    .calls, .result, .files, .commands, .returned, .raw => true,
                },
                else => true,
            };
        }
        view.calls_open.setValue(script, !full and calls > 0);
        view.calls_full.setValue(script, !full);
        view.code_full.setValue(script, !full);
        view.output_full.setValue(script, !full);
        view.flags_toggled.set(script);
        view.check_from = @min(view.check_from, script);
    }

    /// The keys of the actions of an open script: they act on the script of the cursor.
    fn script_key_down(view: *View, timeline: *const Timeline, action: ScriptAction) void {
        const script = view.cursor_script(timeline) orelse return;
        if (!view.open.isSet(script)) return;
        switch (action) {
            .wrap => view.toggle_output_wrap(script, true),
            .copy => view.copy_pending = .{ .row = script, .part = .code },
            .all => if (view.disclosure(script) == .summary) {
                view.toggle_script(script, .script_raw);
            } else view.toggle_script_full(timeline, script),
        }
    }

    /// The columns of `first`, from the top of the higher box to the bottom of the lower one.
    fn rows_union(first: titan.metrics.Rect, second: titan.metrics.Rect) titan.metrics.Rect {
        const top = @min(first.y, second.y);
        const bottom = @max(first.y + first.height, second.y + second.height);
        return .{ .x = first.x, .y = top, .width = first.width, .height = bottom - top };
    }

    /// Adds `target`, a drawn part of open script `script`, to the area of its card.
    fn extend_script_area(
        view: *View,
        ctx: *Context,
        script: u32,
        target: titan.context.Target,
    ) void {
        if (view.script_area) |*area| {
            if (area.script == script) {
                // The clip is the visible part of one element: the card needs that of all.
                const seen = target.clip orelse target.box;
                area.target.clip = rows_union(area.target.clip orelse area.target.box, seen);
                area.target.box = rows_union(area.target.box, target.box);
                return;
            }
        }
        view.close_script_area(ctx);
        view.script_area = .{ .script = script, .target = target };
    }

    /// The whole card, with the gaps between its lines, is one area for the pointer.
    fn close_script_area(view: *View, ctx: *Context) void {
        const area = view.script_area orelse return;
        view.script_area = null;
        // Not `hovered`: a press on an action holds the capture, and the action must stay
        // until the release.
        if (ctx.pointer_match(area.target) == .yes) view.hot_script_next = area.script;
    }

    /// The Show all, Wrap and whole-diff flags of tool `row`, as bits.
    fn output_flags(view: *const View, row: u32, default_wrap: bool) u8 {
        const full: u8 = @intFromBool(view.output_full.isSet(row));
        const wrap: u8 = @intFromBool(view.out_wraps(row, default_wrap));
        const diff: u8 = @intFromBool(view.diff_full.isSet(row));
        return full | (wrap << 1) | (diff << 2);
    }

    /// Whether call `index` of script `script` shows its line: always when it changed a file;
    /// else while the calls of the open script show, and it is one of the newest or all show.
    fn call_shown(view: *const View, timeline: *const Timeline, script: u32, index: u32) bool {
        if (timeline.row(index).patch.len > 0) return true;
        if (!view.open.isSet(script) or !view.calls_open.isSet(script)) return false;
        if (view.calls_full.isSet(script)) return true;
        var later: u32 = 0;
        for (index + 1..calls_end(timeline, script)) |next| {
            if (script_of(timeline, timeline.row(@intCast(next))) == script) later += 1;
            if (later == script_card.CALLS_SHOWN) return false;
        }
        return true;
    }

    /// Whether the cursor passes over row `index`: a folded turn or a closed script hides it.
    fn is_skipped(view: *const View, timeline: *const Timeline, index: u32) bool {
        if (index < view.folds.items.len and view.folds.items[index].hidden) return true;
        const script = script_of(timeline, timeline.row(index)) orelse return false;
        return !view.call_shown(timeline, script, index);
    }

    /// What the lines of a row take from the other rows of its script: for a script, the
    /// revisions of its calls and its folds; for a call, whether its line shows and, for the
    /// last call, the script's output and folds. 0: the row is neither.
    fn script_key(view: *const View, timeline: *const Timeline, row: RowView) u64 {
        if (is_script(row)) {
            var hasher: std.hash.Wyhash = .init(1);
            const end = calls_end(timeline, row.index);
            for (row.index + 1..end) |call| {
                const revision = timeline.row_revision(@intCast(call));
                hasher.update(std.mem.asBytes(&revision));
            }
            hasher.update(&view.script_flags(row.index));
            return hasher.final();
        }
        const script = script_of(timeline, row) orelse return 0;
        var hasher: std.hash.Wyhash = .init(2);
        const last = calls_end(timeline, script) == row.index + 1;
        hasher.update(&.{
            @intFromBool(view.call_shown(timeline, script, row.index)),
            @intFromBool(last),
        });
        if (last) {
            const revision = timeline.row_revision(script);
            hasher.update(std.mem.asBytes(&revision));
            hasher.update(&view.script_flags(script));
        }
        return hasher.final();
    }

    pub fn key(view: *View, timeline: *const Timeline, key_command: KeyCommand) void {
        const count = timeline.row_count();
        if (count == 0) {
            view.cursor = null;
            view.shift = 0;
            view.wheel_row = null;
            view.shift_px = 0;
            view.shift_remainder = 0;
            return;
        }
        const before = view.cursor;
        const group = if (before != null and before.? < view.rows.items.len)
            view.rows.items[before.?].group.get()
        else
            null;
        switch (key_command) {
            .up => {
                var next: u32 = if (view.cursor) |row| row -| 1 else count - 1;
                while (next > 0 and view.is_skipped(timeline, next)) next -= 1;
                view.cursor = next;
            },
            .down => if (view.cursor) |row| {
                var next: u32 = row + 1;
                while (next < count and view.is_skipped(timeline, next)) next += 1;
                view.cursor = if (next < count) next else null;
            },
            .enter => if (view.cursor) |row| {
                if (row < view.folds.items.len and view.folds.items[row].head) {
                    view.toggle_turn_fold(row);
                    return;
                }
                if (group) |head| {
                    if (!view.groups_open.isSet(head)) {
                        view.toggle_group(head);
                        return;
                    }
                }
                if (row < count and openable_row(timeline.row(row))) {
                    view.press_row(timeline, row);
                }
            },
            .follow => {
                // As the Scroll to end pill: away from the end, the list moves only on a request.
                view.cursor = null;
                view.unseen_at = null;
                view.follow_requested = true;
            },
            .copy => if (view.cursor) |row| {
                view.copy_pending = .{ .row = row, .part = .row };
            },
            .wrap => view.script_key_down(timeline, .wrap),
            .show_all => view.script_key_down(timeline, .all),
            .copy_code => view.script_key_down(timeline, .copy),
            .left => {
                view.shift -|= SHIFT_STEP_COLUMNS;
                if (view.shift_column_px > 0) {
                    const step = @as(f32, @floatFromInt(SHIFT_STEP_COLUMNS)) * view.shift_column_px;
                    view.shift_px = @max(@as(f32, 0), view.shift_px - step);
                }
            },
            .right => {
                view.shift = @min(view.shift + SHIFT_STEP_COLUMNS, LINE_BYTES_MAX);
                if (view.shift_column_px > 0) {
                    const step = @as(f32, @floatFromInt(SHIFT_STEP_COLUMNS)) * view.shift_column_px;
                    const limit = @as(f32, @floatFromInt(LINE_BYTES_MAX)) * view.shift_column_px;
                    view.shift_px = @min(view.shift_px + step, limit);
                }
            },
            .switch_pane, .new_session => {},
        }
        if (view.cursor) |row| {
            if (row >= count) view.cursor = null;
        }
        if (view.cursor) |row| {
            if (row < view.rows.items.len) {
                if (view.rows.items[row].group.get()) |head| {
                    if (!view.groups_open.isSet(head)) {
                        if (key_command == .down and group == head) {
                            const next = view.line_starts.items[head] + 1;
                            view.cursor = if (next < view.line_count())
                                view.row_of_line(next)
                            else
                                null;
                        } else view.cursor = head;
                    }
                }
            }
        }
        if (!std.meta.eql(view.cursor, before)) {
            view.shift = 0;
            view.shift_px = 0;
            view.shift_remainder = 0;
            view.wheel_row = null;
            view.cursor_pointed = false;
        }
    }

    /// Moves horizontal scroll by a sideways wheel of `delta` units, positive to the right.
    /// Uses continuous pixel offsets in `.pixel` mode and discrete column stepping in `.cell` mode.
    fn wheel_sideways(view: *View, ctx: *Context, delta: f32) void {
        switch (ctx.metrics.unit) {
            .cell => {
                const columns = titan.scroll.wheel_rows(
                    &view.shift_remainder,
                    delta * @as(f32, @floatFromInt(SHIFT_STEP_COLUMNS)),
                );
                const moved = std.math.clamp(@as(i64, view.shift) + columns, 0, LINE_BYTES_MAX);
                view.shift = @intCast(moved);
            },
            .pixel => {
                const column = ctx.text_size(.mono, " ").width;
                const step = if (column > 0)
                    @as(f32, @floatFromInt(SHIFT_STEP_COLUMNS)) * column
                else
                    WHEEL_PX * rich_scale(ctx);
                const max_px = @as(f32, @floatFromInt(LINE_BYTES_MAX)) * @max(column, 1);
                if (view.shift_px == 0 and view.shift > 0 and column > 0) {
                    view.shift_px = @as(f32, @floatFromInt(view.shift)) * column;
                }
                view.shift_remainder = 0;
                if (titan.scroll.wheel_pixels(&view.shift_px, delta, step, max_px)) {
                    if (column > 0) view.shift = @intFromFloat(@round(view.shift_px / column));
                    ctx.refresh(@src());
                }
            },
        }
    }

    /// Puts the cursor on `row` (a press); another row starts at the left again.
    fn point(view: *View, row: u32) void {
        if (view.shift_row() != row) {
            view.shift = 0;
            view.shift_px = 0;
            view.shift_remainder = 0;
        }
        view.cursor = row;
        view.wheel_row = null;
    }
    /// The row that `shift` moves: the one under the last sideways wheel, or the cursor's.
    fn shift_row(view: *const View) ?u32 {
        return view.wheel_row orelse view.cursor;
    }

    /// Gives the sideways wheel to `row`; another row starts at the left again.
    fn wheel_to(view: *View, row: u32) void {
        if (view.shift_row() != row) {
            view.shift = 0;
            view.shift_px = 0;
            view.shift_remainder = 0;
        }
        view.wheel_row = row;
    }

    /// A line of `shift_row` that moves sideways with `shift`.
    fn shifted(view: *const View, line: Line) bool {
        return view.shift_row() == line.row and shiftable(line);
    }

    /// A code, output, diff or script line: it does not wrap.
    fn shiftable(line: Line) bool {
        return switch (line.kind) {
            .code,
            .diff_add,
            .diff_remove,
            .diff_context,
            .diff_meta,
            .patch_path,
            => true,
            // A wrapped output line shows all of its piece.
            .output => line.piece_end == 0,
            .bulk_diff_bar,
            .section,
            .nested,
            .output_bar,
            .no_output,
            .last_line,
            .tool_status,
            .script_reason,
            .script_code,
            .ask_question,
            .ask_answer,
            .section_rest,
            .user_fold,
            .auto_notice,
            .auto_notice_body,
            .auto_notice_more,
            .notice_details,
            .blank,
            .user,
            .text,
            .heading,
            .list,
            .rule,
            .tool,
            .note,
            .failure,
            .more,
            .card_head,
            .card_node,
            .work,
            .turn_fold,
            .empty_response,
            .language,
            .quote,
            .table_head,
            .table_body,
            .rich_block,
            .rich_failure,
            .mermaid_diagram,
            => false,
        };
    }

    /// Clamps `shift` so that the longest shifted line of the lines `first..end` (the lines in
    /// view) ends at the edge of `width`.
    fn clamp_shift(
        view: *View,
        ctx: *Context,
        timeline: *const Timeline,
        first: u32,
        end: u32,
        width: f32,
    ) void {
        const column = ctx.text_size(.mono, " ").width;
        var overflow: f32 = 0;
        for (first..end) |index| {
            const line = view.line_at(@intCast(index));
            if (!view.shifted(line)) continue;
            const row = timeline.row(line.row);
            const part_text = clip(view_part_of(view, line, row));
            const text_width = ctx.text_size(block_role(line.kind), part_text).width;
            overflow = @max(overflow, lead_width(ctx, line, row) + text_width - width);
        }
        if (column <= 0) {
            view.shift = 0;
            view.shift_px = 0;
            return;
        }
        switch (ctx.metrics.unit) {
            .cell => {
                view.shift_px = 0;
                const cols = @min(@ceil(overflow / column), LINE_BYTES_MAX);
                const columns_max: u32 = @intFromFloat(cols);
                view.shift = @min(view.shift, columns_max);
            },
            .pixel => {
                view.shift_column_px = column;
                if (view.shift_px == 0 and view.shift > 0) {
                    view.shift_px = @as(f32, @floatFromInt(view.shift)) * column;
                }
                const limit = @min(
                    @max(overflow, 0),
                    @as(f32, @floatFromInt(LINE_BYTES_MAX)) * column,
                );
                view.shift_px = std.math.clamp(view.shift_px, 0, limit);
                view.shift = @intFromFloat(@round(view.shift_px / column));
            },
        }
    }
    /// Brings the cached lines up to `timeline`, the messages wrapped by `layout`. Only the
    /// rows the timeline changed since the last build (its change log), new rows and the rows
    /// from `check_from` lay out again; a change of the width or the user mark's width, a new
    /// measure generation or a timeline the log does not cover lays out every row.
    /// `incremental_lazy` is `incremental_width` with a clock for the fill budget: a build
    /// that opens the rows leaves them to the draw (see `build_with`).
    const BuildMode = enum { full, incremental_width, incremental_lazy };

    pub fn build(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        layout: Layout,
    ) Allocator.Error!void {
        return view.build_with(gpa, timeline, layout, .full, false, false);
    }

    fn build_with(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        layout: Layout,
        mode: BuildMode,
        keep_stats: bool,
        has_pre_resize: bool,
    ) Allocator.Error!void {
        if (keep_stats) {
            view.stats.rows_drawn = 0;
        } else {
            view.stats = .{};
        }
        if (view.rich_reset) {
            view.rich_cache.clear(gpa);
            view.rich_reset = false;
        }
        if (view.tool_outs_reset) {
            view.tool_outs.clear(gpa);
            view.tool_outs_reset = false;
        }
        // A half-built cache is not right: the next frame lays out every row.
        errdefer view.forget();
        const count = timeline.row_count();
        const paths_generation = if (layout.paths) |paths| paths.generation else 0;
        const measure_changed = layout.measure.generation != view.measure_generation or
            layout.pixel_scale != view.pixel_scale or
            paths_generation != view.paths_generation;
        const width_or_mark_changed = layout.width != view.wrap_width or
            layout.user_mark != view.user_mark;
        const hard_reset = measure_changed or view.rows.items.len > count or
            view.rich_enabled != view.chat_rich_blocks or
            (width_or_mark_changed and (mode == .full or view.rows.items.len == 0 or
                view.width_gen == std.math.maxInt(u32)));
        const had_rows = view.rows.items.len > 0;
        if (hard_reset) {
            if (had_rows and count > 0 and view.prepended == 0 and
                !has_pre_resize and
                !view.restore_top and !view.follow_requested)
            {
                view.restore_scroll_anchor();
            }
            view.rich_enabled = view.chat_rich_blocks;
            view.forget();
            view.wrap_width = layout.width;
            view.user_mark = layout.user_mark;
            view.pixel_scale = layout.pixel_scale;
            view.measure_generation = layout.measure.generation;
            view.paths_generation = paths_generation;
        } else if (width_or_mark_changed) {
            view.wrap_width = layout.width;
            view.user_mark = layout.user_mark;
            view.width_gen += 1;
            view.width_settle_next = 0;
        }
        const changes = if (view.revision) |since| timeline.changes_since(since) else null;
        try view.sync_row_flags(gpa, timeline, hard_reset or changes == null);
        if (changes == null and view.rows.items.len > 0) view.check_from = 0;
        const old_count: u32 = @intCast(view.rows.items.len);
        // A new row or the end of the run can end the turn of the last row: its card shows.
        // The end of the run can end a turn whose rows a row with no turn follows.
        const running = turn_card.running_turn(timeline, layout.live);
        const busy = running.len > 0 or timeline.busy();
        const busy_changed = busy != view.built_busy;
        if (old_count > 0 and busy_changed) {
            view.check_from = @min(view.check_from, turn_card.last_turn_start(timeline, old_count));
        }
        if (old_count > 0 and count > old_count) {
            view.check_from = @min(view.check_from, old_count - 1);
        }
        view.built_busy = busy;
        // A frame that opens the rows lays out none of them here. The rows are stale: the draw
        // lays out the rows in view first (`relayout_around`), and the others settle within
        // `TL_FILL_MS` a frame (`settle_width_batch`). Until then a row shows no lines.
        // With no clock the budget is a row count, and the open lays out every row here.
        // reference: src/virtual_list/virtual_list.odin:11-12
        // Rows put before the first row lay out now: the list moves by their lines, so the row
        // at the top stays at the top.
        const lazy = old_count == 0 and mode == .incremental_lazy and view.prepended == 0;
        // A new row has width_gen 0: another generation makes it stale.
        if (lazy and view.width_gen == 0) view.width_gen = 1;
        try view.rows.appendNTimes(gpa, .{}, count - old_count);
        try view.folds.resize(gpa, count);
        try view.line_starts.resize(gpa, @as(usize, count) + 1);
        view.line_starts.items[0] = 0;
        // Rows only came at the end: the folds before the changed rows stay right.
        const appended = old_count > 0 and count > old_count and
            view.starts_valid >= old_count and !busy_changed and changes != null;
        view.starts_valid = @min(view.starts_valid, old_count);
        if (changes) |found| {
            var rows = found;
            while (rows.next()) |row| view.folds_from = @min(view.folds_from, row);
        }
        // The end of a run folds its turn with no new row (src/agent/fold.odin:47-62).
        const folds_dirty = count != old_count or busy_changed or
            view.starts_valid < count or changes == null;
        if (folds_dirty) {
            const touched = @min(view.folds_from, old_count -| 1);
            const from = if (appended) turn_fold.turn_start(timeline, touched) else 0;
            try view.sync_turn_folds(gpa, timeline, from);
            const open = &view.turn_folds_open;
            turn_fold.compute_into(timeline, busy, true, open, view.folds.items, from);
            turn_fold.clear_tool_turns(timeline, view.folds.items, &view.groups_touched, from);
            view.starts_valid = @min(view.starts_valid, from);
            view.folds_from = CHECK_NONE;
        }
        if (changes) |found| {
            var rows = found;
            while (rows.next()) |row| {
                if (row < old_count) {
                    try view.lay_out(gpa, timeline, row, layout, running, true);
                }
            }
        }
        // The rows new since the last build; then the rows to check. A row the check lays out
        // again can move `check_from` only past itself.
        if (!lazy) for (old_count..count) |row| {
            try view.lay_out(gpa, timeline, @intCast(row), layout, running, true);
        };
        if (view.check_from < old_count) {
            const check_width = mode == .full;
            for (view.check_from..old_count) |row| {
                try view.lay_out(
                    gpa,
                    timeline,
                    @intCast(row),
                    layout,
                    running,
                    check_width,
                );
            }
        }
        view.check_from = CHECK_NONE;
        view.revision = timeline.revision;
        if (old_count == 0) {
            view.width_settle_next = if (lazy) 0 else count;
        } else if (view.width_settle_next == old_count) {
            // Appended rows were already laid out at the current width_gen.
            view.width_settle_next = count;
        }
        view.sum_starts(timeline);
        try view.compact_if_needed(gpa);
    }

    pub fn has_stale_width(view: *const View) bool {
        return view.width_settle_next < view.rows.items.len;
    }

    fn next_cache_tick(view: *View) u64 {
        view.cache_clock +|= 1;
        return view.cache_clock;
    }

    fn touch_row_caches(view: *View, row_index: u32) void {
        const tick = view.next_cache_tick();
        if (row_index < view.rows.items.len) {
            view.rows.items[row_index].last_use = tick;
        }
        if (view.lua_displays.getPtr(row_index)) |shown| {
            shown.last_use = tick;
        }
    }

    /// Makes the layouts of the scripts in lines `first..end` that the cache dropped: the code of
    /// an open script and the preview of a failed one point into the layout.
    fn keep_lua_displays(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        first: u32,
        end: u32,
    ) Allocator.Error!void {
        var last_row: ?u32 = null;
        for (first..end) |index| {
            const line = view.line_at(@intCast(index));
            const row_index = line.row;
            if (last_row == row_index) continue;
            const row = timeline.row(row_index);
            // The other lines of the row, as the header of its group, need no layout.
            const has_code = line.kind == .script_code or line.input;
            if (!is_script(row) or !has_code) continue;
            last_row = row_index;
            view.touch_row_caches(row_index);
            if (!view.lua_displays.contains(row_index)) _ = try view.lua_shown_of(gpa, row);
        }
    }

    const FillBudget = struct {
        clock: ?*const fn (?*anyopaque) u64 = null,
        clock_ctx: ?*anyopaque = null,
        ctx: *const Context,
        start_ns: u64 = 0,
        limit_ns: u64 = TL_FILL_NS,
        active: bool = false,

        fn begin(view: *const View, ctx: *const Context) FillBudget {
            if (view.fill_clock) |clock_fn| {
                return .{
                    .clock = clock_fn,
                    .clock_ctx = view.fill_clock_ctx,
                    .ctx = ctx,
                    .start_ns = clock_fn(view.fill_clock_ctx),
                    .limit_ns = view.fill_budget_ns,
                    .active = true,
                };
            }
            if (ctx.now_ns()) |now| {
                return .{
                    .ctx = ctx,
                    .start_ns = now,
                    .limit_ns = view.fill_budget_ns,
                    .active = true,
                };
            }
            return .{ .ctx = ctx, .limit_ns = view.fill_budget_ns, .active = false };
        }

        fn now_ns(budget: *const FillBudget) u64 {
            if (budget.clock) |clock_fn| return clock_fn(budget.clock_ctx);
            return budget.ctx.now_ns() orelse budget.start_ns;
        }

        fn over(budget: *const FillBudget) bool {
            if (!budget.active) return false;
            return budget.now_ns() -| budget.start_ns >= budget.limit_ns;
        }

        fn exhausted(budget: *const FillBudget, laid: u32) bool {
            if (budget.active) return budget.over();
            return laid >= WIDTH_SETTLE_BATCH;
        }
    };

    fn visible_row_range(
        view: *const View,
        ctx: *const Context,
        anchor_row: u32,
        height: f32,
        from_bottom: bool,
    ) struct { lo: u32, hi: u32 } {
        const total: u32 = @intCast(view.rows.items.len);
        if (total == 0) return .{ .lo = 0, .hi = 0 };
        if (from_bottom) {
            var hi: u32 = total - 1;
            while (hi > 0 and view.row_is_hidden(hi)) hi -= 1;
            var lo: u32 = hi;
            var used: f32 = view.row_height_approx(ctx, hi);
            while (lo > 0 and used < height) {
                lo -= 1;
                if (view.row_is_hidden(lo)) continue;
                used += view.row_height_approx(ctx, lo);
            }
            return .{ .lo = lo, .hi = hi };
        }
        const lo = @min(anchor_row, total - 1);
        var hi = lo;
        var used: f32 = view.row_height_approx(ctx, lo);
        var r = lo + 1;
        while (r < total and used < height) : (r += 1) {
            if (view.row_is_hidden(r)) continue;
            hi = r;
            used += view.row_height_approx(ctx, r);
        }
        return .{ .lo = lo, .hi = hi };
    }

    fn row_is_hidden(view: *const View, index: u32) bool {
        if (index < view.folds.items.len and view.folds.items[index].hidden) return true;
        // A row that an open did not lay out yet has no lines and is not hidden.
        if (view.rows.items[index].laid and index + 1 < view.line_starts.items.len and
            view.line_starts.items[index + 1] == view.line_starts.items[index])
        {
            return true;
        }
        return false;
    }

    fn row_height_approx(view: *const View, ctx: *const Context, index: u32) f32 {
        const entry = view.rows.items[index];
        if (ctx.metrics.unit == .cell) {
            const extra: u32 = @intFromBool(index < view.folds.items.len and
                view.folds.items[index].head);
            return @as(f32, @floatFromInt(@max(1, entry.count + extra))) * @max(1, ctx.metrics.line);
        }
        const s = &view.pixel_chat;
        const scale = rich_scale(ctx);
        var h: f32 = 0;
        if (index < view.folds.items.len and view.folds.items[index].head) {
            h += 6 * scale + s.action_line + 8 * scale;
        }
        var has_user = false;
        var has_agent = false;
        var has_tool = false;
        var prev_kind: ?LineKind = null;
        for (view.cached.items[entry.start..][0..entry.count]) |line| {
            switch (line.kind) {
                .blank => {},
                .user => {
                    has_user = true;
                    h += if (line.chip) chip_line(ctx) else s.body_line;
                },
                .tool, .work => {
                    has_tool = true;
                    h += s.body_line + s.tool_row;
                },
                .heading => {
                    has_agent = true;
                    const body = if (line.heading_level >= 1 and line.heading_level <= 3)
                        s.heading_line[line.heading_level - 1]
                    else
                        s.body_line;
                    h += body;
                    if (prev_kind != null and !line.continued) h += s.block + s.heading_lead;
                },
                .list => {
                    has_agent = true;
                    h += s.body_line;
                    if (prev_kind) |pk| if (!line.continued) {
                        h += if (pk == .list) s.item else s.block;
                    };
                },
                else => {
                    has_agent = true;
                    if (!(line.kind == .text and line.len == 0)) {
                        h += s.body_line;
                        if (prev_kind) |pk| if (!line.continued and pk != line.kind) {
                            h += s.block;
                        };
                    }
                },
            }
            if (line.kind != .blank) prev_kind = line.kind;
        }
        if (has_user) {
            h += s.message + 2 * bubble_edge(ctx, true) + s.action_line + s.footer +
                view.user_images_height(index);
        } else if (has_agent) {
            h += s.action_line + s.reply;
        } else if (has_tool) {
            h += s.run;
        }
        return @max(s.body_line, h);
    }

    fn relayout_row_if_stale(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        index: u32,
        layout: Layout,
        running: []const u8,
    ) Allocator.Error!bool {
        if (index >= view.rows.items.len) return false;
        const entry = view.rows.items[index];
        if (entry.laid and entry.width_gen == view.width_gen) return false;
        errdefer view.forget();
        const before = view.stats.rows_laid_out;
        try view.lay_out(gpa, timeline, index, layout, running, true);
        return view.stats.rows_laid_out != before;
    }

    /// Relays stale rows in the visible window (plus `overscan` visible rows above and below).
    /// Visible rows always lay out accurately regardless of `budget`; once the visible viewport
    /// height is covered, offscreen margin rows stop as soon as `budget.over()` triggers.
    /// When `from_bottom` is true, fills backward from the last row; otherwise fills forward
    /// from `anchor_row`. Returns true when at least one row was laid out.
    fn relayout_around(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        ctx: *const Context,
        anchor_row: u32,
        height: f32,
        overscan: u32,
        layout: Layout,
        running: []const u8,
        from_bottom: bool,
        budget: *const FillBudget,
    ) Allocator.Error!bool {
        const total: u32 = @intCast(view.rows.items.len);
        if (total == 0) return false;
        var changed = false;
        if (from_bottom) {
            var used: f32 = 0;
            var extra: u32 = 0;
            var r: u32 = total;
            while (r > 0) {
                r -= 1;
                if (view.row_is_hidden(r)) continue;
                if (used >= height and budget.over()) break;
                if (try view.relayout_row_if_stale(gpa, timeline, r, layout, running)) {
                    changed = true;
                }
                if (used < height) {
                    used += view.row_height_approx(ctx, r);
                } else {
                    extra += 1;
                    if (extra >= overscan) break;
                }
            }
        } else {
            const start = @min(anchor_row, total - 1);
            var used: f32 = 0;
            var extra: u32 = 0;
            var r: u32 = start;
            while (r < total) : (r += 1) {
                if (r != start and view.row_is_hidden(r)) continue;
                if (used >= height and budget.over()) break;
                if (try view.relayout_row_if_stale(gpa, timeline, r, layout, running)) {
                    changed = true;
                }
                if (used < height) {
                    used += view.row_height_approx(ctx, r);
                } else {
                    extra += 1;
                    if (extra >= overscan) break;
                }
            }
            var above: u32 = 0;
            var up: u32 = start;
            while (up > 0 and above < overscan) {
                up -= 1;
                if (view.row_is_hidden(up)) continue;
                if (budget.over()) break;
                if (try view.relayout_row_if_stale(gpa, timeline, up, layout, running)) {
                    changed = true;
                }
                above += 1;
            }
        }
        if (changed) {
            view.sum_starts(timeline);
            try view.compact_if_needed(gpa);
        }
        return changed;
    }

    /// Settles offscreen stale-width rows within `budget`, prioritizing `TL_WARM_VIEWS` viewport
    /// heights immediately below and above `[vis_lo, vis_hi]` before sweeping distant rows.
    fn settle_width_batch(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        ctx: *const Context,
        vis_lo: u32,
        vis_hi: u32,
        height: f32,
        layout: Layout,
        running: []const u8,
        budget: *const FillBudget,
    ) Allocator.Error!bool {
        const total: u32 = @intCast(view.rows.items.len);
        if (total == 0) return false;
        const reach = @max(height, 1) * TL_WARM_VIEWS;
        var laid: u32 = 0;

        // Phase 1: warm `TL_WARM_VIEWS` viewport heights immediately below the view.
        var acc: f32 = 0;
        var below: u32 = vis_hi +| 1;
        while (below < total and acc < reach) : (below += 1) {
            if (view.row_is_hidden(below)) continue;
            const entry = view.rows.items[below];
            if (!entry.laid or entry.width_gen != view.width_gen) {
                if (budget.exhausted(laid)) break;
                if (try view.relayout_row_if_stale(gpa, timeline, below, layout, running)) {
                    laid += 1;
                }
            }
            acc += view.row_height_approx(ctx, below);
        }

        // Phase 2: warm `TL_WARM_VIEWS` viewport heights immediately above the view.
        if (!budget.exhausted(laid)) {
            acc = 0;
            var above: u32 = @min(vis_lo, total);
            while (above > 0 and acc < reach) {
                above -= 1;
                if (view.row_is_hidden(above)) continue;
                const entry = view.rows.items[above];
                if (!entry.laid or entry.width_gen != view.width_gen) {
                    if (budget.exhausted(laid)) break;
                    if (try view.relayout_row_if_stale(gpa, timeline, above, layout, running)) {
                        laid += 1;
                    }
                }
                acc += view.row_height_approx(ctx, above);
            }
        }

        // Phase 3: sweep remaining distant rows until all stale rows are settled.
        while (view.width_settle_next < total) {
            const row = view.width_settle_next;
            const entry = view.rows.items[row];
            if (view.row_is_hidden(row) or (entry.laid and entry.width_gen == view.width_gen)) {
                view.width_settle_next += 1;
                continue;
            }
            if (budget.exhausted(laid)) break;
            view.width_settle_next += 1;
            if (try view.relayout_row_if_stale(gpa, timeline, row, layout, running)) {
                laid += 1;
            }
        }

        if (laid > 0) {
            view.sum_starts(timeline);
            try view.compact_if_needed(gpa);
        }
        return laid > 0;
    }

    /// The lines of `row` after the last `build`.
    pub fn row_lines(view: *const View, row: u32) []const Line {
        const entry = view.rows.items[row];
        return view.cached.items[entry.start..][0..entry.count];
    }

    /// The lines that show: all the rows' lines, at most `LINES_MAX`.
    pub fn line_count(view: *const View) u32 {
        return @min(view.line_starts.items[view.rows.items.len], LINES_MAX);
    }

    /// The row of a line that shows, by a binary search of `line_starts`.
    fn row_of_line(view: *const View, line: u32) u32 {
        const starts = view.line_starts.items;
        assert(line < starts[view.rows.items.len]);
        // starts[low] <= line < starts[high].
        var low: u32 = 0;
        var high: u32 = @intCast(view.rows.items.len);
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (starts[middle] <= line) low = middle else high = middle;
        }
        return low;
    }

    /// A line that shows, `line` below `line_count()`.
    pub fn line_at(view: *const View, line: u32) Line {
        const row = view.row_of_line(line);
        const offset = line - view.line_starts.items[row];
        if (row < view.folds.items.len and view.folds.items[row].head) {
            if (offset == 0) return .{ .row = row, .kind = .turn_fold };
            return view.row_lines(row)[offset - 1];
        }
        const header = view.rows.items[row].group.get() == row;
        if (header and offset == 0) return .{ .row = row, .kind = .work };
        return view.row_lines(row)[offset - @intFromBool(header)];
    }

    /// Lays `row` out again when its cache does not match it: its revision, its open state
    /// and whether its parent shows the patch.
    fn lay_out(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        index: u32,
        layout: Layout,
        running: []const u8,
        relayout_width: bool,
    ) Allocator.Error!void {
        view.stats.rows_checked += 1;
        const row = timeline.row(index);
        const old = view.rows.items[index];
        const user_find_hit = view.find.shown and view.find.len > 0 and
            row.kind == .user_message and !row.automatic;
        const fresh_key: RowLines = .{
            .revision = timeline.row_revision(index),
            .width_gen = view.width_gen,
            .open = openable_row(row) and view.open.isSet(index),
            .thought = row.kind == .reasoning,
            .covered = parent_shows_patch(timeline, row),
            .patch = row.patch.len > 0,
            .laid = true,
            .user_open = row.kind == .user_message and !row.automatic and
                view.user_folds.user_open(index, user_find_hit),
            .user_more = if (row.kind == .user_message and !row.automatic)
                view.user_folds.user_more(index)
            else
                0,
            .details_open = row.kind == .notice and view.notice_details_open.isSet(index),
            .dismissed = row.kind == .notice and view.dismissed_notices.isSet(index),
            .notice_open = if (row.automatic) view.notice_open.get(index) orelse 0 else 0,
            .card = turn_card.ends_turn(timeline, index, running),
            .script = view.script_key(timeline, row),
            .output = view.output_flags(index, layout.wrap_lines),
            .empty_response = index < view.folds.items.len and
                view.folds.items[index].empty_response,
        };
        if (old.laid and !old.fence_changed and !old.card_changed and
            (!relayout_width or old.width_gen == fresh_key.width_gen) and
            old.revision == fresh_key.revision and
            old.open == fresh_key.open and old.card == fresh_key.card and
            old.covered == fresh_key.covered and old.script == fresh_key.script and
            old.output == fresh_key.output and
            old.empty_response == fresh_key.empty_response and
            old.user_open == fresh_key.user_open and old.user_more == fresh_key.user_more and
            old.details_open == fresh_key.details_open and
            old.dismissed == fresh_key.dismissed and
            old.notice_open == fresh_key.notice_open) return;
        // A script lists its calls and its last call ends with its output: the other rows
        if (script_of(timeline, row)) |script| view.check_from = @min(view.check_from, script);
        if (is_script(row)) view.check_from = @min(view.check_from, index + 1);
        if (index < view.starts_valid) view.invalidate_offset(view.line_starts.items[index]);
        view.stats.rows_laid_out += 1;
        view.rows.items[index] = .{};
        if (old.laid) {
            for (view.cached.items[old.start..][0..old.count]) |line| {
                if (line.kind == .rich_block) view.rich_count -= 1;
                if (line.kind == .table_head) {
                    _ = view.grids.remove(.{ .row = index, .start = line.start });
                }
            }
            if (old.start + old.count == view.cached.items.len) {
                // The last row (a streamed message): its lines go in the same place.
                view.cached.shrinkRetainingCapacity(old.start);
            } else {
                view.stale += old.count;
            }
        }
        const start: u32 = @intCast(view.cached.items.len);
        errdefer view.cached.shrinkRetainingCapacity(start);
        view.row_start = start;
        const empty_message = row.kind == .agent_message and row.body.len == 0 and
            row.extra.len == 0 and !fresh_key.empty_response;
        if (fresh_key.empty_response) {
            try view.cached.append(gpa, .{ .row = row.index, .kind = .empty_response });
        } else if (!empty_message) {
            try view.add_row(gpa, timeline, row, layout, fresh_key);
        }
        if (fresh_key.card) {
            try view.add_card(gpa, timeline, index, layout.root, layout.pixel_scale > 0);
        }
        if (view.cached.items.len - start > LINES_MAX) {
            view.cached.shrinkRetainingCapacity(start + LINES_MAX);
        }
        var entry = fresh_key;
        entry.last_use = view.next_cache_tick();
        entry.rich_hash = view.rows.items[index].rich_hash;
        entry.user_cut = view.rows.items[index].user_cut;
        entry.user_can_full = view.rows.items[index].user_can_full;
        entry.user_text_height = view.rows.items[index].user_text_height;
        for (view.cached.items[start..]) |line| {
            if (line.kind == .rich_block) view.rich_count += 1;
        }
        const tail_kind: ?LineKind = if (view.cached.items.len > start)
            view.cached.items[view.cached.items.len - 1].kind
        else
            null;
        const has_card = tail_kind == .card_head or tail_kind == .card_node;
        const is_visible_comm = row.detail == .tool and
            (row.detail.tool.verb == .ask_user or tool_row.is_visible_comm_tool(row.title) or
                plan_view.is_plan_tool(row.title));
        // A folded group or an empty message shows no lines; card/ask/msg keep rows apart.
        // reference: src/gui/app_compact_live.odin:53 (ask_user is not foldable)
        entry.foldable = row.kind == .tool_call and row.state != .failed and
            row.patch.len == 0 and !has_card and !is_visible_comm;
        entry.empty_message = view.cached.items.len == start;
        // A row with no lines heads no group.
        if (entry.empty_message) entry.foldable = false;
        entry.steer = row.kind == .user_message and row.steer and !row.automatic;
        entry.image_chips = row.kind == .user_message and row.image_count > 0 and
            Images.sent_marker(row.body, 0) == null;
        entry.group = old.group;
        entry.count = @intCast(view.cached.items.len - start);
        // A row with no lines has no place: the list can get shorter than `start` later.
        entry.start = if (entry.count > 0) start else 0;
        if (row.kind == .user_message and layout.pixel_scale > 0) {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const chips: ContextChips = try .of(
                arena.allocator(),
                row.body,
                row.mention_original_bytes,
            );
            // Cache the width of the wrapped message, not just its visible suffix.
            for (view.cached.items[start..]) |line| {
                if (line.kind != .user) continue;
                if (line.cite) {
                    const quote_slice = row.body[line.start..][0..line.len];
                    var label_buf: [mention_file.LABEL_BYTES_MAX]u8 = undefined;
                    const chip_label = mention_file.Tokens.cite_label(
                        quote_slice,
                        false,
                        &label_buf,
                    );
                    const advance = measure_width(layout.measure, chip_label) +
                        measure_width(layout.measure, "    ");
                    entry.bubble_text_width = @max(entry.bubble_text_width, advance);
                    continue;
                }
                const piece = piece_of(part_of(line, row), line);
                const advance = bubble_width(layout, piece, &chips);
                entry.bubble_text_width = @max(entry.bubble_text_width, advance);
            }
        }
        assert(entry.count > 0 or entry.empty_message);
        view.rows.items[index] = entry;
        if (old.count != entry.count or old.foldable or entry.foldable or
            old.empty_message != entry.empty_message or old.steer != entry.steer or
            old.image_chips != entry.image_chips)
        {
            view.starts_valid = @min(view.starts_valid, index);
        }
        if (old.laid and old.patch != entry.patch) {
            view.check_from = @min(view.check_from, index + 1);
        }
    }

    /// The card lines after the last row of a turn: its head, and when the card is open the
    /// tree rows that show (the rows of a closed folder do not).
    fn add_card(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        index: u32,
        root: []const u8,
        pixels: bool,
    ) Allocator.Error!void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const found = turn_card.of(arena.allocator(), timeline, index, root) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooManyNodes => return,
            };
        const card = found orelse return;
        const open = view.card_fold(card.turn, turn_card.BODY, card.roots <= turn_card.OPEN_ROWS);
        if (pixels) {
            _ = try view.add(gpa, .{
                .row = index,
                .kind = .card_head,
                .len = card.files,
                .first = open,
            });
            return;
        }
        if (!try view.add(gpa, .{ .row = index, .kind = .card_head })) return;
        if (!open) return;
        // The depth of the closed folder whose rows are skipped.
        var skip: ?u32 = null;
        for (card.nodes, 0..) |node, k| {
            if (skip) |depth| {
                if (node.depth > depth) continue;
                skip = null;
            }
            const line: Line = .{ .row = index, .kind = .card_node, .start = @intCast(k) };
            if (!try view.add(gpa, line)) return;
            if (node.is_dir and !view.card_fold(card.turn, node.path, false)) skip = node.depth;
        }
    }

    /// The lines of one row: a message's wrapped lines after a blank line (not before the
    /// first row), a tool row's line, patch, block and open output, or a note's line.
    fn add_row(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        row: RowView,
        layout: Layout,
        entry: RowLines,
    ) Allocator.Error!void {
        switch (row.kind) {
            .user_message => {
                if (row.automatic) {
                    if (row.index > 0) _ = try view.add(gpa, .{ .row = row.index, .kind = .blank });
                    // reference: src/gui/app_notices.odin:19-27 (one header and body per part)
                    const Part = timeline_layout.NoticePart;
                    var parts: [timeline_layout.NOTICE_PARTS_MAX]Part = undefined;
                    for (timeline_layout.auto_notice_parts(row.body, &parts), 0..) |part, k| {
                        const head: Line = .{
                            .row = row.index,
                            .kind = .auto_notice,
                            .start = part.start,
                            .len = part.len,
                            .first = k == 0,
                        };
                        if (!try view.add(gpa, head)) return;
                        const raw = row.body[part.start..][0..part.len];
                        var hbuf: [256]u8 = undefined;
                        const parsed = timeline_layout.parse_automatic_notice(raw, &.{}, &hbuf);
                        const is_card = layout.pixel_scale > 0 and
                            (parsed.kind == .subagent_end or parsed.kind == .subagent_failed or
                                parsed.kind == .message);
                        if (!is_card) {
                            const open = entry.notice_open & (@as(u32, 1) << @intCast(k)) != 0;
                            try view.add_notice_body(gpa, row, layout, head, open);
                        }
                    }
                    return;
                }
                if (row.index > 0) _ = try view.add(gpa, .{ .row = row.index, .kind = .blank });
                const user_start = view.cached.items.len;
                try view.wrap_message(gpa, row, layout);
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                const chips: ContextChips = try .of(
                    arena.allocator(),
                    row.body,
                    row.mention_original_bytes,
                );
                var user_lines: u32 = 0;
                var text_height: f32 = 0;
                for (view.cached.items[user_start..]) |*l| {
                    if (l.kind != .user) continue;
                    user_lines += 1;
                    l.chip = layout.pixel_scale > 0 and !l.cite and
                        try shows_chip(arena.allocator(), piece_of(part_of(l.*, row), l.*), &chips);
                    text_height += if (l.chip) layout.chip_line else layout.body_line;
                }
                view.rows.items[row.index].user_text_height = text_height;
                const can_fold = timeline_layout.user_collapses(chips.prose()) and
                    layout.pixel_scale > 0 and user_lines > 0;
                if (can_fold) {
                    const full_h = text_height + 2 * layout.bubble_inner;
                    const more_h = @as(f32, @floatFromInt(entry.user_more)) *
                        timeline_layout.USER_MORE_H;
                    const max_h = if (entry.user_open)
                        @as(f32, 0)
                    else
                        (timeline_layout.USER_FOLD_H + more_h) * layout.pixel_scale;
                    if (max_h > 0 and full_h > max_h) {
                        const avail = @max(layout.body_line, max_h - 2 * layout.bubble_inner);
                        var shown: u32 = 0;
                        var shown_height: f32 = 0;
                        for (view.cached.items[user_start..][0..user_lines]) |l| {
                            shown_height += if (l.chip) layout.chip_line else layout.body_line;
                            if (shown > 0 and shown_height > avail) break;
                            shown += 1;
                        }
                        if (shown < user_lines) {
                            view.cached.shrinkRetainingCapacity(user_start + shown);
                            view.rows.items[row.index].user_cut = true;
                            const next_max_h = max_h +
                                timeline_layout.USER_MORE_H * layout.pixel_scale;
                            view.rows.items[row.index].user_can_full = full_h > next_max_h;
                        }
                    }
                    const has_fold = view.rows.items[row.index].user_cut or
                        entry.user_open or entry.user_more > 0;
                    if (has_fold) {
                        _ = try view.add(gpa, .{ .row = row.index, .kind = .user_fold });
                    }
                }
            },
            .agent_message => {
                if (row.index > 0) _ = try view.add(gpa, .{ .row = row.index, .kind = .blank });
                try view.wrap_message(gpa, row, layout);
            },
            .tool_call, .command, .file_change => {
                const script = script_of(timeline, row);
                if (script) |parent| {
                    if (view.call_shown(timeline, parent, row.index)) {
                        if (!try view.add_tool(gpa, timeline, row, layout, entry, .nested)) return;
                    }
                    // The last call of an open script with calls ends with its output.
                    const last = calls_end(timeline, parent) == row.index + 1;
                    if (last and view.open.isSet(parent)) {
                        const card = timeline.row(parent);
                        if (!try view.add_earlier_calls(gpa, timeline, parent)) return;
                        if (layout.pixel_scale > 0 or view.disclosure(parent) == .full) {
                            try view.add_script_output(gpa, card, layout);
                        }
                    }
                    return;
                }
                _ = try view.add_tool(gpa, timeline, row, layout, entry, .tool);
            },
            .notice => {
                // The failed answer below says the same error with the retry count.
                if (row.detail.notice.code == .retry_exhausted) return;
                if (view.dismissed_notices.isSet(row.index)) return;
                _ = try view.add(gpa, .{
                    .row = row.index,
                    .kind = .note,
                    .len = first_line_len(row.body),
                    .first = true,
                });
                var err_buf: [512]u8 = undefined;
                if (timeline_layout.condense_error_notice(row.body, &err_buf).has_details) {
                    const raw_lines: u32 = if (entry.details_open and row.body.len > 0) blk: {
                        const char_w = @max(measure_width(layout.measure, "M"), 1);
                        const fit_cols: usize = @intFromFloat(@floor(layout.width / char_w));
                        const cols = @max(fit_cols, 20);
                        break :blk @intCast(@max((row.body.len + cols - 1) / cols, 1));
                    } else 0;
                    _ = try view.add(gpa, .{
                        .row = row.index,
                        .kind = .notice_details,
                        .len = raw_lines,
                    });
                }
            },
            // reference: src/agent/api_events.odin:149-158 (an open request is a dialog, never a
            // timeline row): the card shows its subject once.
            .request => {},
            // reference: src/gui/app_thinking.odin:46-52 (open: the thought as Markdown at the
            // tools' text indent)
            .reasoning => {
                _ = try view.add(gpa, .{
                    .row = row.index,
                    .kind = .note,
                    .len = first_line_len(row.body),
                    .first = true,
                });
                if (!entry.open) return;
                if (std.mem.trim(u8, row.body, " \t\r\n\x0b\x0c").len == 0) return;
                var thought_layout = layout;
                const indent_width = if (layout.pixel_scale > 0)
                    THOUGHT_INDENT * layout.pixel_scale
                else
                    measure_width(layout.measure, "  ");
                thought_layout.width = @max(0, layout.width - indent_width);
                const body_start = view.cached.items.len;
                try view.wrap_message(gpa, row, thought_layout);
                // The head line is the row's first line.
                if (view.cached.items.len > body_start) view.cached.items[body_start].first = false;
            },
            .mail,
            .reference,
            .subagent,
            => _ = try view.add(gpa, .{
                .row = row.index,
                .kind = .note,
                .len = first_line_len(row.body),
                .first = true,
            }),
            .compaction, .@"x-ymir/custom" => {
                _ = try view.add(gpa, .{
                    .row = row.index,
                    .kind = .note,
                    .len = first_line_len(row.body),
                    .first = true,
                });
                if (entry.open and std.mem.trim(u8, row.body, " \t\r\n\x0b\x0c").len > 0) {
                    try view.wrap_message(gpa, row, layout);
                }
            },
        }
    }

    /// A tool row's line (`kind`: `tool`, or `nested` for a call of a script), patch, block
    /// and open output; false at `LINES_MAX` lines of the row.
    fn add_tool(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        row: RowView,
        layout: Layout,
        entry: RowLines,
        kind: LineKind,
    ) Allocator.Error!bool {
        if (!try view.add(gpa, .{ .row = row.index, .kind = kind, .first = true })) return false;
        // The line of a script has its live call and status, so a running script adds no line.
        const is_card = is_script(row);
        if (is_card and script_card.Phase.of(row).is_failure()) {
            if (script_card.Reason.of(row.body).line.len > 0) {
                const reason: Line = .{ .row = row.index, .kind = .script_reason };
                if (!try view.add(gpa, reason)) return false;
            }
            // The summary keeps the failed lines that the closed card shows.
            const has_preview = !entry.open or view.disclosure(row.index) == .summary;
            if (has_preview and !try view.add_script_preview(gpa, row)) return false;
        }
        if (!is_card and row.state == .running and row.status_text.len > 0) {
            if (!try view.add(gpa, .{ .row = row.index, .kind = .tool_status })) return false;
        }
        // reference: src/gui/app_layout.odin:699-704 (folded and running: its last output line)
        if (!is_card and !entry.open and row.state == .running) {
            const last = tool_row.last_line(row.body);
            if (last.len > 0) {
                const start: u32 = @intCast(last.ptr - row.body.ptr);
                const length: u32 = @intCast(last.len);
                const line: Line = .{
                    .row = row.index,
                    .kind = .last_line,
                    .start = start,
                    .len = length,
                };
                if (!try view.add(gpa, line)) return false;
            }
        }
        // A click on the count of hidden lines shows the whole diff, not the open row.
        const diff_open = entry.open or view.diff_full.isSet(row.index);
        if (is_card) {
            if (entry.open) {
                try view.add_script(gpa, timeline, row, layout, entry, diff_open);
                return true;
            }
            if (!entry.covered) {
                const allow_bulk = layout.pixel_scale > 0;
                if (!try view.add_patch(gpa, row, diff_open, allow_bulk)) return false;
            }
            return view.add_block(gpa, row, diff_open, entry.covered);
        }
        if (!entry.covered) {
            const allow_bulk = layout.pixel_scale > 0 and script_of(timeline, row) != null;
            if (!try view.add_patch(gpa, row, diff_open, allow_bulk)) return false;
        }
        // reference: src/gui/app_layout.odin:737-738 (expanded ask_user: Q and A pairs)
        if (entry.open and row.detail == .tool and row.detail.tool.verb == .ask_user and
            ask.has_pairs(row.body))
        {
            return view.add_ask_pairs(gpa, row, layout);
        }
        if (entry.open) {
            if (!try view.add_input(gpa, row, layout)) return false;
        }
        if (!try view.add_block(gpa, row, diff_open, entry.covered)) return false;
        // A file change's body is its diff: the block shows it.
        if (!entry.open or row.kind == .file_change) return true;
        // reference: src/gui/app_layout.odin:740-741 (every open tool: tool_output_block)
        if (row.detail == .tool and row.detail.tool.presentation != null and
            patch_label(row) == null)
        {
            try view.add_result(gpa, row, layout);
            return true;
        }
        return view.add_output_lines(gpa, row, layout);
    }

    /// The sections of open script `row` after its head: its summary when a press opened it, the
    /// code, any inline diff or calls header, and with no child call rows the output (with child
    /// call rows, the lines of the last call end with it). Order matches Workbench v2:
    /// Header -> Lua Code -> Executed calls / Inline Diff -> Output.
    fn add_script(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        row: RowView,
        layout: Layout,
        entry: RowLines,
        diff_open: bool,
    ) Allocator.Error!void {
        const pixels = layout.pixel_scale > 0;
        if (!pixels and view.script_summary.isSet(row.index)) {
            const facts = script_facts(timeline, row);
            for ([_]Section{ .files, .commands, .returned, .raw }) |section| {
                if (section != .raw and fact_line(&facts, section).len == 0) continue;
                const line: Line = .{ .row = row.index, .kind = .section, .section = section };
                if (!try view.add(gpa, line)) return;
            }
        }
        const is_full = pixels or view.disclosure(row.index) == .full;
        if (is_full and !try view.add_script_code(gpa, row, layout)) return;
        const calls = calls_of(timeline, row.index);
        if (calls == 0) {
            if (!entry.covered) {
                if (!try view.add_patch(gpa, row, diff_open, pixels)) return;
            }
            if (!try view.add_block(gpa, row, diff_open, entry.covered)) return;
            if (is_full) try view.add_script_output(gpa, row, layout);
            return;
        }
        var failed: u32 = 0;
        for (row.index + 1..calls_end(timeline, row.index)) |index| {
            const call = timeline.row(@intCast(index));
            if (call.state == .failed and script_of(timeline, call) == row.index) failed += 1;
        }
        _ = try view.add(gpa, .{
            .row = row.index,
            .kind = .section,
            .section = .calls,
            .start = failed,
            .len = calls,
        });
        if (!entry.covered) {
            if (!try view.add_patch(gpa, row, diff_open, pixels)) return;
        }
        _ = try view.add_block(gpa, row, diff_open, entry.covered);
    }

    /// The code of open script `row`: its title, then its lines, the failed statement in them;
    /// false at `LINES_MAX` lines of the row.
    fn add_script_code(
        view: *View,
        gpa: Allocator,
        row: RowView,
        layout: Layout,
    ) Allocator.Error!bool {
        const source = input_of(row);
        if (source.len == 0) return true;
        const drawn = try view.lua_shown_of(gpa, row);
        const has_layout = drawn.script.has_layout(is_live(row));
        const display = has_layout;
        const text = if (display) drawn.script.text else source;
        const failed = drawn.failed.get(if (display) .formatted else .executed);
        var total: u32 = 0;
        var failed_line: ?u32 = null;
        var counted: markdown.Lines = .init(text, false);
        while (counted.next()) |line| : (total += 1) {
            if (failed_line != null or failed == null) continue;
            if (failed.?.has_line(line.start, line.start + line.len)) failed_line = total;
        }
        const closed = view.code_closed.isSet(row.index);
        const all = closed or view.code_full.isSet(row.index);
        const shown = if (all) total else @min(total, script_card.CODE_LINES_SHOWN);
        if (layout.pixel_scale == 0) {
            if (!try view.add(gpa, .{
                .row = row.index,
                .kind = .section,
                .section = .code,
                .display = has_layout,
                .start = shown,
                .len = total,
                .more = !closed and total > script_card.CODE_LINES_SHOWN,
            })) return false;
            if (closed) return true;
        }
        const first = script_card.first_code_line(total, shown, failed_line);
        if (!try view.add_input_lines(gpa, row, layout, text, .{
            .display = display,
            .wraps = view.out_wraps(row.index, true),
            .first = first,
            .count = shown,
        })) return false;
        if (total <= script_card.CODE_LINES_SHOWN) return true;
        return view.add(gpa, .{
            .row = row.index,
            .kind = .section_rest,
            .section = .code,
            .len = total - script_card.CODE_LINES_SHOWN,
        });
    }

    /// Under the shown calls of open script `script`, the count of its earlier calls that its
    /// list does not have; false at `LINES_MAX` lines of the row.
    fn add_earlier_calls(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        script: u32,
    ) Allocator.Error!bool {
        const calls = calls_of(timeline, script);
        if (!view.calls_open.isSet(script) or calls <= script_card.CALLS_SHOWN) return true;
        var hidden: u32 = 0;
        for (script + 1..calls_end(timeline, script)) |index| {
            if (script_of(timeline, timeline.row(@intCast(index))) != script) continue;
            if (!view.call_shown(timeline, script, @intCast(index))) hidden += 1;
        }
        return view.add(gpa, .{
            .row = script,
            .kind = .section_rest,
            .len = hidden,
            .more = true,
        });
    }

    /// The output of open script `row`: its title, which says that an ended script wrote
    /// nothing, then its lines. A failure whose reason is all of its text has no output.
    fn add_script_output(
        view: *View,
        gpa: Allocator,
        row: RowView,
        layout: Layout,
    ) Allocator.Error!void {
        const title: Line = .{ .row = row.index, .kind = .section, .section = .output };
        if (script_card.output_of(row).len == 0) {
            _ = view.output_scrolls.remove(row.index);
            const phase_now = script_card.Phase.of(row);
            const ended = phase_now == .passed or phase_now == .stopped;
            if (ended) _ = try view.add(gpa, title);
            return;
        }
        const failure = script_card.Phase.of(row).is_failure();
        if (failure and script_card.Reason.of(row.body).alone) return;
        const at = view.cached.items.len;
        if (!try view.add(gpa, title)) return;
        if (view.output_closed.isSet(row.index)) {
            // A closed section has no count: one line of one says that nothing is cut.
            view.cached.items[at].start = 1;
            view.cached.items[at].len = 1;
            return;
        }
        if (layout.pixel_scale > 0 and !view.script_raw.isSet(row.index) and
            kit.Fx2Output.parse(row.body).has_structure())
        {
            view.cached.items[at].start = 1;
            view.cached.items[at].len = 1;
            _ = try view.add(gpa, .{ .row = row.index, .kind = .output, .start = 0, .len = 0 });
            return;
        }
        _ = try view.add_output_lines(gpa, row, layout);
    }

    /// The named result of tool `row`: its title, and while it is open its lines
    /// (`add_output_lines`).
    fn add_result(view: *View, gpa: Allocator, row: RowView, layout: Layout) Allocator.Error!void {
        const title: Line = .{ .row = row.index, .kind = .section, .section = .result };
        if (!try view.add(gpa, title)) return;
        if (view.output_closed.isSet(row.index)) return;
        _ = try view.add_output_lines(gpa, row, layout);
    }

    /// The output of an open tool `row`: its lines (its last OUTPUT_LINES_SHOWN until Show
    /// all; wrapped at the width after Wrap) with Copy, Show all and Wrap under them, or
    /// "(no output)"; false at `LINES_MAX` lines of the row.
    /// reference: src/gui/app_tools.odin:705-731 (`tool_output_block`)
    fn add_output_lines(
        view: *View,
        gpa: Allocator,
        row: RowView,
        layout: Layout,
    ) Allocator.Error!bool {
        const plain = if (row.body.len == 0) "" else (try view.tool_outs.get_or_prepare(
            gpa,
            row.index,
            row.title,
            row.body,
            row.body_code.len == 0,
            if (row.detail == .tool) row.detail.tool.presentation else null,
        )).output.plain;
        if (plain.len == 0) {
            _ = view.output_scrolls.remove(row.index);
            return view.add(gpa, .{ .row = row.index, .kind = .no_output });
        }
        const first = view.cached.items.len;
        const wraps = view.out_wraps(row.index, layout.wrap_lines or is_script(row));
        if (layout.pixel_scale > 0 and wraps) {
            const inner = @max(1, layout.width - 2 * rich.FENCE_PAD_X * layout.pixel_scale);
            var runs_buffer: [INLINE_SPANS_MAX]text_wrap.Run = undefined;
            var lines: markdown.Lines = .init(plain, false);
            while (lines.next()) |line| {
                if (view.cached.items.len - view.row_start >= LINES_MAX) return false;
                if (line.kind == .fence) continue;
                const content = lines.bytes(line);
                const base: Line = .{
                    .row = row.index,
                    .kind = .output,
                    .start = line.start,
                    .len = line.len,
                };
                const runs = plain_runs(content, .mono, &runs_buffer);
                try view.add_pieces(gpa, layout.measure, base, content, runs, inner);
            }
        } else {
            var lines: markdown.Lines = .init(plain, false);
            while (lines.next()) |line| {
                if (line.kind == .fence) continue;
                if (!try view.add(gpa, .{
                    .row = row.index,
                    .kind = .output,
                    .start = line.start,
                    .len = line.len,
                })) return false;
            }
        }
        const count = view.cached.items.len - first;
        const tall = count > OUTPUT_LINES_SHOWN;
        const total = source_lines(view.cached.items[first..]);
        if (!tall) {
            _ = view.output_scrolls.remove(row.index);
        } else if (!view.tool_out_full(row.index)) {
            const lines = view.cached.items;
            const hidden: u32 = @intCast(count - OUTPUT_LINES_SHOWN);
            const back = try view.output_back(gpa, row.index, hidden);
            const start_idx = first + hidden - back;
            if (view.output_scrolls.getPtr(row.index)) |scroll| {
                scroll.peek = if (start_idx + OUTPUT_LINES_SHOWN < first + count)
                    lines[start_idx + OUTPUT_LINES_SHOWN]
                else
                    null;
            }
            const shown = lines[start_idx..][0..OUTPUT_LINES_SHOWN];
            @memmove(lines[first..][0..OUTPUT_LINES_SHOWN], shown);
            view.cached.shrinkRetainingCapacity(first + OUTPUT_LINES_SHOWN);
        }
        if (is_script(row)) {
            // The title of the section has the count and the actions.
            const title = &view.cached.items[first - 1];
            assert(title.kind == .section and title.section == .output);
            title.start = source_lines(view.cached.items[first..]);
            title.len = total;
            title.more = tall;
            return true;
        }
        const bar: Line = .{ .row = row.index, .kind = .output_bar, .len = @intFromBool(tall) };
        return view.add(gpa, bar);
    }

    /// Expanded `ask_user` row: wrapped question (dim) and indented answer lines.
    /// reference: src/gui/app_ask.odin:720 (`ask_pairs_block`)
    fn add_ask_pairs(
        view: *View,
        gpa: Allocator,
        row: RowView,
        layout: Layout,
    ) Allocator.Error!bool {
        const body = row.body;
        const trimmed = std.mem.trim(u8, body, " \t\r\n\x0b\x0c");
        const lead = measure_width(layout.measure, indent_and_space(depth_of(row) + 1));
        const answer_indent = measure_width(layout.measure, "  ");
        const q_width = @max(1, layout.width - lead);
        const a_width = @max(1, layout.width - lead - answer_indent);
        var runs_buf: [INLINE_SPANS_MAX]text_wrap.Run = undefined;
        for ([_][]const u8{ "User chose: ", "User answered: " }) |prefix| {
            if (std.mem.startsWith(u8, trimmed, prefix)) {
                const slice = trimmed[prefix.len..];
                const start: u32 = @intCast(slice.ptr - body.ptr);
                const base: Line = .{
                    .row = row.index,
                    .kind = .ask_answer,
                    .start = start,
                    .len = @intCast(slice.len),
                };
                const runs = plain_runs(slice, .ui, &runs_buf);
                try view.add_pieces(gpa, layout.measure, base, slice, runs, a_width);
                return true;
            }
        }
        const Active = enum { none, question, answer };
        var active: Active = .none;
        var pairs_seen: u32 = 0;
        var pos: usize = @intCast(trimmed.ptr - body.ptr);
        const end_pos = pos + trimmed.len;
        while (pos < end_pos) {
            if (view.cached.items.len - view.row_start >= LINES_MAX) return false;
            const nl = std.mem.findScalarPos(u8, body, pos, '\n') orelse end_pos;
            const line_end = @min(nl, end_pos);
            const raw_line = std.mem.trimEnd(u8, body[pos..line_end], "\r");
            pos = if (nl < end_pos) nl + 1 else end_pos;
            var kind: ?LineKind = null;
            var content: []const u8 = "";
            if (std.mem.startsWith(u8, raw_line, "Q: ")) {
                if (pairs_seen >= ask.PAIRS_MAX) break;
                pairs_seen += 1;
                active = .question;
                kind = .ask_question;
                content = raw_line[3..];
            } else if (std.mem.startsWith(u8, raw_line, "A: ") and pairs_seen > 0) {
                active = .answer;
                kind = .ask_answer;
                content = raw_line[3..];
            } else if (std.mem.startsWith(u8, raw_line, "  ") and active != .none) {
                kind = if (active == .question) .ask_question else .ask_answer;
                content = raw_line[2..];
            }
            const line_kind = kind orelse continue;
            const start: u32 = @intCast(content.ptr - body.ptr);
            const base: Line = .{
                .row = row.index,
                .kind = line_kind,
                .start = start,
                .len = @intCast(content.len),
            };
            const width = if (line_kind == .ask_question) q_width else a_width;
            const runs = plain_runs(content, .ui, &runs_buf);
            try view.add_pieces(gpa, layout.measure, base, content, runs, width);
        }
        return true;
    }

    /// The height of the images under user row `row` (0: none shown).
    fn user_images_height(view: *const View, row: u32) f32 {
        return view.user_images_heights.get(row) orelse 0;
    }

    /// Measures the images under each user row with images again when an input changed: the
    /// images shown or loaded, the rows, the column width or the line height.
    fn measure_user_images(
        view: *View,
        gpa: Allocator,
        ctx: *Context,
        timeline: *const Timeline,
        images: UserImages,
    ) Error!void {
        var hasher: std.hash.Wyhash = .init(0);
        hasher.update(std.mem.asBytes(&images.pipeline.ver));
        hasher.update(std.mem.asBytes(&timeline.revision));
        hasher.update(std.mem.asBytes(&timeline.rows.len));
        hasher.update(std.mem.asBytes(&view.wrap_width));
        hasher.update(std.mem.asBytes(&ctx.metrics.line));
        hasher.update(&.{ @intFromBool(images.folded), @intFromBool(images.subagent) });
        const inputs = hasher.final();
        if (inputs == view.user_images_key) return;
        view.user_images_key = inputs;
        var changed = false;
        const counts = timeline.rows.items(.image_count);
        const kinds = timeline.rows.items(.kind);
        for (counts, kinds, 0..) |image_count, kind, index| {
            const row_index: u32 = @intCast(index);
            const old = view.user_images_height(row_index);
            const height = if (kind == .user_message and image_count > 0)
                try user_images(gpa, ctx, images, timeline.row(row_index), false, view.wrap_width)
            else
                0;
            if (height == old) continue;
            changed = true;
            if (height > 0) {
                try view.user_images_heights.put(gpa, row_index, height);
            } else {
                _ = view.user_images_heights.remove(row_index);
            }
        }
        if (changed) view.invalidate_offset(0);
    }

    fn invalidate_offset(view: *View, line: u32) void {
        // A band can inspect up to two lines ahead to choose its trailing gap.
        if (view.pixel_first > line -| 2) {
            view.pixel_first = 0;
            view.pixel_offset = 0;
        }
    }

    fn update_pixel_chat(view: *View, ctx: *const Context, spacing: Spacing) void {
        const metrics = &ctx.metrics;
        // reference: src/gui/app_layout.odin:584-586 (the chip height, then 6 below the chips)
        const chips = timeline_layout.image_chip_height(ctx) + 6 * rich_scale(ctx);
        if (view.image_chips_height != chips) {
            view.invalidate_offset(0);
            view.image_chips_height = chips;
        }
        var chat = metrics.chat;
        inline for ([_]Spacing.Gap{ .message, .footer, .reply, .run, .tool_row, .notice }) |gap| {
            const height = &@field(chat, @tagName(gap));
            height.* = spacing.height(metrics, gap, height.*);
        }
        if (!std.meta.eql(view.pixel_chat, chat)) {
            // Discard the prefix sum, not the list's logical scroll anchor.
            view.invalidate_offset(0);
            view.pixel_chat = chat;
        }
        const notice_line = ctx.label_size(.{ .role = .small }, " ").height;
        if (view.notice_line != notice_line) {
            view.invalidate_offset(0);
            view.notice_line = notice_line;
        }
    }

    fn content_offset(view: *View, ctx: *const Context, first: u32) f32 {
        const cells = ctx.metrics.unit == .cell;
        if (cells and view.rich_count == 0) {
            return @as(f32, @floatFromInt(first)) * ctx.metrics.line;
        }
        while (view.pixel_first < first) : (view.pixel_first += 1)
            view.pixel_offset += band(view, ctx, view.pixel_first).height();
        while (view.pixel_first > first) {
            view.pixel_first -= 1;
            view.pixel_offset -= band(view, ctx, view.pixel_first).height();
        }
        // Anchor the following content, not the outline of a truncated bubble.
        // Its first remaining line gets a new top edge that was not in the prefix sum.
        const leading_edge: f32 = if (!cells and first < view.line_count()) edge: {
            const line = view.line_at(first);
            if (line.kind == .user and !line.first) break :edge bubble_edge(ctx, false);
            break :edge 0;
        } else 0;
        return @floatCast(view.pixel_offset - leading_edge);
    }

    /// Sums the line counts from the first row whose count changed.
    fn sum_starts(view: *View, timeline: *const Timeline) void {
        const starts = view.line_starts.items;
        const count: u32 = @intCast(view.rows.items.len);
        assert(starts.len == @as(usize, count) + 1);
        if (view.starts_valid == count) return;
        // A new or changed member can split a group or extend the previous one.
        var i = view.starts_valid;
        if (i > 0) {
            if (view.rows.items[i - 1].group.get()) |head| {
                i = head;
            } else {
                // Re-scan a preceding failed-tool run when a later assistant row finishes its turn.
                while (i > 0) {
                    const prev_entry = view.rows.items[i - 1];
                    const prev_row = timeline.row(i - 1);
                    if (prev_entry.empty_message or
                        (prev_row.kind == .tool_call and prev_row.state == .failed))
                    {
                        i -= 1;
                    } else break;
                }
            }
        }
        view.invalidate_offset(starts[i]);
        while (i < count) {
            const first = i;
            const entry = &view.rows.items[first];
            const fold = if (first < view.folds.items.len)
                view.folds.items[first]
            else
                turn_fold.Fold{};
            if (fold.hidden) {
                entry.group = .none;
                entry.failed = 0;
                entry.failed_only = false;
                starts[i + 1] = starts[i];
                i += 1;
                continue;
            }
            if (fold.head) {
                entry.group = .none;
                entry.failed = 0;
                entry.failed_only = false;
                starts[i + 1] = starts[i] +| entry.count +| 1;
                i += 1;
                continue;
            }
            // A call goes with the row that runs it: it never heads a group of its own.
            // reference: src/gui/app_tool_groups.odin:29-31 (nested calls live in their item)
            const call = parent_row(timeline.row(first)) != null;
            if (!entry.foldable or call or fold.unfolded or calls_failed(timeline, first)) {
                const first_row = timeline.row(first);
                if (!call and first_row.kind == .tool_call and first_row.state == .failed) {
                    var scan = first;
                    var failed_count: u32 = 0;
                    while (scan < count) : (scan += 1) {
                        const m = &view.rows.items[scan];
                        if (m.empty_message) continue;
                        const r = timeline.row(scan);
                        if (parent_row(r) != null) continue;
                        if (r.kind != .tool_call or r.state != .failed) break;
                        failed_count += 1;
                    }
                    // A finished turn whose tools all failed still shows a "Show Work" summary row
                    // while keeping the failed tool rows visible (`vis_failures.txt`).
                    if (failed_count > 0 and scan < count and
                        timeline.row(scan).kind == .agent_message)
                    {
                        entry.commands = 0;
                        entry.running = 0;
                        entry.tools = failed_count;
                        entry.failed = failed_count;
                        entry.failed_only = true;
                        while (i < scan) : (i += 1) {
                            const member = &view.rows.items[i];
                            member.group = .of(first);
                            starts[i + 1] = starts[i] +| member.count +| @intFromBool(i == first);
                        }
                        continue;
                    }
                }
                entry.group = .none;
                entry.failed = 0;
                entry.failed_only = false;
                starts[i + 1] = starts[i] +| entry.count;
                i += 1;
                continue;
            }
            entry.commands = 0;
            entry.running = 0;
            entry.tools = 0;
            entry.failed = 0;
            entry.failed_only = false;
            while (i < count) : (i += 1) {
                const member = &view.rows.items[i];
                // A blank reply is routine: it joins the group even when the fold drops it
                // (reference: src/gui/app_compact_live.odin:44, compact_routine).
                if (member.empty_message) {
                    member.group = .of(first);
                    starts[i + 1] = starts[i];
                    continue;
                }
                if (i < view.folds.items.len and
                    (view.folds.items[i].hidden or view.folds.items[i].head)) break;
                const row = timeline.row(i);
                // A call is in the group of the row that runs it, and only there.
                if (parent_row(row)) |parent| {
                    if (view.rows.items[parent].group.get() != first) break;
                } else if (!member.foldable or calls_failed(timeline, i)) break;
                member.group = .of(first);
                if (parent_row(row) == null) {
                    entry.tools += 1;
                    const verb = row.detail.tool.verb;
                    if (verb == .bash or verb == .shell_list) entry.commands += 1;
                }
                if (row.state == .running) entry.running += 1;
                const body = if (view.groups_open.isSet(first)) member.count else 0;
                starts[i + 1] = starts[i] +| body +| @intFromBool(i == first);
            }
        }
        view.starts_valid = count;
    }

    pub fn toggle_group(view: *View, head: u32) void {
        assert(view.rows.items[head].group.get() == head);
        view.groups_open.toggle(head);
        view.groups_touched.set(head);
        view.flags_toggled.set(head);
        view.starts_valid = @min(view.starts_valid, head);
        view.width_settle_next = @min(view.width_settle_next, head);
        view.cursor = head;
    }

    pub fn toggle_turn_fold(view: *View, head: u32) void {
        assert(head < view.folds.items.len and view.folds.items[head].head);
        const fold = view.folds.items[head];
        if (fold.turn < turn_fold.ROWS_MAX) view.turn_folds_open.toggle(fold.turn);
        view.starts_valid = 0;
        view.width_settle_next = 0;
        view.cursor = head;
    }

    /// Moves the live lines to a fresh list when half of `cached` is stale.
    fn compact_if_needed(view: *View, gpa: Allocator) Allocator.Error!void {
        if (view.stale <= WRAP_STALE_MIN or view.stale * 2 <= view.cached.items.len) return;
        const live = view.cached.items.len - view.stale;
        var fresh: std.ArrayList(Line) = try .initCapacity(gpa, live);
        for (view.rows.items) |*entry| {
            const start: u32 = @intCast(fresh.items.len);
            fresh.appendSliceAssumeCapacity(view.cached.items[entry.start..][0..entry.count]);
            if (entry.count > 0) entry.start = start;
        }
        assert(fresh.items.len == live);
        view.cached.deinit(gpa);
        view.cached = fresh;
        view.stale = 0;
    }

    /// Appends the wrapped lines of a message row to `cached`: at least one line, at most
    /// `LINES_MAX` lines of its text and its error.
    fn wrap_message(
        view: *View,
        gpa: Allocator,
        row: RowView,
        layout: Layout,
    ) Allocator.Error!void {
        const user = row.kind == .user_message;
        const kind: LineKind = if (user) .user else .text;
        const before = view.cached.items.len;
        var runs_buffer: [INLINE_SPANS_MAX]text_wrap.Run = undefined;
        var image_runs: [BUBBLE_RUNS_MAX]text_wrap.Run = undefined;
        var block_start: u32 = 0;
        var cell_width: f32 = 0;
        var table_columns: u8 = 0;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        // A sent context block does not show: its markers are chips in the prose.
        const chips: ContextChips = if (user)
            try .of(arena.allocator(), row.body, row.mention_original_bytes)
        else
            .{};
        const prose = if (user) chips.prose() else row.body;
        const sent_quote = if (user and layout.pixel_scale > 0) quote_find(prose) else null;
        if (sent_quote) |q| {
            try view.cached.append(gpa, .{
                .row = row.index,
                .kind = .user,
                .start = @intCast(q.lo),
                .len = @intCast(q.hi - q.lo),
                .piece_end = @intCast(q.hi - q.lo),
                .cite = true,
            });
        }
        var lines: markdown.Lines = .init(prose, !user);
        var block_index: u8 = 0;
        var diagnostic: ?Line = null;
        var fence_left_pad: f32 = rich.FENCE_PAD_X * layout.pixel_scale;
        while (lines.next()) |line| {
            if (view.cached.items.len - before >= LINES_MAX) break;
            if (sent_quote) |q| {
                if (line.start >= q.lo and line.start < q.hi) continue;
            }
            const part = lines.bytes(line);
            var base: Line = .{
                .row = row.index,
                .kind = kind,
                .start = line.start,
                .len = line.len,
            };
            var content = part;
            var width = layout.width;
            const runs: []const text_wrap.Run = switch (line.kind) {
                .fence => {
                    if (!lines.in_code) {
                        fence_left_pad = rich.FENCE_PAD_X * layout.pixel_scale;
                        if (diagnostic) |failure| try view.cached.append(gpa, failure);
                        diagnostic = null;
                        continue;
                    }
                    const language = std.mem.trim(u8, part, " `\t");
                    block_start = line.start;
                    base.block_start = block_start;
                    fence_left_pad = rich.FENCE_PAD_X * layout.pixel_scale;
                    if (layout.pixel_scale > 0 and language.len > 0) {
                        var fscan = lines;
                        var code_lines: u32 = 0;
                        for (0..LINES_MAX) |_| {
                            const next = fscan.next() orelse break;
                            if (next.kind != .code) break;
                            code_lines += 1;
                        }
                        if (code_lines > 0) {
                            const zero_w = layout.measure.function(
                                layout.measure.renderer,
                                .mono,
                                "0",
                            ).width;
                            const sp_md = if (layout.gutter_space_md > 0)
                                layout.gutter_space_md
                            else
                                12 * layout.pixel_scale;
                            const gap_sm = if (layout.gutter_gap_sm > 0)
                                layout.gutter_gap_sm
                            else
                                6 * layout.pixel_scale;
                            const gw = kit.Markdown.code_gutter_width_from(
                                zero_w,
                                sp_md,
                                code_lines,
                            );
                            fence_left_pad = gw + gap_sm;
                        }
                    }
                    if (view.rich_enabled and block_index < rich_view.BLOCKS_PER_ROW_MAX) {
                        const word = std.mem.trim(u8, std.mem.trimStart(u8, part, " `"), " \t");
                        if (rich_block.info_of(word)) |info| {
                            if (lines.closed_fence(LINES_MAX)) |fence| {
                                const from = lines.position;
                                base.start = from;
                                base.len = fence.end - from;
                                base.rich = .{ .block = .{ .info = info, .index = block_index } };
                                block_index += 1;
                                const entry = &view.rows.items[row.index];
                                if (entry.rich_hash == null) {
                                    entry.rich_hash = std.hash.Wyhash.hash(0, row.body);
                                }
                                const parsed = view.rich_result(gpa, row, base);
                                if (parsed.* == .failed) {
                                    const failure = parsed.failed;
                                    diagnostic = .{
                                        .row = row.index,
                                        .kind = .rich_failure,
                                        .start = failure.line,
                                        .len = failure.column,
                                        .rich = .{ .failure = .{
                                            .info = failure.info,
                                            .reason = failure.reason,
                                        } },
                                    };
                                    base.start = line.start;
                                    base.rich = .none;
                                } else {
                                    base.kind = .rich_block;
                                    try view.cached.append(gpa, base);
                                    lines = fence.after;
                                    continue;
                                }
                            }
                        }
                    }
                    if (layout.pixel_scale > 0 and
                        std.ascii.eqlIgnoreCase(first_word(language), "mermaid"))
                    {
                        const fence_key: BlockKey = .{ .row = row.index, .start = block_start };
                        if (!(view.mermaid_source.get(fence_key) orelse false)) {
                            if (lines.closed_fence(LINES_MAX)) |fence| {
                                const from = lines.position;
                                base.kind = .mermaid_diagram;
                                base.start = from;
                                base.len = fence.end - from;
                                try view.cached.append(gpa, base);
                                lines = fence.after;
                                continue;
                            }
                        }
                    }
                    base.kind = .language;
                    base.fence_icon = fence_icon(language);
                    base.start += @intCast(language.ptr - part.ptr);
                    base.len = @intCast(language.len);
                    try view.cached.append(gpa, base);
                    continue;
                },
                .quote => runs: {
                    base.kind = .quote;
                    base.start += 2;
                    base.len -= 2;
                    content = part[2..];
                    width -= measure_width(layout.measure, "│ ");
                    break :runs inline_runs(layout, content, &runs_buffer);
                },
                .table_head, .table_body => {
                    if (line.kind == .table_head) {
                        base.kind = .table_head;
                        const cells = markdown.table_cells(part);
                        table_columns = cells.count;
                        block_start = line.start;
                        var grid: Grid = .{ .aligns = lines.table_aligns };
                        var widest: f32 = 0;
                        if (layout.pixel_scale > 0) {
                            grid.measure(&cells, layout, true);
                        } else {
                            widest = widest_cell(&cells, layout.measure);
                        }
                        var scan = lines;
                        for (0..LINES_MAX) |_| {
                            const next = scan.next() orelse break;
                            if (next.kind != .table_body) break;
                            const values = markdown.table_cells_for(scan.bytes(next), cells.count);
                            if (layout.pixel_scale > 0) {
                                grid.measure(&values, layout, false);
                            } else {
                                widest = @max(widest, widest_cell(&values, layout.measure));
                            }
                        }
                        if (layout.pixel_scale > 0) {
                            grid.fit(
                                cells.count,
                                width,
                                rich.TABLE_COL_MIN_CAP * layout.pixel_scale,
                            );
                            try view.put_grid(
                                gpa,
                                .{ .row = row.index, .start = block_start },
                                grid,
                            );
                        } else cell_width = @min(
                            widest + measure_width(layout.measure, "    "),
                            width / @as(f32, @floatFromInt(cells.count)),
                        );
                    } else base.kind = .table_body;
                    base.block_start = block_start;
                    base.cell_width = cell_width;
                    base.table_columns = table_columns;
                    const grid_key: BlockKey = .{ .row = row.index, .start = block_start };
                    if (layout.pixel_scale > 0) if (view.grids.getPtr(grid_key)) |grid| {
                        grid.last_use = view.next_cache_tick();
                        const head = line.kind == .table_head;
                        base.table_lines = try view.table_lines(gpa, layout, grid, part, head);
                    };
                    try view.cached.append(gpa, base);
                    continue;
                },
                .code => {
                    base.kind = .code;
                    base.block_start = block_start;
                    const fence_key: BlockKey = .{ .row = row.index, .start = block_start };
                    if (layout.pixel_scale > 0 and
                        view.fence_wraps(fence_key, layout.wrap_lines))
                    {
                        const code_runs = plain_runs(content, .mono, &runs_buffer);
                        const pad_r = rich.FENCE_PAD_X * layout.pixel_scale;
                        const inner = @max(1, width - fence_left_pad - pad_r);
                        try view.add_pieces(gpa, layout.measure, base, content, code_runs, inner);
                        continue;
                    }
                    base.piece_end = line.len;
                    try view.cached.append(gpa, base);
                    continue;
                },
                .rule => {
                    base.kind = .rule;
                    try view.cached.append(gpa, base);
                    continue;
                },
                .heading => runs: {
                    base.kind = .heading;
                    const heading = markdown.heading_of(part).?;
                    base.heading_level = heading.level;
                    content = heading.content;
                    const role = kit.Markdown.heading_role(heading.level);
                    break :runs inline_runs_role(layout, content, role, &runs_buffer);
                },
                .list => runs: {
                    base.kind = .list;
                    const item = markdown.list_item_of(part).?;
                    content = item.content;
                    var bullet_buffer: [16]u8 = undefined;
                    width -= measure_width(layout.measure, item.indent);
                    width -= if (layout.pixel_scale > 0)
                        rich.LIST_INDENT * layout.pixel_scale
                    else
                        measure_width(layout.measure, kit.Markdown.bullet_of(item, &bullet_buffer));
                    break :runs inline_runs(layout, content, &runs_buffer);
                },
                .text => runs: {
                    if (!user) break :runs inline_runs(layout, content, &runs_buffer);
                    width -= layout.user_mark;
                    if (layout.pixel_scale > 0) {
                        break :runs bubble_runs(layout, content, &chips, &image_runs);
                    }
                    break :runs plain_runs(content, .ui, &runs_buffer);
                },
            };
            try view.add_pieces(gpa, layout.measure, base, content, runs, width);
        }
        if (view.cached.items.len == before) {
            try view.cached.append(gpa, .{ .row = row.index, .kind = kind });
        }
        view.cached.items[before].first = true;
        // Each line of the error wraps: its later lines say what to do next. An empty line
        // between two parts does not show.
        var parts = std.mem.splitScalar(u8, row.extra, '\n');
        while (parts.next()) |part| {
            if (view.cached.items.len - before >= LINES_MAX) break;
            if (part.len == 0) continue;
            const base: Line = .{
                .row = row.index,
                .kind = .failure,
                .start = @intCast(part.ptr - row.extra.ptr),
                .len = @intCast(part.len),
            };
            const runs = plain_runs(part, .ui, &runs_buffer);
            try view.add_pieces(gpa, layout.measure, base, part, runs, layout.width);
        }
    }

    /// The lines of `content` wrapped at `width`: `base` with each piece.
    fn rich_result(
        view: *View,
        gpa: Allocator,
        row: RowView,
        line: Line,
    ) *const rich_block.Result {
        const block = line.rich.block;
        return view.rich_cache.get(gpa, .{
            .row = row.index,
            .text_hash = view.rows.items[row.index].rich_hash.?,
            .block = block.index,
        }, block.info, row.body[line.start..][0..line.len]);
    }

    /// The wrapped lines of a notice part's body: at most `NOTICE_BODY_LINES` while the part
    /// is closed, then a "Show more" / "Show less" line when the body has more.
    /// reference: src/gui/app_notices.odin:66-86
    fn add_notice_body(
        view: *View,
        gpa: Allocator,
        row: RowView,
        layout: Layout,
        head: Line,
        open: bool,
    ) Allocator.Error!void {
        var header_buf: [256]u8 = undefined;
        const part = row.body[head.start..][0..head.len];
        const body = timeline_layout.parse_automatic_notice(part, &.{}, &header_buf).body;
        if (body.len == 0) return;
        const text_x = notice_indent(layout.pixel_scale);
        const width = @max(layout.width - text_x, text_x);
        const first = view.cached.items.len;
        var lines = std.mem.splitScalar(u8, body, '\n');
        var at: u32 = 0;
        while (lines.next()) |text| {
            const start = at;
            at += @intCast(text.len + 1);
            var base = head;
            base.kind = .auto_notice_body;
            base.first = false;
            if (text.len == 0) {
                base.piece_start = start;
                base.piece_end = start;
                if (!try view.add(gpa, base)) return;
                continue;
            }
            const len: u32 = @intCast(text.len);
            const runs = [_]text_wrap.Run{.{ .start = start, .len = len, .role = .small }};
            view.pieces.clearRetainingCapacity();
            try text_wrap.wrap(gpa, layout.measure, body, &runs, width, &view.pieces);
            for (view.pieces.items, 0..) |piece, index| {
                base.piece_start = piece.start;
                base.piece_end = piece.end;
                base.continued = index > 0;
                if (!try view.add(gpa, base)) return;
            }
        }
        const count = view.cached.items.len - first;
        if (count <= NOTICE_BODY_LINES) return;
        if (!open) view.cached.shrinkRetainingCapacity(first + NOTICE_BODY_LINES);
        var more = head;
        more.kind = .auto_notice_more;
        more.first = false;
        _ = try view.add(gpa, more);
    }

    fn add_pieces(
        view: *View,
        gpa: Allocator,
        measure: MeasureText,
        base: Line,
        content: []const u8,
        runs: []const text_wrap.Run,
        width: f32,
    ) Allocator.Error!void {
        view.pieces.clearRetainingCapacity();
        try text_wrap.wrap(gpa, measure, content, runs, width, &view.pieces);
        try view.cached.ensureUnusedCapacity(gpa, view.pieces.items.len);
        for (view.pieces.items, 0..) |piece, index| {
            var line = base;
            line.piece_start = piece.start;
            line.piece_end = piece.end;
            line.continued = index > 0;
            view.cached.appendAssumeCapacity(line);
        }
    }

    /// The lines of the tallest cell of a table row at the column widths of `grid`.
    fn table_lines(
        view: *View,
        gpa: Allocator,
        layout: Layout,
        grid: *const Grid,
        part: []const u8,
        head: bool,
    ) Allocator.Error!u16 {
        const cells = markdown.table_cells_for(part, grid.columns);
        var tallest: usize = 1;
        for (cells.values[0..cells.count], 0..) |cell, column| {
            try view.wrap_cell(gpa, layout, grid, column, clip(cell), head);
            tallest = @max(tallest, view.pieces.items.len);
        }
        return @intCast(@min(tallest, TABLE_CELL_LINES_MAX));
    }

    /// The wrapped lines of a table cell's shown text at its column's width, in `pieces`.
    fn wrap_cell(
        view: *View,
        gpa: Allocator,
        layout: Layout,
        grid: *const Grid,
        column: usize,
        shown: []const u8,
        head: bool,
    ) Allocator.Error!void {
        var cell_layout = layout;
        // An inline chip wider than its column breaks as text.
        cell_layout.width = grid.inner(column, layout.pixel_scale);
        var buffer: [INLINE_SPANS_MAX]text_wrap.Run = undefined;
        const runs = cell_runs(cell_layout, shown, head, &buffer);
        view.pieces.clearRetainingCapacity();
        try text_wrap.wrap(gpa, layout.measure, shown, runs, cell_layout.width, &view.pieces);
    }

    /// The pieces of wrapped input line `content` at `width`. The text after the indent wraps
    /// at the width less the hang (`input_hang`): the first piece keeps the indent, each
    /// continuation piece draws at the hang, and no piece passes `width`.
    fn add_input_pieces(
        view: *View,
        gpa: Allocator,
        measure: MeasureText,
        base: Line,
        content: []const u8,
        width: f32,
    ) Allocator.Error!void {
        var runs_buffer: [INLINE_SPANS_MAX]text_wrap.Run = undefined;
        const cell_w = measure.function(measure.renderer, .mono, " ").width;
        const hang = input_hang(content, cell_w, width);
        if (hang == 0) {
            const runs = plain_runs(content, .mono, &runs_buffer);
            return view.add_pieces(gpa, measure, base, content, runs, width);
        }
        const lead: u32 = @intCast(input_indent(content));
        const tail = content[lead..];
        const runs = plain_runs(tail, .mono, &runs_buffer);
        view.pieces.clearRetainingCapacity();
        try text_wrap.wrap(gpa, measure, tail, runs, width - hang, &view.pieces);
        try view.cached.ensureUnusedCapacity(gpa, view.pieces.items.len);
        for (view.pieces.items, 0..) |piece, index| {
            var line = base;
            line.piece_start = if (index == 0) 0 else lead + piece.start;
            line.piece_end = lead + piece.end;
            line.continued = index > 0;
            view.cached.appendAssumeCapacity(line);
        }
    }

    /// The body's lines; false at `LINES_MAX`.
    fn add_lines(view: *View, gpa: Allocator, row: RowView, kind: LineKind, with_markdown: bool) Allocator.Error!bool {
        var lines: markdown.Lines = .init(row.body, with_markdown);
        while (lines.next()) |line| {
            const line_kind: LineKind = switch (line.kind) {
                .fence => continue,
                .code => .code,
                .rule => .rule,
                .heading => .heading,
                .list => .list,
                .text, .quote, .table_head, .table_body => kind,
            };
            if (!try view.add(gpa, .{ .row = row.index, .kind = line_kind, .start = line.start, .len = line.len })) return false;
        }
        return true;
    }

    /// The patch of a tool row under its line: all of it when `open`, else its first
    /// `PATCH_LINES_COLLAPSED` lines and a line with the count of the others.
    fn add_patch(
        view: *View,
        gpa: Allocator,
        row: RowView,
        open: bool,
        allow_bulk: bool,
    ) Allocator.Error!bool {
        if (row.patch.len == 0) return true;
        const file_count = patch_file_count(row.patch);
        const is_bulk = allow_bulk and file_count >= 2 and (open or file_count >= 3);
        if (is_bulk) {
            if (!try view.add(gpa, .{
                .row = row.index,
                .kind = .bulk_diff_bar,
                .start = 0,
                .len = file_count,
                .patch = true,
            })) return false;
        }
        var lines: markdown.Lines = .init(row.patch, false);
        var shown: u32 = 0;
        var hidden: u32 = 0;
        var shown_code: u32 = 0;
        var hidden_code: u32 = 0;
        var preview_code: u32 = 0;
        var file_idx: u32 = 0;
        var file_open: bool = true;
        while (lines.next()) |line| {
            var patch_line: Line = .{
                .row = row.index,
                .kind = patch_line_kind(lines.bytes(line)),
                .start = line.start,
                .len = line.len,
                .patch = true,
            };
            const is_code = switch (patch_line.kind) {
                .diff_add, .diff_remove, .diff_context => true,
                else => false,
            };
            if (patch_line.kind == .patch_path) {
                // The path without its mark.
                patch_line.start += 1;
                patch_line.len -= 1;
                if (is_bulk) {
                    const file_key: BlockKey = .{ .row = row.index, .start = patch_line.start };
                    file_open = view.bulk_diff_open.get(file_key) orelse (file_idx == 0);
                    patch_line.block_start = file_idx;
                    patch_line.display = true;
                    patch_line.first = file_open;
                    file_idx += 1;
                    if (!try view.add(gpa, patch_line)) return false;
                    continue;
                }
            } else if (is_bulk and !file_open) {
                continue;
            }
            if (!open and shown >= PATCH_LINES_COLLAPSED) {
                hidden += 1;
                if (is_code) hidden_code += 1;
                continue;
            }
            if (!try view.add(gpa, patch_line)) return false;
            if (is_code) {
                shown_code += 1;
                if (shown < PATCH_LINES_COLLAPSED) preview_code += 1;
            }
            shown += 1;
        }
        const total_code = shown_code + hidden_code;
        if (hidden > 0) {
            return view.add(gpa, .{
                .row = row.index,
                .kind = .more,
                .start = shown,
                .len = hidden,
                .piece_start = shown_code,
                .piece_end = total_code,
                .block_start = preview_code,
                .patch = allow_bulk,
            });
        }
        if (allow_bulk and view.diff_full.isSet(row.index) and
            !view.open.isSet(row.index) and shown > PATCH_LINES_COLLAPSED)
        {
            return view.add(gpa, .{
                .row = row.index,
                .kind = .more,
                .start = shown,
                .len = 0,
                .piece_start = shown_code,
                .piece_end = total_code,
                .block_start = preview_code,
                .patch = true,
            });
        }
        return true;
    }

    /// The block of a tool row under its line: all of it when `open`, else its first
    /// `BLOCK_LINES_COLLAPSED` lines and a line with the count of the others. `covered`: the
    /// parent row shows the patch, so the row shows no diff.
    fn add_block(
        view: *View,
        gpa: Allocator,
        row: RowView,
        open: bool,
        covered: bool,
    ) Allocator.Error!bool {
        const kind = block_kind_of(row);
        if (covered and kind == .diff) return true;
        // A script shows as the open row's input (`add_input`).
        if (kind != .diff) return true;
        var lines: markdown.Lines = .init(block_of(row), false);
        var shown: u32 = 0;
        var hidden: u32 = 0;
        while (lines.next()) |line| {
            if (!open and shown >= BLOCK_LINES_COLLAPSED) {
                hidden += 1;
                continue;
            }
            const bytes = lines.bytes(line);
            const block_line: Line = .{
                .row = row.index,
                .kind = diff_line_kind(bytes, row.kind == .file_change),
                .start = line.start,
                .len = line.len,
            };
            if (!try view.add(gpa, block_line)) return false;
            shown += 1;
        }
        if (hidden == 0) return true;
        return view.add(gpa, .{ .row = row.index, .kind = .more, .len = hidden });
    }

    /// The input of an open tool row as a fence: its language line, then its lines, wrapped
    /// to the fence's inner width unless the fence's Wrap is off.
    fn add_input(view: *View, gpa: Allocator, row: RowView, layout: Layout) Allocator.Error!bool {
        assert(!is_script(row));
        const input = input_of(row);
        if (input.len == 0) return true;
        const header: Line = .{
            .row = row.index,
            .kind = .language,
            .input = true,
            .fence_icon = fence_icon(input_language(row)),
        };
        if (!try view.add(gpa, header)) return false;
        const fence: BlockKey = .{ .row = row.index, .start = 0 };
        return view.add_input_lines(gpa, row, layout, input, .{
            .display = false,
            .wraps = view.fence_wraps(fence, true),
            .first = 0,
            .count = std.math.maxInt(u32),
        });
    }

    const InputLines = struct {
        /// The text is the script's layout, not its source.
        display: bool,
        wraps: bool,
        /// The first line and the count of lines that show.
        first: u32,
        count: u32,
    };

    /// The code lines of `text`, the input of open tool `row`, or its layout. A line wraps unless
    /// Wrap is off: an edit's text must not hide past the card's edge.
    fn add_input_lines(
        view: *View,
        gpa: Allocator,
        row: RowView,
        layout: Layout,
        text: []const u8,
        shown: InputLines,
    ) Allocator.Error!bool {
        const wrapped = layout.pixel_scale > 0 and shown.wraps;
        const inner = layout.width - 2 * rich.FENCE_PAD_X * layout.pixel_scale;
        var lines: markdown.Lines = .init(text, false);
        var number: u32 = 0;
        while (lines.next()) |line| : (number += 1) {
            if (number < shown.first) continue;
            if (number - shown.first == shown.count) break;
            if (view.cached.items.len - view.row_start >= LINES_MAX) return false;
            const content = lines.bytes(line);
            var base: Line = .{
                .row = row.index,
                .kind = .code,
                .input = true,
                .display = shown.display,
                .start = line.start,
                .len = line.len,
            };
            if (wrapped) {
                try view.add_input_pieces(gpa, layout.measure, base, content, inner);
                continue;
            }
            base.piece_end = line.len;
            if (!try view.add(gpa, base)) return false;
        }
        return true;
    }

    /// The statement that failed, under the reason of a closed script.
    fn add_script_preview(view: *View, gpa: Allocator, row: RowView) Allocator.Error!bool {
        assert(is_script(row));
        if (script_card.error_line_of(row) == 0 or input_of(row).len == 0) return true;
        const shown = try view.lua_shown_of(gpa, row);
        const display = shown.script.has_layout(is_live(row));
        const failed = shown.failed.get(if (display) .formatted else .executed) orelse return true;
        const text = if (display) shown.script.text else input_of(row);
        var lines: markdown.Lines = .init(text, false);
        var count: u32 = 0;
        while (lines.next()) |line| {
            if (!failed.has_line(line.start, line.start + line.len)) continue;
            if (count == script_card.PREVIEW_LINES_MAX) {
                view.cached.items[view.cached.items.len - 1].more = true;
                break;
            }
            count += 1;
            if (!try view.add(gpa, .{
                .row = row.index,
                .kind = .script_code,
                .input = true,
                .display = display,
                .start = line.start,
                .len = line.len,
            })) return false;
        }
        return true;
    }

    /// Script `row` as the view draws it, made once for each source and its colors.
    fn lua_shown_of(view: *View, gpa: Allocator, row: RowView) Allocator.Error!*const LuaShown {
        assert(is_script(row));
        const source = input_of(row);
        const error_line = script_card.error_line_of(row);
        const source_key = lua_format.Script.key_of(source, row.block_code);
        if (view.lua_displays.getPtr(row.index)) |old| {
            if (old.script.key == source_key and old.error_line == error_line) {
                old.last_use = view.next_cache_tick();
                return old;
            }
            old.deinit(gpa);
            _ = view.lua_displays.remove(row.index);
        }
        if (view.lua_displays.count() >= LUA_DISPLAYS_MAX) view.evict_oldest_lua_displays(gpa);
        var script: lua_format.Script = try .init(gpa, source, row.block_code);
        errdefer script.deinit(gpa);
        try view.lua_displays.put(gpa, row.index, .{
            .script = script,
            .error_line = error_line,
            .failed = .init(.{
                .formatted = script.statement_at(source, error_line, .formatted),
                .executed = script.statement_at(source, error_line, .executed),
            }),
            .last_use = view.next_cache_tick(),
        });
        return view.lua_displays.getPtr(row.index).?;
    }

    fn clear_lua_displays(view: *View, gpa: Allocator) void {
        var it = view.lua_displays.valueIterator();
        while (it.next()) |shown| shown.deinit(gpa);
        view.lua_displays.clearRetainingCapacity();
    }

    /// Evicts the older half of `lua_displays` by `last_use`, keeping recently viewed and
    /// on-screen entries intact instead of wiping the entire cache.
    fn evict_oldest_lua_displays(view: *View, gpa: Allocator) void {
        const total = view.lua_displays.count();
        if (total == 0) return;
        const target = @max(1, total / 2);
        var ages: [LUA_DISPLAYS_MAX]u64 = undefined;
        var evictable: usize = 0;
        var it = view.lua_displays.valueIterator();
        while (it.next()) |shown| {
            if (shown.last_use < view.frame_cache_mark and evictable < ages.len) {
                ages[evictable] = shown.last_use;
                evictable += 1;
            }
        }
        const protect_frame = evictable > 0;
        if (!protect_frame) {
            it = view.lua_displays.valueIterator();
            while (it.next()) |shown| {
                if (evictable < ages.len) {
                    ages[evictable] = shown.last_use;
                    evictable += 1;
                }
            }
        }
        if (evictable == 0) return;
        std.mem.sort(u64, ages[0..evictable], {}, std.sort.asc(u64));
        const remove_goal = @min(target, evictable);
        const cutoff = ages[remove_goal - 1];
        var keys: [LUA_DISPLAYS_MAX]u32 = undefined;
        var remove_count: usize = 0;
        var iter = view.lua_displays.iterator();
        while (iter.next()) |entry| {
            if (protect_frame and entry.value_ptr.last_use >= view.frame_cache_mark) continue;
            if (entry.value_ptr.last_use <= cutoff and remove_count < remove_goal) {
                keys[remove_count] = entry.key_ptr.*;
                remove_count += 1;
            }
        }
        for (keys[0..remove_count]) |k| {
            if (view.lua_displays.fetchRemove(k)) |removed| {
                var shown = removed.value;
                shown.deinit(gpa);
            }
        }
    }

    fn put_grid(
        view: *View,
        gpa: Allocator,
        block_key: BlockKey,
        grid: Grid,
    ) Allocator.Error!void {
        if (!view.grids.contains(block_key) and view.grids.count() >= GRIDS_CACHE_MAX) {
            view.evict_oldest_grids();
        }
        var stamped = grid;
        stamped.last_use = view.next_cache_tick();
        try view.grids.put(gpa, block_key, stamped);
    }

    /// The sideways scroll of block `block`, at its start when the view keeps none. The pointer
    /// is valid until the next call: a new block can move or evict the others.
    fn code_scroll(
        view: *View,
        gpa: Allocator,
        block: BlockKey,
    ) Allocator.Error!*markdown.CodeScroll {
        if (!view.code_scrolls.contains(block) and view.code_scrolls.count() >= CODE_SCROLLS_MAX) {
            view.evict_oldest_code_scrolls();
        }
        const entry = try view.code_scrolls.getOrPutValue(gpa, block, .{});
        entry.value_ptr.last_use = view.next_cache_tick();
        return &entry.value_ptr.scroll;
    }

    /// Evicts the older half of `code_scrolls` by `code_scroll_rank`. The blocks drawn in this
    /// frame stay: a frame that draws more blocks than the limit keeps them for that frame.
    fn evict_oldest_code_scrolls(view: *View) void {
        var ranks: [CODE_SCROLLS_MAX]u64 = undefined;
        var evictable: u32 = 0;
        var values = view.code_scrolls.valueIterator();
        while (values.next()) |entry| {
            if (evictable == ranks.len) break;
            if (entry.last_use >= view.frame_cache_mark) continue;
            ranks[evictable] = code_scroll_rank(entry.*);
            evictable += 1;
        }
        if (evictable == 0) return;
        std.mem.sort(u64, ranks[0..evictable], {}, std.sort.asc(u64));
        const remove_goal = @max(1, @min(view.code_scrolls.count() / 2, evictable));
        const cutoff = ranks[remove_goal - 1];
        var blocks: [CODE_SCROLLS_MAX]BlockKey = undefined;
        var remove_count: u32 = 0;
        var entries = view.code_scrolls.iterator();
        while (entries.next()) |entry| {
            if (remove_count == remove_goal) break;
            if (entry.value_ptr.last_use >= view.frame_cache_mark) continue;
            if (code_scroll_rank(entry.value_ptr.*) > cutoff) continue;
            blocks[remove_count] = entry.key_ptr.*;
            remove_count += 1;
        }
        for (blocks[0..remove_count]) |block| assert(view.code_scrolls.remove(block));
    }

    /// Evicts the older half of cached markdown table grids by `last_use`, preserving recently
    /// viewed and on-screen tables.
    fn evict_oldest_grids(view: *View) void {
        const total = view.grids.count();
        if (total == 0) return;
        const target = @max(1, total / 2);
        var ages: [GRIDS_CACHE_MAX]u64 = undefined;
        var evictable: usize = 0;
        var it = view.grids.valueIterator();
        while (it.next()) |grid| {
            if (grid.last_use < view.frame_cache_mark and evictable < ages.len) {
                ages[evictable] = grid.last_use;
                evictable += 1;
            }
        }
        const protect_frame = evictable > 0;
        if (!protect_frame) {
            it = view.grids.valueIterator();
            while (it.next()) |grid| {
                if (evictable < ages.len) {
                    ages[evictable] = grid.last_use;
                    evictable += 1;
                }
            }
        }
        if (evictable == 0) return;
        std.mem.sort(u64, ages[0..evictable], {}, std.sort.asc(u64));
        const remove_goal = @min(target, evictable);
        const cutoff = ages[remove_goal - 1];
        var keys: [GRIDS_CACHE_MAX]BlockKey = undefined;
        var remove_count: usize = 0;
        var iter = view.grids.iterator();
        while (iter.next()) |entry| {
            if (protect_frame and entry.value_ptr.last_use >= view.frame_cache_mark) continue;
            if (entry.value_ptr.last_use <= cutoff and remove_count < remove_goal) {
                keys[remove_count] = entry.key_ptr.*;
                remove_count += 1;
            }
        }
        for (keys[0..remove_count]) |k| {
            _ = view.grids.remove(k);
        }
    }

    /// Appends a line of the row from `row_start`; false at `LINES_MAX` lines of the row.
    fn add(view: *View, gpa: Allocator, line: Line) Allocator.Error!bool {
        if (view.cached.items.len - view.row_start >= LINES_MAX) return false;
        try view.cached.append(gpa, line);
        return true;
    }

    /// The first line of the cursor's row, or the last line when the view follows the end.
    fn reveal(view: *const View, total: u32) ?u32 {
        if (total == 0) return null;
        const row = view.cursor orelse return total - 1;
        if (row >= view.rows.items.len) return null;
        var line = view.line_starts.items[row];
        if (view.row_lines(row)[0].kind == .blank) line += 1;
        if (line >= total) return null;
        return line;
    }
};

const CiteSource = struct {
    hash: u64 = 0,
    row: u32 = 0,
    valid: bool = false,
};

fn cite_body_hash(body: []const u8) u64 {
    return std.hash.Wyhash.hash(0, std.mem.trimEnd(u8, body, "\n"));
}

/// First Markdown blockquote (`>` lines + trailing blank line) in `text`, or null.
/// reference: src/gui/app_select.odin:524-540 (quote_find)
fn quote_find(text: []const u8) ?struct { lo: usize, hi: usize } {
    var lo: ?usize = null;
    var hi: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        const nl = std.mem.findScalarPos(u8, text, at, '\n');
        const end = nl orelse text.len;
        if (std.mem.startsWith(u8, text[at..end], ">")) {
            if (lo == null) lo = at;
            hi = @min(end + 1, text.len);
        } else if (lo != null) {
            if (at == end) hi = @min(end + 1, text.len);
            return .{ .lo = lo.?, .hi = hi };
        }
        if (nl == null) break;
        at = end + 1;
    }
    if (lo) |start| return .{ .lo = start, .hi = hi };
    return null;
}

fn openable(kind: wire.ItemKind) bool {
    return switch (kind) {
        .tool_call, .command, .file_change, .compaction, .@"x-ymir/custom", .reasoning => true,
        else => false,
    };
}

fn openable_row(row: RowView) bool {
    if (row.kind == .tool_call and plan_view.is_plan_tool(row.title)) return false;
    return openable(row.kind);
}

fn record_cite_source(view: *View, body: []const u8, row: u32) void {
    const slot = &view.cite_sources[view.cite_source_next % view.cite_sources.len];
    slot.* = .{ .hash = cite_body_hash(body), .row = row, .valid = true };
    view.cite_source_next +%= 1;
}

fn find_cite_source(view: *const View, quote: []const u8) ?u32 {
    const want = cite_body_hash(quote);
    var i: usize = view.cite_sources.len;
    while (i > 0) {
        i -= 1;
        const src = view.cite_sources[i];
        if (src.valid and src.hash == want) return src.row;
    }
    return null;
}

/// The block a row shows under its line. A failed edit wrote nothing, so it shows none.
fn block_kind_of(row: RowView) timeline_file.BlockKind {
    return switch (row.detail) {
        .tool => |tool| if (tool.block_kind == .diff and row.state == .failed)
            .none
        else
            tool.block_kind,
        .file_change => .diff,
        else => .none,
    };
}

fn block_of(row: RowView) []const u8 {
    return switch (row.detail) {
        .tool => row.block,
        .file_change => row.body,
        else => "",
    };
}

/// The input an open tool row shows as a code block: a codemode call's script or a bash
/// call's command; empty for other rows.
fn input_of(row: RowView) []const u8 {
    return switch (row.detail) {
        .tool => |tool| switch (tool.verb) {
            // The whole source: a script's block can end before it.
            .codemode => script_card.source_of(row),
            .bash, .shell_list => row.subject,
            .read, .edit, .write, .ls, .ask_user, .other => "",
        },
        else => "",
    };
}

/// The fence language of a tool row's input: Lua for a script, sh for a command.
fn input_language(row: RowView) []const u8 {
    return switch (row.detail) {
        .tool => |tool| switch (tool.verb) {
            .codemode => "lua",
            .bash, .shell_list => "sh",
            .read, .edit, .write, .ls, .ask_user, .other => "",
        },
        else => "",
    };
}

/// The kind of a diff line by its first byte. In a unified diff (`headers`) the `---` and
/// `+++` lines name the files: they are not changes.
fn diff_line_kind(bytes: []const u8, headers: bool) LineKind {
    if (bytes.len == 0) return .diff_context;
    if (headers) {
        const header = std.mem.startsWith(u8, bytes, "---") or std.mem.startsWith(u8, bytes, "+++");
        if (header) return .diff_context;
    }
    return switch (bytes[0]) {
        '+' => .diff_add,
        '-' => .diff_remove,
        else => .diff_context,
    };
}

/// The kind of a patch line by its first byte (`Tool.patch`).
fn patch_line_kind(bytes: []const u8) LineKind {
    if (bytes.len == 0) return .diff_context;
    return switch (bytes[0]) {
        timeline_file.PATCH_PATH_MARK => .patch_path,
        '@', '\\' => .diff_meta,
        '+' => .diff_add,
        '-' => .diff_remove,
        else => .diff_context,
    };
}

/// Whether the call of `row` can still change.
fn is_live(row: RowView) bool {
    return row.state == .pending or row.state == .running;
}

/// Whether `row` failed: a script that the user or a message stopped did not.
fn is_failed(row: RowView) bool {
    return row.state == .failed and !(is_script(row) and row.detail.tool.is_quiet_stop());
}

fn is_script(row: RowView) bool {
    return switch (row.detail) {
        .tool => |tool| tool.verb == .codemode,
        else => false,
    };
}

/// Whether a call of row `index` failed: the row then stays out of a group, with its calls.
/// reference: src/gui/app_compact_live.odin:47-49 (a failed nested call keeps its tool in view)
fn calls_failed(timeline: *const Timeline, index: u32) bool {
    for (index + 1..calls_end(timeline, index)) |call| {
        if (timeline.row(@intCast(call)).state == .failed) return true;
    }
    return false;
}

/// The row that runs `row` as one of its calls, when the timeline has it.
fn parent_row(row: RowView) ?u32 {
    return switch (row.detail) {
        .tool => |tool| tool.parent.get(),
        else => null,
    };
}

/// The script row that runs `row` as one of its calls: its parent, when that is a codemode call.
fn script_of(timeline: *const Timeline, row: RowView) ?u32 {
    const tool = switch (row.detail) {
        .tool => |tool| tool,
        else => return null,
    };
    const parent = tool.parent.get() orelse return null;
    if (parent >= row.index) return null;
    if (!is_script(timeline.row(parent))) return null;
    return parent;
}

/// The row after the calls of script `index` and their own calls: they follow it deeper.
fn calls_end(timeline: *const Timeline, index: u32) u32 {
    const depth = depth_of(timeline.row(index));
    var end = index + 1;
    while (end < timeline.row_count()) : (end += 1) {
        if (depth_of(timeline.row(end)) <= depth) break;
    }
    return end;
}

/// The calls of script `index`.
fn calls_of(timeline: *const Timeline, index: u32) u32 {
    var calls: u32 = 0;
    for (index + 1..calls_end(timeline, index)) |call| {
        if (script_of(timeline, timeline.row(@intCast(call))) == index) calls += 1;
    }
    return calls;
}

/// A nested call whose parent row shows a patch: the parent's patch has the call's change.
fn parent_shows_patch(timeline: *const Timeline, row: RowView) bool {
    const tool = switch (row.detail) {
        .tool => |tool| tool,
        else => return false,
    };
    const parent = tool.parent.get() orelse return false;
    if (parent >= timeline.row_count()) return false;
    return timeline.row(parent).patch.len > 0;
}

fn widest_cell(cells: *const markdown.TableCells, measure: MeasureText) f32 {
    var width: f32 = 0;
    for (cells.values[0..cells.count]) |value| {
        width = @max(width, measure_width(measure, clip(value)));
    }
    return width;
}

fn measure_width(measure: MeasureText, bytes: []const u8) f32 {
    if (bytes.len == 0) return 0;
    return measure.function(measure.renderer, .ui, bytes).width;
}

/// The runs of a bubble line: its text, and its image and context markers as chips.
const BUBBLE_RUNS_MAX = 2 * (Images.COUNT_MAX + context_block.MARKERS_MAX) + 1;

/// The context chips and validated mention records of a sent user message.
const ContextChips = struct {
    body: []const u8 = "",
    block: ?context_block.Block = null,
    records: []const mention_chips.MentionRecord = &.{},

    fn of(
        arena: Allocator,
        body: []const u8,
        mention_original_bytes: ?u64,
    ) Allocator.Error!ContextChips {
        const orig_bytes: usize = if (mention_original_bytes) |n|
            @intCast(@min(n, body.len))
        else
            0;
        const env = try mention_chips.parse_envelope(arena, body, orig_bytes);
        const original = if (env.ok) env.original else body;
        return .{
            .body = original,
            .block = try context_block.parse(arena, original),
            .records = if (env.ok) env.records else &.{},
        };
    }

    /// The text that shows: the prose before the block.
    fn prose(chips: *const ContextChips) []const u8 {
        const block = chips.block orelse return chips.body;
        return chips.body[0..block.start];
    }

    /// The first marker of `text` (a slice of the body) at or after `from`.
    fn next(chips: *const ContextChips, text: []const u8, from: u32) ?BubbleChip {
        const block = chips.block orelse return null;
        const lo = @intFromPtr(chips.body.ptr);
        const at = @intFromPtr(text.ptr);
        if (at < lo or at + text.len > lo + chips.body.len) return null;
        const base: u32 = @intCast(at - lo);
        for (block.markers) |marker| {
            if (marker.start < base + from) continue;
            if (marker.end > base + text.len) return null;
            return .{
                .start = marker.start - base,
                .end = marker.end - base,
                .kind = .{ .context = block.records[marker.record] },
            };
        }
        return null;
    }
};

const BubbleChip = struct {
    start: u32,
    end: u32,
    kind: union(enum) {
        image: Images.SentMarker,
        context: context_block.Record,
        file: []const u8,
    },
};

/// The first image, context, or plain `@path` file chip of `text` at or after `from`.
fn next_bubble_chip(text: []const u8, from: u32, chips: *const ContextChips) ?BubbleChip {
    const context = chips.next(text, from);
    const image: ?BubbleChip = if (Images.sent_marker(text, from)) |marker|
        .{ .start = marker.start, .end = marker.end, .kind = .{ .image = marker } }
    else
        null;
    const file: ?BubbleChip = if (mention_file.next_file_chip(
        text,
        from,
        &@import("../../../state/state.zig").TRIGGERS_DEFAULT,
        null,
        null,
    )) |range| blk: {
        const path = mention_file.file_chip_path(
            text[range.start..range.end],
            &@import("../../../state/state.zig").TRIGGERS_DEFAULT,
        ) orelse break :blk null;
        break :blk .{ .start = range.start, .end = range.end, .kind = .{ .file = path } };
    } else null;
    var best: ?BubbleChip = context;
    if (image) |cand| if (best == null or cand.start < best.?.start) {
        best = cand;
    };
    if (file) |cand| if (best == null or cand.start < best.?.start) {
        best = cand;
    };
    return best;
}

/// The advance of a context chip: the composer's token measure of its label.
fn context_advance(measure: MeasureText, density: f32, label: []const u8) f32 {
    var buffer: [mention_file.CHIP_BYTES_MAX]u8 = undefined;
    const name = label[0..@min(label.len, mention_file.LABEL_BYTES_MAX)];
    const bytes = std.mem.print(&buffer, "{s}{s}{s}", .{
        mention_file.TOK_PAD, name, mention_file.TOK_END,
    }) catch unreachable;
    const width = measure.function(measure.renderer, .ui, bytes).width;
    return if (density > 0) @ceil(width * density - 0.01) / density else width;
}

fn bubble_runs(
    layout: Layout,
    text: []const u8,
    chips: *const ContextChips,
    runs: *[BUBBLE_RUNS_MAX]text_wrap.Run,
) []const text_wrap.Run {
    var count: u32 = 0;
    var start: u32 = 0;
    for (0..Images.COUNT_MAX + context_block.MARKERS_MAX) |_| {
        const chip = next_bubble_chip(text, start, chips) orelse break;
        if (chip.start > start) {
            runs[count] = .{ .start = start, .len = chip.start - start };
            count += 1;
        }
        var buffer: [9]u8 = undefined;
        runs[count] = .{
            .start = chip.start,
            .len = chip.end - chip.start,
            .box_width = switch (chip.kind) {
                .image => |marker| Images.sent_advance(
                    layout.measure,
                    layout.density,
                    marker.label(&buffer),
                ),
                .context => |record| context_advance(layout.measure, layout.density, record.label),
                .file => |path| context_advance(layout.measure, layout.density, path),
            },
        };
        count += 1;
        start = chip.end;
    }
    if (start < text.len) {
        runs[count] = .{ .start = start, .len = @as(u32, @intCast(text.len)) - start };
        count += 1;
    }
    return runs[0..count];
}

/// True when `bubble_text` draws a chip in this line of a sent message.
fn shows_chip(
    arena: Allocator,
    text: []const u8,
    chips: *const ContextChips,
) Allocator.Error!bool {
    if (next_bubble_chip(text, 0, chips) != null) return true;
    const tokens = try mention_chips.bubble_mention_tokens(arena, text, &.{}, chips.records);
    return tokens.spans.len > 0;
}

/// The height of a sent line with a chip: the chip and a gap, so that the chips of two
/// consecutive lines do not touch.
fn chip_line(ctx: *const Context) f32 {
    const height = ctx.metrics.inline_chip_height() + ctx.metrics.gap(.xs);
    return @max(ctx.metrics.chat.body_line, height);
}

fn bubble_width(layout: Layout, text: []const u8, chips: *const ContextChips) f32 {
    var runs: [BUBBLE_RUNS_MAX]text_wrap.Run = undefined;
    var width: f32 = 0;
    for (bubble_runs(layout, text, chips, &runs)) |run| {
        width += run.box_width orelse measure_width(layout.measure, text[run.start..][0..run.len]);
    }
    return width;
}

/// The whole text as one run in `role`; an empty text has none.
fn plain_runs(
    bytes: []const u8,
    role: titan.metrics.TextRole,
    buffer: *[INLINE_SPANS_MAX]text_wrap.Run,
) []const text_wrap.Run {
    buffer[0] = .{ .start = 0, .len = @intCast(bytes.len), .role = role };
    return buffer[0..@intFromBool(bytes.len > 0)];
}

/// The parts of a markdown line that show, in the roles `draw_inline` gives them.
/// In pixels an inline code or path span is a chip: its padding and a path's icon slot are a
/// part of its width, so the wrap leaves room for them.
fn inline_runs(
    layout: Layout,
    bytes: []const u8,
    buffer: *[INLINE_SPANS_MAX]text_wrap.Run,
) []const text_wrap.Run {
    return inline_runs_role(layout, bytes, .ui, buffer);
}

fn inline_runs_role(
    layout: Layout,
    bytes: []const u8,
    base_role: titan.metrics.TextRole,
    buffer: *[INLINE_SPANS_MAX]text_wrap.Run,
) []const text_wrap.Run {
    var parts: markdown.Inline = .init(bytes);
    var count: u32 = 0;
    var start: u32 = 0;
    while (parts.next()) |span| : (start = parts.position) {
        if (count + 1 == INLINE_SPANS_MAX) {
            // The rest of the line is one plain part.
            buffer[count] = .{
                .start = start,
                .len = @as(u32, @intCast(bytes.len)) - start,
                .role = base_role,
            };
            return buffer[0 .. count + 1];
        }
        const text = bytes[span.start..][0..span.len];
        // A path span whose file is not known to exist is inline code.
        const kind: markdown.SpanKind = if (span.kind == .path and !file_known(layout.paths, text))
            .code
        else
            span.kind;
        const file_link = layout.pixel_scale > 0 and parts.file_link(span) != null;
        const role: titan.metrics.TextRole = switch (kind) {
            .code => .mono,
            .bold => if (base_role == .ui) .bold else base_role,
            .link => if (file_link)
                .ui
            else if (base_role == .ui and span.bold) .bold else base_role,
            .path => .ui,
            .text, .italic, .strike => base_role,
        };
        buffer[count] = .{ .start = span.start, .len = span.len, .role = role };
        const scale = layout.pixel_scale;
        if (scale > 0) {
            defer if (buffer[count].box_width) |chip| {
                // A chip wider than the line breaks as text, one chip with its padding on
                // each line (src/ui/rich.odin:66-83); a cut path draws as code.
                if (chip > layout.width) {
                    buffer[count].box_width = null;
                    if (kind != .link) {
                        buffer[count].role = .mono;
                        buffer[count].pad = 2 * rich.CODE_PAD * scale;
                    }
                }
            };
            const measure = layout.measure;
            buffer[count].box_width = switch (kind) {
                .code => measure.function(measure.renderer, .mono, text).width +
                    2 * rich.CODE_PAD * scale,
                .path => measure_width(measure, std.fs.path.basenamePosix(text)) +
                    (rich.FILE_ICON_SLOT + 2 * rich.FILE_PAD) * scale,
                .link => if (file_link) measure_width(measure, text) +
                    (rich.FILE_ICON_SLOT + 2 * rich.FILE_PAD) * scale else null,
                .text, .italic, .strike, .bold => null,
            };
        }
        count += 1;
    }
    return buffer[0..count];
}

/// True when `text`, a path span, names a file that `paths` knows to exist; with no cache,
/// always. reference: src/gui/app_markdown.odin:809 (md_exists of the path before its line)
pub fn file_known(paths: ?*const PathCache, text: []const u8) bool {
    const cache = paths orelse return true;
    return cache.abs(markdown.split_line(text).path) != null;
}

fn to_text_marks(
    marks: Marks,
    buf: *[kit.Markdown.MARKS_MAX]kit.Markdown.MarkSpan,
) kit.Markdown.TextMarks {
    var count: usize = 0;
    for (marks.hits) |hit| {
        if (count >= buf.len) break;
        buf[count] = .{ .start = hit.start, .end = hit.end };
        count += 1;
    }
    return .{
        .hits = buf[0..count],
        .current = if (marks.current) |c| (if (c < count) c else null) else null,
        .body = marks.body,
        .pulse = if (marks.pulse) |hit| .{ .start = hit.start, .end = hit.end } else null,
        .selected = if (marks.selected) |s| .{ .start = s.start, .end = s.end } else null,
    };
}

/// How many lines of a text `lines` show: a wrapped line has one line for each of its pieces.
fn source_lines(lines: []const Line) u32 {
    var count: u32 = 0;
    for (lines, 0..) |line, index| {
        if (index == 0 or lines[index - 1].start != line.start) count += 1;
    }
    return count;
}

/// The text `c` copies of a row: its text as the model has it, with no breaks of the wrap.
pub fn copy_text(row: RowView) []const u8 {
    const text = if (row.body.len > 0) row.body else row.title;
    return markdown.clip_utf8(text, COPY_BYTES_MAX);
}

/// The columns a continuation piece of a wrapped input line starts right of the line's indent:
/// the hanging indent that marks it as a continuation.
const INPUT_HANG_COLUMNS: u32 = 2;

/// The x from the text's left edge where the continuation pieces of wrapped input line
/// `content` start: its indent and INPUT_HANG_COLUMNS. Zero, no hang: the line has only its
/// indent, or the hang leaves less than half of `width` to the text.
fn input_hang(content: []const u8, cell_w: f32, width: f32) f32 {
    const lead = input_indent(content);
    if (lead == content.len) return 0;
    const columns = markdown.tab_fwd(content, lead) + INPUT_HANG_COLUMNS;
    const hang = @as(f32, @floatFromInt(columns)) * cell_w;
    return if (hang * 2 > width) 0 else hang;
}

/// The bytes of the indent of `content`: its leading spaces and tabs.
fn input_indent(content: []const u8) usize {
    return std.mem.findNone(u8, content, " \t") orelse content.len;
}

/// The piece of `content` that a wrapped line shows.
fn piece_of(content: []const u8, line: Line) []const u8 {
    return content[line.piece_start..line.piece_end];
}

fn first_line_len(text: []const u8) u32 {
    return @intCast(std.mem.findScalar(u8, text, '\n') orelse text.len);
}

pub const SubagentRef = struct {
    index: u32,
    run_id: []const u8,
    agent: []const u8 = "",
    task: []const u8 = "",
};

fn find_subagent(subagents: []const SubagentRef, run_id: []const u8) ?SubagentRef {
    if (run_id.len == 0) return null;
    for (subagents) |w| {
        if (std.mem.eql(u8, w.run_id, run_id)) return w;
    }
    return null;
}

pub const DrawOptions = struct {
    /// The text lines in view.
    lines: u16,
    /// Pixel clips meet the status row; rounding the viewport to lines leaves an extra gap.
    height: ?f32 = null,
    diff: ?*DiffView = null,
    spacing: Spacing = .{},
    /// The timeline takes the keys: the cursor's row shows.
    focused: bool,
    /// A session is open.
    open: bool,
    /// The width of the timeline in the frame's unit: the messages wrap to it.
    width: f32,
    /// Settings > Chat width: the widest column, logical pixels (src/gui/app_state.odin:326).
    column_width: f32 = 736,
    /// Optional Workbench v2 responsive reading column mode (Comfortable/Wide/Full).
    chat_width_mode: ?timeline_layout.ChatWidthMode = null,
    /// The prompts that wait to be sent: the Scroll to end pill counts them.
    queued: u32 = 0,
    /// Stop sent the abort and the run has not ended: the working line says so.
    stopping: bool = false,
    /// The project folder: the turn cards show paths relative to it.
    root: []const u8 = "",
    /// The text of a timeline with no rows; null: the prompt hint; "": none.
    empty: ?[]const u8 = null,
    /// Optional path existence cache for output Cmd+click links (`out_link`) and the file
    /// chips of markdown path spans.
    paths: ?*PathCache = null,
    /// Current session id for `paths` lookup.
    session: ?[]const u8 = null,
    /// Current wall-clock Unix ms for live tool clock and silence warning (0: disabled).
    now_unix_ms: i64 = 0,
    /// Whether an approval/dialog is open (suppresses tool silence warnings).
    has_dialog: bool = false,
    /// Default output wrap setting (`out_wraps`).
    wrap_lines: bool = false,
    /// Optional subagent lookup for delegate refs and tool header subagent links.
    subagents: []const SubagentRef = &.{},
    /// The user turned the minimap rail off (Settings, Outline).
    rail_hidden: bool = false,
    /// A fixed time zone offset for the notice times; null: the local offset.
    tz_offset_s: ?i64 = null,
    /// Current composer voice state: Reply with voice shows only when idle.
    voice: prompt_footer.Voice = .off,
    /// The image loader and cache: the sent images of the user messages show under their
    /// bubbles; null: no images.
    images: ?*ImagePipeline = null,
    /// Settings > Show images in the chat is off: an image shows only once the user shows it.
    images_folded: bool = false,
    /// The view is a subagent's: its images keep their own shown state.
    subagent_view: bool = false,
    /// Optional explicit scroll-state key (e.g. subagent run id) to isolate scroll from main.
    scroll_id: ?[]const u8 = null,
    /// The session runs. A subagent run read from its run folder has no runner, so its
    /// timeline names no running turn: its last turn runs while this is set.
    live: bool = false,
    /// Show the first-run no-provider notice and "Set up a provider" button inside `draw_empty`.
    first_run: bool = false,
    /// Project name heading shown on the empty first-run screen when `first_run` is set.
    first_run_project: []const u8 = "",
};

fn scroll_state_key(subagent_view: bool, id: ?[]const u8) titan.id.Key {
    const label = id orelse "";
    if (!subagent_view and label.len == 0) return .none;
    var hasher = std.hash.Wyhash.init(if (subagent_view) 1 else 2);
    hasher.update(label);
    return .{ .number = hasher.final() };
}

/// What `user_images` needs of the draw options.
const UserImages = struct {
    pipeline: *ImagePipeline,
    folded: bool,
    subagent: bool,

    fn of(options: DrawOptions) ?UserImages {
        const pipeline = options.images orelse return null;
        return .{
            .pipeline = pipeline,
            .folded = options.images_folded,
            .subagent = options.subagent_view,
        };
    }
};

/// The sent images of user row `row` shown in the chat, right-aligned under its bubble in a
/// column `width` wide: their height (drawn when `emit`).
/// reference: src/gui/app_layout.odin:1125-1132 (`user_images`)
fn user_images(
    gpa: Allocator,
    ctx: *Context,
    images: UserImages,
    row: RowView,
    emit: bool,
    width: f32,
) Error!f32 {
    const pipeline = images.pipeline;
    if (!pipeline.any_shown(images.folded)) return 0;
    const scope = ImagePipeline.scope_of(row.index, images.subagent);
    const ts_ms: i64 = if (row.at_s) |sec| sec * 1000 else 0;
    var src_bytes: [Images.COUNT_MAX][CHIP_SRC_BYTES_MAX]u8 = undefined;
    var srcs: [Images.COUNT_MAX][]const u8 = undefined;
    var count: usize = 0;
    for (0..@min(row.image_count, Images.COUNT_MAX)) |at| {
        const ordinal: u32 = @intCast(at + 1);
        const src = ImagePipeline.user_src(&src_bytes[count], row.id, ts_ms, ordinal) orelse break;
        if (!pipeline.is_shown(images.folded, scope, src)) continue;
        srcs[count] = src;
        count += 1;
    }
    if (count == 0) return 0;
    return pipeline.draw_row(
        gpa,
        ctx,
        scope,
        srcs[0..count],
        emit,
        width,
        ImagePipeline.THUMB_HEIGHT_MAX,
    );
}

/// Draws the images of `user_images` in a box of their measured `height`, so the drawn rows
/// keep the heights that the bands counted.
fn draw_user_images(
    gpa: Allocator,
    ctx: *Context,
    images: UserImages,
    row: RowView,
    width: f32,
    height: f32,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    const column = try tree.begin(ctx, div().key(row.index).tag("user_images").flex_col()
        .w(.{ .percent = 1 }).h(.{ .fixed = height }).items_end().at(@src()));
    defer column.end(ctx);
    _ = try user_images(gpa, ctx, images, row, true, width);
}

const Band = struct {
    before: f32 = 0,
    body: f32,
    after: f32 = 0,
    user_actions: bool = false,
    action: f32 = 0,

    fn height(b: Band) f32 {
        return b.before + b.body + b.after + b.action;
    }
};

/// A shared line index still names the same content in either renderer. In pixels the
/// separator before a message has no ink; the preceding action row or run owns its gap.
fn band(view: *const View, ctx: *const Context, index: u32) Band {
    const n = view.line_count();
    if (index == n) return .{ .body = ctx.metrics.line };
    const line = view.line_at(index);
    const rich_height = if (line.kind == .rich_block)
        rich_view.height(ctx, view.wrap_width, line.rich.block.info)
    else
        0;
    if (ctx.metrics.unit == .cell) {
        return .{ .body = if (rich_height > 0) rich_height else ctx.metrics.line };
    }
    const s = &view.pixel_chat;
    const scale = rich_scale(ctx);
    const prev: ?Line = if (index > 0) view.line_at(index - 1) else null;
    const next: ?Line = if (index + 1 < n) view.line_at(index + 1) else null;
    const new_row = prev == null or prev.?.row != line.row;
    // A turn card ends the row's own lines: the message footer goes before it.
    const last = next == null or next.?.row != line.row or next.?.kind == .card_head;
    var b: Band = .{ .body = s.body_line };
    switch (line.kind) {
        // reference: src/gui/app_turn_card.odin:78-82 and 130 (4 above, 14 below the card)
        .card_head => {
            b.before = 4 * scale;
            b.body = if (ctx.metrics.unit == .pixel and line.len > 0)
                kit.FileSummaryCard.measure_height(ctx, line.len, line.first)
            else
                ctx.metrics.line + 12 * scale;
            if (last) b.after = 14 * scale;
            return b;
        },
        .card_node => {
            b.body = turn_card.ROW * scale;
            if (last) {
                b.body += 6 * scale;
                b.after = 14 * scale;
            }
            return b;
        },
        .blank => {
            b.body = 0;
            if (next != null and next.?.kind == .user and prev != null and prev.?.kind != .user)
                b.body = s.message;
            return b;
        },
        .user => {
            const last_user = next == null or next.?.row != line.row or next.?.kind != .user;
            const has_fold = next != null and next.?.row == line.row and next.?.kind == .user_fold;
            if (line.chip) b.body = chip_line(ctx);
            if (line.first) b.before = bubble_edge(ctx, true);
            if (line.first and view.rows.items[line.row].steer) b.before += s.action_line;
            if (line.first and view.rows.items[line.row].image_chips) {
                b.before += view.image_chips_height;
            }
            if (line.first and timeline_layout.should_draw_unseen(line.row, view.unseen_at)) {
                b.before += ctx.metrics.line;
            }
            if (last_user) {
                if (has_fold) {
                    b.after = bubble_edge(ctx, true) + 4 * scale;
                } else {
                    const another = index + 2 < n and view.line_at(index + 2).kind == .user;
                    b.user_actions = !another;
                    const gap = if (another) s.own_neighbor else s.action_line + s.footer;
                    b.after = bubble_edge(ctx, true) + gap + view.user_images_height(line.row);
                }
            }
            return b;
        },
        .user_fold => {
            b.body = s.action_line;
            // reference: src/gui/app_layout.odin:649 (the images under the fold buttons)
            b.after = s.footer + view.user_images_height(line.row);
            return b;
        },
        // reference: src/gui/app_notices.odin:58-86 (a Small line each; the notice gap after)
        .auto_notice, .auto_notice_body, .auto_notice_more => {
            if (line.first and timeline_layout.should_draw_unseen(line.row, view.unseen_at)) {
                b.before += ctx.metrics.line;
            }
            if (line.kind == .auto_notice) if (view.notice_card_heights.get(.{
                .row = line.row,
                .start = line.start,
            })) |card_h| {
                b.body = card_h;
                if (last) b.after = s.notice;
                return b;
            };
            b.body = if (view.notice_line > 0) view.notice_line else s.action_line;
            if (last) b.after = s.notice;
            return b;
        },
        .notice_details => {
            b.body = s.action_line + (if (line.len > 0)
                @as(f32, @floatFromInt(line.len)) * ctx.metrics.line + 8 * scale
            else
                0);
            b.after = s.notice;
            return b;
        },
        .turn_fold => {
            b.before = 6 * scale;
            b.body = s.action_line;
            b.after = 8 * scale;
            return b;
        },
        .empty_response => {
            b.body = s.body_line;
            b.after = s.message;
            return b;
        },
        .work, .tool => {
            const next_same_script = line.kind == .tool and next != null and
                next.?.row == line.row and next.?.kind != .blank and next.?.kind != .work and
                next.?.kind != .turn_fold;
            if (index == 0) {
                b.before = s.tool_row;
            } else if (prev.?.kind != .work and prev.?.kind != .tool) {
                b.before = if (view.rows.items[prev.?.row].foldable) s.block else s.tool_row;
            }
            if (line.kind == .tool and next_same_script) {
                b.body = @max(
                    b.body,
                    SCRIPT_ACTION_H * scale + @as(f32, @floatFromInt(ctx.metrics.space(.sm))),
                );
                b.after = 0;
            } else {
                b.after = s.tool_row;
            }
        },
        .language => b.body = rich.FENCE_HEADER * scale,
        .code => {
            b.body = rich.MONO_PITCH * scale;
            if (line.input and prev != null and (prev.?.kind == .section or prev.?.kind == .tool)) {
                b.before = if (prev.?.kind == .tool) 0 else SCRIPT_BOX_GAP * scale;
                b.body += rich.FENCE_PAD_Y * scale;
            }
        },
        .section => {
            b.body = s.action_line;
            if (line.section != .result) {
                b.body = @max(
                    b.body,
                    SCRIPT_ACTION_H * scale + @as(f32, @floatFromInt(ctx.metrics.space(.xs))),
                );
            }
            if (prev != null and prev.?.row == line.row and
                line.section != .calls and line.section != .output)
            {
                b.before = 6 * scale;
            }
        },
        .output, .no_output => blk_out: {
            if (line.kind == .output) if (view.fx2_heights.get(line.row)) |fx2_h| {
                b.before = 0;
                b.body = fx2_h;
                b.after = 0;
                break :blk_out;
            };
            const first_out = prev == null or prev.?.row != line.row or
                (prev.?.kind != .output and prev.?.kind != .no_output);
            const last_out = next == null or next.?.row != line.row or
                (next.?.kind != .output and next.?.kind != .no_output);
            b.body = rich.MONO_PITCH * scale;
            if (first_out) {
                const after_script_sec = prev != null and prev.?.kind == .section and
                    prev.?.section == .output;
                b.before = if (after_script_sec)
                    0
                else if (prev != null and
                    (prev.?.kind == .code or prev.?.kind == .language))
                    8 * scale
                else
                    4 * scale;
                b.body += rich.FENCE_PAD_Y * scale;
            }
            if (last_out) b.after += rich.FENCE_PAD_Y * scale;
        },
        .output_bar => {
            b.before = 4 * scale;
            b.body = s.action_line;
        },
        .script_code => b.body = rich.MONO_PITCH * scale,
        .bulk_diff_bar => b.body = kit.ScriptCard.bulk_bar_height(ctx),
        .more => if (line.patch) {
            b.body = kit.ScriptCard.bulk_bar_height(ctx);
        },
        .patch_path => if (line.display) {
            b.body = kit.ScriptCard.bulk_file_header_height(ctx);
        },
        .rich_block => b.body = rich_height,
        .mermaid_diagram => {
            const key: BlockKey = .{ .row = line.row, .start = line.block_start };
            const diagram_h = view.mermaid_heights.get(key) orelse (ctx.metrics.line * 8);
            b.body = rich.FENCE_HEADER * scale + diagram_h + 2 * rich.FENCE_PAD_Y * scale;
        },
        .table_head, .table_body => {
            const lines: f32 = @floatFromInt(@max(line.table_lines, 1));
            b.body = lines * s.body_line + 2 * rich.TABLE_PAD_Y * scale;
        },
        .note => b.after = if (!last and view.rows.items[line.row].thought) 0 else s.notice,
        .heading => {
            if (line.heading_level <= 3) b.body = s.heading_line[line.heading_level - 1];
        },
        .text => if (line.len == 0) {
            // Markdown empty lines separate blocks; they are not lines of body text.
            b.body = 0;
        },
        else => {},
    }
    const message = switch (line.kind) {
        .text, .list, .rule, .heading, .code, .language, .quote, .table_head, .table_body => true,
        .rich_block, .rich_failure, .mermaid_diagram, .failure => true,
        else => false,
    };
    if (message) {
        const after_head = prev != null and prev.?.kind == .note;
        if (!new_row and !line.first and !line.continued and b.body > 0 and !after_head) {
            const p = prev.?;
            if (line.kind == .list and p.kind == .list) {
                b.before = s.item;
            } else if (p.kind == .heading or line.kind == .heading or
                (p.kind == .text and p.len == 0) or
                (p.kind != line.kind and line.kind != .code and line.kind != .table_body))
            {
                b.before = s.block;
                if (line.kind == .heading) b.before += s.heading_lead;
            }
        }
        if ((line.kind == .code or line.kind == .language) and
            (last or next.?.kind != .code))
        {
            b.after += rich.FENCE_PAD_Y * scale;
        }
        // An input fence ends a tool row, not a message: no message footer under it.
        // reference: src/gui/app_thinking.odin:51 (an open thought: 8 px after, no footer)
        if (last and view.rows.items[line.row].thought) {
            b.after += 8 * scale;
        } else if (last and !line.input) {
            b.after += s.reply;
            b.action = s.action_line;
        }
    }
    if ((!message or line.input) and last and
        (view.rows.items[line.row].foldable or line.kind == .tool or line.input) and
        (next == null or (next.?.kind != .work and next.?.kind != .tool)))
    {
        // A working indicator hangs one tool pitch below the last row.
        if (next != null or view.working_since_ms == null) b.after += s.run;
    }
    if (line.first and line.kind != .blank and
        timeline_layout.should_draw_unseen(line.row, view.unseen_at))
    {
        b.before = timeline_layout.layout_item_height(
            b.before,
            line.row,
            view.unseen_at,
            ctx.metrics.line,
        );
    }
    return b;
}

fn shift_u32(value: u32, delta: i64) u32 {
    const shifted = @as(i64, value) + delta;
    if (shifted <= 0) return 0;
    return @intCast(@min(shifted, @as(i64, std.math.maxInt(u32))));
}

/// Only measure back through one viewport, never through the scrollback.
fn first_ending_at(view: *const View, ctx: *const Context, end: u32, height: f32) u32 {
    var remaining = height - band(view, ctx, end).height();
    var first = end;
    while (first > 0) {
        const pitch = band(view, ctx, first - 1).height();
        if (pitch > remaining) break;
        remaining -= pitch;
        first -= 1;
    }
    return first;
}
/// The first line in view, and the part of it above the view, when the last of `count` lines
/// ends at the bottom. Cells have whole lines: nothing of the first line is cut.
fn last_top(view: *const View, ctx: *const Context, count: u32, height: f32) titan.scroll.Top {
    if (ctx.metrics.unit == .cell) return .{ .row = first_ending_at(view, ctx, count - 1, height) };
    var row = count - 1;
    var used = band(view, ctx, row).height();
    while (row > 0 and used < height) {
        row -= 1;
        used += band(view, ctx, row).height();
    }
    return .{ .row = row, .px = @max(0, used - height) };
}

fn row_height_of(context: *const anyopaque, ctx: *const Context, row: u32) f32 {
    const view: *const View = @ptrCast(@alignCast(context));
    return band(view, ctx, row).height();
}

/// A position as a count of lines, for the scroll bar.
fn rows_at(view: *const View, ctx: *const Context, top: titan.scroll.Top) f32 {
    const whole: f32 = @floatFromInt(top.row);
    if (top.px <= 0) return whole;
    const height = band(view, ctx, top.row).height();
    return if (height > 0) whole + @min(1, top.px / height) else whole;
}

/// The border that a user bubble cut at line `first` draws outside its band.
fn bubble_lead(view: *const View, ctx: *const Context, first: u32) f32 {
    if (ctx.metrics.unit == .cell or first >= view.line_count()) return 0;
    const line = view.line_at(first);
    return if (line.kind == .user and !line.first) bubble_edge(ctx, false) else 0;
}

fn vertical_gap(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    index: u32,
    height: f32,
) Error!void {
    if (height <= 0) return;
    var tree = elements.open(ctx);
    defer tree.close();
    const id = try ctx.make_id(src, .{ .number = index });
    try tree.lower(ctx, div().with_id(id).h(.{ .fixed = height }));
}

fn empty_hint(ctx: *Context, options: DrawOptions, height: f32, hint: []const u8) Error!void {
    const project = if (options.first_run) options.first_run_project else "";
    if (ctx.metrics.unit == .pixel) {
        const gap = @min(2 * ctx.metrics.line, @max(0, height - 4 * ctx.metrics.line));
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, div().h(.{ .fixed = gap }));
    }
    const state = kit.EmptyState.new(if (project.len > 0) project else hint).icon(.none);
    _ = try state.description(if (project.len > 0) hint else "").show(ctx, @src());
}

/// The timeline with no line to draw: an empty box with the hint.
fn draw_empty(
    view: *View,
    ctx: *Context,
    timeline: *const Timeline,
    options: DrawOptions,
    height: f32,
) Error!void {
    view.has_vbar = false;
    view.fold_target_count = 0;
    view.fold_targets_overflow = false;
    const empty_tree = try elements.open(ctx).begin_and_close(ctx, div().tag("timeline")
        .w(.grow).h(.{ .fixed = height }).flex_col().overflow_hidden());
    // A session whose rows draw no line (an open request: its card shows it) has started.
    const pixels = ctx.metrics.unit == .pixel;
    const hint = if (view.seek) |seek|
        (if (ctx.now_ms -| seek.since_ms < AnchorSeek.HINT_MS) "" else "Loading older messages…")
    else if (timeline.row_count() > 0)
        ""
    else
        options.empty orelse if (!pixels and !options.open)
            "Open a session, or press n for a new one"
        else
            "Send a prompt to start";
    if (hint.len > 0) try empty_hint(ctx, options, height, hint);
    if (options.first_run and pixels and timeline.row_count() == 0) {
        if (try timeline_layout.draw_first_run(ctx)) view.setup_provider_clicked = true;
    }
    empty_tree.end(ctx);
}

pub const ALT_TIMES_MS: u64 = 400;

pub const MessageLink = struct {
    session: []const u8,
    entry: []const u8,
};

/// Parses `ymir://session/<session_id>#<entry_id>`.
pub fn parse_message_link(url: []const u8) ?MessageLink {
    const prefix = "ymir://session/";
    if (!std.mem.startsWith(u8, url, prefix)) return null;
    const rest = url[prefix.len..];
    const hash = std.mem.findScalar(u8, rest, '#') orelse return null;
    const session = rest[0..hash];
    const entry = rest[hash + 1 ..];
    if (session.len == 0 or entry.len == 0) return null;
    return .{ .session = session, .entry = entry };
}

/// Jumps the timeline to `entry_id` (matching `row.id` or `row-<index>`).
pub fn jump_to_entry_id(view: *View, timeline: *const Timeline, entry_id: []const u8) bool {
    if (entry_id.len == 0) return false;
    const count = timeline.row_count();
    for (0..count) |i| {
        const idx: u32 = @intCast(i);
        const r = timeline.row(idx);
        if (r.id.len > 0 and std.mem.eql(u8, r.id, entry_id)) {
            view.goto_target = idx;
            return true;
        }
    }
    if (std.mem.startsWith(u8, entry_id, "row-")) {
        const idx = std.fmt.parseInt(u32, entry_id["row-".len..], 10) catch return false;
        if (idx < count) {
            view.goto_target = idx;
            return true;
        }
    }
    return false;
}

pub fn alt_times_shown(view: *const View, now_ms: u64) bool {
    const since = view.alt_held_since_ms orelse return false;
    return !view.alt_cancelled and now_ms >= since and now_ms - since >= ALT_TIMES_MS;
}

fn update_alt_times(view: *View, ctx: *Context) void {
    if (!ctx.mods.alt) {
        view.alt_held_since_ms = null;
        view.alt_cancelled = false;
        return;
    }
    for (ctx.frame_events()) |event| {
        if (event.data == .key) {
            view.alt_cancelled = true;
            view.alt_held_since_ms = null;
            return;
        }
    }
    if (view.alt_cancelled) return;
    if (view.alt_held_since_ms == null) {
        view.alt_held_since_ms = ctx.now_ms;
    }
    if (!alt_times_shown(view, ctx.now_ms)) {
        ctx.refresh(@src());
    }
}

pub fn draw(view: *View, gpa: Allocator, timeline: *const Timeline, ctx: *Context, options: DrawOptions) Error!void {
    assert(options.lines > 0);
    update_alt_times(view, ctx);
    view.setup_provider_clicked = false;
    view.selection.begin(ctx);
    const cells = ctx.metrics.unit == .cell;
    const inset = @min(options.width / 8, if (cells) @as(f32, 1) else ctx.metrics.line * 1.2);
    const active_width_mode = options.chat_width_mode orelse view.chat_width_mode;
    const column = if (active_width_mode) |mode|
        mode.max_column_px()
    else
        options.column_width - 32.0;
    const max_column: f32 = if (cells) std.math.inf(f32) else column * rich_scale(ctx);
    const vbar_gutter: f32 = if (view.has_vbar) titan.scroll.VerticalBar.gutter_width(ctx) else 0;
    const edge_inset = @max(inset, vbar_gutter);
    const list_width = @min(@max(1, options.width - 2 * edge_inset), max_column);
    const width = list_width;
    const empty = timeline.row_count() == 0 and timeline.turn_status != .running;
    const top = if (cells or empty) @as(f32, 0) else ctx.metrics.line * 0.8;
    const outer_height = options.height orelse (@as(f32, @floatFromInt(options.lines)) *
        ctx.metrics.line);
    const full_budget = options.lines - @as(u16, @intFromBool(top > 0 and options.lines > 1));
    var row_budget = full_budget;
    const scroll_key = scroll_state_key(
        options.subagent_view,
        options.scroll_id orelse options.session,
    );
    const outer = try ctx.make_id(@src(), scroll_key);
    const outer_open = elements.open(ctx);
    const outer_box = div().with_id(outer).flex_col().w(.grow).h(.{ .fixed = outer_height })
        .items_center().child(div().h(.{ .fixed = top }));
    const outer_tree = try outer_open.begin_and_close(ctx, outer_box);
    defer outer_tree.end(ctx);
    if (view.find.shown) {
        try Find.bar(view, timeline, ctx, options.paths);
        if (view.find.closing) {
            try Find.close(view, ctx);
        } else {
            const is_jump = view.find.go;
            view.find.unfold(view, timeline);
            if (is_jump) if (view.find.target_row.get()) |row| {
                // The match can be in code or output (switch structured fx2 to raw on jump).
                if (view.disclosure(row) == .summary or view.fx2_heights.contains(row)) {
                    if (!view.script_raw.isSet(row)) view.toggle_script(row, .script_raw);
                }
            };
            const bar_rows = Find.bar_rows(ctx);
            if (row_budget <= bar_rows) return;
            row_budget -= bar_rows;
        }
    }
    // A supplied height keeps the fractional line at the end. The find bar takes its row.
    const taken = @as(f32, @floatFromInt(full_budget - row_budget)) * ctx.metrics.line;
    const height = if (options.height != null)
        @max(0, outer_height - top - taken)
    else
        @as(f32, @floatFromInt(row_budget)) * ctx.metrics.line;
    view.scroll_outputs(ctx);
    // Fold against the layout the user pressed, before computing the visible range.
    if (view.last_list != .none) {
        if (ctx.target_of(view.last_list)) |target| {
            fold_press(view, ctx, target);
            if (view.fold_targets_overflow and view.starts_valid == view.rows.items.len) {
                list_press(view, ctx, timeline, target, view.last_first, .groups);
            }
        }
    }
    if (view.seek_anchor(ctx, timeline)) return draw_empty(view, ctx, timeline, options, height);
    // Anchor the row at the top of the viewport across width changes when scrolled away.
    // reference: src/gui/app_live_resize.odin (proportional top-row anchor across width resize)
    const ResizeAnchor = struct { row: u32, rel: u32, total: u32 };
    const pre_resize: ?ResizeAnchor = if (view.away and !view.follow_requested and
        view.wrap_width > 0 and @abs(width - view.wrap_width) > 0.5 and
        view.rows.items.len > 0 and view.starts_valid == view.rows.items.len and
        view.last_first < view.line_count())
    blk: {
        const a_row = view.row_of_line(view.last_first);
        const row_start = view.line_starts.items[a_row];
        const row_total = view.line_starts.items[a_row + 1] - row_start;
        break :blk .{ .row = a_row, .rel = view.last_first - row_start, .total = row_total };
    } else null;
    if (!cells) view.update_pixel_chat(ctx, options.spacing);
    const held = if (pre_resize == null) view.held_top(timeline) else null;
    // A label cut to its room reads the room from the last layout: after a width change the
    // frame is built again on the new layout.
    const width_changed = view.wrap_width > 0 and @abs(width - view.wrap_width) > 0.5;
    const is_width_redo = view.width_redo_pending and !width_changed;
    view.width_redo_pending = width_changed;
    if (width_changed) ctx.redo_frame(@src());
    const layout: Layout = .{
        .measure = ctx.measure.?,
        .width = width,
        .pixel_scale = if (cells) 0 else rich_scale(ctx),
        .density = @max(1, ctx.metrics.density),
        .root = options.root,
        .paths = options.paths,
        .wrap_lines = options.wrap_lines,
        .live = options.live,
        .body_line = if (cells) ctx.metrics.line else view.pixel_chat.body_line,
        .chip_line = if (cells) ctx.metrics.line else chip_line(ctx),
        .bubble_inner = if (cells) 0 else bubble_edge(ctx, true),
        .gutter_space_md = if (cells) 0 else @as(f32, @floatFromInt(ctx.metrics.space(.md))),
        .gutter_gap_sm = if (cells) 0 else ctx.metrics.gap(.sm),
        .user_mark = if (cells)
            width * 0.18 + inset
        else
            width * (1 - BUBBLE_FRACTION) + bubble_padding(ctx),
    };
    const width_dirty_this_frame = view.rows.items.len > 0 and
        (layout.width != view.wrap_width or layout.user_mark != view.user_mark);
    const running_turn = turn_card.running_turn(timeline, layout.live);
    const prepend_list = if (view.prepended > 0) view.last_list else .none;
    const timed = view.fill_clock != null or ctx.now_ns() != null;
    const build_mode: View.BuildMode = if (view.vbar_redo_pending)
        .full
    else if (timed) .incremental_lazy else .incremental_width;
    view.vbar_redo_pending = false;
    try view.build_with(gpa, timeline, layout, build_mode, is_width_redo, pre_resize != null);
    try view.sync_fx2_heights(gpa, timeline, ctx, width, rich_scale(ctx));
    try view.sync_notice_card_heights(
        gpa,
        timeline,
        ctx,
        width,
        rich_scale(ctx),
        options.subagents,
        options.tz_offset_s,
    );
    view.inline_diff_sel.handle_events(ctx);
    view.inline_diff_sel.begin_frame_capture();
    if (view.prepended > 0) {
        // The rows put before the first row push the line at the top down by their lines:
        // the list offset moves by as many, so the same row stays at the top.
        if (view.prepended < view.line_starts.items.len and prepend_list != .none) {
            // The former first row now has a separator line too: only the first row has none.
            const own = view.row_lines(view.prepended);
            const separator = own.len > 0 and own[0].kind == .blank;
            const lines = view.line_starts.items[view.prepended] + @intFromBool(separator);
            if (try titan.scroll.ScrollBookmark.save_if_present(ctx, prepend_list)) |saved| {
                var bookmark = saved;
                bookmark.state.offset +|= lines;
                try bookmark.restore(ctx, prepend_list);
            }
            view.last_first +|= lines;
        }
        view.prepended = 0;
    }
    if (held) |top_place| try view.hold_top(ctx, top_place);
    const sources = view.selection_sources(timeline);
    view.selected = if (cells) null else view.selection.ordered(sources);
    if (view.cursor) |index| if (index < timeline.row_count()) {
        // A call that no longer shows gives the cursor to its script.
        if (script_of(timeline, timeline.row(index))) |script| {
            if (!view.call_shown(timeline, script, index)) view.cursor = script;
        }
    };
    if (view.copy_pending) |request| {
        view.copy_pending = null;
        if (request.part == .row and view.selected != null) {
            _ = try view.selection.copy_selected(ctx, sources, .plain);
        } else if (request.row < timeline.row_count()) {
            try view.copy_row(ctx, timeline.row(request.row), request.part);
        }
    }
    var message_count = view.line_count();
    const running = timeline.busy();
    const turn_id = timeline.text(timeline.turn);
    const turn_hash: u64 = if (turn_id.len == 0) 0 else std.hash.Wyhash.hash(0, turn_id);
    if (running != (view.working_since_ms != null)) view.invalidate_offset(message_count);
    if (running) {
        if (view.working_since_ms == null or view.working_turn_hash != turn_hash) {
            view.working_since_ms = ctx.now_ms;
            view.working_turn_hash = turn_hash;
        }
    } else {
        view.working_since_ms = null;
        view.working_turn_hash = 0;
    }
    var count = message_count + @intFromBool(running);
    // Rows that an open did not lay out yet show no lines: they are laid out below first.
    if (count == 0 and !view.has_stale_width()) {
        return draw_empty(view, ctx, timeline, options, height);
    }
    const rows_now = timeline.row_count();
    if (options.session) |sid| {
        if (sid.len > 0) try view.track_session_unseen(gpa, timeline, sid, rows_now);
    }
    const caught_up = view.caught_up_seq > 0 and timeline.prompt_seq <= view.caught_up_seq;
    // A keyboard cursor holds the view only while the end is not in view.
    const at_cursor = view.key_cursor() and view.goto_target == null;
    const placed = if (at_cursor) !view.at_tail else view.away;
    if (!view.restore_top and !caught_up and !placed and rows_now > view.rows_seen) {
        // A prompt came while the user is at the end: the view follows it. A view that the user
        // scrolled up, also with the keys, stays; only the send of the user moves it
        // (`queue_link.follow_sent`).
        for (view.rows_seen..rows_now) |index| {
            const r = timeline.row(@intCast(index));
            if (r.kind != .user_message or r.automatic) continue;
            view.cursor = null;
            view.unseen_at = null;
            if (options.session) |sid| {
                if (sid.len > 0) try view.record_session_seen(gpa, timeline, sid, rows_now);
            }
            view.follow_requested = true;
            break;
        }
    }
    if (!view.restore_top or rows_now != 0) view.rows_seen = rows_now;
    if (view.follow_requested) view.away = false;
    if (view.pulse) |p| {
        if (ctx.now_ms -| p.started_ms >= View.PULSE_MS) view.pulse = null;
    }
    const goto_row_target = view.goto_target;
    view.goto_target = null;
    if (goto_row_target) |row| {
        if (row < view.rows.items.len) {
            view.cursor = row;
            view.away = true;
        }
    }
    const finding = view.find.shown;
    const goto_force = view.goto_pending != null;
    const measured_rows = !cells or view.rich_count > 0;
    if (measured_rows) view.update_pixel_chat(ctx, options.spacing);
    if (!cells) {
        if (UserImages.of(options)) |images| {
            try view.measure_user_images(gpa, ctx, timeline, images);
        }
    }
    view.frame_cache_mark = view.cache_clock +| 1;
    const fill_budget = View.FillBudget.begin(view, ctx);

    // Ensure the target visible window (plus overscan within budget) is laid out at the current
    // width before scroll bounds, resize anchoring, find reveal, and offscreen warming run.
    var pre_relayed_row: ?u32 = null;
    var pre_relayed = false;
    var settle_target_row: u32 = 0;
    var settle_from_bottom = true;
    if (view.has_stale_width() and rows_now > 0) {
        const pre_anchor: ?struct { row: u32, start: u32 } = if (pre_resize == null and
            !view.follow_requested and !view.restore_top and
            view.last_list != .none and view.last_first < message_count)
        blk: {
            const a_row = view.row_of_line(view.last_first);
            break :blk .{ .row = a_row, .start = view.line_starts.items[a_row] };
        } else null;
        var target_row: u32 = 0;
        var from_bottom = false;
        const find_row: ?u32 = if (finding and view.find.go)
            if (view.find.index.selected()) |hit| hit.row.get() else null
        else
            null;
        if (pre_resize) |anc| {
            target_row = anc.row;
        } else if (view.rail_go) |r_row| {
            target_row = @min(r_row, rows_now - 1);
        } else if (find_row) |f_row| {
            target_row = @min(f_row, rows_now - 1);
        } else if (view.goto_pending) |g| {
            target_row = @min(g.row, rows_now - 1);
        } else if (view.restore_anchor and view.scroll_anchor.item_id != 0) {
            target_row = view.anchored_row(timeline) orelse 0;
        } else if (view.cursor != null and !view.cursor_pointed) {
            target_row = @min(view.cursor.?, rows_now - 1);
        } else if (view.away and !view.follow_requested and view.last_first < message_count) {
            target_row = view.row_of_line(view.last_first);
        } else {
            from_bottom = true;
        }
        settle_target_row = target_row;
        settle_from_bottom = from_bottom;
        if (try view.relayout_around(
            gpa,
            timeline,
            ctx,
            target_row,
            height,
            WIDTH_OVERSCAN_ROWS,
            layout,
            running_turn,
            from_bottom,
            &fill_budget,
        )) {
            pre_relayed = true;
            if (pre_anchor) |anc| {
                const delta = @as(i64, view.line_starts.items[anc.row]) - @as(i64, anc.start);
                if (delta != 0) {
                    if (try titan.scroll.ScrollBookmark.save_if_present(
                        ctx,
                        view.last_list,
                    )) |saved| {
                        var bookmark = saved;
                        bookmark.state.offset = shift_u32(bookmark.state.offset, delta);
                        try bookmark.restore(ctx, view.last_list);
                    }
                    view.last_first = shift_u32(view.last_first, delta);
                }
            }
            message_count = view.line_count();
            count = message_count + @intFromBool(running);
        }
        if (!from_bottom) pre_relayed_row = target_row;
    }
    // Once the visible viewport is covered, warm `TL_WARM_VIEWS` viewport heights below and above
    // the view and then settle distant offscreen rows within the per-frame `TL_FILL_MS` budget.
    if (view.has_stale_width() and !width_dirty_this_frame and !is_width_redo and !pre_relayed and
        prepend_list == .none and rows_now > 0 and !fill_budget.over())
    {
        const settle_anchor: ?struct { row: u32, start: u32 } = if (!view.follow_requested and
            !view.restore_top and view.last_list != .none and view.last_first < message_count)
        blk: {
            const a_row = view.row_of_line(view.last_first);
            break :blk .{ .row = a_row, .start = view.line_starts.items[a_row] };
        } else null;
        const vis = view.visible_row_range(ctx, settle_target_row, height, settle_from_bottom);
        if (try view.settle_width_batch(
            gpa,
            timeline,
            ctx,
            vis.lo,
            vis.hi,
            height,
            layout,
            running_turn,
            &fill_budget,
        )) {
            if (settle_anchor) |anc| {
                const delta = @as(i64, view.line_starts.items[anc.row]) - @as(i64, anc.start);
                if (delta != 0) {
                    if (try titan.scroll.ScrollBookmark.save_if_present(
                        ctx,
                        view.last_list,
                    )) |saved| {
                        var bookmark = saved;
                        bookmark.state.offset = shift_u32(bookmark.state.offset, delta);
                        try bookmark.restore(ctx, view.last_list);
                    }
                    view.last_first = shift_u32(view.last_first, delta);
                }
            }
            message_count = view.line_count();
            count = message_count + @intFromBool(running);
        }
    }
    if (count == 0) return draw_empty(view, ctx, timeline, options, height);
    var last_first: u32 = if (measured_rows)
        last_top(view, ctx, count, height).row
    else
        count -| row_budget;
    if (measured_rows and (!view.away or view.follow_requested) and last_first < message_count) {
        const tail_row = view.row_of_line(last_first);
        if (view.rows.items[tail_row].width_gen != view.width_gen) {
            if (try view.relayout_around(
                gpa,
                timeline,
                ctx,
                tail_row,
                height,
                WIDTH_OVERSCAN_ROWS,
                layout,
                running_turn,
                false,
                &fill_budget,
            )) {
                message_count = view.line_count();
                count = message_count + @intFromBool(running);
                last_first = last_top(view, ctx, count, height).row;
            }
        }
    }
    var last_px: f32 = if (cells) 0 else last_top(view, ctx, count, height).px;
    const needs_vbar = !cells and
        (last_first > 0 or last_px > 0 or (view.has_vbar and view.has_stale_width()));
    var vbar_changed = needs_vbar != view.has_vbar;
    if (vbar_changed) {
        if (view.last_list != .none and rows_now > 0 and
            !view.restore_top and !view.follow_requested and
            !(finding and view.find.go))
        {
            view.restore_scroll_anchor();
        }
        view.has_vbar = needs_vbar;
        view.vbar_redo_pending = true;
        ctx.redo_frame(@src());
    }
    // reference: src/gui/app_rail.odin:200 (clamp target to max(content_h - view_h, 0)),
    // src/gui/app_layout.odin:984-990, src/ui/widgets.odin:222-227 (stuck at scroll end)
    var rail_tail = false;
    const rail_jump: ?u32 = if (view.rail_go) |rail_row| blk: {
        view.rail_go = null;
        if (rail_row + 1 < view.line_starts.items.len) {
            const target = @min(view.line_starts.items[rail_row], count - 1);
            view.cursor = null;
            if (if (cells) target >= last_first else target > last_first) {
                view.away = false;
                view.follow_requested = true;
                rail_tail = true;
                break :blk null;
            }
            view.away = true;
            break :blk target;
        }
        break :blk null;
    } else null;
    // A loading subagent can draw an empty frame before its snapshot arrives.
    const kept_top: ?u32 = if (view.restore_top and rows_now != 0)
        view.resolve_restore_top(timeline, count)
    else
        null;
    const top_jump = kept_top orelse rail_jump;
    const resize_top: ?u32 = if (pre_resize) |anc| blk: {
        if (anc.row >= view.rows.items.len or anc.row + 1 >= view.line_starts.items.len) {
            break :blk null;
        }
        const new_start = view.line_starts.items[anc.row];
        const new_total = view.line_starts.items[anc.row + 1] - new_start;
        const new_rel = if (anc.total > 0 and new_total > 0)
            @min(new_total - 1, (anc.rel * new_total) / anc.total)
        else
            0;
        break :blk @min(new_start + new_rel, count - 1);
    } else null;
    const force = (finding and view.find.go) or goto_force or top_jump != null or
        resize_top != null;
    const find_target: ?u32 = if (finding and view.find.go and !vbar_changed)
        view.find.reveal(view, ctx, timeline)
    else
        null;
    // Put a find hit one-third down the viewport (`app_find.odin:298-309`) so context above it
    // shows.
    const find_top: ?u32 = if (find_target) |target_line|
        if (measured_rows) first_ending_at(view, ctx, target_line, height / 3) else target_line
    else
        null;
    // Own the outer scrollbar id in ctx.ids so capture survives across multi-frame drags.
    const vbar_id = try ctx.make_id(@src(), scroll_key);
    var vbar_dragged = false;
    var vbar_rows: i64 = 0;
    if (!cells and last_first > 0 and view.last_list != .none) {
        if (ctx.box_of(outer)) |area_box| {
            if (ctx.box_of(view.last_list)) |list_box| {
                if (try titan.scroll.ScrollBookmark.save_if_present(
                    ctx,
                    view.last_list,
                )) |saved| {
                    var bookmark = saved;
                    const view_rows_f: f32 = @floatFromInt(row_budget);
                    const content_rows_f: f32 = view_rows_f + @as(f32, @floatFromInt(last_first));
                    var vbar: titan.scroll.VerticalBar = .{
                        .offset = @floatFromInt(@min(bookmark.state.offset, last_first)),
                        .view_height = view_rows_f,
                        .content_height = content_rows_f,
                    };
                    const drag_box: titan.metrics.Rect = .{
                        .x = area_box.x,
                        .y = list_box.y,
                        .width = area_box.width,
                        .height = list_box.height,
                    };
                    if (titan.scroll.VerticalBar.drag(
                        &view.vbar_grab,
                        ctx,
                        vbar_id,
                        drag_box,
                        &vbar,
                    )) {
                        const drag_from: i64 = bookmark.state.offset;
                        bookmark.state.offset = @intCast(std.math.clamp(
                            @as(i64, @intFromFloat(@round(vbar.offset))),
                            0,
                            last_first,
                        ));
                        vbar_rows = @as(i64, bookmark.state.offset) - drag_from;
                        bookmark.state.wheeled = true;
                        bookmark.state.remainder = 0;
                        bookmark.state.top_px = if (bookmark.state.offset == last_first)
                            last_px
                        else
                            0;
                        try bookmark.restore(ctx, view.last_list);
                        vbar_dragged = true;
                        view.away = true;
                        view.follow_requested = false;
                    }
                }
            }
        }
    }
    const reveal = if (vbar_dragged)
        null
    else if (top_jump) |u_line|
        u_line
    else if (rail_tail)
        count - 1
    else if (goto_force)
        view.reveal_goto(ctx, timeline)
    else if (goto_row_target != null)
        view.reveal(count)
    else if (find_top) |top_line|
        top_line
    else if (resize_top) |r_line|
        r_line
    else if (view.follow_requested)
        count - 1
    else if (finding)
        null
    else if (view.cursor == null and view.away)
        null
    else if (view.cursor != null and view.cursor_pointed)
        (if (view.away) null else count - 1)
    else
        view.reveal(count);
    // If the retained ScrollState was evicted (e.g. a hidden frame or parent box change),
    // seed it from the view's anchor/last_first instead of snapping back to line 0.
    const fallback_offset: u32 = blk: {
        if ((view.away or finding or (view.cursor != null and view.cursor_pointed)) and
            view.scroll_anchor.item_id != 0)
        {
            if (view.anchored_line(timeline)) |line| break :blk @min(line, last_first);
        }
        if (view.last_list != .none) break :blk @min(view.last_first, last_first);
        if (!view.away and !finding and (view.cursor == null or view.cursor_pointed)) {
            break :blk last_first;
        }
        break :blk @min(view.last_first, last_first);
    };
    const wheel_mask = view.rich_wheels.mask_outer(ctx, view.last_list);
    var window = window: {
        defer rich_view.WheelRouter.unmask_inner(ctx, wheel_mask);
        break :window try titan.scroll.scroll_list_begin(ctx, @src(), count, .{
            .key = scroll_key,
            .tag = "timeline",
            .rows = row_budget,
            .row_height = height / @as(f32, @floatFromInt(row_budget)),
            .width = .{ .fixed = list_width },
            .force_reveal = view.follow_requested or view.scroll_reset or force,
            .reveal = reveal,
            // reference: src/gui/app_layout.odin:932 (the scroll region is the whole pane)
            .wheel_area = outer,
            .vbar_area = outer,
            .nudge = edge_rows(ctx, view.selection.edge),
            .initial_offset = fallback_offset,
            .heights = .{ .context = view, .height_of = row_height_of },
            .measured = if (!measured_rows) null else .{
                .last_first = last_first,
                .last_px = last_px,
                .reveal_end = !cells and top_jump == null and find_top == null and
                    resize_top == null and reveal != null and reveal.? + 1 == count,
                .reveal_first = if (top_jump) |u_line|
                    u_line
                else if (rail_tail or view.follow_requested)
                    last_first
                else if (find_top) |top_line|
                    top_line
                else if (resize_top) |r_line|
                    r_line
                else if (reveal) |r|
                    first_ending_at(view, ctx, r, height)
                else
                    0,
                .reveal_px = if (kept_top != null) view.scroll_anchor.top_px else 0,
            },
        });
    };
    const at_end = window.first > last_first or
        (window.first == last_first and (cells or window.top_px >= last_px));
    const pinned_to_tail = view.follow_requested or
        (!view.away and !finding and (view.cursor == null or view.cursor_pointed) and
            !vbar_dragged and top_jump == null and find_top == null and
            resize_top == null and at_end);
    // Only a move up releases the end; a move down near it, or reaching it, follows it again.
    const user_rows: f32 = if (vbar_dragged)
        @floatFromInt(vbar_rows)
    else if (window.moved_px != 0)
        window.moved_px
    else
        @floatFromInt(window.moved_rows);
    if (pinned_to_tail or at_end or user_rows > 0) {
        view.released = false;
    } else if (user_rows < 0) view.released = true;
    // Lay out the newly visible rows (plus overscan) immediately while keeping `window.first` on
    // its row, then reclamp to the updated scroll end so shrinking rows leave no blank band.
    if (window.first < message_count) {
        const first_row = view.row_of_line(window.first);
        const first_rel = window.first - view.line_starts.items[first_row];
        const need_window_relayout = view.rows.items[first_row].width_gen != view.width_gen or
            (view.has_stale_width() and pre_relayed_row != first_row);
        if (need_window_relayout) {
            var relayed = try view.relayout_around(
                gpa,
                timeline,
                ctx,
                first_row,
                height,
                WIDTH_OVERSCAN_ROWS,
                layout,
                running_turn,
                false,
                &fill_budget,
            );
            if (view.has_stale_width() and !fill_budget.over()) {
                if (try view.relayout_around(
                    gpa,
                    timeline,
                    ctx,
                    0,
                    height,
                    WIDTH_OVERSCAN_ROWS,
                    layout,
                    running_turn,
                    true,
                    &fill_budget,
                )) relayed = true;
            }
            if (relayed) {
                const new_start = view.line_starts.items[first_row];
                const new_total = view.line_starts.items[first_row + 1] - new_start;
                message_count = view.line_count();
                count = message_count + @intFromBool(running);
                last_first = if (measured_rows)
                    last_top(view, ctx, count, height).row
                else
                    count -| row_budget;
                const anchored = new_start + @min(first_rel, new_total -| 1);
                window.first = if (pinned_to_tail) last_first else @min(anchored, last_first);
                var bookmark: titan.scroll.ScrollBookmark = try .save(ctx, window.id);
                bookmark.state.offset = window.first;
                if (pinned_to_tail) bookmark.state.top_px = std.math.floatMax(f32);
                try bookmark.restore(ctx, window.id);
                window.end = @min(count, window.first + row_budget);
            }
        }
    }
    const density = ctx.metrics.density;
    const snap = !cells and density > 0;
    // Whenever the remaining lines leave slack inside the viewport and rows exist above
    // `window.first`, pin the last line flush to the bottom so scrolling back down or row height
    // changes never leave an empty band below the last row.
    var pin: f32 = 0;
    var top_px = window.top_px;
    if (!cells and measured_rows) {
        var used: f32 = 0;
        var index = window.first;
        var pin_relayed = false;
        while (index < count and (used <= height or window.first == last_first)) : (index += 1) {
            if (index < message_count) {
                const vis_row = view.row_of_line(index);
                if (view.rows.items[vis_row].width_gen != view.width_gen) {
                    if (try view.relayout_row_if_stale(
                        gpa,
                        timeline,
                        vis_row,
                        layout,
                        running_turn,
                    )) {
                        view.sum_starts(timeline);
                        message_count = view.line_count();
                        count = message_count + @intFromBool(running);
                        pin_relayed = true;
                    }
                }
            }
            used += band(view, ctx, index).height();
        }
        if (pin_relayed) {
            last_first = last_top(view, ctx, count, height).row;
            if (window.first > last_first) {
                window.first = last_first;
                used = 0;
                index = window.first;
                while (index < count) : (index += 1)
                    used += band(view, ctx, index).height();
            }
            var bookmark: titan.scroll.ScrollBookmark = try .save(ctx, window.id);
            bookmark.state.offset = @min(bookmark.state.offset, last_first);
            try bookmark.restore(ctx, window.id);
        }
        // Allow bottom-pinning at `last_first` even when `view.away` is true and `used > height`
        // (e.g. expanded Work block or tall tail tool row) so the last item scrolls clear of
        // the bottom status bar.
        if (index >= count and (used <= height or (window.first == last_first and at_end))) {
            var prev_relayed = false;
            var prev_delta: i64 = 0;
            while (window.first > 0 and used < height) {
                window.first -= 1;
                if (window.first < message_count) {
                    const prev_row = view.row_of_line(window.first);
                    if (view.rows.items[prev_row].width_gen != view.width_gen) {
                        if (try view.relayout_row_if_stale(
                            gpa,
                            timeline,
                            prev_row,
                            layout,
                            running_turn,
                        )) {
                            const prev_end = view.line_starts.items[prev_row + 1];
                            view.sum_starts(timeline);
                            const delta = @as(i64, view.line_starts.items[prev_row + 1]) -
                                @as(i64, prev_end);
                            window.first = shift_u32(window.first, delta);
                            prev_delta += delta;
                            prev_relayed = true;
                            message_count = view.line_count();
                            count = message_count + @intFromBool(running);
                        }
                    }
                }
                used += band(view, ctx, window.first).height();
            }
            if (prev_relayed) {
                last_first = last_top(view, ctx, count, height).row;
                var bookmark: titan.scroll.ScrollBookmark = try .save(ctx, window.id);
                bookmark.state.offset = @min(
                    shift_u32(bookmark.state.offset, prev_delta),
                    last_first,
                );
                try bookmark.restore(ctx, window.id);
            }
            const leading_edge = bubble_lead(view, ctx, window.first);
            top_px = @max(0, used - height);
            if (used + leading_edge > height) pin = height - (used + leading_edge);
        } else if (top_px > 0) {
            // Part of the first line is above the view: a scroll by pixels.
            top_px = @min(top_px, if (window.first == last_first)
                @max(0, used - height)
            else
                band(view, ctx, window.first).height());
            pin = -(top_px + bubble_lead(view, ctx, window.first));
        }
    }
    last_px = last_top(view, ctx, count, height).px;
    const last_rows = rows_at(view, ctx, .{ .row = last_first, .px = last_px });
    const final_needs_vbar = !cells and
        (last_rows > 0 or (view.has_vbar and view.has_stale_width()));
    if (final_needs_vbar != view.has_vbar) {
        if (!vbar_changed and view.last_list != .none and rows_now > 0 and
            !view.restore_top and !view.follow_requested)
        {
            view.restore_scroll_anchor();
        }
        view.has_vbar = final_needs_vbar;
        view.vbar_redo_pending = true;
        vbar_changed = true;
        ctx.redo_frame(@src());
    }
    window.vbar = if (final_needs_vbar) .{
        .offset = @min(rows_at(view, ctx, .{ .row = window.first, .px = top_px }), last_rows),
        .view_height = @floatFromInt(row_budget),
        .content_height = @as(f32, @floatFromInt(row_budget)) + last_rows,
    } else .{};
    const measured = view.content_offset(ctx, window.first);
    const view_top = measured - pin;
    const drawn = if (snap) titan.scroll.snap_pixel(view_top, density) else view_top;
    ctx.add_scroll_viewport(window.id, drawn);
    view.drawn_origin = measured - drawn;
    var shifted_rows: ?elements.Tree = null;
    if (snap or pin != 0) {
        // Recycling already moved the rows by `measured`. Apply only the residual to
        // their layout, not to the list's hit box, viewport clip or sticky button.
        // Allow a device pixel of overdraw below the outer clip for fractional origins.
        var content_tree = elements.open(ctx);
        const content_id = try ctx.make_id(@src(), .none);
        // This box cuts the first row before the list does; a scroll of the list shows it.
        // The list keeps the wheel.
        ctx.record_scroll(.{
            .id = content_id,
            .wheel_id = .none,
            .can_up = drawn > 0,
            .can_down = window.first < last_first or top_px < last_px,
        });
        const content = div().with_id(content_id).flex_col().w(.{ .percent = 1 })
            .h(if (view.drawn_origin == 0) .fit else .{ .fixed = height + 1 / density })
            .child_offset(0, view.drawn_origin);
        shifted_rows = try content_tree.begin_free(ctx, if (view.drawn_origin != 0)
            content.overflow_y_hidden()
        else
            content);
    }
    if (!vbar_changed and rows_now != 0) {
        view.follow_requested = false;
        view.scroll_reset = false;
    }
    var below: f32 = 0;
    if (measured_rows) {
        window.end = window.first;
        var used = view.drawn_origin;
        var vis_relayed = false;
        while (window.end < count and used < height) : (window.end += 1) {
            if (window.end < message_count) {
                const vis_row = view.row_of_line(window.end);
                if (view.rows.items[vis_row].width_gen != view.width_gen) {
                    if (try view.relayout_row_if_stale(
                        gpa,
                        timeline,
                        vis_row,
                        layout,
                        running_turn,
                    )) {
                        view.sum_starts(timeline);
                        message_count = view.line_count();
                        count = message_count + @intFromBool(running);
                        vis_relayed = true;
                    }
                }
            }
            used += band(view, ctx, window.end).height();
        }
        if (vis_relayed and pinned_to_tail and count > 0) {
            const new_last = last_top(view, ctx, count, height).row;
            if (new_last > window.first) {
                last_first = new_last;
                window.first = new_last;
                if (try titan.scroll.ScrollBookmark.save_if_present(ctx, window.id)) |saved| {
                    var bookmark = saved;
                    bookmark.state.offset = new_last;
                    bookmark.state.top_px = std.math.floatMax(f32);
                    bookmark.state.wheeled = false;
                    try bookmark.restore(ctx, window.id);
                }
                window.end = window.first;
                used = view.drawn_origin;
                while (window.end < count and used < height) : (window.end += 1) {
                    used += band(view, ctx, window.end).height();
                }
                ctx.redo_frame(@src());
            }
        }
        // How far the content goes past the view, up to the distance that still follows.
        below = used - height;
        var next = window.end;
        while (next < count and below < FOLLOW_NEAR * rich_scale(ctx)) : (next += 1)
            below += band(view, ctx, next).height();
    } else {
        var check_line = window.first;
        while (check_line < @min(window.end, message_count)) : (check_line += 1) {
            const vis_row = view.row_of_line(check_line);
            if (view.rows.items[vis_row].width_gen != view.width_gen) {
                if (try view.relayout_row_if_stale(
                    gpa,
                    timeline,
                    vis_row,
                    layout,
                    running_turn,
                )) {
                    view.sum_starts(timeline);
                    message_count = view.line_count();
                    count = message_count + @intFromBool(running);
                    window.end = @min(count, window.first + row_budget);
                }
            }
        }
    }
    // Clear the unseen divider once the user scrolls past its row.
    if (view.unseen_at) |unseen_idx| {
        const u_row = unseen_idx - 1;
        if (!vbar_changed and u_row < view.line_starts.items.len and
            view.moved_past_unseen(window.first, view.line_starts.items[u_row]))
        {
            view.unseen_at = null;
            if (options.session) |sid| {
                if (sid.len > 0) try view.record_session_seen(gpa, timeline, sid, rows_now);
            }
        }
    }
    var unseen_label_buf: [160]u8 = undefined;
    const unseen_label: []const u8 = if (view.unseen_at) |unseen_idx|
        format_timeline_unseen(&unseen_label_buf, timeline, unseen_idx - 1, view.unseen_since_s)
    else
        "";
    // Scrolled to near the end, the view follows the end again; farther up it stays.
    const at_tail = !(window.end < count and
        (!measured_rows or below >= FOLLOW_NEAR * rich_scale(ctx)));
    if (!vbar_changed) view.at_tail = at_tail and !view.released;
    if (!vbar_changed and (view.cursor == null or view.cursor_pointed) and
        !(view.restore_top and rows_now == 0))
    {
        view.away = !at_tail or view.released;
        if (!view.away and !vbar_dragged and !finding) {
            if (try titan.scroll.ScrollBookmark.save_if_present(ctx, window.id)) |saved| {
                if (saved.state.wheeled) {
                    var bookmark = saved;
                    bookmark.state.wheeled = false;
                    try bookmark.restore(ctx, window.id);
                }
            }
        }
    }
    const end = @min(window.end, message_count);
    // The rows of the window, from the row of its first line: no row before or after it.
    var last_row: ?u32 = null;
    var reply: ?titan.Id = null;
    var reply_body: ?kit.Markdown.Scope = null;
    var sideways = window.sideways;
    try view.keep_lua_displays(gpa, timeline, window.first, end);
    view.clamp_shift(ctx, timeline, window.first, end, width);
    const shift_width: f32 = switch (ctx.metrics.unit) {
        .cell => @as(f32, @floatFromInt(view.shift)) * ctx.text_size(.mono, " ").width,
        .pixel => titan.scroll.snap_pixel(view.shift_px, ctx.metrics.density),
    };
    const mono_column = ctx.text_size(.mono, " ").width;
    var wide_lines: u32 = 0;
    var wheel_row: ?u32 = null;
    view.fold_target_count = 0;
    const selecting_or_mouse = view.selection.anchor != null or ctx.pointer_down or blk: {
        for (ctx.events.items) |ev| {
            if (ev.data == .mouse) break :blk true;
        }
        break :blk false;
    };
    view.fold_targets_overflow = false;
    var index = window.first;
    while (index < end) : (index += 1) {
        const line = view.line_at(index);
        const entry = view.rows.items[line.row];
        const row = timeline.row(line.row);
        if (last_row != line.row) {
            view.stats.rows_drawn += 1;
            view.touch_row_caches(line.row);
            // Layer 3 subtree cache for finished agent turns (docs/design/levi.md §5.3).
            if (!cells and row.kind == .agent_message and !entry.empty_message and
                row.state != .running and reply == null)
            {
                const row_next_start = view.line_starts.items[line.row + 1];
                const turn_end = @min(end, row_next_start);
                var cacheable_turn = turn_end > index;
                var check_i = index;
                while (check_i < turn_end) : (check_i += 1) {
                    switch (view.line_at(check_i).kind) {
                        .text, .heading, .list, .quote, .rule, .blank => {},
                        else => {
                            cacheable_turn = false;
                            break;
                        },
                    }
                }
                if (cacheable_turn) {
                    const row_rev = timeline.row_revision(row.index);
                    const row_start_line = view.line_starts.items[line.row];
                    const rel_first = index - row_start_line;
                    const vis_count = turn_end - index;
                    const is_row_end = turn_end == row_next_start;
                    const has_unseen = timeline_layout.should_draw_unseen(line.row, view.unseen_at);
                    var hasher = std.hash.Wyhash.init(0x5455_524e_4147_454e);
                    hasher.update(std.mem.asBytes(&row.index));
                    hasher.update(std.mem.asBytes(&row_rev));
                    hasher.update(std.mem.asBytes(&rel_first));
                    hasher.update(std.mem.asBytes(&vis_count));
                    hasher.update(std.mem.asBytes(&is_row_end));
                    hasher.update(std.mem.asBytes(&width));
                    hasher.update(std.mem.asBytes(&view.width_gen));
                    hasher.update(std.mem.asBytes(&view.link_epoch));
                    hasher.update(std.mem.asBytes(&has_unseen));
                    if (has_unseen) hasher.update(unseen_label);
                    hasher.update(std.mem.asBytes(&options.tz_offset_s));
                    if (options.session) |sid| hasher.update(sid);
                    const option_held = alt_times_shown(view, ctx.now_ms);
                    hasher.update(std.mem.asBytes(&option_held));
                    const paths_gen: u32 = if (options.paths) |p| p.generation else 0;
                    hasher.update(std.mem.asBytes(&paths_gen));
                    const turn_ver = hasher.final();

                    const turn_cache_id = try ctx.make_id(@src(), .{ .number = row.index });
                    const TurnArgs = struct {
                        view: *View,
                        gpa: Allocator,
                        timeline: *const Timeline,
                        row: ymir_client.timeline.RowView,
                        options: @TypeOf(options),
                        unseen_label: []const u8,
                        turn_start: u32,
                        turn_end: u32,
                        row_next_start: u32,
                        shift_width: f32,
                        ran: *bool,
                    };
                    const TurnBody = struct {
                        fn run(c: *Context, a: TurnArgs) Error!void {
                            a.ran.* = true;
                            const group = try c.make_id(@src(), .{ .number = a.row.index });
                            var body_scope = try kit.Markdown.begin_body(
                                c,
                                group,
                                kit.Markdown.DEFAULT_TAG,
                            );
                            var li = a.turn_start;
                            while (li < a.turn_end) : (li += 1) {
                                const ln = a.view.line_at(li);
                                const b = band(a.view, c, li);
                                const drew_unseen = ln.first and ln.kind != .blank and
                                    timeline_layout.should_draw_unseen(ln.row, a.view.unseen_at);
                                if (drew_unseen) {
                                    _ = try timeline_layout.draw_unseen_divider(c, a.unseen_label);
                                }
                                try vertical_gap(
                                    c,
                                    @src(),
                                    li,
                                    if (drew_unseen)
                                        @max(0, b.before - c.metrics.line)
                                    else
                                        b.before,
                                );
                                if (b.body > 0) {
                                    const fill = fill_of(ln.kind, c);
                                    const row_id = try c.make_id(@src(), .{ .number = li });
                                    const row_open = elements.open(c);
                                    const row_box = div().with_id(row_id).w(.{ .percent = 1 })
                                        .h(.{ .fixed = b.body })
                                        .gap(switch (ln.kind) {
                                            .text, .heading, .list, .quote => .none,
                                            else => .sm,
                                        }).bg(fill);
                                    if (ln.kind == .rule) _ = row_box.items_center();
                                    const row_tree = try row_open.begin_and_close(c, row_box);
                                    try draw_line(
                                        a.view,
                                        a.gpa,
                                        c,
                                        a.timeline,
                                        ln,
                                        a.row,
                                        a.options,
                                        false,
                                        row_id,
                                        if (a.view.shifted(ln)) a.shift_width else 0,
                                        thought_time(a.timeline, ln.row),
                                    );
                                    row_tree.end(c);
                                }
                                const row_end_here = li + 1 == a.row_next_start;
                                if (row_end_here and b.action > 0) {
                                    try message_footer(
                                        a.view,
                                        a.timeline,
                                        c,
                                        a.row,
                                        group,
                                        b.action,
                                        a.options.tz_offset_s,
                                        a.options.session,
                                    );
                                }
                                if (row_end_here or li + 1 == a.turn_end) {
                                    body_scope.end(c);
                                }
                                try vertical_gap(c, @src(), li, b.after);
                            }
                        }
                    };
                    var turn_ran = false;
                    const turn_args: TurnArgs = .{
                        .view = view,
                        .gpa = gpa,
                        .timeline = timeline,
                        .row = row,
                        .options = options,
                        .unseen_label = unseen_label,
                        .turn_start = index,
                        .turn_end = turn_end,
                        .row_next_start = row_next_start,
                        .shift_width = shift_width,
                        .ran = &turn_ran,
                    };
                    if (!selecting_or_mouse and !finding and vis_count <= 24) {
                        if (view.turn_sel_cache.find(turn_cache_id, turn_ver) == null) {
                            ctx.invalidate_subtree(turn_cache_id);
                        }
                        const runs_before = view.selection.count;
                        const skips_before = view.selection.skip_count;
                        const skips_full_before = view.selection.skips_full;
                        try titan.cached(ctx, .{
                            .id = turn_cache_id,
                            .version = turn_ver,
                            .constraints = .{
                                .avail_width = .{ .definite = width },
                                .avail_height = .max_content,
                            },
                        }, TurnBody.run, .{turn_args});
                        if (!turn_ran) {
                            view.turn_sel_cache.replay(&view.selection, turn_cache_id, turn_ver);
                        } else {
                            const truncated = view.selection.count == view.selection.runs.len or
                                (!skips_full_before and view.selection.skips_full);
                            if (truncated or !view.turn_sel_cache.record(
                                turn_cache_id,
                                turn_ver,
                                view.selection.runs[runs_before..view.selection.count],
                                view.selection.skips[skips_before..view.selection.skip_count],
                            )) {
                                view.turn_sel_cache.evict_id(turn_cache_id);
                                ctx.invalidate_subtree(turn_cache_id);
                            }
                        }
                    } else {
                        try TurnBody.run(ctx, turn_args);
                    }
                    last_row = line.row;
                    index = turn_end - 1;
                    continue;
                }
            }
            if (!cells and row.kind == .agent_message and !entry.empty_message) {
                const group = try ctx.make_id(@src(), .{ .number = row.index });
                reply = group;
                reply_body = try kit.Markdown.begin_body(ctx, group, kit.Markdown.DEFAULT_TAG);
            }
        }
        last_row = line.row;
        if (line.kind == .user) {
            const start = index - view.line_starts.items[line.row];
            var offset = start + 1;
            while (offset < entry.count and index + offset - start < end and
                view.cached.items[entry.start + offset].kind == .user) offset += 1;
            const last_index = index + offset - start - 1;
            const last = offset == entry.count or
                view.cached.items[entry.start + offset].kind != .user;
            const lines = view.cached.items[entry.start + start .. entry.start + offset];
            // A fold bar after the bubble draws the images under its buttons.
            const fold_next = offset < entry.count and
                view.cached.items[entry.start + offset].kind == .user_fold;
            if (!cells and line.first and
                timeline_layout.should_draw_unseen(line.row, view.unseen_at))
            {
                _ = try timeline_layout.draw_unseen_divider(ctx, unseen_label);
            }
            if (!cells and line.first and entry.steer) try steer_tag(ctx, row.index);
            if (cells) {
                try cell_bubble(view.marks_of(ctx, row), ctx, row, lines, inset);
            } else {
                const trailing = band(view, ctx, last_index);
                const bottom = bubble_edge(ctx, last);
                const has_mention = std.mem.findScalar(u8, row.body, '@') != null;
                const mention_extra: f32 = if (has_mention)
                    @as(f32, @floatFromInt(@min(std.mem.count(u8, row.body, "@"), 4))) * 160 *
                        rich_scale(ctx)
                else
                    0;
                const bubble_w = @min(width, @max(
                    bubble_fold_width(ctx, entry),
                    @min(
                        width * BUBBLE_FRACTION,
                        ctx.metrics.text_width(entry.bubble_text_width + mention_extra) +
                            bubble_padding(ctx),
                    ),
                ));
                const top_edge = bubble_edge(ctx, line.first);
                const trail_height = trailing.after - if (last) bottom else 0;
                const trail_actions = trailing.user_actions;
                const trail_images = if (last and !fold_next) UserImages.of(options) else null;
                const row_rev = timeline.row_revision(row.index);
                if (!selecting_or_mouse and !finding and trail_images == null) {
                    var hasher = std.hash.Wyhash.init(0x5455_524e_5553_4552);
                    hasher.update(std.mem.asBytes(&row.index));
                    hasher.update(std.mem.asBytes(&row_rev));
                    hasher.update(std.mem.asBytes(&start));
                    hasher.update(std.mem.asBytes(&offset));
                    hasher.update(std.mem.asBytes(&last));
                    hasher.update(std.mem.asBytes(&width));
                    hasher.update(std.mem.asBytes(&bubble_w));
                    hasher.update(std.mem.asBytes(&top_edge));
                    hasher.update(std.mem.asBytes(&bottom));
                    hasher.update(std.mem.asBytes(&trail_height));
                    hasher.update(std.mem.asBytes(&trail_actions));
                    hasher.update(std.mem.asBytes(&options.tz_offset_s));
                    if (options.session) |sid| hasher.update(sid);
                    const option_held = alt_times_shown(view, ctx.now_ms);
                    hasher.update(std.mem.asBytes(&option_held));
                    const paths_gen: u32 = if (options.paths) |p| p.generation else 0;
                    hasher.update(std.mem.asBytes(&paths_gen));
                    const user_ver = hasher.final();
                    const user_cache_id = try ctx.make_id(@src(), .{ .number = row.index });
                    const UserBubbleArgs = struct {
                        view: *View,
                        gpa: Allocator,
                        root: []const u8,
                        rev: u32,
                        marks: Marks,
                        row: RowView,
                        lines: []const Line,
                        bubble_w: f32,
                        top_edge: f32,
                        bottom: f32,
                        trail_height: f32,
                        trail_actions: bool,
                        tz_offset_s: ?i64,
                        session: ?[]const u8,
                        ran: *bool,
                    };
                    const UserBubbleBody = struct {
                        fn run(c: *Context, a: UserBubbleArgs) Error!void {
                            a.ran.* = true;
                            try bubble(
                                a.view,
                                a.gpa,
                                a.root,
                                a.rev,
                                a.marks,
                                c,
                                a.row,
                                a.lines,
                                a.bubble_w,
                                a.top_edge,
                                a.bottom,
                                .{
                                    .height = a.trail_height,
                                    .actions = a.trail_actions,
                                    .images = null,
                                    .tz_offset_s = a.tz_offset_s,
                                    .session = a.session,
                                },
                            );
                        }
                    };
                    if (view.turn_sel_cache.find(user_cache_id, user_ver) == null) {
                        ctx.invalidate_subtree(user_cache_id);
                    }
                    var user_ran = false;
                    const runs_before = view.selection.count;
                    const skips_before = view.selection.skip_count;
                    const skips_full_before = view.selection.skips_full;
                    try titan.cached(ctx, .{
                        .id = user_cache_id,
                        .version = user_ver,
                        .constraints = .{
                            .avail_width = .{ .definite = width },
                            .avail_height = .max_content,
                        },
                    }, UserBubbleBody.run, .{UserBubbleArgs{
                        .view = view,
                        .gpa = gpa,
                        .root = options.root,
                        .rev = row_rev,
                        .marks = view.marks_of(ctx, row),
                        .row = row,
                        .lines = lines,
                        .bubble_w = bubble_w,
                        .top_edge = top_edge,
                        .bottom = bottom,
                        .trail_height = trail_height,
                        .trail_actions = trail_actions,
                        .tz_offset_s = options.tz_offset_s,
                        .session = options.session,
                        .ran = &user_ran,
                    }});
                    if (!user_ran) {
                        view.turn_sel_cache.replay(&view.selection, user_cache_id, user_ver);
                    } else {
                        const truncated = view.selection.count == view.selection.runs.len or
                            (!skips_full_before and view.selection.skips_full);
                        if (truncated or !view.turn_sel_cache.record(
                            user_cache_id,
                            user_ver,
                            view.selection.runs[runs_before..view.selection.count],
                            view.selection.skips[skips_before..view.selection.skip_count],
                        )) {
                            view.turn_sel_cache.evict_id(user_cache_id);
                            ctx.invalidate_subtree(user_cache_id);
                        }
                    }
                } else {
                    try bubble(
                        view,
                        gpa,
                        options.root,
                        row_rev,
                        view.marks_of(ctx, row),
                        ctx,
                        row,
                        lines,
                        bubble_w,
                        top_edge,
                        bottom,
                        .{
                            .height = trail_height,
                            .actions = trail_actions,
                            .images = trail_images,
                            .tz_offset_s = options.tz_offset_s,
                            .session = options.session,
                        },
                    );
                }
            }
            index += offset - start - 1;
            continue;
        }
        const tail = body: {
            const b = band(view, ctx, index);
            const drew_unseen = !cells and line.first and line.kind != .blank and
                timeline_layout.should_draw_unseen(line.row, view.unseen_at);
            if (drew_unseen) _ = try timeline_layout.draw_unseen_divider(ctx, unseen_label);
            try vertical_gap(
                ctx,
                @src(),
                index,
                if (drew_unseen) @max(0, b.before - ctx.metrics.line) else b.before,
            );
            if (b.body == 0) break :body b;
            if (line.kind == .card_head or line.kind == .card_node) {
                index = try draw_card(view, gpa, ctx, timeline, line.row, index, end, options.root);
                break :body band(view, ctx, index);
            }
            if (line.kind == .rich_block) {
                const parsed = view.rich_result(gpa, row, line);
                const key = (@as(u64, row.index) << 32) | line.block_start;
                const vp_box = ctx.box_of(window.id) orelse ctx.box_of(outer);
                const block = try rich_view.draw(ctx, @src(), parsed, .{
                    .key = .{ .number = key ^ (view.link_epoch *% 0x9e3779b97f4a7c15) },
                    .width = width,
                    .height = b.body,
                    .source = row.body[line.start..][0..line.len],
                    .focus = options.focused and view.cursor == line.row,
                    .export_request = if (view.rich_export_enabled and ctx.metrics.unit == .pixel)
                        &view.rich_export
                    else
                        null,
                    .viewport_top = if (vp_box) |vp| vp.y else null,
                    .viewport_bottom = if (vp_box) |vp| vp.y + vp.height else null,
                    .moved = window.moved_px != 0 or window.moved_rows != 0,
                });
                view.selection.add_skip(block.card);
                view.rich_wheels.add(block.wheel);
                break :body b;
            }
            if (line.kind == .mermaid_diagram) {
                try draw_mermaid_block(view, gpa, ctx, row, line, index, width);
                break :body b;
            }
            if (line.kind == .rich_failure) {
                const failure: rich_block.Failure = .{
                    .info = line.rich.failure.info,
                    .reason = line.rich.failure.reason,
                    .line = line.start,
                    .column = line.len,
                };
                var bytes: [128]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&bytes);
                failure.write(&writer) catch unreachable;
                var tree = elements.open(ctx);
                defer tree.close();
                try tree.lower(ctx, elements.text(writer.buffered()).key(index)
                    .text_color(.muted).whitespace_nowrap());
                break :body b;
            }
            if (!cells) switch (line.kind) {
                .language, .code => {
                    index = try draw_fence(
                        view,
                        gpa,
                        ctx,
                        row,
                        timeline.row_revision(row.index),
                        index,
                        end,
                        width,
                        shift_width,
                        options.wrap_lines,
                        &sideways,
                    );
                    break :body band(view, ctx, index);
                },
                .output, .no_output => {
                    index = try draw_output_box(
                        view,
                        gpa,
                        ctx,
                        timeline,
                        row,
                        index,
                        end,
                        width,
                        options,
                        shift_width,
                        &sideways,
                    );
                    break :body band(view, ctx, index);
                },
                .bulk_diff_bar,
                .patch_path,
                .diff_meta,
                .diff_add,
                .diff_remove,
                .diff_context,
                .more,
                => if (line.patch and
                    (is_script(row) or script_of(timeline, row) != null))
                {
                    index = try draw_inline_diff_box(
                        view,
                        gpa,
                        ctx,
                        timeline,
                        options.diff,
                        row,
                        index,
                        end,
                        width,
                    );
                    break :body band(view, ctx, index);
                },
                .table_head, .table_body => {
                    const paths = PathCheck.of(gpa, options);
                    index = try draw_grid(
                        view,
                        gpa,
                        ctx,
                        row,
                        index,
                        end,
                        options.diff,
                        paths,
                        layout,
                        &sideways,
                    );
                    break :body band(view, ctx, index);
                },
                else => {},
            };
            const selected = cells and options.focused and view.cursor == line.row and
                line.kind != .blank;
            const fill: ColorToken = if (selected and !keeps_fill(line.kind))
                .selection
            else
                fill_of(line.kind, ctx);
            const is_card_line = line.kind != .work and line.kind != .turn_fold and
                line.kind != .blank;
            const script = if (is_card_line)
                (if (is_script(row)) line.row else script_of(timeline, row))
            else
                null;
            const in_script_card = !cells and script != null;
            const is_script_head_line = in_script_card and line.kind == .tool and is_script(row);
            const is_script_sec_bar = in_script_card and line.kind == .section and
                (line.section == .calls or line.section == .output);
            const script_body_line = in_script_card and !is_script_head_line and !is_script_sec_bar;
            const next_in_script = if (in_script_card and index + 1 < end) blk: {
                const next_ln = view.line_at(index + 1);
                if (next_ln.kind == .blank or next_ln.kind == .work or
                    next_ln.kind == .turn_fold) break :blk false;
                const next_row = timeline.row(next_ln.row);
                const next_sc = if (is_script(next_row))
                    next_ln.row
                else
                    script_of(timeline, next_row);
                break :blk next_sc != null and next_sc.? == script.?;
            } else false;
            const row_id = try ctx.make_id(@src(), .{ .number = index });
            const row_open = elements.open(ctx);
            // The list's width, not `.grow`: a grow row in a clipped list takes the width of
            // the longest line.
            var row_box = div().with_id(row_id).w(.{ .percent = 1 }).h(.{ .fixed = b.body })
                // A script line and a markdown line are their parts side by side.
                .gap(switch (line.kind) {
                    .text, .heading, .list, .quote => .none,
                    .table_head, .table_body, .code => .none,
                    // Code spans side by side; `code_lead` keeps the gap after the indent.
                    .output, .diff_add, .diff_remove, .diff_context => .none,
                    // reference: src/gui/app_notices.odin:61 and 69 (the header and the body
                    // start at one x: the indent only)
                    .auto_notice_body, .auto_notice_more, .turn_fold => .none,
                    else => .sm,
                }).bg(if (script_body_line and fill == .none) .code else fill);
            if (script_body_line) {
                const tokens = titan.themes.tokens_of(&ctx.options.theme);
                const script_row = timeline.row(script.?);
                const script_fail = script_card.Phase.of(script_row).is_failure();
                const fail_border = titan.themes.mix(tokens.border, tokens.danger, 30);
                if (line.kind == .script_code) {
                    row_box = row_box.fill_override(titan.themes.mix(tokens.code, tokens.danger, 10));
                }
                row_box = row_box
                    .border(.thin).border_color(if (script_fail) .danger else .border)
                    .border_override(if (script_fail) fail_border else tokens.border)
                    .overlay_border()
                    .border_sides(.{
                    .left = true,
                    .right = true,
                    .top = false,
                    .bottom = !next_in_script,
                });
            }
            switch (line.kind) {
                .work,
                .turn_fold,
                .tool,
                .rule,
                .section,
                .nested,
                .script_reason,
                .script_code,
                .output_bar,
                .section_rest,
                => row_box = row_box.items_center(),
                else => {},
            }
            const row_tree = try row_open.begin_and_close(ctx, row_box);
            if (line.kind == .work or line.kind == .turn_fold) {
                if (view.fold_target_count < FOLD_TARGETS_MAX) {
                    view.fold_targets[view.fold_target_count] = .{
                        .id = row_id,
                        .row = line.row,
                        .kind = if (line.kind == .turn_fold) .turn_fold else .work,
                    };
                    view.fold_target_count += 1;
                } else {
                    view.fold_targets_overflow = true;
                }
            }
            const row_hot = if (!cells and (line.kind == .tool or line.kind == .turn_fold)) hot: {
                const target = ctx.target_of(row_id) orelse break :hot false;
                break :hot ctx.hovered(target);
            } else false;
            if (!cells and View.shiftable(line)) {
                const lead = lead_width(ctx, line, row);
                const part_text = clip(view_part_of(view, line, row));
                const bytes: f32 = @floatFromInt(part_text.len);
                if (lead + bytes * mono_column > width and wide_lines < WIDE_LINES_MAX) {
                    // The sideways wheel shows the rest of this line, to its own end.
                    const text_width = ctx.text_size(block_role(line.kind), part_text).width;
                    const shift_px = if (view.shifted(line)) view.shift_px else 0;
                    ctx.record_scroll(.{
                        .id = row_id,
                        .wheel_id = .none,
                        .can_left = shift_px > 0,
                        .can_right = lead + text_width - width > shift_px,
                    });
                    wide_lines += 1;
                }
                if (sideways != 0) if (ctx.target_of(row_id)) |target| {
                    if (ctx.hovered(target)) wheel_row = line.row;
                };
            }
            if (script != null and view.open.isSet(script.?)) {
                if (ctx.target_of(row_id)) |area| view.extend_script_area(ctx, script.?, area);
            }
            try draw_line(
                view,
                gpa,
                ctx,
                timeline,
                line,
                row,
                options,
                row_hot,
                row_id,
                if (view.shifted(line)) shift_width else 0,
                thought_time(timeline, line.row),
            );
            row_tree.end(ctx);
            break :body b;
        };
        if (reply) |group| {
            const card_next = index + 1 < end and view.line_at(index + 1).kind == .card_head;
            const row_end = index + 1 == view.line_starts.items[line.row + 1] or card_next;
            if (row_end and tail.action > 0) {
                try message_footer(
                    view,
                    timeline,
                    ctx,
                    row,
                    group,
                    tail.action,
                    options.tz_offset_s,
                    options.session,
                );
            }
            if (row_end or index + 1 == end) {
                reply_body.?.end(ctx);
                reply_body = null;
                reply = null;
            }
        } else {
            try vertical_gap(ctx, @src(), index, tail.action);
        }
        const fence = !cells and (line.kind == .code or line.kind == .language);
        const out_box = !cells and (line.kind == .output or line.kind == .no_output);
        const padding = if (fence or out_box) fence_bottom(view, ctx, index) else 0;
        var images_height: f32 = 0;
        if (!cells and line.kind == .user_fold) {
            if (UserImages.of(options)) |images| {
                images_height = view.user_images_height(line.row);
                if (images_height > 0) {
                    try draw_user_images(gpa, ctx, images, row, view.wrap_width, images_height);
                }
            }
        }
        try vertical_gap(ctx, @src(), index, tail.after - padding - images_height);
    }
    if (running and window.end > end) {
        const since = view.working_since_ms.?;
        const elapsed = ctx.now_ms -| since;
        if (view.retry_seen != timeline.retry_rev) {
            view.retry_seen = timeline.retry_rev;
            view.retry_until_ms = if (timeline.retry) |r| ctx.now_ms +| r.delay_ms else null;
        }
        if (timeline.retry == null) view.retry_until_ms = null;
        var buffer: [128]u8 = undefined;
        var clock_bytes: [CLOCK_BYTES_MAX]u8 = undefined;
        var left_bytes: [CLOCK_BYTES_MAX]u8 = undefined;
        const retry_left: u64 = if (view.retry_until_ms) |until| until -| ctx.now_ms else 0;
        const caption = if (timeline.running_compactions > 0)
            "Compacting context"
        else if (options.stopping)
            std.mem.print(&buffer, "Working for {s} · Stopping…", .{
                clock(&clock_bytes, elapsed / 1000),
            }) catch unreachable
        else if (retry_left > 0) caption: {
            // reference: src/gui/app_working.odin:27-30 (the wait counts down; the line
            // wakes on its next second)
            const r = timeline.retry.?;
            ctx.wake_at(ctx.now_ms +| (retry_left % 1000 + 1), @src());
            break :caption std.mem.print(
                &buffer,
                "Working for {s} · Retrying in {s} (attempt {d} of {d})",
                .{
                    clock(&clock_bytes, elapsed / 1000),
                    clock(&left_bytes, (retry_left + 999) / 1000),
                    r.attempt,
                    r.max,
                },
            ) catch unreachable;
        } else std.mem.print(&buffer, "Working for {s}", .{
            clock(&clock_bytes, elapsed / 1000),
        }) catch unreachable;
        if (cells) {
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, elements.text(caption).text_color(.muted).whitespace_nowrap());
        } else {
            const step = titan.anim_step(ctx, @src());
            // The row is as high as the one-line label, so the dot centers on the text line.
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, div().gap(.sm).items_center()
                .child(working_dot(ctx, step))
                .child(kit.ShimmerLabel.new(caption, live_sweep(ctx, step))));
        }
        ctx.wake_at(ctx.now_ms +| (1000 - elapsed % 1000), @src());
    }
    if (shifted_rows) |content| content.end(ctx);
    if (window.end < count) {
        if (!cells) {
            if (ctx.box_of(outer)) |area_box| {
                const remaining_px = @as(f32, @floatFromInt(count - window.end)) * ctx.metrics.line;
                try draw_bottom_fade(ctx, area_box, remaining_px);
            }
        }
        if (try scroll_to_end(view, ctx, options.queued)) {
            view.cursor = null;
            view.unseen_at = null;
            if (options.session) |sid| {
                if (sid.len > 0) try view.record_session_seen(gpa, timeline, sid, rows_now);
            }
            view.follow_requested = true;
            ctx.refresh(@src());
        }
    }
    view.close_script_area(ctx);
    if (view.hot_script_next != view.hot_script) {
        view.hot_script = view.hot_script_next;
        ctx.refresh(@src());
    }
    view.hot_script_next = null;
    if (sideways != 0) {
        if (wheel_row) |row| view.wheel_to(row);
        view.wheel_sideways(ctx, sideways);
    }
    // A drag held past an edge scrolls on with no new motion, until the list ends.
    const edge = view.selection.edge;
    if ((edge < 0 and window.first > 0) or (edge > 0 and window.end < count)) {
        ctx.refresh(@src());
    }
    titan.scroll.scroll_list_end(ctx);
    if (!cells and window.vbar.needs_scrollbar()) {
        view.selection.add_skip(vbar_id);
        if (ctx.box_of(outer)) |area_box| {
            if (ctx.box_of(window.id)) |list_box| {
                try titan.scroll.VerticalBar.draw_in(
                    ctx,
                    vbar_id,
                    "",
                    area_box,
                    list_box.y - area_box.y,
                    list_box.height,
                    window.vbar,
                );
            } else ctx.refresh(@src());
        } else ctx.refresh(@src());
    }
    if (!cells) {
        const area = if (ctx.target_of(outer)) |target| target.box else null;
        const list = if (ctx.target_of(window.id)) |target| target.box else null;
        if (area != null and list != null and message_count > 0) {
            const top_line = @min(window.first, message_count - 1);
            const last_line = if (end > window.first) end - 1 else message_count - 1;
            const picked = try timeline_rail.draw(&view.rail, gpa, ctx, .{
                .timeline = timeline,
                .area = area.?,
                .left = list.?.x,
                .first_row = view.line_at(top_line).row,
                .last_row = view.line_at(last_line).row,
                .hidden = options.rail_hidden,
            });
            if (picked) |row| {
                view.rail_go = row;
                ctx.refresh(@src());
            }
        } else view.rail.reset();
    } else view.rail.reset();
    if (!vbar_changed and (!view.restore_top or rows_now != 0)) {
        view.last_first = window.first;
        view.restore_top = false;
        view.restore_anchor = false;
        if (rows_now > 0 and message_count > 0) {
            const top_line = @min(window.first, message_count - 1);
            const top_row = view.row_of_line(top_line);
            const row_start = view.line_starts.items[top_row];
            view.scroll_anchor = View.anchor_at(timeline, top_row);
            view.scroll_anchor.line_offset = top_line -| row_start;
            view.scroll_anchor.row_lines = view.line_starts.items[top_row + 1] -| row_start;
            view.scroll_anchor.wrap_width = view.wrap_width;
            view.scroll_anchor.top_px = top_px;
            view.scroll_anchor.follow_tail = at_tail and !view.away;
        }
    }
    // The first line came into view, or the first calls have no script card: the page before the
    // first row comes in a later frame.
    const at_top = (window.first == 0 or timeline.first_script_missing()) and
        !view.has_stale_width();
    if (view.seek != null) {
        // `seek_anchor` asks for the pages and counts the retries.
    } else if (at_top and timeline.history_cursor() != null) {
        if (!view.at_top) {
            view.clear_older_retry();
            view.older_wanted = true;
        } else if (view.older_retry_delay_ms > 0) {
            if (view.older_retry_ready(ctx)) view.older_wanted = true;
        }
    } else {
        view.clear_older_retry();
    }
    view.at_top = at_top;
    view.last_list = window.id;
    view.last_outer = outer;
    if (view.has_stale_width() and !width_changed) {
        ctx.refresh(@src());
    }
    if (!cells and !view.ctx_menu.open and view.selection.is_citable(sources)) {
        if (ctx.target_of(window.id)) |target| {
            try draw_selection_toolbar(view, timeline, ctx, target.box, options.voice);
        }
    }
    if (ctx.target_of(window.id)) |target| {
        list_press(view, ctx, timeline, target, window.first, .rows);
        if (!cells and view.selected != null) {
            for (ctx.frame_events()) |*event| {
                if (event.handled) continue;
                const mouse = switch (event.data) {
                    .mouse => |m| m,
                    else => continue,
                };
                if (mouse.button != .right or mouse.action != .press) continue;
                if (ctx.match(event, target, @src()) != .yes) continue;
                ctx.handle(event, @src());
                view.ctx_menu.open_selection(false, mouse.position);
                ctx.refresh(@src());
            }
        }
    }
    if (!cells) {
        var menu_items: [ctx_menu.ROWS_MAX]ctx_menu.MenuItem = undefined;
        const items: []const ctx_menu.MenuItem = switch (view.ctx_menu.kind) {
            .selection => view.ctx_menu.selection_rows(&menu_items),
            .image => ctx_menu.CtxMenu.image_rows(.{}, &menu_items),
            else => &.{},
        };
        const chosen = try view.ctx_menu.show(ctx, items, options.has_dialog);
        if (chosen) |action| switch (action) {
            .copy_selection => {
                _ = try view.selection.copy_selected(ctx, sources, .plain);
            },
            .open_image_panel => {
                if (view.ctx_menu.path().len > 0) view.request_open_image(view.ctx_menu.path());
            },
            else => {},
        };
    }
    if (!cells) try view.inline_diff_sel.draw_overlay(ctx);
}

/// Floating icon toolbar shown by an assistant-message selection end inside `list`:
/// Cite, Reply, and (when voice is idle) Reply with voice.
fn draw_selection_toolbar(
    view: *View,
    timeline: *const Timeline,
    ctx: *Context,
    list: titan.metrics.Rect,
    voice: prompt_footer.Voice,
) Error!void {
    const sources = view.selection_sources(timeline);
    const end_b = view.selection.end_box(ctx, sources) orelse return;
    const fits = view.selection.cite_fits(sources, ctx_menu.CITE_MAX);
    const show_voice = voice == .idle;
    const pad_y = ctx.metrics.gap(.toolbar_pad);
    const inset = ctx.metrics.gap(.sm);
    const side = ctx.metrics.control_height(.default);
    const pad: f32 = @floatFromInt(ctx.metrics.space(.menu_hover_inset) +
        ctx.metrics.border(.thin));
    const btn_gap = ctx.metrics.gap(.xs);
    const count: f32 = if (show_voice) 3 else 2;
    const width = count * side + (count - 1) * btn_gap + 2 * pad;
    const height = side + 2 * pad;
    const x = std.math.clamp(
        end_b.x - width / 2,
        list.x + inset,
        @max(list.x + inset, list.x + list.width - width - inset),
    );
    var y = end_b.y + end_b.height + pad_y;
    const above = y + height > list.y + list.height;
    if (above) y = end_b.y - pad_y - height;
    const bar_id = try titan.Overlay.new()
        .layer(.menu)
        .origin(.{ .x = x, .y = y })
        .occlusion(.except_scroll)
        .shadow(true)
        .card(.{
            .tag = "selection_toolbar",
            .direction = .row,
            .padding = .menu_hover_inset,
            .gap = .xs,
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .card,
            .align_y = .center,
        })
        .begin(ctx, @src());
    defer titan.Overlay.end(ctx);
    view.selection.add_skip(bar_id);
    const tip_side: titan.tooltip.Side = if (above) .above else .below;

    const cite_id = try ctx.make_id(@src(), .none);
    view.selection.add_skip(cite_id);
    const cite_hit = try kit.IconButton.draw(ctx, cite_id, .message_square, .{
        .tag = "selection_cite",
        .accessible_label = "Cite",
        .size = .default,
        .radius = .inner,
        .tooltip_text = if (fits) "Cite" else "Shorten selection",
        .tooltip_options = .{ .side = tip_side },
        .tab = false,
        .disabled = !fits,
    });

    const reply_id = try ctx.make_id(@src(), .none);
    view.selection.add_skip(reply_id);
    const reply_hit = try kit.IconButton.draw(ctx, reply_id, .corner_down_right, .{
        .tag = "selection_reply",
        .accessible_label = "Reply",
        .size = .default,
        .radius = .inner,
        .tooltip_text = if (fits) "Reply" else "Shorten selection",
        .tooltip_options = .{ .side = tip_side },
        .tab = false,
        .disabled = !fits,
    });

    var voice_fired = false;
    if (show_voice) {
        const voice_id = try ctx.make_id(@src(), .none);
        view.selection.add_skip(voice_id);
        const voice_hit = try kit.IconButton.draw(ctx, voice_id, .mic, .{
            .tag = "selection_reply_voice",
            .accessible_label = "Reply with voice",
            .size = .default,
            .radius = .inner,
            .tooltip_text = if (fits) "Reply with voice" else "Shorten selection",
            .tooltip_options = .{ .side = tip_side },
            .tab = false,
            .disabled = !fits,
        });
        voice_fired = voice_hit.fired();
    }

    const chosen: ?View.CiteAction = if (cite_hit.fired())
        .cite
    else if (reply_hit.fired())
        .reply
    else if (voice_fired)
        .reply_voice
    else
        null;
    if (chosen) |action| {
        var w: std.Io.Writer = .fixed(&view.cite_bytes);
        if (view.selection.write_cite_body(sources, &w) catch false) {
            const cited = w.buffered();
            view.cite_len = @intCast(cited.len);
            view.cite_action = action;
            if (view.selection.anchor) |a| {
                const b = view.selection.end orelse a;
                record_cite_source(view, cited, @min(@backingInt(a.row), @backingInt(b.row)));
            }
        }
        view.selection.clear(ctx);
        ctx.refresh(@src());
    }
}

fn home_dir() []const u8 {
    if (!builtin.link_libc) return "";
    const raw = std.c.getenv("HOME") orelse return "";
    return std.mem.span(raw);
}

fn latest_timestamp_s(timeline: *const Timeline, count: u32) i64 {
    var i = count;
    while (i > 0) {
        i -= 1;
        if (timeline.row(i).at_s) |ts| return ts;
    }
    return 0;
}

fn format_timeline_unseen(
    buf: *[160]u8,
    timeline: *const Timeline,
    from_row: usize,
    since_s: i64,
) []const u8 {
    const total = timeline.row_count();
    var turns: u32 = 0;
    // reference: src/gui/app_unseen.odin:96 (the files and failures of tool_group_summary)
    var summary: tool_row.GroupSummary = .{};
    var i: usize = from_row;
    while (i < total) : (i += 1) {
        const r = timeline.row(@intCast(i));
        const failed = r.state == .failed;
        switch (r.kind) {
            .user_message => if (!r.automatic) {
                turns += 1;
            },
            .tool_call => summary.add(r.title, r.subject, failed),
            .command => summary.add("bash", r.title, failed),
            .file_change => summary.add("edit", r.title, failed),
            else => {},
        }
    }
    const files = summary.files();
    const failed = summary.failed;
    const ts = if (since_s > 0) since_s else if (from_row < total)
        (timeline.row(@intCast(from_row)).at_s orelse 0)
    else
        0;
    return timeline_layout.format_unseen_label(buf, ts, @max(turns, 1), files, failed);
}

// reference: src/gui/app_unseen.odin:96-101 (the divider counts tool_group_summary's files:
// each edited file once, a failed edit not)
test "timeline unseen: the seen sessions stay within SESSION_SEEN_MAX; the least recent goes" {
    const gpa = std.testing.allocator;
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    var view: View = .{};
    defer view.deinit(gpa);
    var buffer: [32]u8 = undefined;
    try view.record_session_seen(gpa, &timeline, "first", 0);
    for (0..SESSION_SEEN_MAX) |index| {
        const sid = try std.mem.print(&buffer, "s_{d}", .{index});
        try view.record_session_seen(gpa, &timeline, sid, 0);
        // The first session is seen again: it stays.
        if (index == 1) try view.record_session_seen(gpa, &timeline, "first", 0);
    }
    try std.testing.expectEqual(SESSION_SEEN_MAX, view.session_seen.items.len);
    try std.testing.expect(view.find_session_seen("first") != null);
    try std.testing.expect(view.find_session_seen("s_0") == null);
    try std.testing.expect(view.find_session_seen("s_1") != null);
    const last = try std.mem.print(&buffer, "s_{d}", .{SESSION_SEEN_MAX - 1});
    try std.testing.expect(view.find_session_seen(last) != null);
}

test "timeline view: code scrolls stay within CODE_SCROLLS_MAX; scrolled and drawn ones stay" {
    const gpa = std.testing.allocator;
    var view: View = .{};
    defer view.deinit(gpa);
    const scrolled_key: BlockKey = .{ .row = 0, .start = 0 };
    (try view.code_scroll(gpa, scrolled_key)).offset = 40;
    for (1..CODE_SCROLLS_MAX + 40) |row| {
        // Each block is drawn in its own frame.
        view.frame_cache_mark = view.cache_clock +| 1;
        _ = try view.code_scroll(gpa, .{ .row = @intCast(row), .start = 0 });
        try std.testing.expect(view.code_scrolls.count() <= CODE_SCROLLS_MAX);
    }
    try std.testing.expectEqual(40, view.code_scrolls.get(scrolled_key).?.scroll.offset);
    const last: BlockKey = .{ .row = CODE_SCROLLS_MAX + 39, .start = 0 };
    try std.testing.expect(view.code_scrolls.contains(last));
}

test "timeline unseen: the divider counts each edited file once" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const json = "{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1},\"items\":[" ++
        "{\"id\":\"u\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"go\"}}," ++
        "{\"id\":\"e1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
        "\"data\":{\"tool\":\"edit\",\"args\":{\"path\":\"a.go\"}}}," ++
        "{\"id\":\"e2\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
        "\"data\":{\"tool\":\"edit\",\"args\":{\"path\":\"a.go\"}}}," ++
        "{\"id\":\"e3\",\"kind\":\"tool_call\",\"status\":\"failed\"," ++
        "\"data\":{\"tool\":\"edit\",\"args\":{\"path\":\"b.go\"}}}]}";
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(), json, .{
        .ignore_unknown_fields = true,
    });
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try timeline.load(arena.allocator(), snapshot);
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings(
        "New since last view — 1 turn · 1 file changed · 1 failed",
        format_timeline_unseen(&buf, &timeline, 0, 0),
    );
}

test "timeline TurnSelCache: overflow rejects caching and reset forces L3 miss" {
    const testing = std.testing;
    const gpa = testing.allocator;

    // Overflowing RUNS_CAP / 2 returns false and evicts any prior slot for the same id.
    var cache: TurnSelCache = .{};
    const id_a = titan.id.make(.none, @src(), .{ .number = 1 });
    var small_runs: [2]Selection.Run = .{
        .{ .box = id_a, .start = .{ .row = .of(0), .revision = 1, .byte = 0 }, .end = 3 },
        .{ .box = id_a, .start = .{ .row = .of(0), .revision = 1, .byte = 3 }, .end = 6 },
    };
    try testing.expect(cache.record(id_a, 10, &small_runs, &.{}));
    try testing.expect(cache.find(id_a, 10) != null);
    var big_runs: [TurnSelCache.RUNS_CAP / 2 + 1]Selection.Run = undefined;
    @memset(&big_runs, small_runs[0]);
    try testing.expect(!cache.record(id_a, 11, &big_runs, &.{}));
    try testing.expect(cache.find(id_a, 10) == null);
    try testing.expect(cache.find(id_a, 11) == null);

    // End-to-end: after warming a turn in L3, clearing TurnSelCache must still populate runs.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const json = "{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":2},\"items\":[" ++
        "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"hello cached turn\"}}," ++
        "{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"answer line for selection cache\"}}]}";
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(), json, .{
        .ignore_unknown_fields = true,
    });
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try timeline.load(arena.allocator(), snapshot);

    var view: View = .{};
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 500 }, 1));
    defer t.deinit();

    const Harness = struct {
        view: *View,
        timeline: *const Timeline,
        pub fn run(h: *@This(), c: *Context) Error!void {
            _ = try draw(h.view, gpa, h.timeline, c, .{
                .lines = 25,
                .focused = true,
                .open = true,
                .width = c.metrics.size.width,
            });
        }
    };
    var h: Harness = .{ .view = &view, .timeline = &timeline };
    // Warm L3 cache over 3 frames so turns are recorded and hitting.
    _ = try t.settle(ctx, &h);
    _ = try t.settle(ctx, &h);
    _ = try t.settle(ctx, &h);
    const warm_runs = view.selection.count;
    try testing.expect(warm_runs > 0);
    try testing.expect(ctx.subtree_cache_stats().frame_hits > 0);

    // Simulate TurnSelCache ring churn / eviction while L3 still retains the cached turns.
    view.turn_sel_cache.reset();
    _ = try t.settle(ctx, &h);
    try testing.expectEqual(warm_runs, view.selection.count);
}

/// Left presses on drawn `.work` and `.turn_fold` rows (in the last layout) toggle them directly
/// against their laid-out boxes, avoiding band-sum drift from quotes, cards, or truncated bubbles.
fn fold_press(view: *View, ctx: *Context, list_target: titan.context.Target) void {
    const targets = view.fold_targets[0..view.fold_target_count];
    if (targets.len == 0) return;
    for (ctx.frame_events()) |*event| {
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left or mouse.action != .press) continue;
        if (ctx.match(event, list_target, @src()) != .yes) continue;
        for (targets) |entry| {
            const row_target = ctx.target_of(entry.id) orelse continue;
            if (ctx.match(event, row_target, @src()) != .yes) continue;
            const valid = switch (entry.kind) {
                .turn_fold => entry.row < view.folds.items.len and
                    view.folds.items[entry.row].head,
                .work => entry.row < view.rows.items.len and
                    view.rows.items[entry.row].group.get() == entry.row,
            };
            if (!valid) continue;
            ctx.handle(event, @src());
            const was_following = ctx.metrics.unit == .pixel and view.cursor == null;
            switch (entry.kind) {
                .turn_fold => view.toggle_turn_fold(entry.row),
                .work => view.toggle_group(entry.row),
            }
            if (was_following) view.cursor = null;
            ctx.refresh(@src());
            break;
        }
    }
}

/// A left press on a line of the list (in the last layout) puts the cursor on its row; the
/// second press of a double click opens or closes an openable row.
fn list_press(
    view: *View,
    ctx: *Context,
    timeline: *const Timeline,
    target: titan.context.Target,
    first: u32,
    pass: enum { groups, rows },
) void {
    for (ctx.frame_events()) |*event| {
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left or mouse.action != .press) continue;
        if (ctx.match(event, target, @src()) != .yes) continue;
        var offset = mouse.position.y - target.box.y - view.drawn_origin;
        var index = first;
        while (index < view.line_count()) : (index += 1) {
            const b = band(view, ctx, index);
            if (offset < b.height()) {
                if (offset < b.before or offset >= b.before + b.body) index = view.line_count();
                break;
            }
            offset -= b.height();
        }
        if (index >= view.line_count()) continue;
        const line = view.line_at(index);
        const is_fold = line.kind == .work or line.kind == .turn_fold;
        if (is_fold != (pass == .groups)) continue;
        ctx.handle(event, @src());
        if (line.kind == .blank) continue;
        if (is_fold) {
            const was_following = ctx.metrics.unit == .pixel and view.cursor == null;
            if (line.kind == .turn_fold) {
                view.toggle_turn_fold(line.row);
            } else {
                view.toggle_group(line.row);
            }
            if (was_following) view.cursor = null;
            ctx.refresh(@src());
            continue;
        }
        if (ctx.metrics.unit == .cell or view.cursor != null) view.point(line.row);
        const target_row = timeline.row(line.row);
        const extra_toggle = line.kind == .note and
            (target_row.kind == .compaction or target_row.kind == .@"x-ymir/custom") and
            std.mem.trim(u8, target_row.body, " \t\r\n\x0b\x0c").len > 0;
        // reference: src/gui/app_thinking.odin:21 (a click on a thinking row toggles it)
        const thought_toggle = line.kind == .note and target_row.kind == .reasoning;
        if (line.kind == .more) {
            // The count of a diff's hidden lines shows them; the row stays as it was.
            if (mouse.clicks == 1) {
                view.diff_full.set(line.row);
                view.flags_toggled.set(line.row);
                view.check_from = @min(view.check_from, line.row);
            }
            ctx.refresh(@src());
            continue;
        }
        const header = line.kind == .tool or extra_toggle or thought_toggle;
        const clicks: u8 = if (header) 1 else 2;
        if (mouse.clicks == clicks and openable_row(target_row)) {
            if (line.kind != .note or extra_toggle or thought_toggle) {
                view.press_row(timeline, line.row);
            }
        }
        ctx.refresh(@src());
    }
}

/// Left presses on the chevron of `row` (in the last layout) open or close the row's output;
/// the second press of a double click on it does nothing more.
fn chevron_press(
    view: *View,
    ctx: *Context,
    timeline: *const Timeline,
    chevron: titan.Id,
    row: u32,
) void {
    const target = ctx.target_of(chevron) orelse return;
    for (ctx.frame_events()) |*event| {
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left or mouse.action != .press) continue;
        if (ctx.match(event, target, @src()) != .yes) continue;
        ctx.handle(event, @src());
        if (ctx.metrics.unit == .cell or view.cursor != null) view.point(row);
        if (mouse.clicks == 1) view.press_row(timeline, row);
        ctx.refresh(@src());
    }
}

/// The pill over the bottom of the list while the view is not at its end: an arrow down and
/// "Scroll to end", with " · N queued" while prompts wait. True on a click.
fn scroll_to_end(view: *View, ctx: *Context, queued: u32) Error!bool {
    var buffer: [64]u8 = undefined;
    const text = if (queued > 0)
        std.mem.print(&buffer, "Scroll to end · {d} queued", .{queued}) catch unreachable
    else
        "Scroll to end";
    const pixels = ctx.metrics.unit == .pixel;
    _ = try titan.Overlay.new()
        .placement(.parent_bottom)
        .shadow(false)
        .card(.{ .padding = .none, .padding_bottom = if (pixels) .md else .none })
        .begin(ctx, @src());
    const id = try ctx.make_id(@src(), .none);
    view.selection.add_skip(id);
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    {
        var tree = elements.open(ctx);
        defer tree.close();
        const color: ColorToken = if (hit.hovered) .strong else .muted;
        var pill = div().with_id(id).tag("scroll_to_end").semantic(.button)
            .accessible_label(text)
            .h(if (pixels) .{ .fixed = 28 * ctx.metrics.line / 20 } else .fit)
            .pl(if (pixels) .md else .none).pr(if (pixels) .lg else .none)
            .gap(if (pixels) .sm else .none).items_center()
            .bg(if (hit.hovered) .hover else .surface).border(if (pixels) .thin else .none)
            .border_color(.border).rounded(.pill)
            .child(icon_text(.arrow_down).text_color(color))
            .child(small_text(elements.text(text), color));
        if (pixels) pill = pill.popup_shadow();
        try tree.lower(ctx, pill);
    }
    var tip_buf: [64]u8 = undefined;
    const tip = scroll_to_end_tooltip(&tip_buf, queued);
    try titan.Tooltip.new(id).text(tip).side(.above).show(ctx);
    titan.Overlay.end(ctx);
    return hit.fired();
}

pub fn scroll_to_end_tooltip(buf: []u8, queued: u32) []const u8 {
    if (queued == 0) return "Jump to bottom";
    return std.mem.print(buf, "Jump to bottom ({d} queued)", .{queued}) catch
        "Jump to bottom (queued)";
}

/// Smoothly ramps the bottom fade opacity from 0 at the bottom edge to 1 at 6 lines away.
pub fn bottom_fade_scale(distance_px: f32, line_height: f32) f32 {
    if (distance_px <= 0 or line_height <= 0) return 0;
    const ramp = line_height * 6.0;
    return std.math.clamp(distance_px / ramp, 0.0, 1.0);
}

/// Subtle multi-step bottom gradient fade over the timeline tail when scrolled up.
fn draw_bottom_fade(ctx: *Context, area: titan.metrics.Rect, distance_px: f32) Error!void {
    const opacity = bottom_fade_scale(distance_px, ctx.metrics.line);
    if (opacity <= 0) return;
    const total_h = @min(area.height * 0.25, ctx.metrics.line * 1.8);
    if (total_h <= 1 or area.width <= 0) return;
    const steps: usize = 6;
    const step_h = total_h / @as(f32, @floatFromInt(steps));
    const base_y = area.y + area.height - total_h;
    const base_rgba = ctx.options.theme.rgba(.background);
    var tree = elements.open(ctx);
    defer tree.close();
    for (0..steps) |i| {
        const frac = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(steps));
        var rgba = base_rgba;
        rgba.a = @intFromFloat(@round(frac * frac * 220.0 * opacity));
        try tree.lower(ctx, div().at(@src()).key(i).tag("timeline_bottom_fade")
            .anchored().left(area.x).top(base_y + @as(f32, @floatFromInt(i)) * step_h)
            .w(.{ .fixed = area.width }).h(.{ .fixed = step_h + 0.5 })
            .bg(.background).fill_override(rgba));
    }
}

fn first_word(text: []const u8) []const u8 {
    return text[0 .. std.mem.findAny(u8, text, " \t") orelse text.len];
}

/// Logical pixels: scrolled down to this close to the end, the view follows the end again.
const FOLLOW_NEAR: f32 = 48;

const BlockKey = struct { row: u32, start: u32 };

const fence_icon = kit.Markdown.fence_icon;
/// The bar at the left edge of a failed statement, in logical px.
const FAILED_MARK_W: f32 = 3;
/// The line of a script drops its count, then its time, when it is narrower than this many line
/// heights. The state and the chevron always stay.
const SCRIPT_COUNT_LINES_MIN: f32 = 20;
/// The least height of the title rows of an open script, which have its actions, logical pixels.
const SCRIPT_ACTION_H: f32 = 24;
/// The gap between the title of a script's code and its box, logical pixels.
const SCRIPT_BOX_GAP: f32 = 4;
const SCRIPT_TIME_LINES_MIN: f32 = 14;
const rich = titan.metrics.RichText;

/// The rows a selection drag `edge` past the list scrolls in one frame: half the distance, at
/// most 40 logical px. reference: src/gui/app_select.odin:462-466
fn edge_rows(ctx: *const Context, edge: f32) f32 {
    if (edge == 0 or ctx.metrics.line <= 0) return 0;
    const reach = 40 * rich_scale(ctx);
    return std.math.clamp(edge, -reach, reach) / 2 / ctx.metrics.line;
}

fn rich_scale(ctx: *const Context) f32 {
    return ctx.metrics.line / 20;
}

/// Copy source lines, not the expanded tabs, wrap pieces or language label.
fn fence_body(source: []const u8, start: u32) []const u8 {
    var lines: markdown.Lines = .init(source[start..], true);
    _ = lines.next();
    const from = lines.position;
    var to = from;
    while (lines.next()) |line| {
        if (line.kind != .code) break;
        to = line.start + line.len;
    }
    return source[start..][from..to];
}

test "rich reply: fence copy keeps source tabs and internal line endings" {
    try std.testing.expectEqualStrings(
        "\ta\r\n\tb",
        fence_body("intro\n```go\r\n\ta\r\n\tb\r\n```\nafter", 6),
    );
    try std.testing.expectEqualStrings("", fence_body("```\n```", 0));
    try std.testing.expectEqualStrings("a", fence_body("```\na", 0));
}

fn draw_fence(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    row: RowView,
    revision: u32,
    first: u32,
    end: u32,
    width: f32,
    shift: f32,
    wrap_lines: bool,
    sideways: *f32,
) Error!u32 {
    const initial = view.line_at(first);
    const key: BlockKey = .{ .row = row.index, .start = initial.block_start };
    const scale = rich_scale(ctx);
    const pad_x = rich.FENCE_PAD_X * scale;
    const of_script = initial.input and is_script(row);
    // Scan full fence bounds in `view.cached` (not viewport-clipped `first..end`) so the
    // language header, gutter width, and source line numbers remain invariant during scroll.
    var fence_start = first;
    while (fence_start > 0) {
        const prev = view.line_at(fence_start - 1);
        if ((prev.kind != .language and prev.kind != .code) or
            prev.row != row.index or prev.block_start != key.start) break;
        fence_start -= 1;
    }
    const fence_head = view.line_at(fence_start);
    const has_lang = !of_script and fence_head.kind == .language and
        view_part_of(view, fence_head, row).len > 0;
    var code_line_count: u32 = 0;
    var pre_code_lines: u32 = 0;
    if (has_lang) {
        const total_lines = view.line_count();
        var cscan = fence_start;
        while (cscan < total_lines) : (cscan += 1) {
            const sl = view.line_at(cscan);
            if (cscan != fence_start and (sl.kind != .code or sl.row != row.index or
                sl.block_start != key.start)) break;
            if (sl.kind == .code and sl.piece_start == 0) {
                code_line_count += 1;
                if (cscan < first) pre_code_lines += 1;
            }
        }
    }
    const gutter_w: f32 = if (has_lang and code_line_count > 0)
        kit.Markdown.code_gutter_width(ctx, code_line_count)
    else
        0;
    const left_pad: f32 = if (gutter_w > 0) gutter_w + ctx.metrics.gap(.sm) else pad_x;
    const view_w = @max(width - left_pad - pad_x, 0);
    const cell_w = ctx.text_advance(.mono, " ");
    const wrapped = if (of_script)
        view.out_wraps(row.index, true)
    else
        view.fence_wraps(key, wrap_lines or initial.input);
    const card = try ctx.make_id(@src(), .{ .number = (@as(u64, row.index) << 32) | key.start });
    const script_last = if (of_script) blk: {
        var scan_end = first;
        while (scan_end < end) : (scan_end += 1) {
            const sl = view.line_at(scan_end);
            if (scan_end != first and (sl.kind != .code or sl.row != row.index or
                sl.block_start != key.start)) break;
        }
        if (scan_end >= end) break :blk true;
        const after_ln = view.line_at(scan_end);
        if (after_ln.kind == .blank or after_ln.kind == .work or
            after_ln.kind == .turn_fold) break :blk true;
        break :blk after_ln.row != row.index;
    } else false;
    const cm_scope: ?kit.ScriptCard.Scope = if (of_script)
        try kit.ScriptCard.begin_code_body(
            ctx,
            card,
            width,
            script_card.Phase.of(row).is_failure(),
            script_last,
        )
    else
        null;
    const md_scope: ?kit.Markdown.Scope = if (!of_script)
        try kit.Markdown.begin_fence_card(ctx, card, width)
    else
        null;
    const card_target = ctx.target_of(card);
    const hovered = if (card_target) |target| ctx.hovered(target) else false;
    if (of_script) if (card_target) |target| view.extend_script_area(ctx, row.index, target);
    const bar_id = try ctx.make_id(@src(), .none);
    var scroll: markdown.CodeScroll = .{ .view_width = view_w };
    if (!wrapped) {
        var widest: f32 = 0;
        var scan = first;
        while (scan < end) : (scan += 1) {
            const sl = view.line_at(scan);
            if (scan != first and (sl.kind != .code or sl.row != row.index or
                sl.block_start != key.start)) break;
            if (sl.kind != .code) continue;
            const sp = clip(piece_of(view_part_of(view, sl, row), sl));
            const cols = markdown.tab_fwd(sp, sp.len);
            widest = @max(widest, @as(f32, @floatFromInt(cols)) * cell_w);
        }
        const kept = try view.code_scroll(gpa, key);
        kept.view_width = view_w;
        kept.content_width = widest;
        kept.clamp_offset(kept.offset);
        if (hovered and sideways.* != 0) {
            if (kept.wheel(sideways.* * WHEEL_PX * scale)) ctx.refresh(@src());
            sideways.* = 0;
        }
        if (card_target) |target| drag_sideways_bar(view, ctx, bar_id, target.box, kept);
        record_sideways(ctx, card, kept.*);
        scroll = kept.*;
    }

    const failed: ?lua_format.Range = if (initial.input) blk: {
        const shown = view.lua_displays.getPtr(row.index) orelse break :blk null;
        const form: lua_format.Form =
            if (view.input_source(row) == .display) .formatted else .executed;
        break :blk shown.failed.get(form);
    } else null;
    const mark_w = @min(FAILED_MARK_W * scale, pad_x);
    var i = first;
    while (i < end) : (i += 1) {
        const line = view.line_at(i);
        if (i != first and (line.kind != .code or line.row != row.index or
            line.block_start != key.start)) break;
        const header = line.kind == .language;
        const height = band(view, ctx, i).body;
        const lane = try ctx.make_id(@src(), .{ .number = i });
        if (header) {
            view.selection.add_skip(lane);
            const body = if (initial.input)
                input_of(row)
            else
                fence_body(row.body, key.start);
            const language = if (initial.input)
                input_language(row)
            else
                first_word(view_part_of(view, line, row));
            const copy_key: titan.id.Key = .{ .number = (@as(u64, row.index) << 32) | key.start };
            switch (try kit.Markdown.draw_fence_header(
                ctx,
                lane,
                height,
                pad_x,
                line.fence_icon,
                view_part_of(view, line, row),
                language,
                body,
                hovered,
                wrapped,
                true,
                copy_key,
            )) {
                .none => {},
                .toggle_wrap => {
                    const next = !wrapped;
                    try view.fence_wrap.put(gpa, key, next);
                    if (next) _ = view.code_scrolls.remove(key);
                    view.check_from = @min(view.check_from, row.index);
                    view.rows.items[row.index].fence_changed = true;
                    ctx.refresh(@src());
                },
                .run => {
                    view.request_run(body);
                    ctx.refresh(@src());
                },
            }
            if (!initial.input and std.ascii.eqlIgnoreCase(language, "mermaid") and
                (mermaid.draw(ctx, body, .{}) catch null) != null)
            {
                const toggle_row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                    .key(copy_key.number).w(.grow).pl(.md).pr(.md).pb(.xs)
                    .justify_end().items_center());
                defer toggle_row.end(ctx);
                if (try titan.Button.draw(ctx, @src(), "Show diagram", .{
                    .key = copy_key,
                    .variant = .subtle,
                    .size = .compact,
                    .icon = .eye,
                })) {
                    try view.mermaid_source.put(gpa, key, false);
                    view.check_from = @min(view.check_from, row.index);
                    view.rows.items[row.index].fence_changed = true;
                    ctx.refresh(@src());
                }
            }
            continue;
        }
        // The code of a script has no language line, so its first line owns the top inset.
        const is_top = line.input and i > 0 and
            (view.line_at(i - 1).kind == .section or view.line_at(i - 1).kind == .tool);
        const inset = if (is_top) rich.FENCE_PAD_Y * scale else 0;
        try vertical_gap(ctx, @src(), i, inset);
        var lane_open = elements.open(ctx);
        var lane_box = div().with_id(lane).w(.grow).h(.{ .fixed = height - inset });
        if (gutter_w > 0) lane_box = lane_box.items_center();
        // The failed statement: a fill over the width of the box, and a bar at its left edge, so
        // that color is not the only sign.
        if (failed != null and failed.?.has_line(line.start, line.start + line.len)) {
            const tokens = titan.themes.tokens_of(&ctx.options.theme);
            const bar = div().w(.{ .fixed = mark_w }).h(.grow)
                .bg(.danger).fill_override(tokens.btn_danger_border);
            const fail_tint = titan.themes.mix(tokens.code, tokens.danger, 10);
            lane_box = lane_box.bg(.diff_remove).fill_override(fail_tint)
                .child(bar).child(kit.Gap.w(pad_x - mark_w));
        } else if (gutter_w == 0) {
            lane_box = lane_box.child(kit.Gap.w(pad_x));
        }
        const lane_tree = try lane_open.begin_and_close(ctx, lane_box);
        if (gutter_w > 0) {
            if (line.piece_start == 0) {
                pre_code_lines += 1;
                try kit.Markdown.draw_code_gutter(ctx, pre_code_lines, gutter_w);
            } else {
                try kit.Gap.put_w(ctx, @src(), gutter_w);
            }
            try kit.Gap.put_w(ctx, @src(), ctx.metrics.gap(.sm));
        }
        {
            const piece = clip(piece_of(view_part_of(view, line, row), line));
            const source = line_source(line);
            const marks = view.source_marks(ctx, row, source);
            if (!wrapped) {
                const eff_scroll = scroll.offset + (if (view.shifted(line)) shift else 0);
                const vis = markdown.code_visible_range(piece, eff_scroll, view_w, cell_w);
                const visible = vis.slice(piece);
                if (piece.len > 0) {
                    const line_w = @as(f32, @floatFromInt(markdown.tab_fwd(piece, piece.len))) *
                        cell_w;
                    view.selection.add_run(.{
                        .box = lane,
                        .clip_box = card,
                        .start = .{
                            .row = .of(row.index),
                            .revision = revision,
                            .source = source,
                            .byte = line.start + line.piece_start,
                        },
                        .end = line.start + line.piece_start + @as(u32, @intCast(piece.len)),
                        .role = .mono,
                        .clipped_code = true,
                        .left_inset = left_pad,
                        .scroll_x = eff_scroll,
                        .view_width = view_w,
                        .content_width = line_w,
                    });
                }
                try draw_fence_code(
                    marks,
                    ctx,
                    visible,
                    line.start + line.piece_start + @as(u32, @intCast(vis.start)),
                    code_of(view, line, row),
                    of_script,
                );
            } else {
                const hang = if (line.input and line.continued)
                    input_hang(view_part_of(view, line, row), cell_w, view_w)
                else
                    0;
                if (hang > 0) {
                    var tree = elements.open(ctx);
                    defer tree.close();
                    try tree.lower(ctx, div().w(.{ .fixed = hang }));
                }
                if (piece.len > 0) {
                    view.selection.add_run(.{
                        .box = lane,
                        .start = .{
                            .row = .of(row.index),
                            .revision = revision,
                            .source = source,
                            .byte = line.start + line.piece_start,
                        },
                        .end = line.start + line.piece_start + @as(u32, @intCast(piece.len)),
                        .role = .mono,
                        .left_inset = left_pad + hang,
                    });
                }
                try draw_fence_code(
                    marks,
                    ctx,
                    piece,
                    line.start + line.piece_start,
                    code_of(view, line, row),
                    of_script,
                );
            }
        }
        lane_tree.end(ctx);
    }
    try vertical_gap(ctx, @src(), i, fence_bottom(view, ctx, i - 1));
    if (card_target) |target| {
        if (!wrapped) {
            const band_h = kit.OverlayBar.band_height(ctx);
            const bar_box: ?titan.metrics.Rect = if (target.clip) |clip_rect| blk: {
                const max_bottom = @min(
                    target.box.y + target.box.height,
                    clip_rect.y + clip_rect.height,
                );
                const h = max_bottom - target.box.y;
                if (h < band_h or max_bottom <= clip_rect.y) break :blk null;
                break :blk .{
                    .x = target.box.x,
                    .y = target.box.y,
                    .width = target.box.width,
                    .height = h,
                };
            } else target.box;
            if (bar_box) |box| {
                const bar = overlay(scroll);
                try kit.OverlayBar.draw(ctx, bar_id, "code_hbar", box, hovered, bar);
            }
        }
    }
    if (cm_scope) |s| s.end(ctx) else md_scope.?.end(ctx);
    return i - 1;
}

/// The gap under the last line of a code block or output, inside its card: the bottom pad,
/// which the sideways bar overlays.
fn fence_bottom(view: *const View, ctx: *const Context, index: u32) f32 {
    const scale = rich_scale(ctx);
    return @min(band(view, ctx, index).after, rich.FENCE_PAD_Y * scale);
}

/// Draw a tool's output lines inside one rounded card with inner padding matching the code block
/// above it. reference: src/gui/app_tools.odin:705-741 (`tool_output_block`)
fn draw_output_box(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    timeline: *const Timeline,
    row: RowView,
    first: u32,
    end: u32,
    width: f32,
    draw_options: DrawOptions,
    shift_width: f32,
    sideways: *f32,
) Error!u32 {
    try view.ensure_tool_out(gpa, row);
    const scale = rich_scale(ctx);
    const pad_x = rich.FENCE_PAD_X * scale;
    const pad_y = rich.FENCE_PAD_Y * scale;
    const inner_w = @max(width - 2 * pad_x, 0);
    const first_out = first == 0 or blk: {
        const prev = view.line_at(first - 1);
        break :blk prev.row != row.index or (prev.kind != .output and prev.kind != .no_output);
    };
    const script_out = is_script(row);
    const out_id = try ctx.make_id(@src(), .{ .number = row.index });
    const cm_out_scope: ?kit.ScriptCard.Scope = if (script_out)
        try kit.ScriptCard.begin_output_body(
            ctx,
            out_id,
            width,
            script_card.Phase.of(row).is_failure(),
            true,
        )
    else
        null;
    if (!script_out) {
        _ = try kit.Card.new().key(.{ .number = row.index }).tag("tool_output").variant(.inset)
            .padding(.none).gap(.none).width(.{ .fixed = width }).clip_x(true).begin(ctx, @src());
    }
    const card = ctx.scope.getLast();
    if (script_out and !view.script_raw.isSet(row.index)) {
        const parsed = kit.Fx2Output.parse(row.body);
        if (parsed.has_structure()) {
            var scan_end = first;
            while (scan_end < end) : (scan_end += 1) {
                const ln = view.line_at(scan_end);
                if (scan_end != first and (ln.row != row.index or
                    (ln.kind != .output and ln.kind != .no_output))) break;
            }
            if (ctx.target_of(card)) |target| view.extend_script_area(ctx, row.index, target);
            try kit.Fx2Output.draw(ctx, width, &parsed, rich.MONO_PITCH * scale);
            cm_out_scope.?.end(ctx);
            return scan_end - 1;
        }
    }
    if (first_out) try vertical_gap(ctx, @src(), first, pad_y);
    const revision = timeline.row_revision(row.index);
    const card_target = ctx.target_of(card);
    if (card_target) |target| {
        if (is_script(row)) view.extend_script_area(ctx, row.index, target);
    }
    const card_box: ?titan.metrics.Rect = if (card_target) |target|
        (if (ctx.hovered(target)) target.box else null)
    else
        null;
    const bar_id = try ctx.make_id(@src(), .none);
    const thumb_id = try ctx.make_id(@src(), .none);
    const vertical: ?OutputScroll = if (view.tool_out_full(row.index))
        null
    else if (view.output_scrolls.get(row.index)) |scroll|
        (if (scroll.hidden > 0) scroll else null)
    else
        null;
    if (vertical != null and view.output_box_count < OUTPUT_BOXES_MAX) {
        view.output_boxes[view.output_box_count] = .{
            .id = card,
            .thumb = thumb_id,
            .row = row.index,
            .cache_row = view.row_of_line(first),
        };
        view.selection.add_skip(thumb_id);
        view.output_box_count += 1;
    }
    const sideways_scroll = try output_sideways(view, gpa, ctx, row, first, end, .{
        .view_width = inner_w,
    }, draw_options.wrap_lines);
    if (sideways_scroll) |scroll| {
        if (card_box != null and sideways.* != 0) {
            if (scroll.wheel(sideways.* * WHEEL_PX * scale)) ctx.refresh(@src());
            sideways.* = 0;
        }
        if (card_target) |target| drag_sideways_bar(view, ctx, bar_id, target.box, scroll);
        record_sideways(ctx, card, scroll.*);
    }
    const offset: f32 = if (sideways_scroll) |scroll| scroll.offset else 0;
    // Clip tall output text inside the right padding so unwrapped lines stay clear of output_vbar.
    const pitch = rich.MONO_PITCH * scale;
    const sub_px = if (vertical) |scroll| scroll.sub_px(pitch, ctx.metrics.density) else 0;
    var run_end = first;
    while (run_end < end) : (run_end += 1) {
        const line = view.line_at(run_end);
        if (run_end != first and (line.row != row.index or
            (line.kind != .output and line.kind != .no_output))) break;
    }
    const text_clip_w = @max(0, width - pad_x);
    const text_clip: ?elements.Tree = if (vertical != null) blk: {
        const clip_open = elements.open(ctx);
        const clip_base = div().at(@src()).flex_col()
            .w(.{ .fixed = text_clip_w }).overflow_x_hidden();
        break :blk try clip_open.begin_and_close(ctx, if (sub_px > 0)
            clip_base.h(.{ .fixed = @as(f32, @floatFromInt(run_end - first)) * pitch })
                .overflow_y_hidden().child_offset(0, -sub_px)
        else
            clip_base);
    } else null;
    var i = first;
    while (i < run_end) : (i += 1) {
        const line = view.line_at(i);
        const lane = try ctx.make_id(@src(), .{ .number = i });
        const lane_open = elements.open(ctx);
        const lane_box = div().with_id(lane).w(.grow).h(.{ .fixed = pitch })
            .child(kit.Gap.w(pad_x));
        if (line.kind == .no_output) _ = lane_box.child(elements.text("(no output)")
            .text_role(.mono).text_color(.faint_text).whitespace_nowrap());
        const lane_tree = try lane_open.begin_and_close(ctx, lane_box);
        if (line.kind != .no_output) {
            try draw_output_content(
                view,
                gpa,
                ctx,
                line,
                row,
                draw_options,
                revision,
                offset + if (view.shifted(line)) shift_width else 0,
                inner_w,
            );
        }
        lane_tree.end(ctx);
    }
    if (sub_px > 0) {
        const at_box_end = run_end >= view.line_count() or blk: {
            const next = view.line_at(run_end);
            break :blk next.row != row.index or
                (next.kind != .output and next.kind != .no_output);
        };
        if (at_box_end) {
            if (vertical.?.peek) |peek_line| {
                const lane = try ctx.make_id(@src(), .{ .number = OUTPUT_SCROLL_START });
                const lane_open = elements.open(ctx);
                const lane_box = div().with_id(lane).w(.grow).h(.{ .fixed = pitch })
                    .child(kit.Gap.w(pad_x));
                const lane_tree = try lane_open.begin_and_close(ctx, lane_box);
                try draw_output_content(
                    view,
                    gpa,
                    ctx,
                    peek_line,
                    row,
                    draw_options,
                    revision,
                    offset + if (view.shifted(peek_line)) shift_width else 0,
                    inner_w,
                );
                lane_tree.end(ctx);
            }
        }
    }
    if (text_clip) |tree| tree.end(ctx);
    const bottom_gap = fence_bottom(view, ctx, i - 1);
    try vertical_gap(ctx, @src(), i, bottom_gap);
    if (card_target) |target| {
        const top_gap: f32 = if (first_out) @max(0, pad_y) else 0;
        const card_height = top_gap +
            @as(f32, @floatFromInt(i - first)) * rich.MONO_PITCH * scale +
            @max(0, bottom_gap);
        const clipped_height: f32 = if (target.clip) |clip_rect|
            @max(0, @min(target.box.y + card_height, clip_rect.y + clip_rect.height) - target.box.y)
        else
            card_height;
        const bar_box: titan.metrics.Rect = .{
            .x = target.box.x,
            .y = target.box.y,
            .width = width,
            .height = clipped_height,
        };
        const band_h = kit.OverlayBar.band_height(ctx);
        const has_hbar = sideways_scroll != null and overlay(sideways_scroll.?.*).view_width > 0 and
            overlay(sideways_scroll.?.*).content_width > overlay(sideways_scroll.?.*).view_width;
        const vbar_reserve: f32 = if (vertical != null)
            titan.scroll.VerticalBar.gutter_width(ctx)
        else
            0;
        if (card_box != null or ctx.capture == thumb_id) {
            if (vertical) |scroll| {
                const vbar_box: titan.metrics.Rect = .{
                    .x = bar_box.x,
                    .y = bar_box.y,
                    .width = bar_box.width,
                    .height = @max(0, bar_box.height - if (has_hbar) band_h else 0),
                };
                try output_vertical_bar(ctx, thumb_id, vbar_box, scroll, scale);
            }
        }
        if (sideways_scroll) |scroll| {
            if (bar_box.height >= band_h) {
                const hbar_box: titan.metrics.Rect = .{
                    .x = bar_box.x,
                    .y = bar_box.y,
                    .width = @max(0, bar_box.width - vbar_reserve),
                    .height = bar_box.height,
                };
                const shown = card_box != null;
                const bar = overlay(scroll.*);
                try kit.OverlayBar.draw(ctx, bar_id, "output_hbar", hbar_box, shown, bar);
            }
        }
    }
    if (cm_out_scope) |s| s.end(ctx) else kit.Card.end(ctx);
    return i - 1;
}

/// Language extension badge label (`zig`, `lua`, `ts`, `zon`, ...) from a file path.
fn inline_diff_lang(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (ext.len <= 1 or ext.len > 9) return "";
    return ext[1..];
}

const HunkStart = struct { old: u32 = 1, new: u32 = 1 };

/// Parses the starting old/new line numbers from a unified diff hunk header `@@ -a,b +c,d @@`.
fn parse_hunk_lines(hunk: []const u8) HunkStart {
    var old_ln: u32 = 1;
    var new_ln: u32 = 1;
    if (std.mem.findScalar(u8, hunk, '-')) |minus_at| {
        const after = hunk[minus_at + 1 ..];
        var n: usize = 0;
        while (n < after.len and std.ascii.isDigit(after[n])) : (n += 1) {}
        if (n > 0) old_ln = std.fmt.parseInt(u32, after[0..n], 10) catch 1;
    }
    if (std.mem.findScalar(u8, hunk, '+')) |plus_at| {
        const after = hunk[plus_at + 1 ..];
        var n: usize = 0;
        while (n < after.len and std.ascii.isDigit(after[n])) : (n += 1) {}
        if (n > 0) new_ln = std.fmt.parseInt(u32, after[0..n], 10) catch 1;
    }
    return .{ .old = old_ln, .new = new_ln };
}

/// Draws a contiguous run of patch lines inside a Workbench v2 rounded `.cm-inline-diff` card
/// with `[lang]` badge, `@@ hunk` header, `Open in Diff ↗` button, and numbered red/green rows.
fn draw_inline_diff_box(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    timeline: *const Timeline,
    diff: ?*DiffView,
    row: RowView,
    first: u32,
    end: u32,
    width: f32,
) Error!u32 {
    var run_end = first;
    while (run_end < end) : (run_end += 1) {
        const ln = view.line_at(run_end);
        if (ln.row != row.index or !ln.patch) break;
        switch (ln.kind) {
            .bulk_diff_bar, .patch_path, .diff_meta, .diff_add, .diff_remove, .diff_context, .more => {},
            else => break,
        }
    }
    const parent_script = if (is_script(row)) row.index else script_of(timeline, row);
    const in_script = parent_script != null;
    const script_fail = if (parent_script) |s|
        script_card.Phase.of(timeline.row(s)).is_failure()
    else
        false;
    const next_in_script = if (in_script and run_end < end) blk: {
        const next_ln = view.line_at(run_end);
        if (next_ln.kind == .blank or next_ln.kind == .work or next_ln.kind == .turn_fold) {
            break :blk false;
        }
        const next_row = timeline.row(next_ln.row);
        const next_sc = if (is_script(next_row)) next_ln.row else script_of(timeline, next_row);
        break :blk next_sc != null and next_sc.? == parent_script.?;
    } else false;

    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const diff_key: u32 = row.index;
    const row_base: u32 = if (row.index < view.line_starts.items.len)
        view.line_starts.items[row.index]
    else
        0;
    const diff_open = view.open.isSet(row.index) or view.diff_full.isSet(row.index);
    const is_bulk = ctx.metrics.unit == .pixel and patch_file_count(row.patch) >= 2 and
        (diff_open or patch_file_count(row.patch) >= 3);

    if (view.inline_diff_sel.dragging and !ctx.pointer_down) {
        view.inline_diff_sel.end_drag();
    }
    const drag_pt: ?titan.metrics.Point = if (view.inline_diff_sel.dragging and
        view.inline_diff_sel.diff_key == diff_key)
        ctx.pointer_any()
    else
        null;

    const outer_open = elements.open(ctx);
    var outer = div().at(@src()).key(diff_key).flex_col().w(.{ .fixed = width });
    if (in_script) {
        const b_tok: ColorToken = if (script_fail) .danger else .border;
        const b_rgba = if (script_fail)
            titan.themes.mix(tokens.border, tokens.danger, 30)
        else
            tokens.border;
        outer = outer.bg(.surface).fill_override(tokens.surface).px(.md)
            .border(.thin).border_color(b_tok).border_override(b_rgba)
            .border_sides(.{
                .top = false,
                .left = true,
                .right = true,
                .bottom = !next_in_script,
            }).overlay_border();
    }
    const outer_scope = try outer_open.begin_and_close(ctx, outer);
    defer outer_scope.end(ctx);

    const inset_px = if (in_script) @as(f32, @floatFromInt(ctx.metrics.space(.md) * 2)) else 0;
    const card_w = @max(1, width - inset_px);
    const diff_id = try ctx.make_id(@src(), .{ .number = diff_key });
    const diff_scope = if (is_bulk)
        try kit.ScriptCard.begin_bulk_diffs(ctx, diff_id, card_w)
    else
        try kit.ScriptCard.begin_inline_diff(ctx, diff_id, card_w);
    defer diff_scope.end(ctx);

    // Recover active file path & hunk line numbers from lines scrolled above `first` within `row`.
    const patch_first = first_patch_path(row.patch);
    var file_path: []const u8 = if (patch_first.len > 0) patch_first else first_line(row.subject);
    var hunk_title: []const u8 = "";
    var old_ln: u32 = 1;
    var new_ln: u32 = 1;
    {
        var back = first;
        var scan_start = first;
        while (back > 0) {
            const pl = view.line_at(back - 1);
            if (pl.row != row.index or !pl.patch) break;
            back -= 1;
            scan_start = back;
        }
        var pre = scan_start;
        while (pre < first) : (pre += 1) {
            const pl = view.line_at(pre);
            const pt = clip(view_part_of(view, pl, row));
            switch (pl.kind) {
                .patch_path => {
                    file_path = pt;
                    hunk_title = "";
                },
                .diff_meta => if (std.mem.startsWith(u8, pt, "@@")) {
                    hunk_title = pt;
                    const parsed = parse_hunk_lines(pt);
                    old_ln = parsed.old;
                    new_ln = parsed.new;
                },
                .diff_remove => old_ln += 1,
                .diff_add => new_ln += 1,
                .diff_context => {
                    old_ln += 1;
                    new_ln += 1;
                },
                else => {},
            }
        }
    }

    var hdr_end = first;
    if (!is_bulk) {
        while (hdr_end < run_end) : (hdr_end += 1) {
            const ln = view.line_at(hdr_end);
            const txt = clip(view_part_of(view, ln, row));
            if (ln.kind == .patch_path) {
                file_path = txt;
                continue;
            }
            if (ln.kind == .diff_meta and std.mem.startsWith(u8, txt, "@@")) {
                hunk_title = txt;
                const parsed = parse_hunk_lines(txt);
                old_ln = parsed.old;
                new_ln = parsed.new;
                hdr_end += 1;
                break;
            }
            break;
        }

        // Single-file header bar: [lang] @@ hunk / path     Open in Diff ↗
        if (hdr_end > first) {
            var hdr_h: f32 = 0;
            var h_idx = first;
            while (h_idx < hdr_end) : (h_idx += 1) {
                hdr_h += band(view, ctx, h_idx).body;
            }
            const hdr_open = elements.open(ctx);
            const hdr_scope = try hdr_open.begin_and_close(
                ctx,
                div().at(@src()).key(diff_key).flex_row().w(.grow).h(.{ .fixed = hdr_h })
                    .px(.sm).gap(.sm).items_center()
                    .bg(.bubble).fill_override(tokens.surface_2)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .border_sides(.{ .top = false, .left = false, .right = false, .bottom = true })
                    .overlay_border(),
            );
            defer hdr_scope.end(ctx);

            const lang = inline_diff_lang(file_path);
            if (lang.len > 0) try kit.ScriptCard.draw_lang_badge(ctx, lang);
            const caption = if (hunk_title.len > 0) hunk_title else file_path;
            var hdr_tree = elements.open(ctx);
            defer hdr_tree.close();
            const cap_txt = elements.text(caption).text_role(.mono)
                .text_color(.muted).whitespace_nowrap();
            try hdr_tree.lower(
                ctx,
                div().at(@src()).w(.grow).overflow_x_hidden().items_center().child(cap_txt),
            );

            if (card_w >= 460 * rich_scale(ctx)) {
                try hdr_tree.lower(
                    ctx,
                    elements.text("hover gutter + to cite").text_role(.small)
                        .text_color(.faint_text).whitespace_nowrap(),
                );
            }
            if (file_path.len > 0 and file_path.len <= view.source_bytes.len) {
                const open_id = try ctx.make_id(@src(), .{ .number = diff_key });
                const open_hit = try titan.element.interact(ctx, @src(), open_id, .{ .tab = null });
                const open_bg = if (open_hit.hovered) tokens.hover else tokens.surface;
                const open_btn = div().with_id(open_id).tag("cm_open_diff").semantic(.button)
                    .accessible_label("Open in Diff").px(.sm).rounded(.inner).items_center()
                    .bg(.surface).fill_override(open_bg)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .overlay_border().hit(open_hit)
                    .child(elements.text("Open in Diff ↗").text_role(.small)
                    .text_color(if (open_hit.hovered) .strong else .muted).whitespace_nowrap());
                try hdr_tree.lower(ctx, open_btn);
                if (open_hit.clicked) {
                    const start_ln = if (hunk_title.len > 0)
                        parse_hunk_lines(hunk_title).new
                    else
                        1;
                    try open_path(view, ctx, diff, open_id, .{
                        .path = file_path,
                        .line = start_ln,
                    });
                }
            }
        }
    }

    const gutter_w = ctx.text_advance(.mono, "00000") + @as(f32, @floatFromInt(ctx.metrics.space(.sm)));
    var i = hdr_end;
    var active_path = file_path;
    while (i < run_end) : (i += 1) {
        const ln = view.line_at(i);
        const text = clip(view_part_of(view, ln, row));
        const row_h = band(view, ctx, i).body;
        if (ln.kind == .bulk_diff_bar) {
            const bar_wrap_id = try ctx.make_id(@src(), .{ .number = diff_key });
            view.selection.add_skip(bar_wrap_id);
            const bar_wrap = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(bar_wrap_id).w(.grow),
            );
            defer bar_wrap.end(ctx);
            const stats = patch_stats(row.patch);
            const all_open = bulk_all_files_open(view, row.index, row.patch);
            switch (try kit.ScriptCard.draw_bulk_bar(
                ctx,
                @src(),
                stats.files,
                stats.add,
                stats.del,
                all_open,
            )) {
                .none => {},
                .toggle_all => {
                    try set_bulk_all_files(view, gpa, row.index, row.patch, !all_open);
                    view.rows.items[row.index].fence_changed = true;
                    view.check_from = @min(view.check_from, row.index);
                    ctx.refresh(@src());
                },
                .open_dock => {
                    const dock_path = if (patch_first.len > 0) patch_first else active_path;
                    if (dock_path.len > 0 and dock_path.len <= view.source_bytes.len) {
                        try open_path(view, ctx, diff, diff_id, .{
                            .path = dock_path,
                            .line = 1,
                        });
                    }
                },
            }
            continue;
        }
        if (ln.kind == .patch_path) {
            active_path = text;
            if (!is_bulk) hunk_title = "";
            if (is_bulk) {
                const hdr_num = (@as(u64, diff_key) << 32) | ln.block_start;
                const hdr_wrap_id = try ctx.make_id(@src(), .{ .number = hdr_num });
                view.selection.add_skip(hdr_wrap_id);
                const hdr_wrap = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(hdr_wrap_id).w(.grow),
                );
                defer hdr_wrap.end(ctx);
                const fstats = patch_file_stats(row.patch, ln.start);
                const file_key: BlockKey = .{ .row = row.index, .start = ln.start };
                const is_open = view.bulk_diff_open.get(file_key) orelse (ln.block_start == 0);
                switch (try kit.ScriptCard.draw_bulk_file_header(
                    ctx,
                    @src(),
                    ln.block_start,
                    text,
                    inline_diff_lang(text),
                    fstats.add,
                    fstats.del,
                    fstats.hunks,
                    is_open,
                )) {
                    .none => {},
                    .toggle => {
                        try view.bulk_diff_open.put(gpa, file_key, !is_open);
                        view.rows.items[row.index].fence_changed = true;
                        view.check_from = @min(view.check_from, row.index);
                        ctx.refresh(@src());
                    },
                    .open_file => {
                        try open_path(view, ctx, diff, diff_id, .{ .path = text, .line = 1 });
                    },
                }
                continue;
            }
            var ptree = elements.open(ctx);
            defer ptree.close();
            try ptree.lower(ctx, div().at(@src()).key(i).flex_row().w(.grow).h(.{ .fixed = row_h })
                .px(.sm).items_center().bg(.bubble).fill_override(tokens.surface_2)
                .child(elements.text(text).text_role(.mono).text_color(.strong)
                .whitespace_nowrap()));
            continue;
        }
        if (ln.kind == .more) {
            const foot_id = try ctx.make_id(@src(), .{ .number = diff_key });
            view.selection.add_skip(foot_id);
            const foot_open = elements.open(ctx);
            const foot_scope = try foot_open.begin_and_close(
                ctx,
                div().with_id(foot_id).tag("cm_inline_diff_foot").flex_row().w(.grow)
                    .h(.{ .fixed = row_h }).px(.sm).gap(.sm).items_center()
                    .bg(.bubble).fill_override(tokens.surface_2)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .border_sides(.{ .top = true, .left = false, .right = false, .bottom = false })
                    .overlay_border(),
            );
            defer foot_scope.end(ctx);

            const stats = if (is_bulk)
                patch_open_stats(view, row.index, row.patch)
            else
                patch_stats(row.patch);
            const is_expanded = ln.len == 0;
            const total_code = if (ln.piece_end > 0) ln.piece_end else ln.start + ln.len;
            const shown_code = if (is_expanded)
                total_code
            else if (ln.piece_end > 0)
                ln.piece_start
            else
                ln.start;
            const preview_code = if (ln.block_start > 0)
                ln.block_start
            else
                @min(total_code, PATCH_LINES_COLLAPSED);

            var info_buf: [64]u8 = undefined;
            const info_txt = if (is_expanded)
                std.mem.print(&info_buf, "Showing all {d} lines", .{total_code}) catch
                    "Showing all lines"
            else
                std.mem.print(&info_buf, "Showing {d} of {d} lines", .{
                    shown_code,
                    total_code,
                }) catch "Showing lines";
            var add_buf: [20]u8 = undefined;
            const add_txt = std.mem.print(&add_buf, "+{d}", .{stats.add}) catch "+0";
            var del_buf: [20]u8 = undefined;
            const del_txt = std.mem.print(&del_buf, "-{d}", .{stats.del}) catch "-0";

            var ftree = elements.open(ctx);
            defer ftree.close();
            try ftree.lower(
                ctx,
                div().at(@src()).flex_row().w(.grow).items_center().gap(.xs).overflow_x_hidden()
                    .child(elements.text(info_txt).text_role(.small).text_color(.muted)
                        .whitespace_nowrap())
                    .child(elements.text("·").text_role(.mono).text_color(.faint_text)
                        .whitespace_nowrap())
                    .child(elements.text(add_txt).text_role(.mono).text_color(.success)
                        .whitespace_nowrap())
                    .child(elements.text(del_txt).text_role(.mono).text_color(.danger)
                    .whitespace_nowrap()),
            );

            var tog_buf: [48]u8 = undefined;
            const tog_lbl = if (is_expanded)
                std.mem.print(&tog_buf, "▴ Show {d} lines", .{preview_code}) catch "▴ Show less"
            else
                std.mem.print(&tog_buf, "▾ Show all {d} lines", .{total_code}) catch "▾ Show all";
            const tog_id = try ctx.make_id(@src(), .{ .number = diff_key });
            const tog_hit = try titan.element.interact(ctx, @src(), tog_id, .{ .tab = null });
            const tog_btn = div().with_id(tog_id).hit(tog_hit).tag("cm_diff_toggle")
                .semantic(.button).accessible_label(tog_lbl).px(.sm).rounded(.pill).items_center()
                .bg(.code).fill_override(if (tog_hit.hovered) tokens.hover else tokens.code)
                .border(.thin).border_color(.border).border_override(tokens.border)
                .overlay_border()
                .child(elements.text(tog_lbl).text_role(.small)
                .text_color(if (tog_hit.hovered) .strong else .text).whitespace_nowrap());
            try ftree.lower(ctx, tog_btn);
            if (tog_hit.fired()) {
                view.diff_full.toggle(row.index);
                view.flags_toggled.set(row.index);
                view.check_from = @min(view.check_from, row.index);
                ctx.refresh(@src());
            }

            const foot_path = if (is_bulk and patch_first.len > 0) patch_first else active_path;
            if (foot_path.len > 0 and foot_path.len <= view.source_bytes.len) {
                const fopen_id = try ctx.make_id(@src(), .{ .number = diff_key });
                const fopen_hit = try titan.element.interact(ctx, @src(), fopen_id, .{ .tab = null });
                const fopen_bg = if (fopen_hit.hovered) tokens.hover else tokens.code;
                const fopen_btn = div().with_id(fopen_id).hit(fopen_hit).tag("cm_diff_foot_open")
                    .semantic(.button).accessible_label("Open in Diff").px(.sm).rounded(.inner)
                    .items_center().bg(.code).fill_override(fopen_bg)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .overlay_border()
                    .child(elements.text("Open in Diff ↗").text_role(.small)
                    .text_color(if (fopen_hit.hovered) .strong else .muted).whitespace_nowrap());
                try ftree.lower(ctx, fopen_btn);
                if (fopen_hit.fired()) {
                    const start_ln = if (!is_bulk and hunk_title.len > 0)
                        parse_hunk_lines(hunk_title).new
                    else
                        1;
                    try open_path(view, ctx, diff, fopen_id, .{
                        .path = foot_path,
                        .line = start_ln,
                    });
                }
            }
            continue;
        }
        if (ln.kind == .diff_meta) {
            if (std.mem.startsWith(u8, text, "@@")) {
                if (!is_bulk and hunk_title.len == 0) hunk_title = text;
                const parsed = parse_hunk_lines(text);
                old_ln = parsed.old;
                new_ln = parsed.new;
            }
            var mtree = elements.open(ctx);
            defer mtree.close();
            const hunk_gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
            try mtree.lower(ctx, div().at(@src()).key(i).flex_row().w(.grow).h(.{ .fixed = row_h })
                .items_center().bg(.bubble).fill_override(tokens.surface_2)
                .border(.thin).border_color(.border).border_override(tokens.border_soft)
                .border_sides(.{ .top = true, .left = false, .right = false, .bottom = true })
                .overlay_border()
                .child(div().w(.{ .fixed = gutter_w }).h(.grow)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .border_sides(.{ .top = false, .left = false, .right = true, .bottom = false })
                    .overlay_border())
                .child(kit.Gap.w(hunk_gap))
                .child(elements.text(text).text_role(.mono).text_color(.muted)
                .whitespace_nowrap()));
            continue;
        }
        const row_bg: ColorToken = switch (ln.kind) {
            .diff_add => .diff_add,
            .diff_remove => .diff_remove,
            else => .code,
        };
        const row_bg_rgba: titan.command.Rgba = switch (ln.kind) {
            .diff_add => tokens.diff_add,
            .diff_remove => tokens.diff_del,
            else => tokens.code,
        };
        const ln_num: u32 = switch (ln.kind) {
            .diff_remove => blk: {
                const v = old_ln;
                old_ln += 1;
                break :blk v;
            },
            .diff_add => blk: {
                const v = new_ln;
                new_ln += 1;
                break :blk v;
            },
            else => blk: {
                const v = new_ln;
                old_ln += 1;
                new_ln += 1;
                break :blk v;
            },
        };
        const line_in_row: u32 = i -| row_base;
        const stable_key: u64 = (@as(u64, diff_key) << 32) | line_in_row;
        const line_id = try ctx.make_id(@src(), .{ .number = stable_key });
        const gutter_id = try ctx.make_id(@src(), .{ .number = stable_key });
        view.selection.add_skip(gutter_id);
        const gutter_hit = try titan.element.interact(ctx, @src(), gutter_id, .{ .tab = null });
        if (gutter_hit.pressed and !view.inline_diff_sel.dragging) {
            view.inline_diff_sel.begin_drag(diff_key, active_path, line_in_row, ln_num);
            ctx.refresh(@src());
        } else if (drag_pt) |pt| {
            if (ctx.box_of(line_id)) |row_box| {
                if (row_box.height > 0 and pt.y >= row_box.y and
                    pt.y < row_box.y + row_box.height)
                {
                    if (view.inline_diff_sel.focus_idx != line_in_row) {
                        view.inline_diff_sel.extend_drag(diff_key, line_in_row, ln_num);
                        ctx.refresh(@src());
                    }
                }
            }
        }
        const is_sel = view.inline_diff_sel.contains(diff_key, line_in_row);
        const from: u32 = if (text.len > 0 and (text[0] == '+' or text[0] == '-' or text[0] == ' '))
            1
        else
            0;
        if (is_sel) {
            view.inline_diff_sel.capture_line(text[from..], ctx.box_of(line_id));
        }

        const row_open = elements.open(ctx);
        var line_div = div().with_id(line_id).flex_row().w(.grow).h(.{ .fixed = row_h })
            .items_center().overflow_x_hidden();
        if (is_sel) {
            line_div = line_div.bg(.text_selection).fill_override(tokens.diff_sel_bg);
        } else {
            line_div = line_div.bg(row_bg).fill_override(row_bg_rgba);
        }
        const line_scope = try row_open.begin_and_close(ctx, line_div);
        defer line_scope.end(ctx);

        const theme = &ctx.options.theme;
        const is_light = theme.tone == .light;
        const bar_w: f32 = if (is_sel)
            3
        else if (ln.kind == .diff_add or ln.kind == .diff_remove)
            @min(2, 2 * ctx.metrics.line / 20)
        else
            0;
        const bar_color: ColorToken = if (is_sel)
            .accent
        else switch (ln.kind) {
            .diff_add => .success,
            .diff_remove => .danger,
            else => .none,
        };
        const bar_rgba: ?titan.command.Rgba = if (is_sel)
            tokens.diff_sel_bar
        else switch (ln.kind) {
            .diff_add => theme.diff_add_gutter orelse tokens.diff_add,
            .diff_remove => theme.diff_remove_gutter orelse tokens.diff_del,
            else => null,
        };
        const num_color: ColorToken = if (is_sel) .accent_text else .line_number;
        const num_ink: ?titan.command.Rgba = if (is_sel) null else switch (ln.kind) {
            .diff_add => theme.diff_add_ink orelse if (is_light)
                .{ .r = 0x15, .g = 0x80, .b = 0x3d, .a = 255 }
            else
                .{ .r = 0x1a, .g = 0x56, .b = 0x3f, .a = 255 },
            .diff_remove => theme.diff_remove_ink orelse if (is_light)
                .{ .r = 0xb9, .g = 0x1c, .b = 0x1c, .a = 255 }
            else
                .{ .r = 0x9d, .g = 0x26, .b = 0x40, .a = 255 },
            else => tokens.diff_ln_color,
        };
        var num_buf: [16]u8 = undefined;
        const num_txt = std.mem.print(&num_buf, "{d}", .{ln_num}) catch "";
        var gtree = elements.open(ctx);
        defer gtree.close();
        var gwrap = div().at(@src()).flex_row().w(.{ .fixed = gutter_w }).h(.grow).items_center();
        if (!is_sel) {
            gwrap = gwrap.bg(row_bg).fill_override(row_bg_rgba);
        }
        if (bar_w > 0) {
            var sign_bar = div().w(.{ .fixed = bar_w }).h(.grow).bg(bar_color);
            if (bar_rgba) |rgba| sign_bar = sign_bar.fill_override(rgba);
            gwrap = gwrap.child(sign_bar);
        }
        var num_el = elements.text(num_txt).text_role(.mono)
            .text_color(num_color)
            .whitespace_nowrap();
        if (num_ink) |ink| num_el = num_el.ink(ink);
        gwrap = gwrap.child(div().with_id(gutter_id).hit(gutter_hit)
            .semantic(.button).accessible_label("Select diff line")
            .w(.grow).h(.grow).px(.xs)
            .justify_end().items_center()
            .border(.thin).border_color(.border).border_override(tokens.border_soft)
            .border_sides(.{ .top = false, .left = false, .right = true, .bottom = false })
            .overlay_border()
            .child(num_el));
        try gtree.lower(ctx, gwrap);
        try gtree.lower(ctx, kit.Gap.w(@floatFromInt(ctx.metrics.space(.sm))));
        const spans = code_of(view, ln, row);
        if (spans.len == 0) {
            if (from < text.len) {
                try code_label(.{}, ctx, text[from..], .{ .role = .mono, .wrap = .none });
            }
        } else {
            try draw_code(.{}, ctx, text, from, ln.start, spans, .text);
        }
    }
    return run_end - 1;
}

/// The sideways scroll of the unwrapped output lines `first..end` of `row`, sized to the widest
/// of them; null when the output wraps.
/// reference: src/gui/app_tools.odin:751-760
fn output_sideways(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    row: RowView,
    first: u32,
    end: u32,
    size: markdown.CodeScroll,
    wrap_lines: bool,
) Error!?*markdown.CodeScroll {
    if (view.out_wraps(row.index, wrap_lines or is_script(row))) return null;
    var widest: f32 = 0;
    var scan = first;
    while (scan < end) : (scan += 1) {
        const line = view.line_at(scan);
        if (line.row != row.index or line.kind != .output) break;
        widest = @max(widest, mono_x(ctx, clip(view_part_of(view, line, row))));
    }
    const key: BlockKey = .{ .row = row.index, .start = OUTPUT_SCROLL_START };
    const kept = try view.code_scroll(gpa, key);
    kept.view_width = size.view_width;
    kept.content_width = widest;
    kept.clamp_offset(kept.offset);
    return kept;
}

/// The thin bar at the right edge of a hovered tall output `box`.
/// reference: src/ui/ui.odin:372-379 (`scrollbar`), app_tools.odin:817
fn output_vertical_bar(
    ctx: *Context,
    thumb_id: titan.Id,
    box: titan.metrics.Rect,
    scroll: OutputScroll,
    scale: f32,
) Error!void {
    assert(scroll.hidden > 0);
    const shown: f32 = @floatFromInt(OUTPUT_LINES_SHOWN);
    const total = shown + @as(f32, @floatFromInt(scroll.hidden));
    const inset = OUTPUT_TRACK_INSET * scale;
    const track = box.height - 2 * inset;
    const vbar_x_inset = 7 * scale;
    if (track <= 0 or box.width <= vbar_x_inset) return;
    const thumb = @min(track, @max(track * shown / total, 24 * scale));
    const pitch = rich.MONO_PITCH * scale;
    const max_px = @as(f32, @floatFromInt(scroll.hidden)) * pitch;
    const ratio = if (scroll.pitch > 0 and max_px > 0) blk: {
        const back_px = std.math.clamp(scroll.back_px, 0, max_px);
        break :blk (max_px - back_px) / max_px;
    } else @as(f32, @floatFromInt(scroll.hidden - scroll.back)) /
        @as(f32, @floatFromInt(scroll.hidden));
    try output_bar_thumb(ctx, thumb_id, "output_vbar", .{
        .x = box.width - vbar_x_inset,
        .y = inset + (track - thumb) * ratio,
        .width = 4 * scale,
        .height = thumb,
    }, .focus);
}

fn overlay(scroll: markdown.CodeScroll) kit.OverlayBar {
    return .{
        .offset = scroll.offset,
        .view_width = scroll.view_width,
        .content_width = scroll.content_width,
    };
}

/// Tells how far the text of `card` scrolls sideways; the card itself routes the wheel.
fn record_sideways(ctx: *Context, card: titan.Id, scroll: markdown.CodeScroll) void {
    ctx.record_scroll(.{
        .id = card,
        .wheel_id = .none,
        .can_left = scroll.offset > 0,
        .can_right = scroll.offset < scroll.max_offset(),
    });
}

/// A drag of the sideways bar's thumb `id` moves `scroll`; a press on it starts no selection.
fn drag_sideways_bar(
    view: *View,
    ctx: *Context,
    id: titan.Id,
    box: titan.metrics.Rect,
    scroll: *markdown.CodeScroll,
) void {
    view.selection.add_skip(id);
    var bar = overlay(scroll.*);
    kit.OverlayBar.drag(&view.hbar_grab, ctx, id, box, &bar);
    scroll.offset = bar.offset;
}

/// A thumb in `color` at `place` inside the output box, over its lines.
fn output_bar_thumb(
    ctx: *Context,
    id: titan.Id,
    tag: []const u8,
    place: titan.metrics.Rect,
    color: ColorToken,
) Error!void {
    var declaration = titan.element.box_declaration(ctx, .{
        .width = .{ .fixed = place.width },
        .height = .{ .fixed = place.height },
        .fill = color,
        .radius = .pill,
    });
    declaration.floating = .{
        .attach_to = .parent,
        .clip_to = .attached_parent,
        .offset = .{ .x = place.x, .y = place.y },
        .pointer_capture_mode = .passthrough,
    };
    try ctx.open(id, declaration, .{ .color = color, .tag = try ctx.add_tag(id, tag) });
    ctx.close();
}

// The diff is drawn below the tool header, separate from its output message.
fn patch_label(row: RowView) ?[]const u8 {
    if (row.detail != .tool) return null;
    const kind = row.detail.tool.presentation orelse return null;
    return switch (kind) {
        .patch, .patch_cut => tool_row.presentation_label(kind),
        else => null,
    };
}

fn draw_output_content(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    line: Line,
    row: RowView,
    draw_options: DrawOptions,
    revision: u32,
    shift: f32,
    width: f32,
) Error!void {
    const part = view_part_of(view, line, row);
    const visible = cut(ctx, .mono, clip(part), shift);
    const marks = view.source_marks(ctx, row, .output);
    const wrapped = line.piece_end > 0;
    const first_col = if (wrapped) 0 else marks.output_start(ctx, part, width);
    const shown = if (wrapped)
        clip(piece_of(part, line))
    else if (first_col > 0)
        clip(part[first_col..])
    else
        visible;
    const spans = code_of(view, line, row);
    const text_id = try ctx.make_id(@src(), .none);
    const text_row = try elements.open(ctx).begin_and_close(ctx, div().with_id(text_id));
    defer text_row.end(ctx);
    if (shown.len > 0) {
        const start = line.start + @as(u32, @intCast(shown.ptr - part.ptr));
        view.selection.add_run(.{
            .box = text_id,
            .start = .{
                .row = .of(row.index),
                .revision = revision,
                .source = .output,
                .byte = start,
            },
            .end = start + @as(u32, @intCast(shown.len)),
            .role = .mono,
            .clipped_code = true,
            .view_width = width,
        });
    }
    const ansi_spans: []const tool_row.AnsiSpan = if (view.tool_outs.find(line.row)) |prep|
        prep.output.spans
    else
        &.{};
    // A failed call's body is softer than danger (user 12-02); the X and exit keep danger.
    const base_color: ColorToken = if (is_failed(row) and ansi_spans.len == 0)
        .danger_text
    else
        .muted;
    if (spans.len == 0 and ansi_spans.len == 0) {
        try code_label(marks, ctx, shown, .{
            .role = .mono,
            .color = base_color,
            .wrap = .none,
        });
    } else if (spans.len > 0) {
        const skipped: u32 = @intCast(shown.ptr - part.ptr);
        try draw_code(
            marks,
            ctx,
            shown,
            0,
            line.start + skipped,
            spans,
            base_color,
        );
    } else {
        const skipped: u32 = @intCast(shown.ptr - part.ptr);
        try draw_ansi_output(
            marks,
            ctx,
            shown,
            line.start + skipped,
            ansi_spans,
            base_color,
        );
    }
    try output_link(
        view,
        gpa,
        ctx,
        draw_options.diff,
        draw_options.paths,
        draw_options.session,
        text_id,
        part,
        shown,
    );
}

/// Emit syntax spans in source byte coordinates. A tab advances without adding a byte
/// to the span; leading white space must not enlarge the following token's hit box.
fn draw_fence_code(
    marks: Marks,
    ctx: *Context,
    bytes: []const u8,
    offset: u32,
    spans: []const CodeSpan,
    lua_palette: bool,
) Error!void {
    var at: u32 = 0;
    var span_index = std.sort.partitionPoint(CodeSpan, spans, offset, ends_at_or_before);
    while (at < bytes.len) {
        const pos = at + offset;
        while (span_index < spans.len and ends_at_or_before(pos, spans[span_index])) {
            span_index += 1;
        }
        const span = if (span_index < spans.len) spans[span_index] else null;
        const inside = if (span) |s| pos >= s.start else false;
        var stop = bytes.len;
        if (span) |s| stop = @min(stop, (if (inside) s.start + s.len else s.start) - offset);
        const start = at;
        if (bytes[at] == '\t' or bytes[at] == ' ') {
            while (at < stop and (bytes[at] == '\t' or bytes[at] == ' ')) : (at += 1) {}
            try draw_fence_blank(marks, ctx, bytes[start..at], start);
        } else {
            const tail = bytes[at..stop];
            at += @intCast(std.mem.findScalar(u8, tail, '\t') orelse tail.len);
            const role: CodeRole = if (inside) code_role(span.?.role) else .none;
            const ink_ov: ?titan.command.Rgba = if (lua_palette and
                ctx.metrics.unit == .pixel and role != .none)
            blk: {
                const tok = kit.ScriptCard.lua_token_for_role(role);
                break :blk if (tok != .plain)
                    kit.ScriptCard.lua_token_rgba(&ctx.options.theme, tok)
                else
                    null;
            } else null;
            try marks.label(ctx, @src(), bytes[start..at], .{
                .key = .{ .number = start },
                .role = .mono,
                .code = role,
                .ink_override = ink_ov,
                .wrap = .none,
                .text_width = .advance,
            });
        }
    }
}

fn blank_columns(slice: []const u8) u32 {
    var columns: u32 = 0;
    for (slice) |c| columns += if (c == '\t') rich.TAB_COLUMNS else 1;
    return columns;
}

fn draw_fence_blank(marks: Marks, ctx: *Context, slice: []const u8, key_base: u32) Error!void {
    const cell_w = ctx.text_advance(.mono, " ");
    var sel_lo: usize = 0;
    var sel_hi: usize = 0;
    if (marks.selected) |span| {
        const body_lo = @intFromPtr(marks.body.ptr);
        const body_hi = body_lo + marks.body.len;
        const addr = @intFromPtr(slice.ptr);
        if (addr >= body_lo and addr + slice.len <= body_hi) {
            const base = addr - body_lo;
            if (span.start < base + slice.len and span.end > base) {
                sel_lo = @max(span.start, base) - base;
                sel_hi = @min(span.end, base + slice.len) - base;
            }
        }
    }
    var tree = elements.open(ctx);
    defer tree.close();
    if (sel_lo >= sel_hi) {
        const blank = @as(f32, @floatFromInt(blank_columns(slice))) * cell_w;
        try tree.lower(ctx, div().key(key_base).w(.{ .fixed = blank }));
        return;
    }
    if (sel_lo > 0) {
        const w = @as(f32, @floatFromInt(blank_columns(slice[0..sel_lo]))) * cell_w;
        try tree.lower(ctx, div().key(key_base).w(.{ .fixed = w }));
    }
    const sel_w = @as(f32, @floatFromInt(blank_columns(slice[sel_lo..sel_hi]))) * cell_w;
    try tree.lower(
        ctx,
        div().key(key_base + 1).w(.{ .fixed = sel_w }).h(.grow).bg(.text_selection),
    );
    if (sel_hi < slice.len) {
        const w = @as(f32, @floatFromInt(blank_columns(slice[sel_hi..]))) * cell_w;
        try tree.lower(ctx, div().key(key_base + 2).w(.{ .fixed = w }));
    }
}

const Grid = struct {
    /// Each column's natural width (its cells on one line), then its width after `fit`.
    widths: [markdown.TABLE_COLUMNS_MAX]f32 = @splat(0),
    /// Each column's widest unbreakable part (a word or an inline chip).
    minimums: [markdown.TABLE_COLUMNS_MAX]f32 = @splat(0),
    /// GFM column alignment parsed from the delimiter row.
    aligns: [markdown.TABLE_COLUMNS_MAX]markdown.TableAlign = @splat(.left),
    columns: u8 = 0,
    total: f32 = 0,
    last_use: u64 = 0,
    fn measure(grid: *Grid, cells: *const markdown.TableCells, layout: Layout, head: bool) void {
        var buffer: [INLINE_SPANS_MAX]text_wrap.Run = undefined;
        const role: titan.metrics.TextRole = if (head) .bold else .ui;
        const pads = 2 * rich.TABLE_PAD_X * layout.pixel_scale;
        var measure_layout = layout;
        measure_layout.width = std.math.inf(f32);
        for (cells.values[0..cells.count], 0..) |cell, i| {
            const shown = clip(cell);
            const size = layout.measure.function(layout.measure.renderer, role, shown);
            const runs = cell_runs(measure_layout, shown, head, &buffer);
            const extent = runs_extent(layout.measure, shown, runs);
            // The drawn parts (chips with their pads) can be wider than the source text.
            const natural = cell_content(layout, @max(size.width, extent.natural)) + pads;
            grid.widths[i] = @max(grid.widths[i], natural);
            grid.minimums[i] = @max(grid.minimums[i], cell_content(layout, extent.word) + pads);
        }
    }

    /// The natural widths when they fit. Else each column gets its minimum and a share of the
    /// rest in proportion to what it needs more to be natural; when the minimums do not fit
    /// either, each column keeps its minimum so the table scrolls horizontally instead of
    /// crushing columns past their unbreakable tokens.
    fn fit(grid: *Grid, count: u8, width: f32, col_cap: f32) void {
        grid.columns = count;
        const widths = grid.widths[0..count];
        const minimums = grid.minimums[0..count];
        var natural: f32 = 0;
        var least: f32 = 0;
        for (widths, minimums) |column, *minimum| {
            minimum.* = @min(minimum.*, column);
            natural += column;
            least += minimum.*;
        }
        if (natural > width) {
            if (least >= width) {
                var capped_least: f32 = 0;
                for (minimums) |minimum| capped_least += @min(minimum, col_cap);
                if (capped_least <= width and natural > capped_least) {
                    const share = (width - capped_least) / (natural - capped_least);
                    for (widths, minimums) |*column, minimum| {
                        const floor = @min(minimum, col_cap);
                        column.* = floor + (column.* - floor) * share;
                    }
                } else {
                    for (widths, minimums) |*column, minimum| column.* = minimum;
                }
            } else {
                const share = (width - least) / (natural - least);
                for (widths, minimums) |*column, minimum| {
                    column.* = minimum + (column.* - minimum) * share;
                }
            }
        }
        grid.total = 0;
        for (widths) |column| grid.total += column;
    }

    /// The width that column `column`'s text wraps at: the column without its side pads.
    fn inner(grid: *const Grid, column: usize, pixel_scale: f32) f32 {
        return @max(grid.widths[column] - 2 * rich.TABLE_PAD_X * pixel_scale, 1);
    }
};

/// A table cell's text width in whole device pixels, with room for the last glyph's bearing.
fn cell_content(layout: Layout, width: f32) f32 {
    return (@ceil(width * layout.density - 0.01) + rich.TABLE_BEARING) / layout.density;
}

/// The runs of a table cell as `draw_grid` draws them: inline spans with bold weight in headers.
fn cell_runs(
    layout: Layout,
    bytes: []const u8,
    head: bool,
    buffer: *[INLINE_SPANS_MAX]text_wrap.Run,
) []const text_wrap.Run {
    return inline_runs_role(layout, bytes, if (head) .bold else .ui, buffer);
}

const RunsExtent = struct {
    /// The runs on one line.
    natural: f32 = 0,
    /// The widest word or inline chip.
    word: f32 = 0,
};

fn runs_extent(measure: MeasureText, bytes: []const u8, runs: []const text_wrap.Run) RunsExtent {
    var extent: RunsExtent = .{};
    for (runs) |run| {
        if (run.box_width) |box| {
            extent.natural += box;
            extent.word = @max(extent.word, box);
            continue;
        }
        const text = bytes[run.start..][0..run.len];
        if (text.len == 0) continue;
        extent.natural += measure.function(measure.renderer, run.role, text).width + run.pad;
        var words = std.mem.tokenizeScalar(u8, text, ' ');
        while (words.next()) |word| {
            const advance = measure.function(measure.renderer, run.role, word).width;
            extent.word = @max(extent.word, advance + run.pad);
        }
    }
    return extent;
}

test "rich reply: grid keeps natural widths that fit" {
    var grid: Grid = .{};
    grid.widths[0..3].* = .{ 18, 30, 40 };
    grid.minimums[0..3].* = .{ 18, 20, 40 };
    grid.fit(3, 96, rich.TABLE_COL_MIN_CAP);
    try std.testing.expectEqualSlices(f32, &.{ 18, 30, 40 }, grid.widths[0..3]);
    try std.testing.expectEqual(88, grid.total);
}

test "rich reply: grid gives each column its minimum and shares the rest by need" {
    var grid: Grid = .{};
    grid.widths[0..3].* = .{ 18, 60, 80 };
    grid.minimums[0..3].* = .{ 18, 20, 40 };
    grid.fit(3, 96, rich.TABLE_COL_MIN_CAP);
    try std.testing.expectEqualSlices(f32, &.{ 18, 29, 49 }, grid.widths[0..3]);
    try std.testing.expectEqual(96, grid.total);
}

test "rich reply: grid keeps minimums when the minimums do not fit" {
    var grid: Grid = .{};
    grid.widths[0..3].* = .{ 60, 60, 80 };
    grid.minimums[0..3].* = .{ 40, 40, 40 };
    grid.fit(3, 96, rich.TABLE_COL_MIN_CAP);
    try std.testing.expectEqualSlices(f32, &.{ 40, 40, 40 }, grid.widths[0..3]);
    try std.testing.expectEqual(120, grid.total);
}

fn align_table_row(el: elements.Element, table_align: markdown.TableAlign) elements.Element {
    return switch (table_align) {
        .left => el.justify_start(),
        .center => el.justify_center(),
        .right => el.justify_end(),
    };
}

fn draw_grid(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    row: RowView,
    first: u32,
    end: u32,
    diff: ?*DiffView,
    paths: ?PathCheck,
    layout: Layout,
    sideways: *f32,
) Error!u32 {
    const initial = view.line_at(first);
    const marks = view.marks_of(ctx, row);
    const key: BlockKey = .{ .row = row.index, .start = initial.block_start };
    const grid: Grid = if (view.grids.getPtr(key)) |cached_grid| blk: {
        cached_grid.last_use = view.next_cache_tick();
        break :blk cached_grid.*;
    } else blk: {
        var rebuilt: Grid = .{};
        var lines: markdown.Lines = .init(row.body, true);
        while (lines.next()) |md_line| {
            if (md_line.start < initial.block_start) continue;
            if (md_line.kind != .table_head or md_line.start != initial.block_start) break;
            rebuilt.aligns = lines.table_aligns;
            const head_cells = markdown.table_cells(lines.bytes(md_line));
            rebuilt.measure(&head_cells, layout, true);
            for (0..LINES_MAX) |_| {
                const next = lines.next() orelse break;
                if (next.kind != .table_body) break;
                const values = markdown.table_cells_for(lines.bytes(next), head_cells.count);
                rebuilt.measure(&values, layout, false);
            }
            rebuilt.fit(
                head_cells.count,
                layout.width,
                rich.TABLE_COL_MIN_CAP * layout.pixel_scale,
            );
            break;
        }
        try view.put_grid(gpa, key, rebuilt);
        break :blk rebuilt;
    };
    const columns = if (grid.columns > 0) grid.columns else initial.table_columns;
    const scale = rich_scale(ctx);
    var stop = first + 1;
    while (stop < end) : (stop += 1) {
        const line = view.line_at(stop);
        if (line.row != row.index or line.kind != .table_body) break;
    }
    var height: f32 = 0;
    for (first..stop) |i| height += band(view, ctx, @intCast(i)).body;

    const scrollable = layout.width > 0 and grid.total > layout.width + 0.5;
    var view_tree: ?elements.Tree = null;
    var shift_tree: ?elements.Tree = null;
    var center_tree: ?elements.Tree = null;
    var view_target: ?titan.context.Target = null;
    var view_hovered = false;
    var table_bar_id: titan.Id = .none;
    var table_scroll: markdown.CodeScroll = .{
        .view_width = layout.width,
        .content_width = grid.total,
    };
    var copy_anchor: titan.Id = .none;
    var hbar_box: ?titan.metrics.Rect = null;

    if (scrollable) {
        const view_id = try ctx.make_id(@src(), .{ .number = first });
        view_target = ctx.target_of(view_id);
        view_hovered = if (view_target) |target| ctx.hovered(target) else false;
        table_bar_id = try ctx.make_id(@src(), .{ .number = first });
        const scroll = try view.code_scroll(gpa, key);
        scroll.view_width = layout.width;
        scroll.content_width = grid.total;
        scroll.clamp_offset(scroll.offset);
        if (view_hovered and sideways.* != 0) {
            if (scroll.wheel(sideways.* * WHEEL_PX * scale)) ctx.refresh(@src());
            sideways.* = 0;
        }
        if (view_target) |target| {
            const band_h = kit.OverlayBar.band_height(ctx);
            hbar_box = if (target.clip) |clip_rect| blk: {
                const max_bottom = @min(
                    target.box.y + target.box.height,
                    clip_rect.y + clip_rect.height,
                );
                const h = max_bottom - target.box.y;
                if (h < band_h or max_bottom <= clip_rect.y) break :blk null;
                break :blk .{
                    .x = target.box.x,
                    .y = target.box.y,
                    .width = target.box.width,
                    .height = h,
                };
            } else target.box;
            if (hbar_box) |box| {
                drag_sideways_bar(view, ctx, table_bar_id, box, scroll);
                scroll.clamp_offset(scroll.offset);
            }
        }
        table_scroll = scroll.*;
        view_tree = try elements.open(ctx).begin_and_close(
            ctx,
            div().with_id(view_id).w(.{ .fixed = layout.width }).h(.{ .fixed = height })
                .overflow_x_hidden(),
        );
        shift_tree = try elements.open(ctx).begin_and_close(
            ctx,
            div().w(.{ .fixed = layout.width }).h(.{ .fixed = height })
                .overflow_x_hidden()
                .child_offset(-table_scroll.offset, 0),
        );
        copy_anchor = view_id;
    } else {
        _ = view.code_scrolls.remove(key);
        if (layout.width > 0 and grid.total < layout.width - 0.5) {
            center_tree = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(try ctx.make_id(@src(), .{ .number = first }))
                    .w(.{ .fixed = layout.width })
                    .h(.{ .fixed = height })
                    .justify_center(),
            );
        }
    }

    const card_id = try ctx.make_id(@src(), .{ .number = first });
    const card_hovered = try kit.Markdown.begin_table_card(
        ctx,
        card_id,
        grid.total,
        height,
        grid.widths[0..columns],
    );
    if (!scrollable) copy_anchor = card_id;

    var y: f32 = 0;
    for (first..stop) |i| {
        const pitch = band(view, ctx, @intCast(i)).body;
        const head = i == first and initial.kind == .table_head;
        if (i != first) try kit.Markdown.draw_grid_rule(ctx, columns + i, 0, y, grid.total, scale);
        y += pitch;
        if (head and stop == first + 1) {
            try kit.Markdown.draw_grid_rule(ctx, columns + stop, 0, y - scale, grid.total, scale);
        }
        var tree = elements.open(ctx);
        defer tree.close();
        var row_el = div().key(i).w(.{ .fixed = grid.total }).h(.{ .fixed = pitch });
        if (head) {
            row_el = row_el.bg(.raised).rounded(.round);
            if (stop > first + 1) row_el = row_el.square_bottom();
        }
        var line_box = try tree.begin(ctx, row_el);
        defer line_box.end(ctx);
        const cells = markdown.table_cells_for(part_of(view.line_at(@intCast(i)), row), columns);
        for (cells.values[0..cells.count], 0..) |cell, j| {
            const column = try ctx.make_id(@src(), .{ .number = j });
            const inner_w = grid.inner(j, scale);
            var cell_box = try line_box.begin(ctx, div().with_id(column)
                .w(.{ .fixed = grid.widths[j] }).h(.grow).overflow_x_hidden());
            try cell_box.lower(ctx, kit.Gap.w(rich.TABLE_PAD_X * scale));
            var text_box = try cell_box.begin(ctx, div().flex_col().w(.{ .fixed = inner_w }));
            try text_box.lower(ctx, kit.Gap.h(rich.TABLE_PAD_Y * scale));
            // Each wrapped line is a line of the row's pitch, its text centred in it.
            const shown = clip(cell);
            try view.wrap_cell(gpa, layout, &grid, j, shown, head);
            const shown_lines = @min(view.pieces.items.len, TABLE_CELL_LINES_MAX);
            for (view.pieces.items[0..shown_lines], 0..) |piece, k| {
                const piece_id = try ctx.make_id(@src(), .{ .number = k });
                var piece_box = try text_box.begin(ctx, align_table_row(
                    div().with_id(piece_id).w(.{ .fixed = inner_w })
                        .h(.{ .fixed = view.pixel_chat.body_line }).items_center(),
                    grid.aligns[j],
                ));
                const site: LinkSite = .{
                    .view = view,
                    .row = &row,
                    .column = column,
                    .paths = paths,
                    .selection_line = piece_id,
                };
                try draw_inline_role(
                    marks,
                    ctx,
                    site,
                    diff,
                    shown,
                    piece.start,
                    piece.end,
                    if (head) .bold else .ui,
                    .text,
                    true,
                );
                piece_box.end(ctx);
            }
            try text_box.lower(ctx, kit.Gap.h(rich.TABLE_PAD_Y * scale));
            text_box.end(ctx);
            try cell_box.lower(ctx, kit.Gap.w(rich.TABLE_PAD_X * scale));
            cell_box.end(ctx);
        }
    }

    const bar_hovered = if (scrollable) view_hovered else card_hovered;
    if (scrollable) {
        kit.Markdown.end_table_card(ctx);
        shift_tree.?.end(ctx);
        try draw_table_copy(view, gpa, ctx, row, key, copy_anchor, bar_hovered);
        if (hbar_box) |box| {
            try kit.OverlayBar.draw(
                ctx,
                table_bar_id,
                "table_hbar",
                box,
                view_hovered,
                overlay(table_scroll),
            );
        }
        view_tree.?.end(ctx);
    } else {
        try draw_table_copy(view, gpa, ctx, row, key, copy_anchor, bar_hovered);
        kit.Markdown.end_table_card(ctx);
        if (center_tree) |*ct| ct.end(ctx);
    }
    return stop - 1;
}

/// Copy as CSV and Copy as Markdown at the top right of the header row, while the pointer is
/// on the table or holds a button, and while a copy shows its check.
fn draw_table_copy(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    row: RowView,
    key: BlockKey,
    card: titan.Id,
    card_hovered: bool,
) Error!void {
    const scale = rich_scale(ctx);
    const bar_h = view.pixel_chat.body_line + 2 * rich.TABLE_PAD_Y * scale;
    view.selection.add_skip(kit.Markdown.table_copy_bar_id(card));
    const action = try kit.Markdown.draw_table_copy_bar(ctx, card, card_hovered, bar_h);
    if (action == .none) return;
    const source = markdown.table_source(row.body, key.start);
    switch (action) {
        .none => {},
        .csv => {
            var csv: std.Io.Writer.Allocating = .init(gpa);
            defer csv.deinit();
            markdown.write_table_csv(source, &csv.writer) catch return error.OutOfMemory;
            try ctx.copy(csv.written());
        },
        .markdown => try ctx.copy(source),
    }
}

fn fill_of(kind: LineKind, ctx: *const Context) ColorToken {
    const cells = ctx.metrics.unit == .cell;
    const inset = ctx.options.theme.title_fill;
    return switch (kind) {
        .code, .language => if (cells) .raised else inset,
        .output, .no_output => if (cells) .none else inset,
        .diff_add => .diff_add,
        .diff_remove => .diff_remove,
        .script_code => .diff_remove,
        else => .none,
    };
}

/// A diff line keeps its color under the cursor: the change stays readable.
fn keeps_fill(kind: LineKind) bool {
    return switch (kind) {
        .diff_add, .diff_remove, .script_code => true,
        else => false,
    };
}

/// The word before a note row's text: a user word, never the wire kind's name.
fn note_label(kind: wire.ItemKind) []const u8 {
    return switch (kind) {
        .reasoning => "Thinking",
        .reference => "Reference",
        .subagent => "Subagent",
        else => "",
    };
}

/// The part of the row's text that a line shows.
fn part_of(line: Line, row: RowView) []const u8 {
    if (line.input) {
        // A display line is a part of the view's display (`view_part_of`).
        const src = input_of(row);
        if (line.display or line.start + line.len > src.len) return "";
        return src[line.start..][0..line.len];
    }
    switch (line.kind) {
        // A count or bar, never a byte slice of row.patch or row.body.
        .more, .rich_failure, .card_head, .card_node => return "",
        .bulk_diff_bar => return "",
        .section, .nested, .output_bar, .no_output, .section_rest => return "",
        .turn_fold, .empty_response => return "",
        else => {},
    }
    if (line.patch) return row.patch[line.start..][0..line.len];
    return switch (line.kind) {
        .diff_add,
        .diff_remove,
        .diff_context,
        .diff_meta,
        .patch_path,
        => block_of(row)[line.start..][0..line.len],
        .failure => row.extra[line.start..][0..line.len],
        else => row.body[line.start..][0..line.len],
    };
}

fn line_source(line: Line) Selection.Source {
    if (line.input) {
        return if (line.display) .display else .input;
    }
    return if (line.kind == .output) .output else .body;
}

/// Like `part_of`, but slices tool output lines from the ANSI-stripped `ToolOuts` cache and
/// a script's lines from its layout.
fn view_part_of(view: *const View, line: Line, row: RowView) []const u8 {
    const source = line_source(line);
    if (source == .body or line.kind == .language) return part_of(line, row);
    const bytes = view.selection_text(row, source) orelse return "";
    if (line.start + line.len > bytes.len) return "";
    return bytes[line.start..][0..line.len];
}

/// The text role of a line that moves sideways.
fn block_role(kind: LineKind) titan.metrics.TextRole {
    return if (kind == .patch_path) .bold else .mono;
}

/// The width before the text of a line that moves sideways: its indent and the gap after it.
fn lead_width(ctx: *Context, line: Line, row: RowView) f32 {
    const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    return switch (line.kind) {
        .output => ctx.text_size(.ui, indent(depth_of(row) + 1)).width + gap,
        .diff_add,
        .diff_remove,
        .diff_context,
        .diff_meta,
        .patch_path,
        => ctx.text_size(.ui, indent(DIFF_DEPTH)).width + gap + sign_gap(ctx, line, row),
        else => 0,
    };
}

/// The gap after the sign column of a diff line in pixels: the sign is part of the line's text.
fn sign_gap(ctx: *const Context, line: Line, row: RowView) f32 {
    if (!signed_column(ctx, line.kind, part_of(line, row))) return 0;
    return DIFF_SIGN_GAP * rich_scale(ctx);
}

/// Whether a diff line draws its sign column in pixels: a change, or a context line that
/// starts with the space of its sign. A file header (`--- a/x`) or a hunk header in a diff
/// block starts at the sign's x, as a patch's hunk header does.
fn signed_column(ctx: *const Context, kind: LineKind, text: []const u8) bool {
    if (ctx.metrics.unit != .pixel or text.len == 0) return false;
    return switch (kind) {
        .diff_add, .diff_remove => true,
        .diff_context => text[0] == ' ',
        else => false,
    };
}

/// The gap between a diff line's sign and its code, in logical px: the Diff panel's text pad
/// (diff_body.zig `Geometry.text_pad`).
const DIFF_SIGN_GAP: f32 = 8;

/// The theme's own ink for the solid color of a diff line (`success` or `danger`), if any.
fn diff_ink(ctx: *const Context, solid: ColorToken) ?titan.command.Rgba {
    const theme = &ctx.options.theme;
    return switch (solid) {
        .success => theme.diff_add_ink,
        .danger => theme.diff_remove_ink,
        else => null,
    };
}

/// The indent depth of every inline diff line, whatever the depth of its tool row: each diff
/// draws its bar, sign and code at one x, as the Diff panel draws each row from one gutter
/// (reference: src/gui/app_diff.odin:1054-1064).
const DIFF_DEPTH: u8 = 1;

/// The width of the solid bar at the left edge of a diff line, in logical px (lesson 127).
const DIFF_BAR_WIDTH: f32 = 2;

/// The lead of a diff line: in pixels, a bar in `solid` at the line's left edge (none: an
/// empty bar of the same width), then the indent and a gap less the bar, so that the code
/// starts where the code of the other block lines starts.
fn diff_lead(ctx: *Context, solid: ColorToken) Error!void {
    if (ctx.metrics.unit != .pixel) {
        try app_file.blank(ctx, @src(), indent(DIFF_DEPTH));
        return kit.Gap.put_w(ctx, @src(), @floatFromInt(ctx.metrics.space(.sm)));
    }
    const width = DIFF_BAR_WIDTH * rich_scale(ctx);
    {
        var tree = elements.open(ctx);
        defer tree.close();
        var bar = div().w(.{ .fixed = width }).h(.grow).bg(solid);
        // The theme's own diff ink, when it has one, covers the solid token (Targino: Zed's
        // keys).
        if (diff_ink(ctx, solid)) |ink| bar = bar.fill_override(ink);
        try tree.lower(ctx, bar.at(@src()));
    }
    try app_file.blank(ctx, @src(), indent(DIFF_DEPTH));
    const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    try kit.Gap.put_w(ctx, @src(), @max(gap - width, 0));
}

/// The indent of a block line of `row` and the gap after it, before the line's code spans.
fn code_lead(ctx: *Context, row: RowView) Error!void {
    try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
    try kit.Gap.put_w(ctx, @src(), @floatFromInt(ctx.metrics.space(.sm)));
}

/// The text of a line `offset` to the right of its start, from a grapheme start.
fn cut(ctx: *Context, role: titan.metrics.TextRole, text: []const u8, offset: f32) []const u8 {
    if (offset <= 0) return text;
    return text[text_wrap.cut_start(ctx.measure.?, role, text, offset)..];
}

/// Maximum fraction of the timeline occupied by a user message.
const BUBBLE_FRACTION = 0.8;

/// The width of the fold links under a folded user message and the bubble's side padding: a
/// narrow bubble widens to keep its links under it.
fn bubble_fold_width(ctx: *const Context, entry: RowLines) f32 {
    const can_less = entry.user_open or entry.user_more > 0;
    const links = timeline_layout.user_fold_width(
        ctx,
        can_less,
        entry.user_cut,
        entry.user_can_full,
    );
    if (links == 0) return 0;
    return links + bubble_padding(ctx);
}

/// `text` cut with "…" to the room inside `row` in the last layout, less `reserve` (its side
/// padding and what follows the text in it); the whole text when `row` was not laid out.
/// reference: src/gui/app_tools.odin:600 (ui.label_ellipsis of the title)
fn fit_room(
    ctx: *const Context,
    row: titan.Id,
    reserve: f32,
    role: titan.metrics.TextRole,
    text: []const u8,
    buffer: []u8,
) []const u8 {
    const box = ctx.box_of(row) orelse return text;
    // An element that is not laid out yet has an empty box.
    if (box.height <= 0) return text;
    return sidebar.fit_text(ctx, role, text, @max(0, box.width - reserve), buffer);
}

fn bubble_padding(ctx: *const Context) f32 {
    const pad: f32 = @floatFromInt(ctx.metrics.space(.lg));
    return 2 * pad + 2 / @max(1, ctx.metrics.density);
}

/// Keep the terminal's half-cell margins. The cell painter rounds the two edges.
fn cell_bubble(
    marks: Marks,
    ctx: *Context,
    row: RowView,
    lines: []const Line,
    inset: f32,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    var outer = try tree.begin(ctx, div().with_id(try ctx.make_id(@src(), .{ .number = row.index }))
        .w(.{ .percent = 1 }).justify_end());
    defer outer.end(ctx);
    var bubble_box = try outer.begin(ctx, div().tag("user_bubble").bg(.raised).rounded(.round)
        .at(@src()));
    defer bubble_box.end(ctx);
    try bubble_box.lower(ctx, kit.Gap.w(inset / 2));
    var column = try bubble_box.begin(ctx, div().flex_col().at(@src()));
    for (lines, 0..) |line, at| {
        const line_box = try column.begin(ctx, div().key(at).h(.{ .fixed = ctx.metrics.line }));
        try marks.label(ctx, @src(), piece_of(part_of(line, row), line), .{ .wrap = .none });
        line_box.end(ctx);
    }
    column.end(ctx);
    try bubble_box.lower(ctx, kit.Gap.w(inset / 2));
}

/// "Steer" over a message sent into the running turn, at the right edge.
fn steer_tag(ctx: *Context, row: u32) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    const tag = try ctx.make_id(@src(), .{ .number = row });
    try tree.lower(ctx, div().key(row).w(.{ .percent = 1 })
        .h(.{ .fixed = ctx.metrics.chat.action_line }).justify_end().items_center()
        .child(div().with_id(tag).gap(.xs).items_center()
        .child(icon_text(.corner_down_right))
        .child(small_text(elements.text("Steer"), .muted))));
    try titan.Tooltip.new(tag).text("Steered the active turn").side(.above).show(ctx);
}

/// Space from the outside of the outline to the text. A cut edge loses the
/// inner gap, but layout still insets the children by the border thickness.
fn bubble_edge(ctx: *const Context, padded: bool) f32 {
    const border: f32 = @floatFromInt(ctx.metrics.border(.thin));
    return if (padded) @max(border, ctx.metrics.chat.bubble_inner) else border;
}

const CHIP_SRC_BYTES_MAX = 160;

fn bubble(
    view: *View,
    gpa: Allocator,
    root: []const u8,
    revision: u32,
    marks: Marks,
    ctx: *Context,
    row: RowView,
    lines: []const Line,
    width: f32,
    top: f32,
    bottom: f32,
    footer: struct {
        height: f32,
        actions: bool,
        images: ?UserImages,
        tz_offset_s: ?i64,
        session: ?[]const u8 = null,
    },
) Error!void {
    assert(lines.len > 0 and lines.len <= LINES_MAX);
    assert(ctx.metrics.unit == .pixel);
    const group = try ctx.make_id(@src(), .{ .number = row.index });
    const group_tree = try elements.open(ctx).begin_and_close(ctx, div().with_id(group)
        .flex_col().w(.{ .percent = 1 }).items_end());
    defer group_tree.end(ctx);
    // reference: src/gui/app_layout.odin:583-587: the attached images as chips over the bubble,
    // right-aligned, only when the text has no inline "[Image #n]" chip; 6 below them.
    if (lines[0].first and view.rows.items[lines[0].row].image_chips) {
        var chip_srcs: [Images.COUNT_MAX][]const u8 = undefined;
        // An entry id and an ordinal: "entry:<id>#<n>"; a longer source ends the chips.
        var chip_bytes: [Images.COUNT_MAX][CHIP_SRC_BYTES_MAX]u8 = undefined;
        const ts_ms: i64 = if (row.at_s) |sec| sec * 1000 else 0;
        var count: usize = 0;
        while (count < @min(row.image_count, Images.COUNT_MAX)) : (count += 1) {
            const ordinal: u32 = @intCast(count + 1);
            chip_srcs[count] = ImagePipeline.user_src(&chip_bytes[count], row.id, ts_ms, ordinal) orelse
                break;
        }
        const chips_width = @max(view.wrap_width, width);
        if (try timeline_layout.draw_image_chips(ctx, chip_srcs[0..count], chips_width)) |act| {
            view.ctx_menu.open_image(act.src, row.index, ctx.pointer_any());
            ctx.refresh(@src());
        }
        const chip_height = timeline_layout.image_chip_height(ctx);
        try vertical_gap(ctx, @src(), row.index, view.image_chips_height - chip_height);
    }
    const border: f32 = @floatFromInt(ctx.metrics.border(.thin));
    const bubble_tree = try elements.open(ctx).begin_and_close(ctx, div().flex_col()
        .w(.{ .fixed = width }).px(.lg).border(.thin).bg(ctx.options.theme.title_fill)
        .rounded(.bubble).tag("user_bubble"));
    try vertical_gap(ctx, @src(), row.index, top - border);
    const body = ctx.metrics.chat.body_line;
    var chips_arena: std.heap.ArenaAllocator = .init(gpa);
    defer chips_arena.deinit();
    const chips: ContextChips = try .of(
        chips_arena.allocator(),
        row.body,
        row.mention_original_bytes,
    );
    for (lines, 0..) |line, at| {
        if (line.cite) {
            const quote_slice = row.body[line.start..][0..line.len];
            var label_buf: [mention_file.LABEL_BYTES_MAX]u8 = undefined;
            const chip_label = mention_file.Tokens.cite_label(quote_slice, false, &label_buf);
            const src_row = find_cite_source(view, quote_slice);
            const chip_id = try ctx.make_id(@src(), .{ .number = row.index });
            view.selection.add_skip(chip_id);
            const hit = try titan.element.interact(ctx, @src(), chip_id, .{ .tab = null });
            {
                var tree = elements.open(ctx);
                defer tree.close();
                try tree.lower(
                    ctx,
                    div().with_id(chip_id).hit(hit).tag("cite_chip").semantic(.button)
                        .bg(if (hit.hovered) .hover else .surface)
                        .border(.thin).rounded(.round).px(.sm)
                        .items_center().h(.{ .fixed = body })
                        .child(elements.text(chip_label).text_role(.small).text_color(.accent_text)
                        .whitespace_nowrap()),
                );
            }
            var tip_buf: [512]u8 = undefined;
            var tw: std.Io.Writer = .fixed(&tip_buf);
            var qlines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, quote_slice, "\n"), '\n');
            var shown: usize = 0;
            while (qlines.next()) |ql| {
                if (shown >= 6) {
                    tw.writeAll("\n…") catch break;
                    break;
                }
                if (shown > 0) tw.writeByte('\n') catch break;
                var stripped = ql;
                if (std.mem.startsWith(u8, stripped, ">")) stripped = stripped[1..];
                if (std.mem.startsWith(u8, stripped, " ")) stripped = stripped[1..];
                tw.writeAll(stripped) catch break;
                shown += 1;
            }
            if (src_row != null) {
                tw.writeAll("\n\nClick to go to source") catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            }
            try titan.Tooltip.new(chip_id).text(tw.buffered()).side(.above).show(ctx);
            if (hit.fired()) {
                if (src_row) |target_row| {
                    view.point(target_row);
                    ctx.refresh(@src());
                }
            }
            continue;
        }
        const line_text = piece_of(part_of(line, row), line);
        const box = try ctx.make_id(@src(), .{ .number = at });
        const line_open = elements.open(ctx);
        const line_height = if (line.chip) chip_line(ctx) else body;
        var line_box = div().with_id(box).h(.{ .fixed = line_height });
        const has_mention = std.mem.findScalar(u8, line_text, '@') != null;
        if (line.chip or has_mention) line_box = line_box.items_center();
        const line_tree = try line_open.begin_and_close(ctx, line_box);
        view.selection.run(
            box,
            row.index,
            revision,
            line.start + line.piece_start,
            line.start + line.piece_end,
        );
        try bubble_text(view, gpa, root, ctx, marks, &chips, row.index, at, line_text);
        line_tree.end(ctx);
    }
    try vertical_gap(ctx, @src(), row.index, bottom - border);
    bubble_tree.end(ctx);

    // reference: src/gui/app_layout.odin:649 (the shown images under the bubble, then the row
    // of the time and the actions)
    var images_height: f32 = 0;
    if (footer.images) |images| {
        images_height = view.user_images_height(row.index);
        if (images_height > 0) {
            try draw_user_images(gpa, ctx, images, row, view.wrap_width, images_height);
        }
    }
    const action = if (footer.actions) ctx.metrics.chat.action_line else 0;
    if (action > 0) {
        try message_footer(view, null, ctx, row, group, action, footer.tz_offset_s, footer.session);
    }
    try vertical_gap(ctx, @src(), row.index, footer.height - action - images_height);
}

const TurnSpan = struct { start: u32, end: u32, last: bool };

/// Turn range `[start, end)` around `row_index` and whether it is the last non-empty assistant
/// reply of its turn (`reference: src/gui/app_turn_md.odin:14-24`).
fn turn_span(timeline: *const Timeline, row_index: u32) TurnSpan {
    const total = timeline.row_count();
    var start = row_index;
    while (start > 0 and timeline.row(start).kind != .user_message) start -= 1;
    var end = total;
    var last = true;
    var j = row_index + 1;
    while (j < total) : (j += 1) {
        const r = timeline.row(j);
        if (r.kind == .user_message) {
            end = j;
            break;
        }
        if (r.kind == .agent_message and
            std.mem.trim(u8, r.body, " \t\r\n").len > 0)
        {
            last = false;
        }
    }
    return .{ .start = start, .end = end, .last = last };
}

/// Formats `[start, end)` as a Markdown turn document (`src/gui/app_turn_md.odin:27-88`).
pub fn write_turn_markdown(
    timeline: *const Timeline,
    start: u32,
    end: u32,
    out: *std.Io.Writer,
) std.Io.Writer.Error!void {
    var wrote = false;
    var assistant = false;
    var list = false;
    var i = start;
    while (i < end) : (i += 1) {
        const r = timeline.row(i);
        switch (r.kind) {
            .user_message => {
                if (wrote) try out.writeAll("\n\n");
                try out.writeAll("## User\n\n");
                try out.writeAll(std.mem.trim(u8, r.body, " \t\r\n"));
                wrote = true;
                assistant = false;
                list = false;
            },
            .agent_message => {
                const trimmed = std.mem.trim(u8, r.body, " \t\r\n");
                if (trimmed.len == 0) continue;
                if (!assistant) {
                    if (wrote) try out.writeAll("\n\n");
                    try out.writeAll("## Assistant");
                    wrote = true;
                    assistant = true;
                }
                if (wrote) try out.writeAll("\n\n");
                try out.writeAll(trimmed);
                wrote = true;
                list = false;
            },
            .tool_call => {
                if (!assistant) {
                    if (wrote) try out.writeAll("\n\n");
                    try out.writeAll("## Assistant");
                    wrote = true;
                    assistant = true;
                }
                try out.writeAll(if (list) "\n" else "\n\n");
                var label_buf: [tool_row.LABEL_BYTES_MAX]u8 = undefined;
                const label = tool_row.tool_label(r.title, &label_buf);
                try out.writeAll("- ");
                try out.writeAll(label);
                const subj = std.mem.trim(u8, first_line(r.subject), " \t\r\n");
                if (subj.len > 0) {
                    const has_tick = std.mem.findScalar(u8, subj, '`') != null;
                    if (has_tick) {
                        try out.writeAll(" `` ");
                        try out.writeAll(subj);
                        try out.writeAll(" ``");
                    } else {
                        try out.writeAll(" `");
                        try out.writeAll(subj);
                        try out.writeByte('`');
                    }
                }
                const is_bash = r.detail == .tool and
                    (r.detail.tool.verb == .bash or r.detail.tool.verb == .shell_list);
                if (is_bash and r.state != .running) {
                    if (tool_row.exit_code(r.body).code) |code| {
                        if (code > 0) {
                            try out.print(" (exit {d})", .{code});
                        } else if (r.state == .failed) {
                            try out.writeAll(" (failed)");
                        }
                    } else if (r.state == .failed) {
                        try out.writeAll(" (failed)");
                    }
                } else if (r.state == .failed) {
                    try out.writeAll(" (failed)");
                } else if (r.detail == .tool and
                    (r.detail.tool.verb == .edit or r.detail.tool.verb == .write))
                {
                    const cnt = ymir_client.diff.patch_counts(r.patch);
                    if (cnt.add + cnt.del > 0) {
                        try out.print(" (+{d} \xe2\x88\x92{d})", .{ cnt.add, cnt.del });
                    }
                }
                wrote = true;
                list = true;
            },
            else => {},
        }
    }
}

/// Returns the user prompt row index to resend when `row` is the failed assistant message of
/// the current (last) turn and no turn is running. Returns null on normal or stopped turns.
fn failed_turn_prompt_row(timeline: *const Timeline, row: RowView) ?u32 {
    if (row.kind != .agent_message or row.state != .failed) return null;
    if (timeline.busy() or timeline.turn_status == .interrupted) return null;
    if (std.mem.eql(u8, row.extra, "Interrupted")) return null;
    const span = turn_span(timeline, row.index);
    if (!span.last or span.end != timeline.row_count()) return null;
    const prompt = timeline.row(span.start);
    if (prompt.kind != .user_message or prompt.automatic) return null;
    if (std.mem.trim(u8, prompt.body, " \t\r\n").len == 0) return null;
    return span.start;
}

fn message_footer(
    view: *View,
    timeline: ?*const Timeline,
    ctx: *Context,
    row: RowView,
    group: titan.Id,
    height: f32,
    /// Replaces the local timezone offset of the message time (tests).
    tz_offset_s: ?i64,
    session_id: ?[]const u8,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    const footer_id = try ctx.make_id(@src(), .none);
    // The selection input runs before the timeline draws, and its hit pad around the text
    // above reaches into this row: the row's buttons take their presses first.
    view.selection.add_skip(footer_id);
    var footer = try tree.begin(ctx, div().with_id(footer_id).h(.{ .fixed = height }).gap(.md)
        .items_center());
    defer footer.end(ctx);
    const retry_row: ?u32 = if (row.kind == .agent_message)
        if (timeline) |tl| failed_turn_prompt_row(tl, row) else null
    else
        null;
    if (retry_row) |prompt_row| {
        if (try titan.Button.draw(ctx, @src(), "Retry", .{
            .key = .{ .number = row.index },
            .tag = "retry_turn",
            .variant = .secondary,
            .size = .compact,
            .icon = .refresh,
        })) {
            view.retry_row = prompt_row;
            ctx.refresh(@src());
        }
    }
    const copy_src = @src();
    const link_src = @src();
    const layers_src = @src();
    const fork_id = try ctx.make_id(@src(), .{ .number = row.index });
    const group_hit = try ctx.tab_stop(group, .field, 0);
    const over = if (ctx.target_of(group)) |target| ctx.hovered(target) else false;
    const held = ctx.capture != .none and
        (ctx.capture == titan.Clipboard.button_id(footer_id, copy_src, .none) or
            ctx.capture == titan.Clipboard.button_id(footer_id, link_src, .none) or
            ctx.capture == titan.Clipboard.button_id(footer_id, layers_src, .none) or
            ctx.capture == fork_id);
    const option_held = alt_times_shown(view, ctx.now_ms);
    if (!over and !group_hit.ring and !held) {
        if (option_held and row.at_s != null) {
            try draw_message_time(ctx, &footer, row.index, row.at_s, tz_offset_s);
        }
        return;
    }
    const user = row.kind == .user_message;
    if (user) try draw_message_time(ctx, &footer, row.index, row.at_s, tz_offset_s);
    // The reference trims the outer spaces first (app_msg_actions.odin:81-82).
    const trimmed = std.mem.trim(u8, copy_text(row), " \t\r\n\x0b\x0c");
    _ = try titan.Clipboard.draw(ctx, copy_src, trimmed, .{
        .tag = "copy_message",
        .look = .plain_icon,
        .side = height,
        .icon_size = .medium,
        .feedback = .beside_after,
        .gap = .md,
    });
    if (!user) try draw_message_time(ctx, &footer, row.index, row.at_s, tz_offset_s);
    if (!user) {
        if (timeline) |tl| {
            const span = turn_span(tl, row.index);
            if (span.last) {
                if (try titan.Clipboard.draw(ctx, layers_src, null, .{
                    .tag = "copy_turn_md",
                    .look = .plain_icon,
                    .side = height,
                    .icon = .layers,
                    .icon_size = .medium,
                    .tooltip_text = "Copy turn as Markdown",
                    .tooltip_options = .{ .side = .above },
                    .feedback = .beside_after,
                    .gap = .md,
                    .tab = false,
                })) {
                    var buf: [COPY_BYTES_MAX]u8 = undefined;
                    var w: std.Io.Writer = .fixed(&buf);
                    write_turn_markdown(tl, span.start, span.end, &w) catch |err| switch (err) {
                        error.WriteFailed => {},
                    };
                    if (w.buffered().len > 0) try ctx.copy(w.buffered());
                }
            }
        }
    }
    var entry_buf: [32]u8 = undefined;
    const entry_id = if (row.id.len > 0)
        row.id
    else
        std.mem.print(&entry_buf, "row-{d}", .{row.index}) catch "row";
    var link_buf: [256]u8 = undefined;
    const link_text = if (session_id) |sid|
        if (sid.len > 0)
            std.mem.print(
                &link_buf,
                "ymir://session/{s}#{s}",
                .{ sid, entry_id },
            ) catch "ymir://session"
        else
            std.mem.print(&link_buf, "ymir://message/{s}", .{entry_id}) catch "ymir://message"
    else
        std.mem.print(&link_buf, "ymir://message/{s}", .{entry_id}) catch "ymir://message";
    _ = try titan.Clipboard.draw(ctx, link_src, link_text, .{
        .tag = "copy_link",
        .look = .plain_icon,
        .side = height,
        .icon = .link,
        .icon_size = .medium,
        .tooltip_text = "Copy link",
        .tooltip_options = .{ .side = .above },
        .feedback = .beside_after,
        .gap = .md,
        .tab = false,
    });
    const fork = try titan.IconButton.draw(ctx, fork_id, .git_branch, .{
        .shape = .action,
        .side = height,
        .tag = "fork_here",
        .tooltip_text = "Fork here",
    });
    if (fork.fired()) {
        view.fork_request = .from_row(row);
        ctx.refresh(@src());
    }
}

/// The message's local time "HH:MM" with a full-timestamp tooltip "YYYY-MM-DD HH:MM:SS".
/// reference: src/gui/app_msg_actions.odin:89-95
fn draw_message_time(
    ctx: *Context,
    footer: *elements.Tree,
    row_index: u32,
    at_s: ?i64,
    tz_offset_s: ?i64,
) Error!void {
    const seconds = at_s orelse return;
    const offset = tz_offset_s orelse ymir_client.time.local_offset_s(seconds);
    const local = seconds + offset;
    const day_secs: u32 = @intCast(@mod(local, 24 * 60 * 60));
    const hour: u16 = @intCast(day_secs / 3600);
    const min: u16 = @intCast((day_secs % 3600) / 60);
    const sec: u16 = @intCast(day_secs % 60);
    const time_id = try ctx.make_id(@src(), .{ .number = row_index });
    const short = elements.fmt_text("{d:0>2}:{d:0>2}", .{ hour, min });
    try footer.lower(ctx, div().with_id(time_id).tag("message_time").items_center()
        .child(small_text(short, .faint)));
    var full_buf: [32]u8 = undefined;
    const full = format_full_timestamp(&full_buf, local, hour, min, sec);
    try titan.Tooltip.new(time_id).text(full).side(.above).show(ctx);
}
fn message_time(at_s: ?i64, tz_offset_s: ?i64) Element {
    const seconds = at_s orelse return .none;
    const offset = tz_offset_s orelse ymir_client.time.local_offset_s(seconds);
    const local = seconds + offset;
    const minutes: u16 = @intCast(@mod(@divFloor(local, 60), 24 * 60));
    const time = elements.fmt_text("{d:0>2}:{d:0>2}", .{ minutes / 60, minutes % 60 });
    return small_text(time, .faint);
}

fn format_full_timestamp(buf: *[32]u8, local_s: i64, hour: u16, min: u16, sec: u16) []const u8 {
    // Civil date from Unix days (Howard Hinnant's algorithm).
    const z = @divFloor(local_s, 86_400) + 719_468;
    const era = @divFloor(if (z >= 0) z else z - 146_096, 146_097);
    const doe: u64 = @intCast(z - era * 146_097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const day: u64 = doy - (153 * mp + 2) / 5 + 1;
    const month: u64 = if (mp < 10) mp + 3 else mp - 9;
    const year: i64 = y + @as(i64, @intFromBool(month <= 2));
    return std.mem.print(
        buf,
        "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}",
        .{ year, month, day, hour, min, sec },
    ) catch "";
}
const BUBBLE_INK: titan.element.LabelOptions = .{ .color = .strong, .wrap = .none };

/// The rows of a diff chip's card, and its width in logical pixels
/// (reference: src/gui/app_diff_sel.odin:13-14).
const REF_TIP_LINES = 16;
const REF_TIP_W = 520;
const REF_TIP_LINE_BYTES_MAX = 512;

/// The card of a sent diff chip: its path, then up to `REF_TIP_LINES` rows tinted like the
/// diff, under the chip (over it when there is no room).
/// reference: src/gui/app_diff_sel.odin:22-55 (ref_tip_post).
fn draw_ref_card(ctx: *Context, at: titan.metrics.Rect, ref: context_block.DiffRef) Error!void {
    const scale = ctx.metrics.line / 20;
    const window = ctx.metrics.size;
    const small = ctx.text_size(.small, "Ag").height;
    const mono = ctx.text_size(.mono, "Ag").height;
    const rows = std.mem.trimEnd(u8, ref.body, "\n");
    const count = std.mem.count(u8, rows, "\n") + 1;
    const more = count > REF_TIP_LINES;
    const shown: f32 = @floatFromInt(@min(count, REF_TIP_LINES));
    const pad = 10 * scale;
    const width = @min(REF_TIP_W * scale, window.width - 16 * scale);
    if (width <= 0) return;
    const height = small + 6 * scale + shown * mono + (if (more) mono else 0) + 2 * pad;
    const x = @max(8 * scale, @min(at.x + at.width - width, window.width - width - 8 * scale));
    var y = at.y + at.height + 6 * scale;
    if (y + height > window.height - 8 * scale) y = at.y - 6 * scale - height;
    var tree = elements.open(ctx);
    defer tree.close();
    // The pointer passes through: the chip under the card keeps its hover.
    const card = div().anchored().left(x).top(y).layer(.tooltip).pointer_passthrough()
        .tag("diff_ref_card").flex_col().w(.{ .fixed = width }).h(.{ .fixed = height })
        .bg(.surface).border_1().border_color(.border_focus).rounded(.round)
        .overflow_hidden().inset_y(pad)
        .child(div().w(.grow).h(.{ .fixed = small }).overflow_x_hidden().inset_x(pad)
            .child(elements.text(ref.path).text_role(.small).text_color(.muted)
            .whitespace_nowrap()))
        .child(div().h(.{ .fixed = 6 * scale }));
    var lines = std.mem.splitScalar(u8, rows, '\n');
    var index: u32 = 0;
    while (lines.next()) |line| : (index += 1) {
        if (index == REF_TIP_LINES) break;
        const fill: titan.command.ColorToken = if (std.mem.startsWith(u8, line, "+"))
            .diff_add
        else if (std.mem.startsWith(u8, line, "-")) .diff_remove else .none;
        var buffer: [REF_TIP_LINE_BYTES_MAX]u8 = undefined;
        _ = card.child(div().key(index).w(.grow).h(.{ .fixed = mono }).bg(fill)
            .overflow_x_hidden().inset_x(pad)
            .child(elements.fmt_text("{s}", .{detab(line, &buffer)}).text_role(.mono)
            .whitespace_nowrap()));
    }
    if (more) {
        _ = card.child(elements.text("…").text_role(.mono).text_color(.faint)
            .whitespace_nowrap());
    }
    try tree.lower(ctx, card);
}

/// `line` with each tab as four spaces, cut at the buffer.
fn detab(line: []const u8, buffer: *[REF_TIP_LINE_BYTES_MAX]u8) []const u8 {
    var len: usize = 0;
    for (line) |byte| {
        const width: usize = if (byte == '\t') 4 else 1;
        if (len + width > buffer.len) break;
        if (byte == '\t') @memset(buffer[len..][0..4], ' ') else buffer[len] = byte;
        len += width;
    }
    return buffer[0..len];
}

/// Draw numbered image markers and context markers as the same padded label used in the
/// composer. The diff chip under the pointer shows its lines in a card.
fn bubble_text_images(
    ctx: *Context,
    marks: Marks,
    chips: *const ContextChips,
    text: []const u8,
) Error!void {
    var start: u32 = 0;
    for (0..text.len) |_| {
        const chip = next_bubble_chip(text, start, chips) orelse break;
        if (start < chip.start) {
            var ink = BUBBLE_INK;
            ink.key = .{ .number = start };
            try marks.label(ctx, @src(), text[start..chip.start], ink);
        }
        const id = try ctx.make_id(@src(), .{ .number = chip.start });
        switch (chip.kind) {
            .image => |marker| {
                var buffer: [9]u8 = undefined;
                const name = marker.label(&buffer);
                try inline_chip.draw(ctx, id, name, .{
                    .advance = Images.sent_advance(ctx.measure.?, ctx.metrics.density, name),
                    .kind = .image,
                    .tag = "message_image_chip",
                });
            },
            .context => |record| {
                const advance = context_advance(ctx.measure.?, ctx.metrics.density, record.label);
                const kind = inline_chip.kind_of(record.kind);
                const look: inline_chip.Look = switch (record.kind) {
                    .workflow => .{
                        .advance = advance,
                        .kind = kind,
                        .tag = "message_context_chip",
                        .icon = .layers_2,
                        .file_icon = null,
                    },
                    .secret => .{
                        .advance = advance,
                        .kind = kind,
                        .tag = "secret_mention_chip",
                        .icon = .lock,
                        .file_icon = null,
                    },
                    .quote, .subagent => .{
                        .advance = advance,
                        .kind = kind,
                        .tag = "message_context_chip",
                        .icon = .message_square,
                        .file_icon = null,
                    },
                    .diff, .file, .symbol => .{
                        .advance = advance,
                        .kind = kind,
                        .tag = "message_context_chip",
                        .file_icon = if (record.path.len > 0)
                            titan.command.FileIcon.from_path(record.path)
                        else
                            .default,
                    },
                    .image => .{
                        .advance = advance,
                        .kind = kind,
                        .tag = "message_context_chip",
                        .file_icon = .image,
                    },
                    .paste, .text => .{
                        .advance = advance,
                        .kind = kind,
                        .tag = "message_context_chip",
                        .icon = .file,
                        .file_icon = null,
                    },
                };
                try inline_chip.draw(ctx, id, record.label, look);
                if (context_block.diff_ref(record.body)) |ref| {
                    if (ctx.target_of(id)) |target| {
                        if (ctx.hovered(target)) try draw_ref_card(ctx, target.box, ref);
                    }
                }
            },
            .file => |path| {
                try inline_chip.draw(ctx, id, path, .{
                    .advance = context_advance(ctx.measure.?, ctx.metrics.density, path),
                    .kind = .file,
                    .tag = "message_file_chip",
                    .file_icon = titan.command.FileIcon.from_path(path),
                });
            },
        }
        start = chip.end;
    }
    if (start < text.len) try marks.label(ctx, @src(), text[start..], BUBBLE_INK);
}

/// Draw user bubble text with mention chips (`mention_chips.zig`) and numbered image chips.
fn bubble_text(
    view: *View,
    gpa: Allocator,
    root: []const u8,
    ctx: *Context,
    marks: Marks,
    chips: *const ContextChips,
    row_index: u32,
    line_at_row: usize,
    text: []const u8,
) Error!void {
    // A line with a context chip keeps the runs of its layout (`bubble_runs`).
    if (std.mem.findScalar(u8, text, '@') == null or chips.next(text, 0) != null) {
        return bubble_text_images(ctx, marks, chips, text);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const tokens = mention_chips.bubble_mention_tokens(
        alloc,
        text,
        &.{},
        chips.records,
    ) catch {
        return bubble_text_images(ctx, marks, chips, text);
    };
    if (tokens.spans.len == 0) {
        return bubble_text_images(ctx, marks, chips, text);
    }
    var cursor: usize = 0;
    for (tokens.spans, 0..) |span, si| {
        if (span.lo > cursor) {
            try bubble_text_images(ctx, marks, chips, tokens.text[cursor..span.lo]);
        }
        var label_buf: [mention_chips.MENTION_CHIP_NAME_MAX + 96]u8 = undefined;
        const label = mention_chips.chip_label(tokens.text, span, &label_buf);
        const row_hi = @as(u64, row_index) << 32;
        const line_mid = @as(u64, @intCast(line_at_row)) << 12;
        const chip_key: u64 = row_hi | line_mid | @as(u64, @intCast(si));
        const res = try mention_chips.draw_chip(
            ctx,
            @src(),
            &span,
            label,
            .{ .number = chip_key },
        );
        if (res.id != .none) view.selection.add_skip(res.id);
        if (res.activated and span.path.len > 0) {
            const resolved = mention_chips.mention_chip_path(
                alloc,
                root,
                span.path,
                home_dir(),
            ) catch span.path;
            if (resolved.len <= view.source_bytes.len) {
                view.open_source(.{ .path = resolved, .line = null });
                ctx.refresh(@src());
            }
        }
        cursor = span.hi;
    }
    if (cursor < tokens.text.len) {
        try bubble_text_images(ctx, marks, chips, tokens.text[cursor..]);
    }
}

const WORK_CAPTION_BYTES_MAX = 128;

/// The work row's caption in plain words: "Show Work · 3 tools · ran 1 command · 1 running".
/// The parts the reference fold row has (src/gui/app_markdown.odin:1143-1156), plus the live
/// count, since this row also shows while the turn runs; a zero count says nothing.
fn work_caption(
    buffer: *[WORK_CAPTION_BYTES_MAX]u8,
    expanded: bool,
    entry: RowLines,
) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    // 4 counts of u32 fit: the longest caption is under 100 bytes.
    w.print("{s} Work · {d} {s}", .{
        if (expanded) "Hide" else "Show",
        entry.tools,
        if (entry.tools == 1) "tool" else "tools",
    }) catch unreachable;
    if (entry.commands > 0) w.print(" · ran {d} {s}", .{
        entry.commands,
        if (entry.commands == 1) "command" else "commands",
    }) catch unreachable;
    if (entry.running > 0) w.print(" · {d} running", .{entry.running}) catch unreachable;
    if (entry.failed > 0) w.print(" · {d} failed", .{entry.failed}) catch unreachable;
    return w.buffered();
}

/// Kit-built finished-turn fold summary row:
/// "── Show Work · 15m 50s · edited 2 files +12 -3 · ran 4 commands · 1 failed › ──"
/// Drops commands, then files (and their counts) when narrower than `tw - 2 * 40 * S`.
/// reference: a0301b53d:src/gui/app_markdown.odin:1143-1190 (fold_row),
/// src/i18n/i18n.odin:810-811, 825-828, 851
fn draw_turn_fold_row(
    tree: *elements.Tree,
    ctx: *Context,
    fold: turn_fold.Fold,
    row_width: f32,
    hot: bool,
) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    const scale = rich_scale(ctx);
    const hairline_gap: f32 = if (pixels) 16 * scale else 1;
    const count_gap: f32 = if (pixels) 6 * scale else 1;
    const chevron_gap: f32 = if (pixels) 4 * scale else 1;
    const chevron_w: f32 = if (pixels) 14 * scale else 1;
    const rule_h: f32 = if (pixels) @max(scale, 1) else 1;

    var dur_buf: [turn_fold.DURATION_BYTES_MAX]u8 = undefined;
    var base_buf: [WORK_CAPTION_BYTES_MAX]u8 = undefined;
    var base_w: std.Io.Writer = .fixed(&base_buf);
    if (fold.dur_ms > 0) {
        const dur = turn_fold.format_duration(&dur_buf, fold.dur_ms);
        base_w.print("Show Work · {s}", .{dur}) catch unreachable;
    } else {
        base_w.writeAll("Show Work") catch unreachable;
    }
    const base_text = base_w.buffered();

    var files_buf: [48]u8 = undefined;
    const files_text: []const u8 = if (fold.files > 0) blk: {
        var fw: std.Io.Writer = .fixed(&files_buf);
        fw.print(" · edited {d} {s}", .{
            fold.files,
            if (fold.files == 1) "file" else "files",
        }) catch unreachable;
        break :blk fw.buffered();
    } else "";

    var cmds_buf: [48]u8 = undefined;
    const cmds_text: []const u8 = if (fold.cmds > 0) blk: {
        var cw: std.Io.Writer = .fixed(&cmds_buf);
        cw.print(" · ran {d} {s}", .{
            fold.cmds,
            if (fold.cmds == 1) "command" else "commands",
        }) catch unreachable;
        break :blk cw.buffered();
    } else "";

    var fail_buf: [32]u8 = undefined;
    const fail_text: []const u8 = if (fold.failed > 0) blk: {
        var ew: std.Io.Writer = .fixed(&fail_buf);
        ew.print(" · {d} failed", .{fold.failed}) catch unreachable;
        break :blk ew.buffered();
    } else "";

    const has_counts = fold.files > 0 and (fold.add > 0 or fold.del > 0);
    const counts_w: f32 = if (has_counts) blk: {
        var add_buf: [kit.DiffStat.COUNT_BYTES_MAX]u8 = undefined;
        var del_buf: [kit.DiffStat.COUNT_BYTES_MAX]u8 = undefined;
        var total: f32 = 0;
        if (fold.add > 0) {
            total += ctx.text_size(.mono, kit.DiffStat.signed(&add_buf, '+', fold.add)).width;
        }
        if (fold.del > 0) {
            if (fold.add > 0) total += count_gap;
            total += ctx.text_size(.mono, kit.DiffStat.signed(&del_buf, '-', fold.del)).width;
        }
        break :blk total;
    } else 0;

    const lw = ctx.text_size(.small, base_text).width;
    var filew: f32 = if (files_text.len > 0)
        ctx.text_size(.small, files_text).width + (if (counts_w > 0) counts_w + count_gap else 0)
    else
        0;
    var cmdw: f32 = if (cmds_text.len > 0) ctx.text_size(.small, cmds_text).width else 0;
    const failw: f32 = if (fail_text.len > 0) ctx.text_size(.small, fail_text).width else 0;
    const room: f32 = if (pixels) row_width - 2 * 40 * scale else row_width - 4;
    var show_cmds = cmds_text.len > 0;
    var show_files = files_text.len > 0;
    if (show_cmds and lw + filew + cmdw + failw + chevron_gap + chevron_w > room) {
        show_cmds = false;
        cmdw = 0;
    }
    if (show_files and lw + filew + failw + chevron_gap + chevron_w > room) {
        show_files = false;
        filew = 0;
    }

    const color: ColorToken = if (hot) .text else .faint_text;
    try tree.lower(ctx, if (pixels) kit.Rule.h(rule_h) else kit.Markdown.rule_element(ctx));
    try tree.lower(ctx, kit.Gap.w(hairline_gap));
    try tree.lower(ctx, small_text(elements.text(base_text), color));
    if (show_files) {
        try tree.lower(ctx, small_text(elements.text(files_text), color));
        if (has_counts) {
            try tree.lower(ctx, kit.Gap.w(count_gap));
            try tree.lower(ctx, kit.DiffStat.new(fold.add, fold.del, count_gap));
        }
    }
    if (show_cmds) {
        try tree.lower(ctx, small_text(elements.text(cmds_text), color));
    }
    if (fail_text.len > 0) {
        try tree.lower(ctx, small_text(elements.text(fail_text), .danger));
    }
    try tree.lower(ctx, kit.Gap.w(chevron_gap));
    try tree.lower(ctx, kit.Chevron.new(!fold.folded).icon_size(.medium).text_color(color));
    try tree.lower(ctx, kit.Gap.w(hairline_gap));
    try tree.lower(ctx, if (pixels) kit.Rule.h(rule_h) else kit.Markdown.rule_element(ctx));
}

/// The line of script `row`: what it does or did, its state, and its time. `Phase` gives the word;
/// the icon or the mark before it repeats the state without color.
fn draw_script_head(
    view: *View,
    ctx: *Context,
    timeline: *const Timeline,
    row: RowView,
    now_unix_ms: i64,
    row_hot: bool,
) Error!void {
    assert(is_script(row));
    var tree = elements.open(ctx);
    defer tree.close();
    const phase_now = script_card.Phase.of(row);
    const running = phase_now == .running;
    var calls: script_card.Calls = .{};
    for (row.index + 1..calls_end(timeline, row.index)) |index| {
        const call = timeline.row(@intCast(index));
        if (script_of(timeline, call) == row.index) calls.add(call);
    }
    const tool = row.detail.tool;
    const has_clock = now_unix_ms > 0 and tool.started_ms > 0;
    const live_ms = if (has_clock) @max(0, now_unix_ms -| tool.started_ms) else 0;
    const ms = if (running) live_ms else tool.duration_ms orelse 0;
    if (running and has_clock) {
        const wait_ms: u64 = @intCast(1000 - @mod(live_ms, 1000));
        ctx.wake_at(ctx.now_ms +| wait_ms, @src());
    }
    var time_buffer: [script_card.TIME_BYTES_MAX]u8 = undefined;
    const time = script_card.time_text(&time_buffer, ms, phase_now);
    var summary_buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    const known = script_card.summary(timeline, row, &calls, &summary_buffer);
    var summary_line: tool_row.FactLine = .{};
    const summary = tool_row.script_summary(row, known, calls.total_of(row) > 0, &summary_line);
    var name_buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    const name = script_card.accessible_name(phase_now, summary, time, &name_buffer);

    const pixels = ctx.metrics.unit == .pixel;
    const failure = phase_now.is_failure();
    const has_body = view.open.isSet(row.index) or
        script_card.Phase.of(row).is_failure() or
        (row.index < view.rows.items.len and view.rows.items[row.index].count > 1);
    const cm_head: ?kit.ScriptCard.Scope = if (pixels)
        try kit.ScriptCard.begin_header(ctx, @src(), failure, has_body)
    else
        null;
    defer if (cm_head) |s| s.end(ctx);
    const icon_color: ColorToken = if (pixels)
        (if (failure) .danger else .accent)
    else if (running)
        .accent
    else if (failure)
        .danger
    else
        .success;
    const icon: titan.command.Icon = if (pixels)
        .circle_dot
    else
        tool_row.tool_row_icon(row.title, row.subject);
    const action = try tree.lower_id(ctx, kit.IconTile.lane(icon).text_color(icon_color)
        .semantic(.button).accessible_label(name).at(@src()));
    chevron_press(view, ctx, timeline, action, row.index);
    const step = if (running and pixels) titan.anim_step(ctx, @src()) else null;
    if (!pixels) {
        try tree.lower(ctx, kit.ShimmerLabel.new("Script", live_sweep(ctx, step))
            .text_color(if (row_hot) .strong else .tool));
    }

    const title_text = if (pixels and summary.len == 0) "Codemode" else summary;
    const summary_id = try ctx.make_id(@src(), .none);
    var fit_buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    const shown = fit_room(ctx, summary_id, 0, .ui, title_text, &fit_buffer);
    const summary_ink: ColorToken = if (pixels) .strong else .muted;
    if (pixels) {
        try tree.lower(ctx, div().with_id(summary_id).items_center().overflow_x_hidden()
            .child(elements.text(shown).text_color(summary_ink).whitespace_nowrap()));
    } else {
        try tree.lower(ctx, div().with_id(summary_id).w(.grow).items_center().overflow_x_hidden()
            .child(elements.text(shown).text_color(summary_ink).whitespace_nowrap()));
    }
    if (shown.len != title_text.len) {
        try titan.Tooltip.new(summary_id).text(title_text).side(.above).show(ctx);
    }

    const columns = view.wrap_width / ctx.metrics.line;
    if (pixels) {
        var meta_buf: [96]u8 = undefined;
        const stopped = phase_now == .stopped;
        const meta_color: ColorToken = if (running)
            .accent
        else if (failure)
            .danger
        else if (stopped)
            .muted
        else
            .success;
        const meta_text: []const u8 = if (running)
            "● Running…"
        else if (stopped) blk: {
            break :blk if (time.len > 0)
                std.mem.print(&meta_buf, "stopped · {s}", .{time}) catch "stopped"
            else
                "stopped";
        } else if (failure) blk: {
            const w = phase_now.word();
            break :blk if (time.len > 0)
                std.mem.print(&meta_buf, "✕ {s} · {s}", .{ w, time }) catch "✕ error"
            else
                std.mem.print(&meta_buf, "✕ {s}", .{w}) catch "✕ error";
        } else if (calls.total > 0 and time.len > 0)
            std.mem.print(&meta_buf, "✓ {d} {s} · {s}", .{
                calls.total,
                if (calls.total == 1) "call" else "calls",
                time,
            }) catch "✓ ok"
        else if (calls.total > 0)
            std.mem.print(&meta_buf, "✓ {d} {s}", .{
                calls.total,
                if (calls.total == 1) "call" else "calls",
            }) catch "✓ ok"
        else if (time.len > 0)
            std.mem.print(&meta_buf, "✓ {s}", .{time}) catch "✓ ok"
        else
            "✓ ok";
        if (stopped) {
            try tree.lower(ctx, elements.text(titan.command.Icon.square.glyph())
                .icon(.square).icon_size(.small).text_color(.muted).whitespace_nowrap());
        }
        try tree.lower(ctx, elements.text(meta_text).tag("tool_clock")
            .text_role(.mono).text_color(meta_color).whitespace_nowrap());
        try tree.lower(ctx, div().w(.grow));

        const wrapped = view.out_wraps(row.index, true);
        const wrap_id = try ctx.make_id(@src(), .none);
        const wrap_hit = try titan.element.interact(ctx, @src(), wrap_id, .{ .tab = null });
        const wrap_fg: ColorToken = if (wrapped) .strong else if (wrap_hit.hovered) .text else .muted;
        var wrap_btn = div().with_id(wrap_id).tag("code_wrap").semantic(.button)
            .accessible_label(if (wrapped) "Disable line wrap" else "Toggle line wrap")
            .px(.xs).py(.xs).rounded(.inner).items_center()
            .child(elements.text(titan.command.Icon.wrap.glyph()).icon(.wrap).icon_size(.small)
            .text_color(wrap_fg).whitespace_nowrap());
        if (wrapped) wrap_btn = wrap_btn.bg(.selection) else if (wrap_hit.hovered) wrap_btn = wrap_btn.bg(.hover);
        try tree.lower(ctx, wrap_btn);
        try titan.Tooltip.new(wrap_id).text(if (wrapped) "Disable line wrap" else "Toggle line wrap")
            .side(.above).show(ctx);
        if (wrap_hit.clicked) {
            view.toggle_output_wrap(row.index, true);
            ctx.refresh(@src());
        }

        const copied = if (view.copied) |c|
            c.row == row.index and c.part == .code and ctx.now_ms < c.until_ms
        else
            false;
        if (copied) ctx.wake_at(view.copied.?.until_ms, @src());
        const copy_id = try ctx.make_id(@src(), .none);
        const copy_hit = try titan.element.interact(ctx, @src(), copy_id, .{ .tab = null });
        const copy_fg: ColorToken = if (copied) .success else if (copy_hit.hovered) .text else .muted;
        const copy_ic: titan.command.Icon = if (copied) .check else .copy;
        var copy_btn = div().with_id(copy_id).tag("code_copy").semantic(.button)
            .accessible_label("Copy Lua script").px(.xs).py(.xs).rounded(.inner).items_center()
            .child(elements.text(copy_ic.glyph()).icon(copy_ic).icon_size(.small)
            .text_color(copy_fg).whitespace_nowrap());
        if (copy_hit.hovered) copy_btn = copy_btn.bg(.hover);
        try tree.lower(ctx, copy_btn);
        try titan.Tooltip.new(copy_id).text(if (copied) "Copied" else "Copy Lua script")
            .side(.above).show(ctx);
        if (copy_hit.clicked) try view.copy_row(ctx, row, .code);

        const chevron = kit.Chevron.new(view.open.isSet(row.index)).text_color(.muted);
        try tree.lower(ctx, chevron.icon_size(.normal));
        return;
    }

    // Cell mode (TUI): preserve compact status pill, call count, time, and chevron.
    const word = if (phase_now == .passed) "" else phase_now.word();
    const word_color: ColorToken = if (failure) .danger else .muted;
    if (failure or phase_now == .stopped) {
        const mark: titan.command.Icon = if (failure) .close else .square;
        try tree.lower(ctx, elements.text(mark.glyph()).icon(mark).text_color(word_color)
            .whitespace_nowrap());
    }
    if (word.len > 0) {
        const label = small_text(elements.text(word).tag("script_state"), word_color);
        try tree.lower(ctx, div().items_center().child(label));
    }
    if (calls.total > 0 and columns >= SCRIPT_COUNT_LINES_MIN) {
        const noun = if (calls.total == 1) "call" else "calls";
        const count = elements.fmt_text("{d} {s}", .{ calls.total, noun });
        try tree.lower(ctx, small_text(count.tag("script_count"), .muted));
    }
    if (time.len > 0 and columns >= SCRIPT_TIME_LINES_MIN) {
        try tree.lower(ctx, small_text(elements.text(time).tag("tool_clock"), .muted));
    }
    const chevron = kit.Chevron.new(view.open.isSet(row.index)).text_color(.muted);
    try tree.lower(ctx, chevron.icon_size(.normal));
}

/// The title of a section, with the mark that opens and closes it; true: it was pressed.
fn draw_section_title(ctx: *Context, closed: bool, title: []const u8) Error!bool {
    var tree = elements.open(ctx);
    defer tree.close();
    const id = try ctx.make_id(@src(), .none);
    const title_id = try ctx.make_id(@src(), .none);
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    const pixel = ctx.metrics.unit == .pixel;
    const hovered = hit.hovered;
    const fg: ColorToken = if (hovered) .text else .muted;
    var fit_buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    const shown = fit_room(ctx, title_id, 0, .ui, title, &fit_buffer);
    const chevron = kit.Chevron.new(!closed).icon_size(.small).text_color(fg);
    var box = div().with_id(id).tag("script_section").semantic(.button)
        .accessible_label(title).w(.grow).h(.grow).items_center()
        .gap(if (pixel) .xs else .sm);
    if (pixel and hovered) box = box.bg(.hover).rounded(.inner);
    try tree.lower(ctx, box
        .child(chevron)
        .child(div().with_id(title_id).w(.grow).overflow_x_hidden()
        .child(elements.text(shown).text_color(fg).whitespace_nowrap())));
    return hit.fired();
}

/// The title row of a section of open script `row`, then its actions. An action that does not
/// show keeps its place, so that the title has the same room at rest, hover and focus.
fn draw_script_section(
    view: *View,
    ctx: *Context,
    timeline: *const Timeline,
    row: RowView,
    line: Line,
    draw_options: DrawOptions,
) Error!void {
    assert(is_script(row));
    assert(line.kind == .section);
    const pixels = ctx.metrics.unit == .pixel;
    if (pixels and line.section == .calls) {
        const failure = script_card.Phase.of(row).is_failure();
        const closed = !view.calls_open.isSet(row.index);
        const bar_scope = try kit.ScriptCard.begin_section_bar(ctx, @src(), failure, false);
        defer bar_scope.end(ctx);
        var bar_tree = elements.open(ctx);
        defer bar_tree.close();
        const bar_id = try ctx.make_id(@src(), .none);
        const hit = try titan.element.interact(ctx, @src(), bar_id, .{ .tab = null });
        var title_buf: [64]u8 = undefined;
        const label = std.mem.print(&title_buf, "Executed calls ({d})", .{line.len}) catch
            "Executed calls";
        const fg: ColorToken = if (hit.hovered) .strong else .muted;
        var btn = div().with_id(bar_id).tag("script_section").semantic(.button)
            .accessible_label(label).flex_row().w(.grow).h(.grow).items_center().gap(.sm)
            .child(small_text(elements.text(label), fg));
        if (line.start > 0) {
            var fail_buf: [32]u8 = undefined;
            const fl = std.mem.print(&fail_buf, "· {d} failed", .{line.start}) catch "";
            btn = btn.child(small_text(elements.text(fl), .danger));
        }
        btn = btn.child(div().w(.grow))
            .child(kit.Chevron.new(!closed).icon_size(.small).text_color(fg));
        try bar_tree.lower(ctx, btn);
        if (hit.fired()) {
            view.toggle_script(row.index, .calls_open);
            ctx.refresh(@src());
        }
        return;
    }
    if (pixels and line.section == .output) {
        const failure = script_card.Phase.of(row).is_failure();
        const closed = view.output_closed.isSet(row.index);
        const has_out = line.len > 0;
        const bar_scope = try kit.ScriptCard.begin_section_bar(
            ctx,
            @src(),
            failure,
            closed or !has_out,
        );
        defer bar_scope.end(ctx);
        const toggle_id = try ctx.make_id(@src(), .none);
        const toggle_hit = try titan.element.interact(ctx, @src(), toggle_id, .{ .tab = null });
        const fg: ColorToken = if (toggle_hit.hovered) .strong else .muted;
        const status_txt: []const u8 = if (!has_out)
            ""
        else if (failure)
            "✕ error"
        else
            "✓ ok";
        const status_col: ColorToken = if (failure) .danger else .success;
        const left_label: []const u8 = if (!has_out) "Output (none)" else "Output";
        {
            var left_tree = elements.open(ctx);
            defer left_tree.close();
            var lbtn = div().with_id(toggle_id).tag("script_section").semantic(.button)
                .accessible_label(left_label).flex_row().w(.grow).h(.grow).items_center().gap(.sm)
                .child(small_text(elements.text(left_label), fg));
            if (status_txt.len > 0) {
                lbtn = lbtn.child(elements.text(status_txt).text_role(.mono)
                    .text_color(status_col).whitespace_nowrap());
            }
            try left_tree.lower(ctx, lbtn);
        }
        if (toggle_hit.fired() and has_out) {
            view.toggle_script(row.index, .output_closed);
            ctx.refresh(@src());
        }
        if (has_out) {
            if (line.more) {
                const full = view.output_full.isSet(row.index);
                const all_id = try ctx.make_id(@src(), .none);
                const all_hit = try titan.element.interact(ctx, @src(), all_id, .{ .tab = null });
                const all_lbl = if (full) "Show less" else "Show all";
                var atree = elements.open(ctx);
                defer atree.close();
                var abtn = div().with_id(all_id).tag("output_all").semantic(.button)
                    .accessible_label(all_lbl).px(.sm).py(.xs).rounded(.inner).items_center()
                    .child(small_text(elements.text(all_lbl), if (all_hit.hovered) .strong else .muted));
                if (all_hit.hovered) abtn = abtn.bg(.hover);
                try atree.lower(ctx, abtn);
                if (all_hit.fired()) {
                    view.toggle_script(row.index, .output_full);
                    ctx.refresh(@src());
                }
            }
            const s_id = try ctx.make_id(@src(), .none);
            const r_id = try ctx.make_id(@src(), .none);
            const is_raw = view.script_raw.isSet(row.index);
            const mode = try kit.ScriptCard.draw_mode_switch(ctx, s_id, r_id, is_raw);
            if (mode.structured and is_raw) {
                view.toggle_script(row.index, .script_raw);
                ctx.refresh(@src());
            } else if (mode.raw and !is_raw) {
                view.toggle_script(row.index, .script_raw);
                ctx.refresh(@src());
            }

            const out_wrapped = view.out_wraps(row.index, true);
            const owrap_id = try ctx.make_id(@src(), .none);
            const owrap_hit = try titan.element.interact(ctx, @src(), owrap_id, .{ .tab = null });
            const owrap_fg: ColorToken = if (out_wrapped)
                .strong
            else if (owrap_hit.hovered)
                .text
            else
                .muted;
            {
                var wtree = elements.open(ctx);
                defer wtree.close();
                var wbtn = div().with_id(owrap_id).tag("output_wrap").semantic(.button)
                    .accessible_label(if (out_wrapped) "Disable line wrap" else "Wrap lines")
                    .px(.xs).py(.xs).rounded(.inner).items_center()
                    .child(elements.text(titan.command.Icon.wrap.glyph()).icon(.wrap)
                    .icon_size(.small).text_color(owrap_fg).whitespace_nowrap());
                if (out_wrapped) {
                    wbtn = wbtn.bg(.selection);
                } else if (owrap_hit.hovered) {
                    wbtn = wbtn.bg(.hover);
                }
                try wtree.lower(ctx, wbtn);
            }
            if (owrap_hit.fired()) {
                view.toggle_output_wrap(row.index, true);
                ctx.refresh(@src());
            }

            const copied = if (view.copied) |c|
                c.row == row.index and c.part == .output and ctx.now_ms < c.until_ms
            else
                false;
            if (copied) ctx.wake_at(view.copied.?.until_ms, @src());
            const copy_id = try ctx.make_id(@src(), .none);
            const copy_hit = try titan.element.interact(ctx, @src(), copy_id, .{ .tab = null });
            const copy_fg: ColorToken = if (copied) .success else if (copy_hit.hovered) .text else .muted;
            const copy_ic: titan.command.Icon = if (copied) .check else .copy;
            var rtree = elements.open(ctx);
            defer rtree.close();
            var copy_btn = div().with_id(copy_id).tag("output_copy").semantic(.button)
                .accessible_label("Copy output").px(.xs).py(.xs).rounded(.inner).items_center()
                .child(elements.text(copy_ic.glyph()).icon(copy_ic).icon_size(.small)
                .text_color(copy_fg).whitespace_nowrap());
            if (copy_hit.hovered) copy_btn = copy_btn.bg(.hover);
            try rtree.lower(ctx, copy_btn);
            if (copy_hit.clicked) try view.copy_row(ctx, row, .output);

            const chev_id = try ctx.make_id(@src(), .none);
            const chev_hit = try titan.element.interact(ctx, @src(), chev_id, .{ .tab = null });
            try rtree.lower(ctx, div().with_id(chev_id).semantic(.button)
                .accessible_label(if (closed) "Expand output" else "Collapse output")
                .px(.xs).items_center()
                .child(kit.Chevron.new(!closed).icon_size(.small).text_color(fg)));
            if (chev_hit.fired()) {
                view.toggle_script(row.index, .output_closed);
                ctx.refresh(@src());
            }
        }
        return;
    }

    var tree = elements.open(ctx);
    defer tree.close();
    const lead = indent(depth_of(row) + 1);
    try app_file.blank(ctx, @src(), lead);
    const is_raw_shown = view.script_raw.isSet(row.index);
    var buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    const title = switch (line.section) {
        .files, .commands, .returned => return draw_script_fact(ctx, timeline, row, line.section),
        .raw => if (is_raw_shown) "Hide script / raw output" else "Show script / raw output",
        .calls => script_card.calls_title(line.len, line.start, &buffer),
        .code => script_card.code_title(
            line.start,
            line.len,
            script_card.is_repaired(row),
            &buffer,
        ),
        .output => blk: {
            if (line.len == 0) {
                return tree.lower(ctx, muted_text("Output (none)").tag("script_section"));
            }
            const scroll = view.output_scrolls.get(row.index);
            const at_end = scroll == null or scroll.?.back == 0;
            break :blk if (at_end or line.start == line.len)
                script_card.output_title(line.start, line.len, &buffer)
            else
                std.mem.print(&buffer, "Output · {d} of {d} lines", .{
                    line.start,
                    line.len,
                }) catch unreachable;
        },
        .result => unreachable,
    };
    const closed = switch (line.section) {
        .calls => !view.calls_open.isSet(row.index),
        .code => view.code_closed.isSet(row.index),
        .output => view.output_closed.isSet(row.index),
        .raw => !is_raw_shown,
        .result, .files, .commands, .returned => unreachable,
    };
    if (try draw_section_title(ctx, closed, title)) {
        view.toggle_script(row.index, switch (line.section) {
            .calls => .calls_open,
            .code => .code_closed,
            .output => .output_closed,
            .raw => .script_raw,
            .result, .files, .commands, .returned => unreachable,
        });
        ctx.refresh(@src());
    }
    if (line.section == .calls or line.section == .raw) return;

    const section = line.section;
    var shown: std.EnumSet(ScriptAction) = .initMany(&.{ .wrap, .copy });
    if (line.more) shown.insert(.all);

    const keyboard = if (draw_options.focused) view.cursor_script(timeline) else null;
    const has_keys = keyboard == row.index;
    const active = (view.hot_script orelse keyboard) == row.index;
    const btn_gap = ctx.metrics.gap(.sm);
    var first_action = true;
    var actions = shown.iterator();
    while (actions.next()) |action| {
        if (!first_action) try tree.lower(ctx, kit.Gap.w(btn_gap));
        first_action = false;
        const on = action_on(view, ctx, row, section, action);
        if (!active and action != .all) {
            try tree.lower(ctx, kit.Gap.w(action_width(ctx, action, section, on, false)));
            continue;
        }
        try draw_script_action(view, ctx, row, section, action, on, active and has_keys);
    }
}

/// What script `row` did, from its result and its calls.
fn script_facts(timeline: *const Timeline, row: RowView) tool_row.ScriptFacts {
    var facts: tool_row.ScriptFacts = .init(row);
    for (row.index + 1..calls_end(timeline, row.index)) |index| {
        const call = timeline.row(@intCast(index));
        if (script_of(timeline, call) == row.index) facts.add(call);
    }
    return facts;
}

fn fact_line(facts: *const tool_row.ScriptFacts, section: Section) *const tool_row.FactLine {
    return switch (section) {
        .files => &facts.files,
        .commands => &facts.commands,
        .returned => &facts.returned,
        .calls, .code, .output, .result, .raw => unreachable,
    };
}

/// One line of the summary of open script `row`: its name, then what the script did.
fn draw_script_fact(
    ctx: *Context,
    timeline: *const Timeline,
    row: RowView,
    section: Section,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    const facts = script_facts(timeline, row);
    const text = fact_line(&facts, section).text();
    const label = switch (section) {
        .files => "Files",
        .commands => "Commands",
        .returned => "Returned",
        .calls, .code, .output, .result, .raw => unreachable,
    };
    try tree.lower(ctx, small_text(elements.text(label), .muted));
    try tree.lower(ctx, kit.Gap.w(ctx.metrics.gap(.md)));
    const id = try ctx.make_id(@src(), .none);
    var fit_buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    const shown = fit_room(ctx, id, 0, .small, text, &fit_buffer);
    try tree.lower(ctx, div().with_id(id).w(.grow).items_center().overflow_x_hidden()
        .child(small_text(elements.text(shown).tag("script_fact"), .text)));
    if (shown.len != text.len) {
        try titan.Tooltip.new(id).text(text).side(.above).show(ctx);
    }
}

fn action_on(
    view: *const View,
    ctx: *const Context,
    row: RowView,
    section: Section,
    action: ScriptAction,
) bool {
    const part: CopyPart = if (section == .code) .code else .output;
    return switch (action) {
        .wrap => view.out_wraps(row.index, true),
        .copy => if (view.copied) |copied|
            copied.row == row.index and copied.part == part and ctx.now_ms < copied.until_ms
        else
            false,
        .all => (if (section == .code) view.code_full else view.output_full).isSet(row.index),
    };
}

/// Exact content width of `action` so hidden hover actions keep the section header stable.
fn action_width(
    ctx: *Context,
    action: ScriptAction,
    section: Section,
    on: bool,
    has_key: bool,
) f32 {
    const pixel = ctx.metrics.unit == .pixel;
    const show_text = action.shows_caption(pixel, on);
    const pad_x: f32 = if (pixel) ctx.metrics.gap(.sm) else 1;
    const item_gap: f32 = if (pixel) ctx.metrics.gap(.xs) else 1;
    const icon_px: f32 = if (pixel)
        titan.command.IconSize.small.pixels(action.icon(on)) * rich_scale(ctx)
    else
        0;
    const label_w: f32 = if (show_text) ctx.text_size(.small, action.caption(on)).width else 0;
    const key_w: f32 = if (has_key) ctx.text_size(.small, action.key_text(section)).width else 0;
    var content_w: f32 = 0;
    var parts: u32 = 0;
    if (icon_px > 0) {
        content_w += icon_px;
        parts += 1;
    }
    if (label_w > 0) {
        content_w += label_w;
        parts += 1;
    }
    if (key_w > 0) {
        content_w += key_w;
        parts += 1;
    }
    if (parts > 1) content_w += @as(f32, @floatFromInt(parts - 1)) * item_gap;
    return 2 * pad_x + content_w;
}

fn draw_script_action(
    view: *View,
    ctx: *Context,
    row: RowView,
    section: Section,
    action: ScriptAction,
    on: bool,
    has_key: bool,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    const part: CopyPart = if (section == .code) .code else .output;
    if (action == .copy and on) ctx.wake_at(view.copied.?.until_ms, @src());
    const id = try ctx.make_id(@src(), .{ .number = @backingInt(action) });
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    const hovered = hit.hovered;
    const pixel = ctx.metrics.unit == .pixel;
    const name = action.name(section, on and action != .copy);
    const fg: ColorToken = if (action == .copy and on)
        .success
    else if (hovered)
        .text
    else
        .muted;
    const icon = action.icon(on);
    var box = div().with_id(id).tag(action.tag(section)).semantic(.button)
        .accessible_label(name).h(.grow).items_center()
        .px(if (pixel) .sm else .xs)
        .gap(if (pixel) .xs else .sm);
    if (pixel and hovered) box = box.bg(.hover).rounded(.inner);
    if (pixel) {
        box = box.child(elements.text(icon.glyph()).icon(icon).icon_size(.small)
            .text_color(fg).whitespace_nowrap());
    }
    if (action.shows_caption(pixel, on)) {
        box = box.child(small_text(elements.text(action.caption(on)), fg));
    }
    if (has_key) box = box.child(small_text(elements.text(action.key_text(section)), .faint_text));
    try tree.lower(ctx, box);
    var tip_buffer: [64]u8 = undefined;
    const tip = if (action == .copy and on)
        "Copied"
    else
        std.mem.print(&tip_buffer, "{s} ({s})", .{ name, action.key_text(section) }) catch
            unreachable;
    try titan.Tooltip.new(id).text(tip).side(.above).show(ctx);
    if (!hit.fired()) return;
    switch (action) {
        .wrap => view.toggle_output_wrap(row.index, true),
        .copy => view.copy_pending = .{ .row = row.index, .part = part },
        .all => view.toggle_script(
            row.index,
            if (section == .code) .code_full else .output_full,
        ),
    }
    ctx.refresh(@src());
}

/// Why script `row` failed, in one line; the tooltip has a longer reason in full.
fn draw_script_reason(ctx: *Context, row: RowView) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try code_lead(ctx, row);
    var buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    const reason = script_card.Reason.of(row.body).write(&buffer);
    const id = try ctx.make_id(@src(), .none);
    var fit_buffer: [script_card.LINE_BYTES_MAX]u8 = undefined;
    const shown = fit_room(ctx, id, 0, .small, reason, &fit_buffer);
    try tree.lower(ctx, div().with_id(id).w(.grow).items_center().overflow_x_hidden()
        .child(small_text(elements.text(shown).tag("script_reason"), .danger_text)));
    if (shown.len != reason.len) {
        try titan.Tooltip.new(id).text(reason).side(.above).show(ctx);
    }
}

/// A line of the failed statement of a closed script: the bar, then the text in one color, which
/// stays readable on the tint of the row.
fn draw_script_code(ctx: *Context, row: RowView, line: Line, text: []const u8) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
    const cells = ctx.metrics.unit == .cell;
    const mark_w = if (cells) 1 else FAILED_MARK_W * rich_scale(ctx);
    var mark_bar = div().w(.{ .fixed = mark_w }).h(.grow).bg(.danger);
    if (!cells) {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        mark_bar = mark_bar.fill_override(tokens.btn_danger_border);
    }
    try tree.lower(ctx, mark_bar);
    const id = try ctx.make_id(@src(), .none);
    const more_text = " …";
    const more = line.more and text.len + more_text.len <= LINE_BYTES_MAX;
    var more_buffer: [LINE_BYTES_MAX]u8 = undefined;
    const whole = if (more)
        std.mem.print(&more_buffer, "{s}{s}", .{ text, more_text }) catch unreachable
    else
        text;
    var fit_buffer: [LINE_BYTES_MAX]u8 = undefined;
    const shown = fit_room(ctx, id, 0, .mono, whole, &fit_buffer);
    try tree.lower(ctx, div().with_id(id).w(.grow).items_center().overflow_x_hidden()
        .child(elements.text(shown).tag("script_code").text_role(.mono).text_color(.text)
        .whitespace_nowrap()));
}

fn draw_line(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    timeline: *const Timeline,
    line: Line,
    row: RowView,
    draw_options: DrawOptions,
    row_hot: bool,
    row_id: titan.Id,
    offset: f32,
    /// A reasoning row: live, or how long it took.
    thought: ThoughtTime,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    if (line.kind == .output or line.kind == .output_bar) {
        try view.ensure_tool_out(gpa, row);
    }
    const diff = draw_options.diff;
    const part = view_part_of(view, line, row);
    const marks = view.source_marks(ctx, row, line_source(line));
    const visible = cut(ctx, block_role(line.kind), clip(part), offset);
    const site: LinkSite = .{
        .view = view,
        .row = &row,
        .paths = PathCheck.of(gpa, draw_options),
        .selection_line = if (ctx.metrics.unit == .pixel and !line.input and !line.patch)
            row_id
        else
            .none,
    };
    // reference: src/gui/app_thinking.odin:47-50 (an open thought: text and strong in the dim
    // colour, at the tools' text indent)
    const thought_body = row.kind == .reasoning and line.kind != .note;
    if (thought_body) try kit.Gap.put_w(ctx, @src(), thought_indent(ctx));
    const body_color: ColorToken = if (thought_body) .muted else .text;
    switch (line.kind) {
        .work,
        .turn_fold,
        .tool,
        .more,
        .output_bar,
        .section_rest,
        .user_fold,
        .note,
        .script_reason,
        .script_code,
        .section,
        => view.selection.add_skip(row_id),
        else => {},
    }
    switch (line.kind) {
        // `draw_card` draws the card.
        .blank, .card_head, .card_node => {},
        .rule => try kit.Markdown.draw_rule(ctx),
        .turn_fold => try draw_turn_fold_row(
            &tree,
            ctx,
            if (line.row < view.folds.items.len) view.folds.items[line.row] else turn_fold.Fold{},
            view.wrap_width,
            row_hot or (draw_options.focused and view.cursor == line.row),
        ),
        .empty_response => try tree.lower(ctx, muted_text("(empty response)")),
        .work => {
            const entry = view.rows.items[line.row];
            const expanded = view.groups_open.isSet(line.row);
            try tree.lower(ctx, kit.IconTile.lane(.chevron_left).text_color(.muted).at(@src()));
            var buffer: [WORK_CAPTION_BYTES_MAX]u8 = undefined;
            const caption = work_caption(&buffer, expanded, entry);
            // The lead icon and the disclosure lane: a caption that fits beside them draws as
            // is; a longer one takes the rest of the line and cuts to it
            // (app_tool_groups.odin:178).
            const lanes: f32 = if (ctx.metrics.unit == .cell)
                4 * ctx.metrics.line
            else
                4 * ctx.metrics.chat.work_disclosure_lane;
            const fits = ctx.text_size(.ui, caption).width + lanes <= view.wrap_width;
            if (fits) {
                try tree.lower(ctx, muted_text(caption));
                if (expanded) try tree.lower(ctx, div().w(.grow).h(.grow));
            } else {
                const caption_row = try ctx.make_id(@src(), .none);
                // The running and failed counts at the end stay whole; the words before them
                // cut (app_tool_groups.odin:170-185 keeps the failure tail).
                var tail_buffer: [WORK_CAPTION_BYTES_MAX]u8 = undefined;
                var tail_writer: std.Io.Writer = .fixed(&tail_buffer);
                if (entry.running > 0) {
                    tail_writer.print(" · {d} running", .{entry.running}) catch unreachable;
                }
                if (entry.failed > 0) {
                    tail_writer.print(" · {d} failed", .{entry.failed}) catch unreachable;
                }
                const tail = tail_writer.buffered();
                assert(std.mem.endsWith(u8, caption, tail));
                const head = caption[0 .. caption.len - tail.len];
                const tail_width = ctx.text_size(.ui, tail).width;
                var fit_buffer: [WORK_CAPTION_BYTES_MAX]u8 = undefined;
                const shown = fit_room(ctx, caption_row, tail_width, .ui, head, &fit_buffer);
                try tree.lower(ctx, div().with_id(caption_row).w(.grow).overflow_x_hidden()
                    .items_center()
                    .child(muted_text(shown))
                    .child(if (tail.len > 0) muted_text(tail) else .none));
            }
            if (expanded) {
                // Levi starts an oversized label at the lane edge. Reserve the distance
                // from the centered glyph's left edge to the end of the disclosure lane.
                const arrow: titan.command.Icon = .chevron_down;
                const width = if (ctx.metrics.unit == .cell)
                    ctx.metrics.line
                else
                    (ctx.metrics.chat.work_disclosure_lane + arrow.side(&ctx.metrics)) / 2;
                try tree.lower(ctx, div().w(.{ .fixed = width }).child(icon_text(arrow)));
            }
        },
        // Drawn directly by the list.
        .user, .rich_block, .rich_failure, .mermaid_diagram => unreachable,
        .quote => {
            try draw_md_quote(
                marks,
                ctx,
                site,
                diff,
                part,
                line.piece_start,
                line.piece_end,
                body_color,
            );
        },
        .language => {
            try tree.lower(ctx, file_icon(line.fence_icon));
            const language = elements.text(if (part.len == 0) "text" else clip(part));
            try tree.lower(ctx, small_text(language, .muted));
        },
        .table_head, .table_body => {
            const cells = if (line.table_columns > 0)
                markdown.table_cells_for(part, line.table_columns)
            else
                markdown.table_cells(part);
            for (cells.values[0..cells.count], 0..) |cell, i| {
                const fill: ColorToken = if (line.kind == .table_head) .raised else .none;
                const cell_box = try tree.begin(ctx, div().key(@intCast(i))
                    .w(.{ .fixed = line.cell_width }).h(.grow).overflow_x_hidden().items_center()
                    .bg(fill).at(@src()));
                try app_file.blank(ctx, @src(), " ");
                if (line.kind == .table_head) {
                    try marks.label(ctx, @src(), clip(cell), .{
                        .role = .bold,
                        .wrap = .none,
                    });
                } else {
                    const shown = clip(cell);
                    try draw_inline(marks, ctx, site, diff, shown, 0, @intCast(shown.len));
                }
                cell_box.end(ctx);
            }
        },
        .text => {
            const from = line.piece_start;
            try draw_inline_color(marks, ctx, site, diff, part, from, line.piece_end, body_color);
        },
        .heading => {
            const heading = markdown.heading_of(part).?;
            try draw_md_heading(
                marks,
                ctx,
                site,
                diff,
                heading.content,
                line.piece_start,
                line.piece_end,
                heading.level,
                if (thought_body) .muted else .strong,
            );
        },
        .list => {
            const item = markdown.list_item_of(part).?;
            try draw_md_list(
                marks,
                ctx,
                site,
                diff,
                item,
                line.continued,
                line.piece_start,
                line.piece_end,
                body_color,
            );
        },
        .code => {
            const spans = code_of(view, line, row);
            if (spans.len == 0) {
                try code_label(marks, ctx, visible, .{ .role = .mono, .wrap = .none });
            } else {
                const text = clip(part);
                const skipped: u32 = @intCast(text.len - visible.len);
                try draw_code(marks, ctx, text, skipped, line.start, spans, .text);
            }
        },
        .failure => {
            const failure = elements.text(piece_of(part, line)).text_color(.danger);
            try tree.lower(ctx, failure.whitespace_nowrap());
        },
        .user_fold => {
            const entry = view.rows.items[row.index];
            const can_less = entry.user_open or entry.user_more > 0;
            const can_more = entry.user_cut;
            const fold_action = try timeline_layout.draw_user_fold_buttons(
                ctx,
                row.index,
                can_less,
                can_more,
                entry.user_can_full,
                ctx.metrics.chat.action_line,
            );
            if (fold_action != .none) view.user_fold_clicked = true;
            switch (fold_action) {
                .none => {},
                .more => {
                    try view.user_folds.user_more_set(gpa, row.index, entry.user_more + 1);
                    view.check_from = @min(view.check_from, row.index);
                    ctx.refresh(@src());
                },
                .full => {
                    try view.user_folds.set_open(gpa, row.index, true);
                    view.check_from = @min(view.check_from, row.index);
                    ctx.refresh(@src());
                },
                .less => {
                    if (entry.user_open) {
                        const scale = rich_scale(ctx);
                        const full_h = entry.user_text_height + 2 * bubble_edge(ctx, true);
                        try view.user_folds.set_open(gpa, row.index, false);
                        try view.user_folds.user_more_set(
                            gpa,
                            row.index,
                            timeline_layout.step_below_full(full_h, scale),
                        );
                    } else if (entry.user_more > 0) {
                        try view.user_folds.user_more_set(gpa, row.index, entry.user_more - 1);
                    }
                    view.check_from = @min(view.check_from, row.index);
                    ctx.refresh(@src());
                },
            }
        },
        .auto_notice => {
            var wrefs: [64]timeline_layout.SubagentRef = undefined;
            const wn = @min(draw_options.subagents.len, wrefs.len);
            for (draw_options.subagents[0..wn], 0..) |w, wi| {
                const lbl = if (w.agent.len > 0) w.agent else w.run_id;
                wrefs[wi] = .{ .id = w.run_id, .label = lbl };
            }
            var hbuf: [256]u8 = undefined;
            const parsed = timeline_layout.parse_automatic_notice(part, wrefs[0..wn], &hbuf);
            const pixels = ctx.metrics.unit == .pixel;
            const key = (@as(u64, row.index) << 32) | line.start;

            if (pixels and (parsed.kind == .subagent_end or parsed.kind == .subagent_failed)) {
                const bit = notice_part_bit(row.body, line.start);
                const opened = view.notice_open.get(row.index) orelse 0;
                const is_open = (opened & bit) != 0;
                var tbuf: [16]u8 = undefined;
                var fbuf: [4]kit.SubagentEventCard.Finding = undefined;
                const built = build_subagent_card_opts(
                    part,
                    parsed,
                    row.at_s,
                    draw_options.tz_offset_s,
                    draw_options.subagents,
                    is_open,
                    view.wrap_width,
                    .{ .number = key },
                    &tbuf,
                    &fbuf,
                );
                const wrap_id = try ctx.make_id(@src(), .{ .number = key });
                view.selection.add_skip(wrap_id);
                const wrap_tree = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(wrap_id).w(.grow),
                );
                defer wrap_tree.end(ctx);
                const res = try kit.SubagentEventCard.show(ctx, @src(), built.opts);
                switch (res.action) {
                    .none, .cite => {},
                    .toggle => {
                        try view.notice_open.put(gpa, row.index, opened ^ bit);
                        view.notice_card_epoch +%= 1;
                        view.check_from = @min(view.check_from, row.index);
                        ctx.refresh(@src());
                    },
                    .open_transcript => {
                        if (built.subagent_index) |sidx| {
                            view.open_subagent_index = sidx;
                            ctx.refresh(@src());
                        }
                    },
                }
                return;
            }
            if (pixels and parsed.kind == .message) {
                const bit = notice_part_bit(row.body, line.start);
                const opened = view.notice_open.get(row.index) orelse 0;
                const is_open = (opened & bit) != 0;
                var tbuf: [16]u8 = undefined;
                const opts = build_inbox_card_opts(
                    part,
                    parsed,
                    row.at_s,
                    draw_options.tz_offset_s,
                    is_open,
                    view.wrap_width,
                    .{ .number = key },
                    &tbuf,
                );
                const wrap_id = try ctx.make_id(@src(), .{ .number = key });
                view.selection.add_skip(wrap_id);
                const wrap_tree = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(wrap_id).w(.grow),
                );
                defer wrap_tree.end(ctx);
                switch (try kit.AgentInboxCard.show(ctx, @src(), opts)) {
                    .none => {},
                    .toggle => {
                        try view.notice_open.put(gpa, row.index, opened ^ bit);
                        view.notice_card_epoch +%= 1;
                        view.check_from = @min(view.check_from, row.index);
                        ctx.refresh(@src());
                    },
                    .copy => {
                        try ctx.copy(parsed.body);
                        ctx.refresh(@src());
                    },
                    .reply => {
                        view.inbox_action = .{ .row = row.index, .kind = .reply };
                        ctx.refresh(@src());
                    },
                    .ack => {
                        view.inbox_action = .{ .row = row.index, .kind = .ack };
                        if (is_open) {
                            try view.notice_open.put(gpa, row.index, opened ^ bit);
                            view.notice_card_epoch +%= 1;
                            view.check_from = @min(view.check_from, row.index);
                        }
                        ctx.refresh(@src());
                    },
                }
                return;
            }

            // Compact inline notice for `.claim`, `.wake`, and TUI cell mode.
            const icon: titan.command.Icon = switch (parsed.kind) {
                .message => .message_square,
                .claim => .lock,
                .wake => .alarm_clock,
                .subagent_end => .circle_check,
                .subagent_failed => .circle_x,
            };
            const notice_icon = icon_text(icon).icon_size(.small).text_color(.faint_text);
            var stamped: [256 + NOTICE_TIME_BYTES]u8 = undefined;
            const header =
                notice_header(&stamped, parsed.header, row.at_s, draw_options.tz_offset_s);
            const header_width = @max(0, view.wrap_width - notice_indent(rich_scale(ctx)));
            var fit_buffer: [256 + NOTICE_TIME_BYTES]u8 = undefined;
            const shown = sidebar.fit_text(ctx, .small, header, header_width, &fit_buffer);
            const lead = div().w(.{ .fixed = notice_indent(rich_scale(ctx)) })
                .h(.grow).items_center().child(notice_icon);
            const nrow = div().key(key).tag("auto_notice").w(.grow).h(.grow).items_center()
                .child(lead)
                .child(small_text(elements.text(clip(shown)), .faint));
            try tree.lower(ctx, nrow);
        },
        .auto_notice_body => {
            var hbuf: [256]u8 = undefined;
            const body = timeline_layout.parse_automatic_notice(part, &.{}, &hbuf).body;
            try tree.lower(ctx, kit.Gap.w(notice_indent(rich_scale(ctx))));
            const text = elements.text(clip(body[line.piece_start..line.piece_end]));
            try tree.lower(ctx, small_text(text, .faint_text));
        },
        // reference: src/gui/app_notices.odin:76-84 ("Show more" / "Show less" in accent)
        .auto_notice_more => {
            var parts: [timeline_layout.NOTICE_PARTS_MAX]timeline_layout.NoticePart = undefined;
            var bit: u32 = 0;
            for (timeline_layout.auto_notice_parts(row.body, &parts), 0..) |p, k| {
                if (p.start == line.start) bit = @as(u32, 1) << @intCast(k);
            }
            const opened = view.notice_open.get(row.index) orelse 0;
            const is_open = opened & bit != 0;
            try tree.lower(ctx, kit.Gap.w(notice_indent(rich_scale(ctx))));
            const id = try ctx.make_id(@src(), .{ .number = line.start });
            const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
            const caption = elements.text(if (is_open) "Show less" else "Show more");
            try tree.lower(ctx, div().with_id(id).tag("auto_notice_more").semantic(.button)
                .h(.grow).items_center()
                .child(small_text(caption, .accent_text)));
            if (hit.fired()) {
                try view.notice_open.put(gpa, row.index, opened ^ bit);
                view.check_from = @min(view.check_from, row.index);
                ctx.refresh(@src());
            }
        },
        .notice_details => {
            var is_open = view.notice_details_open.isSet(row.index);
            if (try timeline_layout.draw_system_details(ctx, row.index, row.body, &is_open)) {
                view.notice_details_open.setValue(row.index, is_open);
                view.flags_toggled.set(row.index);
                view.check_from = @min(view.check_from, row.index);
                ctx.refresh(@src());
            }
        },
        .note => switch (row.kind) {
            .compaction, .@"x-ymir/custom" => try draw_extra(view, ctx, row),
            .notice => {
                var err_buf: [512]u8 = undefined;
                const condensed = timeline_layout.condense_error_notice(row.body, &err_buf);
                const dismissible = condensed.has_details or
                    row.detail.notice.level == .warning or
                    row.detail.notice.level == .@"error";
                if (condensed.has_details) {
                    // One line that leaves room for the close button; Details has the whole text.
                    const reserve = ctx.metrics.line + ctx.metrics.gap(.lg);
                    var fit_buffer: [err_buf.len + 3]u8 = undefined;
                    const text = clip(condensed.summary);
                    const shown = fit_room(ctx, row_id, reserve, .ui, text, &fit_buffer);
                    const summary = elements.text(shown).text_color(.danger);
                    try tree.lower(ctx, summary.whitespace_nowrap());
                } else {
                    // A notice is its text alone (reference: src/agent/adapter.odin:186-190);
                    // its level gives the color.
                    const color: titan.command.ColorToken = switch (row.detail.notice.level) {
                        .info => .muted,
                        .warning => .warning,
                        .@"error" => .danger,
                    };
                    const text = clip(if (part.len > 0) part else row.title);
                    const reserve = if (dismissible)
                        ctx.metrics.line + ctx.metrics.gap(.lg)
                    else
                        0;
                    const text_id = try ctx.make_id(@src(), .{ .number = row.index });
                    var fit_buffer: [LINE_BYTES_MAX + 3]u8 = undefined;
                    const shown = fit_room(ctx, row_id, reserve, .ui, text, &fit_buffer);
                    const is_cut = shown.len != text.len;
                    var notice = elements.text(shown).text_color(color).whitespace_nowrap();
                    // A cut notice gives its whole text on hover.
                    if (is_cut) {
                        const hit = try titan.element.interact(ctx, @src(), text_id, .{
                            .tab = null,
                        });
                        notice = div().with_id(text_id).hit(hit).child(notice);
                    }
                    try tree.lower(ctx, notice);
                    if (is_cut) {
                        try titan.Tooltip.new(text_id).text(text).side(.above).show(ctx);
                    }
                }
                if (dismissible) {
                    const dismiss_id = try ctx.make_id(@src(), .{ .number = row.index });
                    view.selection.add_skip(dismiss_id);
                    const hit = try titan.element.interact(
                        ctx,
                        @src(),
                        dismiss_id,
                        .{ .tab = null },
                    );
                    const side = ctx.metrics.line;
                    try tree.lower(ctx, div().with_id(dismiss_id).hit(hit).tag("dismiss_notice")
                        .semantic(.button).accessible_label("Dismiss")
                        .w(.{ .fixed = side }).h(.{ .fixed = side })
                        .justify_center().items_center().rounded(.chip)
                        .bg(if (hit.hovered) .hover else .none)
                        .child(kit.Icon.new(.close).icon_size(.small)
                        .text_color(if (hit.hovered) .strong else .muted)));
                    try titan.Tooltip.new(dismiss_id).text("Dismiss").side(.above).show(ctx);
                    if (hit.fired()) {
                        view.dismissed_notices.set(row.index);
                        view.check_from = @min(view.check_from, row.index);
                        ctx.refresh(@src());
                    }
                }
            },
            .mail => {
                var wrefs: [64]timeline_layout.SubagentRef = undefined;
                const wn = @min(draw_options.subagents.len, wrefs.len);
                for (draw_options.subagents[0..wn], 0..) |w, wi| {
                    const lbl = if (w.agent.len > 0) w.agent else w.run_id;
                    wrefs[wi] = .{ .id = w.run_id, .label = lbl };
                }
                const sender = if (row.title.len > 0) row.title else "mail";
                try timeline_layout.draw_mail_tag(ctx, sender, wrefs[0..wn]);
                const text = clip(if (part.len > 0) part else row.body);
                if (text.len > 0) try tree.lower(ctx, muted_text(text));
            },
            else => {
                // ended thought reads "Thought" or "Thought for 12s" (app_thinking.odin:26-31).
                const done_thinking = row.kind == .reasoning and !thought.live;
                const live_thinking = row.kind == .reasoning and thought.live;
                var thought_buffer: [THOUGHT_BYTES_MAX]u8 = undefined;
                const label = if (done_thinking)
                    thought_label(&thought_buffer, thought.seconds, false)
                else if (live_thinking) blk: {
                    const live_ms = live_thought_ms(row.at_s, draw_options.now_unix_ms);
                    if (live_ms) |ms| {
                        const wait_ms: u64 = @intCast(1000 - @mod(ms, 1000));
                        ctx.wake_at(ctx.now_ms +| wait_ms, @src());
                    }
                    const live_s: ?i64 = if (live_ms) |ms|
                        if (ms >= 1000) @divFloor(ms, 1000) else null
                    else
                        null;
                    break :blk thought_label(&thought_buffer, live_s, true);
                } else note_label(row.kind);
                if (row.kind == .reasoning) {
                    try draw_thought_head(view, ctx, row, label, live_thinking);
                } else {
                    const kind = elements.text(label).text_color(.faint);
                    try tree.lower(ctx, kind.whitespace_nowrap());
                    try tree.lower(ctx, muted_text(clip(if (part.len > 0) part else row.title)));
                }
            },
        },
        .script_reason => try draw_script_reason(ctx, row),
        .script_code => try draw_script_code(ctx, row, line, clip(part)),
        .tool => {
            if (depth_of(row) > 0) try app_file.blank(ctx, @src(), indent(depth_of(row)));
            if (is_script(row)) {
                const now_ms = draw_options.now_unix_ms;
                return draw_script_head(view, ctx, timeline, row, now_ms, row_hot);
            }
            const pad_x: titan.metrics.Space = if (ctx.metrics.unit == .pixel) .sm else .none;
            const failed = row.state == .failed;
            // reference: src/gui/app_tools.odin:249-276 (tool_icon_color, tool_row_icon)
            const icon: titan.command.Icon = switch (row.detail) {
                .tool => tool_row.tool_row_icon(row.title, row.subject),
                .command => .terminal,
                .file_change => .file_diff,
                else => unreachable,
            };
            const icon_color: ColorToken = switch (row.state) {
                .running => .accent,
                .failed => if (is_failed(row)) .danger else .muted,
                .pending, .completed => .muted,
            };
            const is_plan = row.detail == .tool and plan_view.is_plan_tool(row.title);
            const lane = kit.IconTile.lane(icon).text_color(icon_color).at(@src());
            const action = try tree.lower_id(ctx, lane);
            if (!is_plan) chevron_press(view, ctx, timeline, action, row.index);
            if (is_plan) {
                var plan_buf: [256]u8 = undefined;
                const summary = plan_view.tool_summary(&plan_buf, row.extra, row.body, row.title);
                const active = row.state == .running or row.state == .pending;
                const step = if (active and ctx.metrics.unit == .pixel)
                    titan.anim_step(ctx, @src())
                else
                    null;
                try tree.lower(
                    ctx,
                    kit.ShimmerLabel.new(summary, live_sweep(ctx, step))
                        .text_color(if (row_hot) .text else .tool),
                );
            } else if (row.detail == .tool) {
                const verb = row.detail.tool.verb;
                const active = row.state == .running or row.state == .pending;
                // reference: src/gui/app_tools.odin:359-409 (tool_verb)
                const tool_data = row.detail.tool;
                var ymir_subj_buf: [LINE_BYTES_MAX]u8 = undefined;
                const ymir_sum = tool_row.ymir_tool_summary(
                    row.title,
                    row.extra,
                    row.state,
                    &ymir_subj_buf,
                );
                var verb_bytes: [tool_row.LABEL_BYTES_MAX]u8 = undefined;
                const verb_caption = if (row.tool_verb.len == 0 and ymir_sum.verb.len > 0)
                    ymir_sum.verb
                else
                    tool_row.tool_verb_with_server(
                        row.title,
                        row.subject,
                        row.state,
                        row.tool_verb,
                        &verb_bytes,
                    );
                const step = if (active and ctx.metrics.unit == .pixel)
                    titan.anim_step(ctx, @src())
                else
                    null;
                // A shell call that failed with no exit line did not run: "Listed" or "Ran"
                // would read as done.
                const shell_call = verb == .bash or verb == .shell_list;
                const not_run = failed and shell_call and
                    tool_row.exit_code(row.body).code == null;
                const verb_shown = if (not_run) "Failed to run" else verb_caption;
                try tree.lower(
                    ctx,
                    kit.ShimmerLabel.new(verb_shown, live_sweep(ctx, step))
                        .text_color(if (row_hot) .text else .tool),
                );
                if (patch_label(row)) |caption| try tree.lower(ctx, muted_text(caption));
                // A shell read shows its file as a read does (app_tools.odin:568-575).
                const shell = if (verb == .bash or verb == .shell_list)
                    tool_row.bash_kind(row.subject)
                else
                    tool_row.Bash{ .kind = .run };
                const file = verb == .read or verb == .edit or verb == .write or
                    shell.kind == .read;
                const changed: ymir_client.diff.LineCounts = if (!failed and
                    (verb == .edit or verb == .write))
                    ymir_client.diff.patch_counts(row.patch)
                else
                    .{ .add = 0, .del = 0 };
                const has_counts = changed.add + changed.del > 0;
                const raw_subject = if (shell.kind == .read)
                    shell.target
                else if (row.subject.len == 0 and ymir_sum.subject.len > 0)
                    ymir_sum.subject
                else
                    first_line(row.subject);
                var plain_buf: [LINE_BYTES_MAX]u8 = undefined;
                var subagent_buf: [LINE_BYTES_MAX]u8 = undefined;
                const subject = if (verb == .ask_user)
                    ask.plain_slice(raw_subject, &plain_buf)
                else if (tool_row.is_delegate_ref(row.title)) blk: {
                    if (find_subagent(draw_options.subagents, raw_subject)) |match| {
                        break :blk tool_row.subagent_name(match.agent, match.task, &subagent_buf);
                    }
                    break :blk raw_subject;
                } else raw_subject;
                // Subagent link in tool header (app_tools.odin:445-451, 576-597).
                const link_who = tool_row.subagent_link_name(row.title, row.tool_run, subject);
                const link_match: ?SubagentRef = if (link_who.len > 0)
                    find_subagent(draw_options.subagents, row.tool_run)
                else
                    null;
                var ans_buf: [LINE_BYTES_MAX]u8 = undefined;
                const ask_ans: []const u8 = if (verb == .ask_user) ans: {
                    var aw: std.Io.Writer = .fixed(&ans_buf);
                    ask.row_answer(&aw, row.body) catch |err| switch (err) {
                        error.WriteFailed => {},
                    };
                    break :ans aw.buffered();
                } else "";
                // reference: src/gui/app_tools.odin:542-549 ("exit N" of a failed command)
                const exit = if ((verb == .bash or verb == .shell_list) and !active)
                    tool_row.exit_code(row.body).code
                else
                    null;
                const exit_shown = if (exit) |code| code > 0 else false;
                // Running clock & silence warning (app_tools.odin:500-517, 603-633).
                var clock_buf: [tool_row.CLOCK_BYTES_MAX]u8 = undefined;
                const ts_ms: i64 = if (row.at_s) |s| s * 1000 else 0;
                const clock_res = if (draw_options.now_unix_ms > 0 or row.state != .running)
                    tool_row.tool_clock(
                        row.state,
                        tool_data.started_ms,
                        tool_data.ended_ms,
                        tool_data.duration_ms,
                        ts_ms,
                        draw_options.now_unix_ms,
                        &clock_buf,
                    )
                else
                    tool_row.ClockResult{};
                const show_clock = clock_res.text.len > 0 and (row.state == .running or row_hot);
                if (show_clock) if (clock_res.next_tick_ms) |tick| {
                    ctx.wake_at(ctx.now_ms +| tick, @src());
                };
                var silent_buf: [64]u8 = undefined;
                const silent_text = if (draw_options.now_unix_ms > 0 and !draw_options.has_dialog)
                    tool_row.tool_silent(
                        row.title,
                        row.state,
                        tool_data.heard_ms,
                        draw_options.now_unix_ms,
                        tool_row.quiet_since_start(tool_data.started_ms, tool_data.heard_ms),
                        &silent_buf,
                    )
                else
                    "";
                // The title is the input's first line: a closed row counts the others.
                const hidden = if (view.open.isSet(row.index))
                    0
                else
                    std.mem.count(u8, input_of(row), "\n");
                // Right marks: exit, X, hidden lines, clock, silence, counts, hover.
                const marks_right = hidden > 0 or failed or has_counts or exit_shown or
                    show_clock or silent_text.len > 0 or row_hot or is_script(row);
                // reference: src/gui/app_tools.odin:561-574 ("question · answer")
                if (verb == .ask_user and ask_ans.len > 0) {
                    const asked = subject.len > 0;
                    const question: Element = if (asked) muted_text(clip(subject)) else .none;
                    const dot: Element = if (asked) muted_text(" · ") else .none;
                    try tree.lower(ctx, div().tag("ask_row_summary").w(.grow).overflow_x_hidden()
                        .items_center().px(pad_x)
                        .child(question)
                        .child(dot)
                        .child(elements.text(clip(ask_ans)).whitespace_nowrap()));
                } else if (link_match) |match| {
                    const grow = marks_right and !file;
                    const link_id = try ctx.make_id(@src(), .{ .number = row.index });
                    const link_hit = try titan.element.interact(
                        ctx,
                        @src(),
                        link_id,
                        .{ .tab = null },
                    );
                    const link_color: ColorToken = if (link_hit.pressed) .muted else .accent_text;
                    const rest: Element = if (link_who.len < subject.len)
                        elements.text(clip(subject[link_who.len..]))
                            .text_color(if (row_hot) .text else .muted).whitespace_nowrap()
                    else
                        .none;
                    var link_row = div().w(if (grow) .grow else .fit).items_center().px(pad_x)
                        .child(div().with_id(link_id).tag("tool_subagent_link").semantic(.button)
                            .items_center()
                            .child(elements.text(clip(link_who)).text_color(link_color)
                            .whitespace_nowrap()))
                        .child(rest);
                    if (grow) link_row = link_row.overflow_x_hidden();
                    try tree.lower(ctx, link_row);
                    var tip_buf: [128]u8 = undefined;
                    const tip = std.mem.print(
                        &tip_buf,
                        "Open {s}",
                        .{link_who},
                    ) catch "Open subagent";
                    try titan.Tooltip.new(link_id).text(tip).side(.above).show(ctx);
                    if (link_hit.fired()) {
                        view.open_subagent_index = match.index;
                        ctx.refresh(@src());
                    }
                } else if (subject.len > 0) {
                    // A subject before the right marks cuts with "…" to its room. A file chip
                    // keeps its size in that room.
                    const grow = marks_right;
                    const subject_id = try ctx.make_id(@src(), .none);
                    const subject_role: titan.metrics.TextRole = if (file or verb == .ls or
                        verb == .ask_user or ymir_sum.subject.len > 0) .ui else .mono;
                    var fit_text: [LINE_BYTES_MAX]u8 = undefined;
                    const pad: f32 = if (ctx.metrics.unit == .pixel)
                        @floatFromInt(ctx.metrics.space(.sm))
                    else
                        0;
                    const icon_room: f32 = if (file)
                        titan.command.Icon.side(.file, &ctx.metrics) +
                            ctx.metrics.gap(.file_icon_gap)
                    else
                        0;
                    const shown = if (grow)
                        fit_room(
                            ctx,
                            subject_id,
                            2 * pad + icon_room,
                            subject_role,
                            clip(subject),
                            &fit_text,
                        )
                    else
                        clip(subject);
                    var subject_row = div().w(if (grow and !file) .grow else .fit)
                        .items_center().px(pad_x).gap(if (file) .file_icon_gap else .none)
                        .bg(if (file and ctx.metrics.unit == .cell) .raised else .none)
                        .rounded(.round)
                        .child(if (file) file_icon_of(subject) else .none)
                        .child(elements.text(shown).text_role(subject_role).whitespace_nowrap());
                    if (grow and file) {
                        subject_row = div().w(.grow).items_center().child(subject_row);
                    }
                    subject_row = subject_row.with_id(subject_id);
                    if (grow) subject_row = subject_row.overflow_x_hidden();
                    try tree.lower(ctx, subject_row);
                    if (shown.len != clip(subject).len) {
                        try titan.Tooltip.new(subject_id).text(clip(subject)).side(.above)
                            .show(ctx);
                    }
                }
                if (marks_right and subject.len == 0) {
                    try tree.lower(ctx, div().w(.grow).h(.grow));
                }
                if (exit_shown) {
                    const code = elements.fmt_text("exit {d}", .{exit.?});
                    try tree.lower(ctx, small_text(code, .danger));
                }
                if (is_failed(row)) {
                    const x: titan.command.Icon = .close;
                    const mark = elements.text(x.glyph()).icon(x).text_color(.danger);
                    try tree.lower(ctx, mark.whitespace_nowrap());
                }
                if (hidden > 0) {
                    const count = elements.fmt_text("+{d} lines", .{hidden});
                    try tree.lower(ctx, small_text(count, .faint_text));
                }
                if (show_clock) {
                    const clock_color: ColorToken = if (row.state == .running)
                        .muted
                    else
                        .faint_text;
                    const clock_text = elements.text(clock_res.text).tag("tool_clock");
                    try tree.lower(ctx, small_text(clock_text, clock_color));
                }
                if (silent_text.len > 0) {
                    const silent = elements.text(silent_text).tag("tool_silent");
                    try tree.lower(ctx, small_text(silent, .warning));
                }
                if (row_hot or alt_times_shown(view, ctx.now_ms)) {
                    try tree.lower(ctx, message_time(row.at_s, draw_options.tz_offset_s));
                }
                if (has_counts) {
                    // reference: src/gui/app_tools.odin:483-491 (the counts and their tip)
                    const gap = if (ctx.metrics.unit == .pixel) 6 * rich_scale(ctx) else 1;
                    const counts_id = try tree.lower_id(ctx, div().tag("tool_counts")
                        .child(kit.DiffStat.new(changed.add, changed.del, gap)));
                    try titan.Tooltip.new(counts_id).text(TOOL_COUNT_TIP).side(.above).show(ctx);
                }
                if (row_hot) {
                    const open = view.open.isSet(row.index);
                    const chevron = kit.Chevron.new(open).text_color(.muted);
                    try tree.lower(ctx, chevron.icon_size(.normal));
                } else if (ctx.metrics.unit == .pixel and has_counts) {
                    const slot = kit.Chevron.icon_of(false).side(&ctx.metrics);
                    try tree.lower(ctx, kit.Gap.w(slot));
                }
            } else {
                try tree.lower(ctx, elements.text(clip(row.title)).font_bold().whitespace_nowrap());
                if (row.detail == .command) if (row.detail.command.exit) |exit| {
                    if (exit != 0) {
                        const code = elements.fmt_text("exit {d}", .{exit}).text_color(.danger);
                        try tree.lower(ctx, code.whitespace_nowrap());
                    }
                };
            }
        },
        .output => {
            try code_lead(ctx, row);
            const width = view.wrap_width - lead_width(ctx, line, row);
            // A wrapped line (Wrap) shows its piece.
            const wrapped = line.piece_end > 0;
            const first = if (wrapped) 0 else marks.output_start(ctx, part, width);
            const shown = if (wrapped)
                clip(piece_of(part, line))
            else if (first > 0)
                clip(part[first..])
            else
                visible;
            const spans = code_of(view, line, row);
            const text_id = try titan.row_begin(ctx, @src(), .{});
            defer titan.row_end(ctx);
            const ansi_spans: []const tool_row.AnsiSpan = if (view.tool_outs.find(line.row)) |prep|
                prep.output.spans
            else
                &.{};
            // A failed call's body is softer than danger (user 12-02); the X and exit keep danger.
            const base_color: ColorToken = if (is_failed(row) and ansi_spans.len == 0)
                .danger_text
            else
                .muted;
            if (spans.len == 0 and ansi_spans.len == 0) {
                const label_opts: titan.element.LabelOptions = .{
                    .role = .mono,
                    .color = base_color,
                    .wrap = .none,
                };
                try code_label(marks, ctx, shown, label_opts);
            } else if (spans.len > 0) {
                const skipped: u32 = @intCast(shown.ptr - part.ptr);
                try draw_code(
                    marks,
                    ctx,
                    shown,
                    0,
                    line.start + skipped,
                    spans,
                    base_color,
                );
            } else {
                const skipped: u32 = @intCast(shown.ptr - part.ptr);
                try draw_ansi_output(
                    marks,
                    ctx,
                    shown,
                    line.start + skipped,
                    ansi_spans,
                    base_color,
                );
            }
            try output_link(
                view,
                gpa,
                ctx,
                diff,
                draw_options.paths,
                draw_options.session,
                text_id,
                part,
                shown,
            );
        },
        .diff_add, .diff_remove, .diff_context => {
            const text = clip(part);
            const skipped: u32 = @intCast(text.len - visible.len);
            const solid: ColorToken = switch (line.kind) {
                .diff_add => .success,
                .diff_remove => .danger,
                else => .none,
            };
            try diff_lead(ctx, solid);
            var from = skipped;
            if (signed_column(ctx, line.kind, text)) {
                // In pixels the sign keeps its own column, also while the line moves sideways,
                // and the code starts after the sign gap: a context line's code takes the same x.
                if (solid != .none) {
                    var sign = elements.open(ctx);
                    defer sign.close();
                    try sign.lower(ctx, elements.label(text[0..1], .{
                        .role = .mono,
                        .color = solid,
                        .ink_override = diff_ink(ctx, solid),
                        .wrap = .none,
                    }));
                } else {
                    try kit.Gap.put_w(ctx, @src(), ctx.text_size(.mono, " ").width);
                }
                try kit.Gap.put_w(ctx, @src(), DIFF_SIGN_GAP * rich_scale(ctx));
                from = @max(skipped, 1);
            } else if (ctx.metrics.unit != .pixel) {
                // The sign in the solid color, while the line shows its start (lesson 127).
                const signed = solid != .none and skipped == 0 and visible.len > 0;
                if (signed) try tree.lower(ctx, mono_text(visible[0..1], solid));
                from += @intFromBool(signed);
            }
            const spans = code_of(view, line, row);
            if (spans.len == 0) {
                if (from < text.len) {
                    try code_label(.{}, ctx, text[from..], .{ .role = .mono, .wrap = .none });
                }
            } else {
                try draw_code(.{}, ctx, text, from, line.start, spans, .text);
            }
        },
        .diff_meta => {
            try app_file.blank(ctx, @src(), indent(DIFF_DEPTH));
            try tree.lower(ctx, mono_text(visible, .faint));
        },
        .patch_path => {
            try app_file.blank(ctx, @src(), indent(DIFF_DEPTH));
            const path = elements.text(visible).text_role(.bold).text_color(.strong);
            try tree.lower(ctx, path.whitespace_nowrap());
        },
        .bulk_diff_bar => {},
        .section => if (line.section == .result) {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            const label = if (row.detail.tool.presentation) |shown|
                tool_row.presentation_label(shown)
            else
                "Output";
            const closed = view.output_closed.isSet(line.row);
            if (try draw_section_title(ctx, closed, label)) {
                view.toggle_script(line.row, .output_closed);
                ctx.refresh(@src());
            }
        } else try draw_script_section(view, ctx, timeline, row, line, draw_options),
        // reference: src/gui/app_layout.odin:717-725 (the dot, the verb, the title)
        .nested => {
            if (ctx.metrics.unit == .pixel) {
                const verb = if (row.title.len > 0) row.title else "call";
                const subject = first_line(row.subject);
                const tool = row.detail.tool;
                var ms_buf: [script_card.TIME_BYTES_MAX]u8 = undefined;
                const ms_txt = if (tool.duration_ms) |dur|
                    script_card.time_text(&ms_buf, dur, .passed)
                else
                    "";
                var row_div = div().flex_row().w(.grow).h(.grow).px(.md).gap(.sm).items_center()
                    .child(icon_text(.dot).text_color(dot_color(row.state)))
                    .child(elements.text(verb).text_role(.mono).text_color(.accent)
                    .whitespace_nowrap());
                if (subject.len > 0) {
                    row_div = row_div.child(div().w(.grow).overflow_x_hidden().items_center()
                        .child(elements.text(clip(subject)).text_role(.mono).text_color(.text)
                        .whitespace_nowrap()));
                } else {
                    row_div = row_div.child(div().w(.grow));
                }
                if (row.patch.len > 0) {
                    const counts = ymir_client.diff.patch_counts(row.patch);
                    if (counts.add > 0 or counts.del > 0) {
                        row_div = row_div.child(kit.DiffStat.new(
                            counts.add,
                            counts.del,
                            ctx.metrics.gap(.xs),
                        ));
                    }
                }
                if (ms_txt.len > 0) {
                    row_div = row_div.child(elements.text(ms_txt).text_role(.mono)
                        .text_color(.faint_text).whitespace_nowrap());
                }
                try tree.lower(ctx, row_div);
            } else {
                if (depth_of(row) > 0) try app_file.blank(ctx, @src(), indent(depth_of(row)));
                try tree.lower(ctx, icon_text(.dot).text_color(dot_color(row.state)));
                var label_bytes: [tool_row.LABEL_BYTES_MAX]u8 = undefined;
                try tree.lower(ctx, small_text(elements.text(call_label(row, &label_bytes)), .muted));
                if (patch_label(row)) |caption| try tree.lower(ctx, muted_text(caption));
                const subject = first_line(row.subject);
                if (subject.len > 0) {
                    try tree.lower(ctx, small_text(elements.text(clip(subject)), .faint_text));
                }
            }
        },
        // reference: src/gui/app_tools.odin:886-915 (right-aligned: Copy, then Show all and
        // Wrap to its left; i18n.odin:862, 874, 2328, 2331, 2248, 2249)
        .output_bar => {
            try tree.lower(ctx, div().w(.grow).h(.grow));
            const wrap = view.out_wraps(line.row, draw_options.wrap_lines);
            if (try titan.Button.draw_inline(ctx, @src(), if (wrap) "No wrap" else "Wrap", .{
                .tag = "output_wrap",
                .icon = .wrap,
                .tab = false,
            })) {
                view.toggle_output_wrap(line.row, draw_options.wrap_lines);
                ctx.refresh(@src());
            }
            if (line.len > 0) {
                try tree.lower(ctx, kit.Gap.w(ctx.metrics.gap(.xs)));
                const full = view.tool_out_full(line.row);
                const caption = if (full) "Show less" else "Show all";
                if (try titan.Button.draw_inline(ctx, @src(), caption, .{
                    .tag = "output_all",
                    .icon = if (full) .chevron_up else .chevron_down,
                    .tab = false,
                })) {
                    view.toggle_script(line.row, .output_full);
                    ctx.refresh(@src());
                }
            }
            try tree.lower(ctx, kit.Gap.w(ctx.metrics.gap(.xs)));
            _ = try titan.Clipboard.draw(ctx, @src(), view.out_text(line.row, row), .{
                .key = .{ .number = line.row },
                .tag = "output_copy",
                .look = .inline_text,
                .tab = false,
            });
        },
        // reference: src/gui/app_layout.odin:702 (Mono_Sm in faint_text, cut at the edge)
        .last_line => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            var plain_line: [LINE_BYTES_MAX]u8 = undefined;
            const stripped = tool_row.strip_ansi_line(visible, &plain_line);
            try tree.lower(ctx, mono_text(stripped, .faint_text));
        },
        .tool_status => {
            var plain_line: [LINE_BYTES_MAX]u8 = undefined;
            const stripped = tool_row.strip_ansi_line(row.status_text, &plain_line);
            try tree.lower(
                ctx,
                elements.text(clip(stripped)).text_role(.small).text_color(.muted)
                    .whitespace_nowrap(),
            );
        },
        .section_rest => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            var bytes: [48]u8 = undefined;
            const code = line.section == .code;
            const full = if (code) &view.code_full else &view.calls_full;
            const noun = if (code) "more line" else "earlier call";
            const plural = if (line.len == 1) "" else "s";
            const caption = if (full.isSet(line.row))
                "Show less"
            else
                std.mem.print(&bytes, "Show {d} {s}{s}", .{ line.len, noun, plural }) catch
                    unreachable;
            if (try titan.Button.draw_inline(ctx, @src(), caption, .{
                .tag = if (code) "code_rest" else "calls_all",
                .icon = if (full.isSet(line.row)) .chevron_up else .chevron_down,
                .tab = false,
            })) {
                view.toggle_script(line.row, if (code) .code_full else .calls_full);
                ctx.refresh(@src());
            }
        },
        // reference: src/gui/app_ask.odin:720-738 (`ask_pairs_block`)
        .ask_question => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            var plain_buf: [LINE_BYTES_MAX]u8 = undefined;
            const piece = piece_of(part, line);
            const shown = ask.plain_slice(piece, &plain_buf);
            if (ctx.metrics.unit == .pixel) {
                const tokens = titan.themes.tokens_of(&ctx.options.theme);
                try tree.lower(ctx, div().w(.grow).h(.grow).px(.sm).items_center()
                    .bg(.bubble).fill_override(tokens.surface_2)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .border_sides(.{ .top = true, .left = true, .right = true, .bottom = false })
                    .overlay_border()
                    .child(muted_text(clip(shown)).tag("ask_pair_question")));
            } else {
                try tree.lower(ctx, muted_text(clip(shown)).tag("ask_pair_question"));
            }
        },
        .ask_answer => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            const piece = piece_of(part, line);
            if (ctx.metrics.unit == .pixel) {
                const tokens = titan.themes.tokens_of(&ctx.options.theme);
                const delegated = std.mem.indexOf(u8, piece, "You decide") != null;
                const pill_bg = if (delegated) tokens.badge_warn_bg else tokens.badge_success_bg;
                const pill_border = if (delegated)
                    tokens.badge_warn_border
                else
                    tokens.badge_success_border;
                const pill_fg: ColorToken = if (delegated) .tool else .success;
                try tree.lower(ctx, div().w(.grow).h(.grow).px(.sm).items_center()
                    .bg(.surface).fill_override(tokens.surface)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .border_sides(.{ .top = false, .left = true, .right = true, .bottom = true })
                    .overlay_border()
                    .child(div().px(.sm).rounded(.inner).items_center()
                    .bg(.hover).fill_override(pill_bg)
                    .border(.thin).border_color(pill_fg).border_override(pill_border)
                    .overlay_border()
                    .child(elements.text(clip(piece)).tag("ask_pair_answer")
                    .text_role(.mono).text_color(pill_fg).whitespace_nowrap())));
            } else {
                try app_file.blank(ctx, @src(), "  ");
                const answer = elements.text(clip(piece)).tag("ask_pair_answer").text_color(.text);
                try tree.lower(ctx, answer.whitespace_nowrap());
            }
        },
        // reference: src/gui/app_tools.odin:732-741, src/i18n/i18n.odin:817
        .no_output => {
            try code_lead(ctx, row);
            try tree.lower(ctx, mono_text("(no output)", .faint_text));
        },
        .more => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            var buffer: [64]u8 = undefined;
            const noun = if (line.len == 1) "line" else "lines";
            const shown = std.mem.print(&buffer, "… {d} more {s}", .{ line.len, noun }) catch
                unreachable;
            try tree.lower(ctx, mono_text(shown, .faint));
        },
    }
}

/// The bytes of the longest `clock` text: hours of a u64 of seconds, then ":mm:ss".
pub const CLOCK_BYTES_MAX = 26;

/// A running time as "0:12", "12:05" or "1:02:03".
/// reference: src/gui/app_working.odin:98-102 (`clock`)
const THOUGHT_BYTES_MAX = 48;
/// reference: src/gui/app_tools.odin:453 (TOOL_ICON_X: the text of a tool row at 28 logical px)
const THOUGHT_INDENT = 28;
/// reference: src/gui/app_thinking.odin:39-41 (lw = text + 2, then x += lw + 6 * S)
const THOUGHT_PREVIEW_GAP = 2 + 6;
const PREVIEW_BYTES_MAX = 512;

/// The first line of a thought as plain text, up to its first sentence's end: no heading,
/// quote, list or emphasis marks. reference: src/gui/app_thinking.odin:68-85
fn thinking_preview(buffer: *[PREVIEW_BYTES_MAX]u8, text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line: []const u8 = "";
    while (lines.next()) |each| {
        line = std.mem.trim(u8, each, " \t\r");
        if (line.len > 0) break;
    }
    line = std.mem.trimStart(u8, line, "#>-+ ");
    // Only a whole bold line or joined headings are titles; inline emphasis is prose.
    if (std.mem.startsWith(u8, line, "**")) {
        if (std.mem.find(u8, line[2..], "**")) |end| {
            const tail = line[2 + end + 2 ..];
            if (tail.len == 0 or std.mem.startsWith(u8, tail, "**")) line = line[2 .. 2 + end];
        }
    }
    line = markdown.clip_utf8(line, PREVIEW_BYTES_MAX);
    @memcpy(buffer[0..line.len], line);
    var plain = buffer[0..line.len];
    // The reference removes "*", then "__", then "`", in that order.
    for ([_][]const u8{ "*", "__", "`" }) |mark| {
        var write: usize = 0;
        var read: usize = 0;
        while (read < plain.len) {
            if (std.mem.startsWith(u8, plain[read..], mark)) {
                read += mark.len;
            } else {
                plain[write] = plain[read];
                write += 1;
                read += 1;
            }
        }
        plain = plain[0..write];
    }
    const trimmed = std.mem.trim(u8, plain, "_ ");
    if (std.mem.find(u8, trimmed, ". ")) |end| return trimmed[0 .. end + 1];
    return trimmed;
}

/// A reasoning row's time: still live, or how long it took in seconds (null: unknown).
const ThoughtTime = struct {
    live: bool = false,
    seconds: ?i64 = null,
};

/// A running thought is live only while no row comes after it: an answer or a tool call ends it,
/// and then it took until that row.
/// reference: src/agent/adapter.odin:531-544 (think_stop: a call or the text ends the thought)
fn thought_time(timeline: *const Timeline, index: u32) ThoughtTime {
    const row = timeline.row(index);
    if (row.kind != .reasoning) return .{};
    const last = index + 1 >= timeline.row_count();
    if (last) return .{ .live = row.state == .running };
    return .{ .seconds = thought_seconds(timeline, index) };
}

/// How long the thought at `index` took: until the row after it (the answer or a tool call),
/// in seconds. Null: its time is unknown.
/// reference: src/gui/app_thinking.odin:60-65 (thought_ms)
fn thought_seconds(timeline: *const Timeline, index: u32) ?i64 {
    const row = timeline.row(index);
    assert(row.kind == .reasoning);
    if (index + 1 >= timeline.row_count()) return null;
    const next = timeline.row(index + 1);
    // A user message after it would count the user's time.
    if (next.kind == .user_message) return null;
    const start = row.at_s orelse return null;
    const end = next.at_s orelse return null;
    if (end <= start) return null;
    return end - start;
}

/// Milliseconds elapsed for a running thought using the app wall clock; null if unknown.
fn live_thought_ms(at_s: ?i64, now_unix_ms: i64) ?i64 {
    if (now_unix_ms <= 0) return null;
    const start_s = at_s orelse return null;
    return @max(now_unix_ms - start_s * 1000, 0);
}

/// The head of a reasoning row: the brain in the tools' icon column, the label, the preview while
/// closed, the chevron while hovered or open. `list_press` toggles the row on a click.
/// reference: src/gui/app_thinking.odin:20-43 (thinking_row)
fn draw_thought_head(
    view: *View,
    ctx: *Context,
    row: RowView,
    label: []const u8,
    live: bool,
) Error!void {
    const open = view.open.isSet(row.index);
    const id = try ctx.make_id(@src(), .none);
    const hot = if (ctx.target_of(id)) |target| ctx.hovered(target) else false;
    const pixels = ctx.metrics.unit == .pixel;
    // HTML .think-block: warm .tool icon & label, faint preview, always-visible subtle chevron.
    const icon_color: ColorToken = if (live)
        .accent
    else if (pixels)
        .tool
    else if (hot)
        .muted
    else
        .faint;
    const preview_gap: f32 = if (pixels)
        @max(0, THOUGHT_PREVIEW_GAP - @as(f32, @floatFromInt(ctx.metrics.space(.sm))))
    else
        0;
    var preview_buffer: [PREVIEW_BYTES_MAX]u8 = undefined;
    const chevron_color: titan.command.ColorToken = if (hot) .muted else .faint;
    var tree = elements.open(ctx);
    defer tree.close();
    const rest = if (open) div().w(.grow).h(.grow) else div().w(.grow).overflow_x_hidden()
        .items_center()
        .child(kit.Gap.w(preview_gap))
        .child(elements.text(clip(thinking_preview(&preview_buffer, row.body)))
        .text_color(.faint_text).whitespace_nowrap());
    const chevron: Element = if (pixels or hot or open)
        kit.Chevron.new(open).text_color(chevron_color).icon_size(.small)
    else
        .none;
    try tree.lower(ctx, div().with_id(id).tag("thinking_row").w(.grow).h(.grow).gap(.sm)
        .items_center()
        .child(kit.IconTile.lane(.brain).text_color(icon_color).at(@src()))
        .child(elements.text(label).text_color(if (hot) .strong else .tool).whitespace_nowrap())
        .child(rest)
        .child(chevron));
}

/// The x of a reasoning row's label: the icon column (`work_icon`) and the row gap.
fn thought_indent(ctx: *const Context) f32 {
    const icon: titan.command.Icon = .brain;
    const side = icon.side(&ctx.metrics);
    const column = if (ctx.metrics.unit == .pixel) side * 1.5 else side;
    return column + @as(f32, @floatFromInt(ctx.metrics.space(.sm)));
}

/// "Thinking"/"Thought", or with " for " and duration (reference: src/gui/app_thinking.odin:29-31
/// and src/agent/fold.odin:110-117, format_duration: "12s", "2m 5s", "1h 3m").
fn thought_label(buffer: *[THOUGHT_BYTES_MAX]u8, seconds: ?i64, live: bool) []const u8 {
    const prefix = if (live) "Thinking" else "Thought";
    const s = seconds orelse return prefix;
    assert(s > 0);
    const result = if (s < 60)
        std.mem.print(buffer, "{s} for {d}s", .{ prefix, s })
    else if (s < 3600)
        std.mem.print(buffer, "{s} for {d}m {d}s", .{ prefix, @divFloor(s, 60), @mod(s, 60) })
    else
        std.mem.print(buffer, "{s} for {d}h {d}m", .{
            prefix,
            @divFloor(s, 3600),
            @mod(@divFloor(s, 60), 60),
        });
    // The longest text, "Thinking for " and two i64 numbers, fits the buffer.
    return result catch unreachable;
}

pub fn clock(buffer: *[CLOCK_BYTES_MAX]u8, seconds: u64) []const u8 {
    const minute = (seconds / 60) % 60;
    const second = seconds % 60;
    if (seconds >= 3600) {
        const hour = seconds / 3600;
        return std.mem.print(buffer, "{d}:{d:0>2}:{d:0>2}", .{ hour, minute, second }) catch
            unreachable;
    }
    return std.mem.print(buffer, "{d}:{d:0>2}", .{ seconds / 60, second }) catch unreachable;
}

/// The dot of a script's call. reference: src/gui/app_layout.odin:1155-1162 (`tool_dot`)
fn dot_color(state: timeline_file.State) ColorToken {
    return switch (state) {
        .running => .accent,
        .failed => .danger,
        .pending, .completed => .faint,
    };
}

/// The verb of a script's call. reference: src/gui/app_tools.odin:194-232 (`tool_label`)
fn call_label(row: RowView, buffer: *[tool_row.LABEL_BYTES_MAX]u8) []const u8 {
    const verb = switch (row.detail) {
        .tool => |tool| tool.verb,
        else => return clip(row.title),
    };
    return switch (verb) {
        .read => "Read",
        .edit => "Edited",
        .write => "Wrote",
        .bash, .shell_list => "Ran",
        .ls => "Listed",
        .codemode => "Script",
        .ask_user => "Asked",
        .other => CALL_LABELS.get(row.title) orelse tool_row.tool_label(row.title, buffer),
    };
}

const CALL_LABELS: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "ffgrep", "Searched" },               .{ "grep", "Searched" },
    .{ "fffind", "Found" },                  .{ "find", "Found" },
    .{ "ls", "Listed" },                     .{ "ask_user", "Asked" },
    .{ "acp_delegate", "Delegated" },        .{ "acp_delegate_wait", "Waited for" },
    .{ "acp_delegate_cancel", "Cancelled" }, .{ "ymir_plan", "Plan" },
    .{ "plan", "Plan" },                     .{ "ymir_msg", "Sent to" },
    .{ "msg", "Sent to" },                   .{ "ymir_wait", "Waited for" },
    .{ "wait", "Waited for" },               .{ "ymir_subagent", "Subagent" },
    .{ "subagent", "Subagent" },             .{ "ymir_claim", "Claimed" },
    .{ "claim", "Claimed" },                 .{ "ymir_link", "Read link" },
    .{ "read_link", "Read link" },           .{ "check", "Checked" },
    .{ "lsp", "Looked up" },                 .{ "ymir_decisions", "Decisions" },
    .{ "decisions", "Decisions" },
});

const SWEEP_MS: u32 = 2000;

fn phase(step: u64) f32 {
    return @as(f32, @floatFromInt(step % SWEEP_MS)) / SWEEP_MS;
}

/// The band of a live caption at `step`; none when the frame does not animate.
fn live_sweep(ctx: *Context, step: ?u64) ?titan.command.Sweep {
    const sample = step orelse return null;
    return .{ .width = 72 * rich_scale(ctx), .phase = phase(sample) };
}

/// The pulsing dot of the working row in the middle of a lane 24 wide.
fn working_dot(ctx: *Context, step: ?u64) Element {
    const scale = rich_scale(ctx);
    var accent = ctx.options.theme.rgba(.accent);
    if (step) |sample| {
        const wave = (1 + @cos(2 * std.math.pi * phase(sample))) / 2;
        accent.a = @intFromFloat(@as(f32, @floatFromInt(accent.a)) * (0.35 + 0.65 * wave));
    }
    const dot = div().tag("working_dot").w(.{ .fixed = 6 * scale }).h(.{ .fixed = 6 * scale })
        .bg(.accent).rounded(.round).fill_override(accent);
    return div().w(.{ .fixed = 24 * scale }).justify_center().items_center().child(dot);
}

/// A one-line text in the ui font and the muted color.
fn muted_text(bytes: []const u8) Element {
    return elements.text(bytes).text_color(.muted).whitespace_nowrap();
}

/// A one-line text in the mono font and `color`.
fn mono_text(bytes: []const u8, color: ColorToken) Element {
    return elements.text(bytes).text_role(.mono).text_color(color).whitespace_nowrap();
}

/// The one-line small text `label` in `color`.
fn small_text(label: Element, color: ColorToken) Element {
    return label.text_role(.small).text_color(color).whitespace_nowrap();
}

/// The muted icon of the file type of `path`.
fn file_icon_of(path: []const u8) Element {
    return file_icon(titan.command.FileIcon.from_path(path));
}

/// The muted icon of the file type `kind`.
fn file_icon(kind: titan.command.FileIcon) Element {
    return kit.Icon.file(kind).text_color(.muted).icon_size(.normal);
}

/// `icon` as a one-line muted glyph of the ui font.
fn icon_text(icon: titan.command.Icon) Element {
    return elements.text(icon.glyph()).icon(icon).text_color(.muted).whitespace_nowrap();
}

/// The card of the turn that `row` ends, from line `first`: its head (fold, title, counts,
/// Open diff) and its tree rows. Returns the card's last line in view.
/// reference: src/gui/app_turn_card.odin:83-125
fn draw_card(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    timeline: *const Timeline,
    row: u32,
    first: u32,
    end: u32,
    root: []const u8,
) Error!u32 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const found = turn_card.of(arena.allocator(), timeline, row, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyNodes => null,
    };
    var last = first;
    while (last + 1 < end) : (last += 1) {
        const next = view.line_at(last + 1);
        if (next.row != row or next.kind != .card_node) break;
    }
    const card = found orelse return last;
    const pixels = ctx.metrics.unit == .pixel;
    const scale = rich_scale(ctx);
    const open = view.card_fold(card.turn, turn_card.BODY, card.roots <= turn_card.OPEN_ROWS);
    if (pixels) {
        var entries: [turn_card.FILES_MAX]kit.FileSummaryCard.FileEntry = undefined;
        var count: usize = 0;
        for (card.nodes) |node| {
            if (node.is_dir) continue;
            if (count >= entries.len) break;
            const st: kit.FileSummaryCard.Status = if (node.add > 0 and node.del == 0)
                .added
            else if (node.del > 0 and node.add == 0)
                .deleted
            else
                .modified;
            entries[count] = .{
                .path = node.path,
                .status = st,
                .add = node.add,
                .del = node.del,
            };
            count += 1;
        }
        const wrap_id = try ctx.make_id(@src(), .{ .number = row });
        view.selection.add_skip(wrap_id);
        const wrap_tree = try elements.open(ctx).begin_and_close(
            ctx,
            div().with_id(wrap_id).w(.grow),
        );
        defer wrap_tree.end(ctx);
        const act = try kit.FileSummaryCard.show(ctx, @src(), .{
            .key = .{ .number = row },
            .tag = "turn_card",
            .files = entries[0..count],
            .total_add = card.add,
            .total_del = card.del,
            .expanded = open,
            .width = view.wrap_width,
        });
        switch (act) {
            .none => {},
            .toggle => {
                try view.toggle_card(gpa, row, card.turn, turn_card.BODY, open);
                ctx.refresh(@src());
            },
            .open_diff => {
                view.request_open_diff(card.number, "");
                ctx.refresh(@src());
            },
            .open_file => |idx| if (idx < count) {
                view.request_open_diff(card.number, entries[idx].path);
                ctx.refresh(@src());
            },
        }
        return last;
    }
    const pad = if (pixels) 12 * scale else 1;
    _ = try kit.Card.new().key(.{ .number = first }).tag("turn_card").variant(.inset_framed)
        .padding(.none).gap(.none).clip_x(true).begin(ctx, @src());
    defer kit.Card.end(ctx);
    view.selection.add_skip(ctx.scope.getLast());
    var i = first;
    while (i <= last) : (i += 1) {
        const line = view.line_at(i);
        const b = band(view, ctx, i);
        if (line.kind == .card_head) {
            const fold_id = try ctx.make_id(@src(), .{ .number = i });
            const fold = try titan.element.interact(ctx, @src(), fold_id, .{ .tab = null });
            var title_bytes: [48]u8 = undefined;
            const title = if (card.files == 1)
                "1 changed file"
            else
                std.mem.print(&title_bytes, "{d} changed files", .{card.files}) catch unreachable;
            const head = try elements.open(ctx).begin_and_close(ctx, div().key(i).w(.grow)
                .h(.{ .fixed = b.body }).items_center()
                .child(div().with_id(fold_id).hit(fold).tag("turn_card_fold").semantic(.button)
                .w(.grow).h(.grow).items_center()
                .child(kit.Gap.w(pad))
                .child(elements.text(if (open) "▾" else "▸").text_color(.muted)
                    .whitespace_nowrap())
                .child(kit.Gap.w(if (pixels) 2 * scale else 1))
                .child(elements.text(title).text_color(.strong).whitespace_nowrap())
                .child(kit.Gap.w(if (pixels) 8 * scale else 1))
                .child(kit.DiffStat.new(card.add, card.del, if (pixels) 6 * scale else 1))));
            if (fold.fired()) {
                try view.toggle_card(gpa, row, card.turn, turn_card.BODY, open);
                ctx.refresh(@src());
            }
            if (try titan.Button.wide(ctx, @src(), "Open diff", .{
                .key = .{ .number = i },
                .tag = "open_diff",
            })) {
                view.request_open_diff(card.number, "");
                ctx.refresh(@src());
            }
            try kit.Gap.put_w(ctx, @src(), if (pixels) 6 * scale else 1);
            head.end(ctx);
            continue;
        }
        assert(line.kind == .card_node);
        if (line.start >= card.nodes.len) continue;
        const node = card.nodes[line.start];
        const height = if (pixels) turn_card.ROW * scale else b.body;
        const node_id = try ctx.make_id(@src(), .{ .number = i });
        const hit = try titan.element.interact(ctx, @src(), node_id, .{ .tab = null });
        const depth: f32 = @floatFromInt(node.depth);
        const folder_open = node.is_dir and view.card_fold(card.turn, node.path, false);
        {
            var tree = elements.open(ctx);
            defer tree.close();
            const mark = if (node.is_dir)
                elements.text(if (folder_open) "▾" else "▸").text_role(.small)
                    .text_color(.muted).whitespace_nowrap()
            else
                file_icon_of(node.name);
            var row_el = div().with_id(node_id).hit(hit).tag("turn_card_row")
                .semantic(.button).w(.grow).h(.{ .fixed = height }).items_center()
                .bg(if (hit.hovered) .hover else .none).rounded(.inner)
                .child(kit.Gap.w(if (pixels) (12 + 16 * depth) * scale else 1 + 2 * depth))
                .child(mark)
                .child(kit.Gap.w(if (pixels) 6 * scale else 1))
                .child(elements.text(node.name).text_role(.small)
                    .text_color(if (node.is_dir) .text else .strong).whitespace_nowrap())
                .child(div().w(.grow).h(.grow))
                .child(kit.DiffStat.new(node.add, node.del, if (pixels) 6 * scale else 1));
            if (pixels and !node.is_dir and (node.add > 0 or node.del > 0)) {
                row_el = row_el.child(kit.Gap.w(ctx.metrics.gap(.sm)))
                    .child(kit.FileSummaryCard.minibar(ctx, node.add, node.del));
            }
            row_el = row_el.child(kit.Gap.w(if (pixels)
                ctx.metrics.gap(.sm) + kit.Chevron.icon_of(false).side(&ctx.metrics)
            else
                1));
            try tree.lower(ctx, row_el);
        }
        if (hit.fired()) {
            if (node.is_dir) {
                try view.toggle_card(gpa, row, card.turn, node.path, folder_open);
            } else {
                view.request_open_diff(card.number, node.path);
            }
            ctx.refresh(@src());
        }
        if (b.body > height) try vertical_gap(ctx, @src(), i, b.body - height);
    }
    return last;
}

/// The tip of an edit row's counts. reference: src/i18n/i18n.odin:1535 (tool_count_tip)
const TOOL_COUNT_TIP = "This tool’s recorded patch only. Repeated edits count again in " ++
    "transcript totals. Git worktree totals are net changes.";

/// The path cache of one draw call: a path span is a file chip only when its file exists.
const PathCheck = struct {
    gpa: Allocator,
    cache: *PathCache,
    session: ?[]const u8,

    fn of(gpa: Allocator, options: DrawOptions) ?PathCheck {
        const cache = options.paths orelse return null;
        return .{ .gpa = gpa, .cache = cache, .session = options.session };
    }
};

/// Geometry comes from the last visible layout. A changed session, row, source span or
/// destination gets a different capture id, even if the new link occupies the same box.
const LinkSite = struct {
    view: *View,
    row: *const RowView,
    column: titan.Id = .none,
    /// Null: every path span is a file chip.
    paths: ?PathCheck = null,
    selection_line: titan.Id = .none,

    fn file_chip_mask(
        site: LinkSite,
        bytes: []const u8,
        from: u32,
        to: u32,
    ) Allocator.Error!?kit.Markdown.PathMask {
        const check = site.paths orelse return null;
        var found: [kit.Markdown.PATH_SPANS_MAX]kit.Markdown.PathSpan = undefined;
        const n = kit.Markdown.collect_paths(bytes, from, to, &found);
        var mask: kit.Markdown.PathMask = .empty;
        for (found[0..n]) |item| {
            const path = markdown.split_line(item.text).path;
            if (try check.cache.exists(check.gpa, check.session, path)) {
                mask.set(item.index);
            }
        }
        return mask;
    }

    fn link_options(site: LinkSite, mask: ?kit.Markdown.PathMask) kit.Markdown.LinkOptions {
        return .{
            .row_hash = std.hash.Wyhash.hash(site.view.link_epoch, site.row.id),
            .body_base = @intFromPtr(site.row.body.ptr),
            .list_clip = site.view.last_list,
            .column_clip = site.column,
            .record_runs = site.selection_line != .none,
            .file_chip_mask = mask,
        };
    }

    fn apply_events(
        site: LinkSite,
        ctx: *Context,
        diff: ?*DiffView,
        events: *const kit.Markdown.InlineEvents,
    ) Error!void {
        const index = site.row.index;
        const rev = site.view.rows.items[index].revision;
        for (events.runs[0..events.run_count]) |run| {
            site.view.selection.add_run(.{
                .box = run.id,
                .line_box = site.selection_line,
                .clip_box = site.column,
                .start = .{ .row = .of(index), .revision = rev, .byte = run.start },
                .end = run.start + run.len,
                .role = run.role,
            });
        }
        for (events.skip_chips[0..events.skip_count]) |chip_id| {
            site.view.selection.add_skip(chip_id);
        }
        if (events.clicked_url) |url| site.view.open_web(url);
        if (events.clicked_chip_text.len > 0) {
            var path_buf: [markdown.SourceTarget.PATH_BYTES_MAX]u8 = undefined;
            if (markdown.SourceTarget.parse_into(&path_buf, events.clicked_chip_text)) |source| {
                try open_path(site.view, ctx, diff, events.clicked_chip_id, source);
            }
        }
    }
};

fn draw_md_heading(
    marks: Marks,
    ctx: *Context,
    site: LinkSite,
    diff: ?*DiffView,
    bytes: []const u8,
    from: u32,
    to: u32,
    level: u8,
    color: ColorToken,
) Error!void {
    var mark_buf: [kit.Markdown.MARKS_MAX]kit.Markdown.MarkSpan = undefined;
    const mask = try site.file_chip_mask(bytes, from, to);
    var events: kit.Markdown.InlineEvents = .{};
    try kit.Markdown.draw_heading_span(
        ctx,
        bytes,
        from,
        to,
        level,
        color,
        to_text_marks(marks, &mark_buf),
        site.link_options(mask),
        &events,
    );
    try site.apply_events(ctx, diff, &events);
}

fn draw_md_quote(
    marks: Marks,
    ctx: *Context,
    site: LinkSite,
    diff: ?*DiffView,
    bytes: []const u8,
    from: u32,
    to: u32,
    color: ColorToken,
) Error!void {
    var mark_buf: [kit.Markdown.MARKS_MAX]kit.Markdown.MarkSpan = undefined;
    const mask = try site.file_chip_mask(bytes, from, to);
    var events: kit.Markdown.InlineEvents = .{};
    try kit.Markdown.draw_quote(
        ctx,
        bytes,
        from,
        to,
        color,
        to_text_marks(marks, &mark_buf),
        site.link_options(mask),
        &events,
    );
    try site.apply_events(ctx, diff, &events);
}

fn draw_mermaid_block(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    row: RowView,
    line: Line,
    index: u32,
    width: f32,
) Error!void {
    const key: BlockKey = .{ .row = row.index, .start = line.block_start };
    const body = row.body[line.start..][0..line.len];
    const measured = mermaid.draw(ctx, body, .{}) catch {
        // Unsupported or invalid diagram: fall back to raw fenced source code.
        try view.mermaid_source.put(gpa, key, true);
        view.check_from = @min(view.check_from, row.index);
        view.rows.items[row.index].fence_changed = true;
        ctx.refresh(@src());
        return;
    };
    const prev_h = view.mermaid_heights.get(key) orelse 0;
    if (@abs(prev_h - measured.height) > 0.5) {
        try view.mermaid_heights.put(gpa, key, measured.height);
        ctx.refresh(@src());
    }
    const scale = rich_scale(ctx);
    const pad_x = rich.FENCE_PAD_X * scale;
    const header_h = rich.FENCE_HEADER * scale;
    const card = try ctx.make_id(@src(), .{ .number = index });
    view.selection.add_skip(card);
    const card_scope = try kit.Markdown.begin_fence_card(ctx, card, width);
    defer card_scope.end(ctx);
    const copy_key: titan.id.Key = .{ .number = (@as(u64, row.index) << 32) | key.start };
    {
        // The builders need an open tree; the buttons below need it closed.
        const hdr = hdr: {
            var tree = elements.open(ctx);
            defer tree.close();
            break :hdr try tree.begin(ctx, div().at(@src())
                .key(copy_key.number).w(.grow).h(.{ .fixed = header_h })
                .pl(.md).pr(.md).gap(.sm).items_center()
                .child(file_icon(fence_icon("mermaid")))
                .child(small_text(elements.text("mermaid"), .muted)));
        };
        defer hdr.end(ctx);
        try titan.spacer(ctx, @src(), copy_key);
        if (try titan.Button.draw(ctx, @src(), "Show source", .{
            .key = copy_key,
            .tag = "mermaid_toggle",
            .size = .compact,
            .icon = .eye,
        })) {
            try view.mermaid_source.put(gpa, key, true);
            view.check_from = @min(view.check_from, row.index);
            view.rows.items[row.index].fence_changed = true;
            ctx.refresh(@src());
        }
        _ = try titan.Clipboard.draw(ctx, @src(), body, .{
            .key = copy_key,
            .tag = "copy_mermaid",
            .look = .plain_icon,
            .side = ctx.metrics.line,
            .icon_size = .small,
            .feedback = .beside_before,
        });
    }
    const canvas = titan.canvas_begin(ctx, @src(), .{
        .key = copy_key,
        .tag = "timeline_mermaid",
        .label = "Mermaid diagram",
        .height = .{ .fixed = measured.height },
    }) catch |err| switch (err) {
        error.CanvasFull, error.InvalidGeometry, error.OutOfMemory => return error.CommandsFull,
        else => |rest| return rest,
    };
    defer titan.canvas_end(ctx);
    const draw_w = @max(1, width - 2 * pad_x);
    _ = mermaid.draw(ctx, body, .{ .canvas = canvas, .width = draw_w }) catch |err| switch (err) {
        error.Unsupported, error.InvalidDiagram, error.DiagramTooLarge => {},
        else => |rest| return rest,
    };
}

fn draw_md_list(
    marks: Marks,
    ctx: *Context,
    site: LinkSite,
    diff: ?*DiffView,
    item: markdown.ListItem,
    continued: bool,
    from: u32,
    to: u32,
    color: ColorToken,
) Error!void {
    var mark_buf: [kit.Markdown.MARKS_MAX]kit.Markdown.MarkSpan = undefined;
    const mask = try site.file_chip_mask(item.content, from, to);
    var events: kit.Markdown.InlineEvents = .{};
    try kit.Markdown.draw_list_item(
        ctx,
        item,
        continued,
        from,
        to,
        color,
        to_text_marks(marks, &mark_buf),
        site.link_options(mask),
        &events,
    );
    try site.apply_events(ctx, diff, &events);
}
/// The inline parts of a markdown line in `[from, to)` (a piece of its wrap) as labels side by
/// side: code in mono, bold text in bold, a link underlined with its target.
fn draw_inline(
    marks: Marks,
    ctx: *Context,
    site: LinkSite,
    diff: ?*DiffView,
    bytes: []const u8,
    from: u32,
    to: u32,
) Error!void {
    try draw_inline_color(marks, ctx, site, diff, bytes, from, to, .text);
}

fn draw_inline_color(
    marks: Marks,
    ctx: *Context,
    site: LinkSite,
    diff: ?*DiffView,
    bytes: []const u8,
    from: u32,
    to: u32,
    color: ColorToken,
) Error!void {
    try draw_inline_role(marks, ctx, site, diff, bytes, from, to, .ui, color, false);
}

fn draw_inline_role(
    marks: Marks,
    ctx: *Context,
    site: LinkSite,
    diff: ?*DiffView,
    bytes: []const u8,
    from: u32,
    to: u32,
    base_role: titan.metrics.TextRole,
    color: ColorToken,
    unescape_pipes: bool,
) Error!void {
    var mark_buf: [kit.Markdown.MARKS_MAX]kit.Markdown.MarkSpan = undefined;
    const mask = try site.file_chip_mask(bytes, from, to);
    var opts = site.link_options(mask);
    opts.unescape_pipes = unescape_pipes;
    var events: kit.Markdown.InlineEvents = .{};
    try kit.Markdown.draw_inline_role(
        ctx,
        bytes,
        from,
        to,
        base_role,
        color,
        to_text_marks(marks, &mark_buf),
        opts,
        &events,
    );
    try site.apply_events(ctx, diff, &events);
}

/// A path link: its change in the Changes panel when the session changed it, else the file.
fn open_path(
    view: *View,
    ctx: *Context,
    diff: ?*DiffView,
    from: titan.Id,
    source: markdown.SourceTarget,
) Error!void {
    if (diff) |changes| {
        if (changes.source != .recorded and changes.find_path(source.path) != null) {
            try changes.reveal_file(ctx, from, source.path);
            changes.surface = .diff;
            return;
        }
    }
    view.open_source(source);
    ctx.refresh(@src());
}

/// The link under the pointer in the text of an output line while Cmd (Ctrl) is down: an
/// http(s) URL or a path[:line], underlined in the accent color; a Cmd click opens it as a
/// Markdown link does. A plain click still selects. reference: src/gui/app_tools.odin:833-867
/// (`out_link`), :781-797 (the underline)
/// Draws one ANSI-styled piece of a tool output line (`app_tools.odin:927-931`).
fn out_piece(
    marks: Marks,
    ctx: *Context,
    text: []const u8,
    color: ColorToken,
    ink_override: ?titan.command.Rgba,
) Error!void {
    if (text.len == 0) return;
    try code_label(marks, ctx, text, .{
        .role = .mono,
        .color = color,
        .ink_override = ink_override,
        .wrap = .none,
    });
}

/// Splits an output line across ANSI SGR spans and draws each piece (`app_tools.odin:801-815`).
fn draw_ansi_output(
    marks: Marks,
    ctx: *Context,
    text: []const u8,
    line_start: u32,
    spans: []const tool_row.AnsiSpan,
    base: ColorToken,
) Error!void {
    const line_end = line_start + @as(u32, @intCast(text.len));
    var si: usize = 0;
    while (si < spans.len and spans[si].end <= line_start) : (si += 1) {}
    var at = line_start;
    var k = si;
    while (k < spans.len and spans[k].start < line_end) : (k += 1) {
        const sp = spans[k];
        const s0 = @max(sp.start, line_start);
        const s1 = @min(sp.end, line_end);
        if (s0 > at) {
            try out_piece(marks, ctx, text[at - line_start .. s0 - line_start], base, null);
        }
        var color = base;
        var override: ?titan.command.Rgba = null;
        if (sp.fg.a > 0) {
            var c = sp.fg;
            c.a = if (sp.dim) 166 else 255;
            override = c;
        } else {
            if (sp.bold) color = .strong;
            if (sp.dim) color = .faint_text;
        }
        try out_piece(marks, ctx, text[s0 - line_start .. s1 - line_start], color, override);
        at = s1;
    }
    if (at < line_end) {
        try out_piece(marks, ctx, text[at - line_start ..], base, null);
    }
}

fn output_link(
    view: *View,
    gpa: Allocator,
    ctx: *Context,
    diff: ?*DiffView,
    paths: ?*PathCache,
    session: ?[]const u8,
    text_id: titan.Id,
    part: []const u8,
    shown: []const u8,
) Error!void {
    if (!ctx.mods.is_command()) return;
    var target = ctx.target_of(text_id) orelse return;
    target.clip = ctx.box_of(view.last_list) orelse return;
    if (!ctx.hovered(target)) return;
    const base = shown.ptr - part.ptr;
    const at = mono_index(ctx, shown, ctx.pointer_tracked(target.box).x - target.box.x);
    const link = markdown.link_at(part, base + at) orelse return;
    const bytes = part[link.start..link.end];
    var web: ?markdown.WebUrl = null;
    var source: ?markdown.SourceTarget = null;
    if (link.url) {
        web = markdown.WebUrl.parse(bytes) orelse return;
    } else {
        source = markdown.link_source(bytes) orelse return;
        if (paths) |cache| {
            const exists = try cache.exists(gpa, session, source.?.path);
            if (!exists) return;
        }
    }
    ctx.extras.pointer = .hand;
    if (ctx.metrics.unit == .pixel) {
        const lo = @max(link.start, base) - base;
        const hi = @min(link.end, base + shown.len) - base;
        const x = mono_x(ctx, shown[0..lo]);
        const width = mono_x(ctx, shown[0..hi]) - x;
        var declaration = titan.element.box_declaration(ctx, .{
            .width = .{ .fixed = width },
            .height = .{ .fixed = 1 },
            .fill = .accent,
        });
        declaration.floating = .{
            .attach_to = .parent,
            .clip_to = .attached_parent,
            .offset = .{ .x = x, .y = target.box.height - 2 },
            .pointer_capture_mode = .passthrough,
        };
        const id = try ctx.make_id(@src(), .none);
        const tag = try ctx.add_tag(id, "out_link");
        try ctx.open(id, declaration, .{ .color = .accent, .tag = tag });
        ctx.close();
    }
    for (ctx.frame_events()) |*event| {
        if (event.data != .mouse) continue;
        const mouse = event.data.mouse;
        if (mouse.button != .left or !mouse.mods.is_command()) continue;
        if (ctx.match(event, target, @src()) != .yes) continue;
        switch (mouse.action) {
            .press => ctx.capture_set(text_id),
            .release => {
                if (ctx.capture != text_id) continue;
                ctx.capture_release(text_id);
                if (ctx.match_point(mouse.position, target) == .yes) {
                    if (web) |url| {
                        view.open_web(url);
                    } else {
                        try open_path(view, ctx, diff, text_id, source.?);
                    }
                }
            },
        }
        ctx.handle(event, @src());
    }
}

/// The advance of a code label's text: a tab is `TAB_COLUMNS` spaces (`code_label`).
/// `mono_x` with the layout's measure.
fn mono_width(measure: MeasureText, text: []const u8) f32 {
    var x: f32 = 0;
    var parts = std.mem.splitScalar(u8, text, '\t');
    while (parts.next()) |run| {
        if (run.len > 0) x += measure.function(measure.renderer, .mono, run).width;
    }
    const tabs: f32 = @floatFromInt(std.mem.count(u8, text, "\t") * rich.TAB_COLUMNS);
    return x + tabs * measure.function(measure.renderer, .mono, " ").width;
}

fn mono_x(ctx: *Context, text: []const u8) f32 {
    var x: f32 = 0;
    var parts = std.mem.splitScalar(u8, text, '\t');
    while (parts.next()) |run| x += ctx.text_advance(.mono, run);
    const tabs: f32 = @floatFromInt(std.mem.count(u8, text, "\t") * rich.TAB_COLUMNS);
    return x + tabs * ctx.text_advance(.mono, " ");
}

/// The byte of a code label's text under `x` from its left edge; past its end: its length.
fn mono_index(ctx: *Context, text: []const u8, x: f32) usize {
    const tab = @as(f32, @floatFromInt(rich.TAB_COLUMNS)) * ctx.text_advance(.mono, " ");
    var left: f32 = 0;
    var at: usize = 0;
    while (at < text.len) {
        const length = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
        const next = @min(text.len, at + length);
        const advance = if (text[at] == '\t') tab else ctx.text_advance(.mono, text[at..next]);
        if (x < left + advance) return at;
        left += advance;
        at = next;
    }
    return text.len;
}

/// The code spans of the text a line shows: its row's spans of that text.
fn code_of(view: *const View, line: Line, row: RowView) []const CodeSpan {
    if (line.input) {
        if (!is_script(row)) return &.{};
        const shown = view.lua_displays.getPtr(line.row) orelse return &.{};
        return if (line.display) shown.script.text_spans else shown.script.source_spans;
    }
    if (line.patch) return row.patch_code;
    return switch (line.kind) {
        .code, .output => row.body_code,
        else => &.{},
    };
}

/// A line's text as labels side by side from byte `from`: each part a code span colors in the
/// theme's color of its role, the other parts in `color`. `text` starts at byte `offset` of
/// the text whose spans are `spans`, so a line moved sideways keeps its colors. Spaces before
/// a span go with it: a label of only spaces has no height.
pub fn draw_code(
    marks: Marks,
    ctx: *Context,
    text: []const u8,
    from: u32,
    offset: u32,
    spans: []const CodeSpan,
    color: ColorToken,
) titan.context.Error!void {
    const end = offset + @as(u32, @intCast(text.len));
    var index = std.sort.partitionPoint(CodeSpan, spans, offset, ends_at_or_before);
    var kit_spans: [CODE_PARTS_MAX]kit.Markdown.CodeSpan = undefined;
    var n: usize = 0;
    while (index < spans.len and n < kit_spans.len) : (index += 1) {
        const span = spans[index];
        if (span.start >= end) break;
        kit_spans[n] = .{ .start = span.start, .len = span.len, .role = code_role(span.role) };
        n += 1;
    }
    var mark_buf: [kit.Markdown.MARKS_MAX]kit.Markdown.MarkSpan = undefined;
    try kit.Markdown.draw_code_line(
        ctx,
        text,
        from,
        offset,
        kit_spans[0..n],
        color,
        to_text_marks(marks, &mark_buf),
    );
}

fn code_label(
    marks: Marks,
    ctx: *Context,
    text: []const u8,
    options: titan.element.LabelOptions,
) titan.context.Error!void {
    var mark_buf: [kit.Markdown.MARKS_MAX]kit.Markdown.MarkSpan = undefined;
    try kit.Markdown.draw_code_label(ctx, to_text_marks(marks, &mark_buf), text, options);
}

fn ends_at_or_before(offset: u32, span: CodeSpan) bool {
    return span.start + span.len <= offset;
}

/// The theme's code color of a span's role: the role of the same name.
fn code_role(role: wire.HighlightRole) CodeRole {
    return switch (role) {
        inline else => |tag| @field(CodeRole, @tagName(tag)),
    };
}

// reference: src/i18n/i18n.odin:2300-2305 (compacted_row..reduction_tip)
const COMPACTED_ROW = "Context compacted";
const HISTORY_SUMMARIZED = "History summarized";
const TOOL_RESULTS_REDUCED = "Tool results reduced";
const REDUCTION_TIP = "Estimates describe active context. The session file keeps every message.";
/// The code points of a custom row's first line that are shown.
/// reference: src/gui/app_extra_rows.odin:43
const HEAD_CODEPOINTS = 200;
const HEAD_BYTES_MAX = HEAD_CODEPOINTS * 4;

/// Group decimal digits without rounding: 123456 -> "123,456".
/// reference: src/gui/app_extra_rows.odin:15-23 (group_digits)
pub fn group_digits(buffer: *[32]u8, value: i64) []const u8 {
    var raw: [24]u8 = undefined;
    const digits = std.mem.print(&raw, "{d}", .{value}) catch unreachable;
    const sign_len: usize = if (digits.len > 0 and digits[0] == '-') 1 else 0;
    const body = digits[sign_len..];
    var len: usize = 0;
    if (sign_len > 0) {
        buffer[len] = '-';
        len += 1;
    }
    for (body, 0..) |byte, index| {
        if (index > 0 and (body.len - index) % 3 == 0) {
            buffer[len] = ',';
            len += 1;
        }
        buffer[len] = byte;
        len += 1;
    }
    return buffer[0..len];
}

/// Keep exact grouped estimates: rounding must not turn equal or increased context into apparent
/// savings.
/// reference: src/gui/app_extra_rows.odin:26-41 (reduction_label)
pub fn reduction_label(buffer: *[128]u8, compaction: timeline_file.Compaction) []const u8 {
    const label = switch (compaction.reduction_kind) {
        .history_summary => HISTORY_SUMMARIZED,
        .tool_results => TOOL_RESULTS_REDUCED,
        .unknown => COMPACTED_ROW,
    };
    if (compaction.tokens_after >= 0) {
        var before_buf: [32]u8 = undefined;
        var after_buf: [32]u8 = undefined;
        const before_text = group_digits(&before_buf, @max(compaction.tokens_before, 0));
        const after_text = group_digits(&after_buf, compaction.tokens_after);
        return std.mem.print(
            buffer,
            "{s} · ~{s} → ~{s} tokens",
            .{ label, before_text, after_text },
        ) catch label;
    }
    if (compaction.tokens_before > 0) {
        var before_buf: [32]u8 = undefined;
        const before_text = group_digits(&before_buf, compaction.tokens_before);
        if (compaction.reduction_kind == .unknown) {
            return std.mem.print(
                buffer,
                "Context compacted from {s} tokens",
                .{before_text},
            ) catch label;
        }
        return std.mem.print(
            buffer,
            "{s} from ~{s} tokens",
            .{ label, before_text },
        ) catch label;
    }
    return label;
}

/// A compaction or custom row: a dim label (the text color under the pointer), then a custom
/// row's head in faint text, then an expand chevron when the row has Markdown detail.
/// reference: src/gui/app_extra_rows.odin:58-105 (layout_extra)
fn draw_extra(view: *View, ctx: *Context, row: RowView) Error!void {
    const compaction = row.kind == .compaction;
    const body = std.mem.trim(u8, row.body, " \t\r\n\x0b\x0c");
    const open = view.open.isSet(row.index);
    const id = try ctx.make_id(@src(), .none);
    const hot = if (ctx.target_of(id)) |target| ctx.hovered(target) else false;
    const color: titan.command.ColorToken = if (hot) .text else .muted;
    var label_buf: [128]u8 = undefined;
    const label = if (compaction) switch (row.detail) {
        .compaction => |info| reduction_label(&label_buf, info),
        else => COMPACTED_ROW,
    } else clip(row.title);
    var buffer: [HEAD_BYTES_MAX]u8 = undefined;
    const head = if (compaction) "" else custom_head(row.body, &buffer);
    var tree = elements.open(ctx);
    defer tree.close();
    const head_text: Element = if (head.len > 0)
        elements.text(head).text_color(.faint_text).whitespace_nowrap()
    else
        .none;
    const fold: Element = if (body.len > 0)
        elements.text(if (open) "▾" else "›").text_color(color).whitespace_nowrap()
    else
        .none;
    try tree.lower(ctx, div().with_id(id).tag("extra_row").gap(.sm)
        .child(elements.text(label).text_color(color).whitespace_nowrap())
        .child(head_text)
        .child(fold));
    if (compaction) try titan.Tooltip.new(id).text(REDUCTION_TIP).side(.above).show(ctx);
}

/// The first nonempty line of a custom row, cut to `HEAD_CODEPOINTS` code points, with no `**`.
/// reference: src/gui/app_extra_rows.odin:46-56 (custom_head)
fn custom_head(text: []const u8, buffer: *[HEAD_BYTES_MAX]u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r\x0b\x0c");
        if (trimmed.len == 0) continue;
        var codepoints: u32 = 0;
        var end: usize = 0;
        for (trimmed, 0..) |byte, index| {
            if (index == HEAD_BYTES_MAX) break;
            if (byte & 0xC0 != 0x80) {
                if (codepoints == HEAD_CODEPOINTS) break;
                codepoints += 1;
            }
            end = index + 1;
        }
        const head = trimmed[0..end];
        var len: usize = 0;
        var index: usize = 0;
        while (index < head.len) {
            if (std.mem.startsWith(u8, head[index..], "**")) {
                index += 2;
                continue;
            }
            buffer[len] = head[index];
            len += 1;
            index += 1;
        }
        return buffer[0..len];
    }
    return "";
}

/// The bytes of " · HH:MM" after a notice header.
const NOTICE_TIME_BYTES = " · 00:00".len;

/// The notice header with its local time at the end; `tz_offset_s` replaces the local offset
/// (reference: src/gui/app_notices.odin:51-53).
fn notice_header(
    buffer: *[256 + NOTICE_TIME_BYTES]u8,
    header: []const u8,
    at_s: ?i64,
    tz_offset_s: ?i64,
) []const u8 {
    const seconds = at_s orelse return header;
    const offset = tz_offset_s orelse ymir_client.time.local_offset_s(seconds);
    const minutes: u16 = @intCast(@mod(@divFloor(seconds + offset, 60), 24 * 60));
    return std.mem.print(buffer, "{s} · {d:0>2}:{d:0>2}", .{
        header, minutes / 60, minutes % 60,
    }) catch header;
}

fn notice_time_short(buf: *[16]u8, at_s: ?i64, tz_offset_s: ?i64) []const u8 {
    const seconds = at_s orelse return "";
    const offset = tz_offset_s orelse ymir_client.time.local_offset_s(seconds);
    const minutes: u16 = @intCast(@mod(@divFloor(seconds + offset, 60), 24 * 60));
    return std.mem.print(buf, "{d:0>2}:{d:0>2}", .{ minutes / 60, minutes % 60 }) catch "";
}

fn notice_part_bit(body: []const u8, start: u32) u32 {
    var parts: [timeline_layout.NOTICE_PARTS_MAX]timeline_layout.NoticePart = undefined;
    for (timeline_layout.auto_notice_parts(body, &parts), 0..) |p, k| {
        if (p.start == start) return @as(u32, 1) << @intCast(k);
    }
    return 1;
}

fn extract_notice_run_id(raw: []const u8) []const u8 {
    const first_nl = std.mem.findScalar(u8, raw, '\n') orelse raw.len;
    const head = raw[0..first_nl];
    if (std.mem.find(u8, head, "runId `")) |pos| {
        const rest = head[pos + "runId `".len ..];
        if (std.mem.findScalar(u8, rest, '`')) |tick| return rest[0..tick];
    }
    return "";
}

fn build_subagent_card_opts(
    raw: []const u8,
    parsed: timeline_layout.AutoNotice,
    at_s: ?i64,
    tz_offset_s: ?i64,
    subagents: []const SubagentRef,
    expanded: bool,
    width: f32,
    key: titan.Key,
    time_buf: *[16]u8,
    findings_buf: *[4]kit.SubagentEventCard.Finding,
) struct { opts: kit.SubagentEventCard.Options, subagent_index: ?u32 } {
    const title = if (std.mem.find(u8, parsed.header, " · ")) |sep|
        parsed.header[0..sep]
    else
        parsed.header;
    const run_id = extract_notice_run_id(raw);
    var sub_idx: ?u32 = null;
    if (run_id.len > 0) {
        for (subagents) |w| {
            if (std.mem.eql(u8, w.run_id, run_id)) {
                sub_idx = w.index;
                break;
            }
        }
    }
    var summary: []const u8 = "";
    var finding_n: usize = 0;
    var it = std.mem.splitScalar(u8, parsed.body, '\n');
    while (it.next()) |ln| {
        const t = std.mem.trim(u8, ln, " \t\r");
        if (t.len == 0) continue;
        if (summary.len == 0) {
            summary = t;
        } else if (finding_n < findings_buf.len) {
            const clean = if (std.mem.startsWith(u8, t, "- ")) t[2..] else t;
            findings_buf[finding_n] = .{ .text = clean };
            finding_n += 1;
        }
    }
    const kind: kit.SubagentEventCard.Kind = if (std.mem.find(u8, title, "review") != null)
        .review
    else if (std.mem.find(u8, title, "workflow") != null or std.mem.find(u8, title, "lane") != null)
        .workflow
    else
        .subagent;
    return .{
        .opts = .{
            .key = key,
            .tag = "auto_notice",
            .title = if (title.len > 0) title else "Subagent",
            .status = if (parsed.kind == .subagent_failed) .failed else .passed,
            .kind = kind,
            .time = notice_time_short(time_buf, at_s, tz_offset_s),
            .summary = summary,
            .run_id = run_id,
            .findings = findings_buf[0..finding_n],
            .expanded = expanded,
            .show_open_transcript = sub_idx != null or run_id.len > 0,
            .width = width,
        },
        .subagent_index = sub_idx,
    };
}

fn build_inbox_card_opts(
    raw: []const u8,
    parsed: timeline_layout.AutoNotice,
    at_s: ?i64,
    tz_offset_s: ?i64,
    expanded: bool,
    width: f32,
    key: titan.Key,
    time_buf: *[16]u8,
) kit.AgentInboxCard.Options {
    const trimmed = std.mem.trimStart(u8, raw, " \t\r\n");
    const from = if (std.mem.find(u8, parsed.header, " · ")) |sep|
        parsed.header[0..sep]
    else
        parsed.header;
    const kind: kit.AgentInboxCard.Kind = if (std.mem.startsWith(u8, trimmed, "[ymir steer"))
        .dispatch
    else if (std.mem.startsWith(u8, trimmed, "[ymir oracle"))
        .rework
    else
        .peer;
    const badge: []const u8 = switch (kind) {
        .dispatch => "Dispatch",
        .rework => "Oracle",
        .peer => if (std.mem.find(u8, parsed.header, "Reply") != null) "Reply" else "Message",
    };
    return .{
        .key = key,
        .tag = "auto_notice",
        .from = if (from.len > 0) from else "agent",
        .kind = kind,
        .badge = badge,
        .time = notice_time_short(time_buf, at_s, tz_offset_s),
        .body = parsed.body,
        .expanded = expanded,
        .show_actions = true,
        .width = width,
    };
}

fn patch_file_count(patch: []const u8) u32 {
    if (patch.len == 0) return 0;
    var count: u32 = 0;
    var lines: markdown.Lines = .init(patch, false);
    while (lines.next()) |line| {
        if (patch_line_kind(lines.bytes(line)) == .patch_path) count += 1;
    }
    return count;
}

fn first_patch_path(patch: []const u8) []const u8 {
    if (patch.len == 0) return "";
    var lines: markdown.Lines = .init(patch, false);
    while (lines.next()) |line| {
        const bytes = lines.bytes(line);
        if (patch_line_kind(bytes) == .patch_path and bytes.len > 1) {
            return std.mem.trim(u8, bytes[1..], " \t\r");
        }
    }
    return "";
}

const PatchStats = struct {
    files: u32 = 0,
    add: u32 = 0,
    del: u32 = 0,
    code_lines: u32 = 0,
};
fn patch_stats(patch: []const u8) PatchStats {
    var st: PatchStats = .{};
    var lines: markdown.Lines = .init(patch, false);
    while (lines.next()) |line| {
        switch (patch_line_kind(lines.bytes(line))) {
            .patch_path => st.files += 1,
            .diff_add => {
                st.add += 1;
                st.code_lines += 1;
            },
            .diff_remove => {
                st.del += 1;
                st.code_lines += 1;
            },
            .diff_context => st.code_lines += 1,
            else => {},
        }
    }
    return st;
}

fn patch_open_stats(view: *const View, row_index: u32, patch: []const u8) PatchStats {
    var st: PatchStats = .{};
    var lines: markdown.Lines = .init(patch, false);
    var file_idx: u32 = 0;
    var file_open: bool = true;
    while (lines.next()) |line| {
        switch (patch_line_kind(lines.bytes(line))) {
            .patch_path => {
                const key: BlockKey = .{ .row = row_index, .start = line.start + 1 };
                file_open = view.bulk_diff_open.get(key) orelse (file_idx == 0);
                file_idx += 1;
                if (file_open) st.files += 1;
            },
            .diff_add => if (file_open) {
                st.add += 1;
                st.code_lines += 1;
            },
            .diff_remove => if (file_open) {
                st.del += 1;
                st.code_lines += 1;
            },
            .diff_context => if (file_open) {
                st.code_lines += 1;
            },
            else => {},
        }
    }
    return st;
}

const FilePatchStats = struct { add: u32 = 0, del: u32 = 0, hunks: u32 = 0 };

fn patch_file_stats(patch: []const u8, path_start: u32) FilePatchStats {
    var st: FilePatchStats = .{};
    var lines: markdown.Lines = .init(patch, false);
    var in_file = false;
    while (lines.next()) |line| {
        const bytes = lines.bytes(line);
        const kind = patch_line_kind(bytes);
        if (kind == .patch_path) {
            if (in_file) break;
            if (line.start + 1 == path_start) in_file = true;
            continue;
        }
        if (!in_file) continue;
        switch (kind) {
            .diff_add => st.add += 1,
            .diff_remove => st.del += 1,
            .diff_meta => if (std.mem.startsWith(u8, bytes, "@@")) {
                st.hunks += 1;
            },
            else => {},
        }
    }
    return st;
}

fn bulk_all_files_open(view: *const View, row_idx: u32, patch: []const u8) bool {
    var lines: markdown.Lines = .init(patch, false);
    var file_idx: u32 = 0;
    while (lines.next()) |line| {
        if (patch_line_kind(lines.bytes(line)) != .patch_path) continue;
        const fkey: BlockKey = .{ .row = row_idx, .start = line.start + 1 };
        const is_open = view.bulk_diff_open.get(fkey) orelse (file_idx == 0);
        if (!is_open) return false;
        file_idx += 1;
    }
    return file_idx > 0;
}

fn set_bulk_all_files(
    view: *View,
    gpa: Allocator,
    row_idx: u32,
    patch: []const u8,
    open_val: bool,
) Allocator.Error!void {
    var lines: markdown.Lines = .init(patch, false);
    while (lines.next()) |line| {
        if (patch_line_kind(lines.bytes(line)) != .patch_path) continue;
        try view.bulk_diff_open.put(gpa, .{ .row = row_idx, .start = line.start + 1 }, open_val);
    }
}

fn clip(text: []const u8) []const u8 {
    return markdown.clip_utf8(text, LINE_BYTES_MAX);
}

fn depth_of(row: RowView) u8 {
    return switch (row.detail) {
        .tool => |tool| tool.depth,
        else => 0,
    };
}

/// Two spaces per level of nesting.
fn indent(depth: u8) []const u8 {
    const spaces: [2 * (timeline_file.DEPTH_MAX + 1)]u8 = @splat(' ');
    return spaces[0 .. 2 * @as(usize, @min(depth, timeline_file.DEPTH_MAX + 1))];
}

/// Two spaces per level of nesting and one more.
fn indent_and_space(depth: u8) []const u8 {
    const spaces: [2 * (timeline_file.DEPTH_MAX + 1) + 1]u8 = @splat(' ');
    return spaces[0 .. 2 * @as(usize, @min(depth, timeline_file.DEPTH_MAX + 1)) + 1];
}

fn first_line(text: []const u8) []const u8 {
    return text[0..first_line_len(text)];
}

fn state_color(state: timeline_file.State) ColorToken {
    return switch (state) {
        .pending => .muted,
        .running => .accent,
        .completed => .success,
        .failed => .danger,
    };
}
