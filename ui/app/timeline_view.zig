//! The timeline screen: the client's timeline model as text lines in a ymui scroll list. User
//! and agent messages show their text (agent text with the markdown subset of `markdown.zig`:
//! headings, list items, code blocks, inline code, bold text and links); a tool call, a
//! command or a file change is one line with its status, a nested call indented under its
//! parent, and Enter opens its output below it. A write, an edit or a codemode call with a patch
//! shows it right under its line: removed lines on red, added lines on green, hunk headers dim,
//! and for a script the path of each file before its lines; the first
//! `PATCH_LINES_COLLAPSED` lines until Enter. A nested call under a parent that shows the patch
//! shows no diff of its own. An edit call with no patch (an older server) and a file change
//! show their diff the same way, the first `BLOCK_LINES_COLLAPSED` lines until Enter. A codemode
//! call shows its Lua script the same way, with its keywords, strings, comments and numbers in
//! color. The lines come again from the model each frame, so a streamed delta shows in the next
//! frame.
//!
//! Message text, markdown paragraphs, headings and list items, and an agent's error wrap at
//! spaces to the timeline's width (`ymui.text_wrap`); a list item's later lines hang under its
//! text. Code blocks, diffs, scripts and tool output do not wrap: a line wider than the
//! timeline is cut at its edge, so columns stay in place and a line stays one line. Left and
//! Right move these lines of the cursor's row sideways by `SHIFT_STEP_COLUMNS`; a view starts
//! at a grapheme, and the offset stops when the longest of them in view ends at the edge. Another
//! row under the cursor starts at the left again. The wrapped
//! lines of a message are cached per row and width; a change of its text or of the width wraps
//! it again. `c` copies the text of the cursor's row, without the breaks of the wrap.
//!
//! The pointer: a press on a line puts the cursor on its row; a double press, or a press on a
//! tool row's chevron, opens or closes the row's output. The wheel scrolls the list.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");
const markdown = @import("markdown.zig");
const lua_highlight = @import("lua_highlight.zig");

const wire = ymir_client.wire;
const timeline_file = ymir_client.timeline;
const text_wrap = ymui.text_wrap;
const Allocator = std.mem.Allocator;
const MeasureText = ymui.context.MeasureText;
const Context = ymui.Context;
const ColorToken = ymui.command.ColorToken;
const Timeline = timeline_file.Timeline;
const RowView = timeline_file.RowView;
const Error = app_file.Error;
const KeyCommand = app_file.KeyCommand;

/// The lines of one timeline; more do not show.
pub const LINES_MAX: u32 = 1 << 20;
/// The bytes of one drawn line; a longer line shows its start.
pub const LINE_BYTES_MAX: u32 = 1024;
/// The block lines a closed tool row shows (an edit's diff, a codemode script); Enter shows
/// the rest.
pub const BLOCK_LINES_COLLAPSED: u32 = 8;
/// The patch lines a closed tool row shows; Enter shows the rest.
pub const PATCH_LINES_COLLAPSED: u32 = 24;
/// The colored parts of one script line; the rest of the line is one plain part.
pub const SCRIPT_TOKENS_MAX: u32 = 64;
/// The inline parts of one markdown line; the rest of the line is one plain part.
pub const INLINE_SPANS_MAX: u32 = 64;
/// The stale lines of the wrap cache before it starts again, if they are half of it.
pub const WRAP_STALE_MIN: u32 = 4096;
/// The bytes `c` copies of a row; a longer text copies its start.
pub const COPY_BYTES_MAX: u32 = 1 << 18;
/// The columns one Left or Right moves the cursor row's blocks sideways.
pub const SHIFT_STEP_COLUMNS: u32 = 8;

pub const LineKind = enum(u8) {
    /// The space before a message.
    blank,
    user,
    text,
    code,
    /// A markdown heading or list item of an agent message.
    heading,
    list,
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
    /// A line of a codemode script, in the colors of its Lua tokens.
    script,
    /// How many block lines a closed row hides, in `len`.
    more,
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
    /// A script line: the long string or comment it starts in.
    script_state: lua_highlight.State = .{},
    /// A part of the row's patch, not of its block.
    patch: bool = false,
    /// A wrapped line (`user`, `text`, `heading`, `list`, `failure`): its piece of the
    /// line's content (the text, the heading's text, or the list item's text after its
    /// marker), as offsets in the content.
    piece_start: u32 = 0,
    piece_end: u32 = 0,
    /// A wrapped line after the first piece of its line.
    continued: bool = false,
};

/// What the wrap of a message needs.
pub const Layout = struct {
    measure: MeasureText,
    /// The width of the timeline in the frame's unit.
    width: f32,
    /// The width of the mark of a user line and the gap after it.
    user_mark: f32,
};

/// The cached lines of a message row: `count` lines from `start` of `View.cached`; 0: none.
const RowWrap = struct {
    hash: u64 = 0,
    start: u32 = 0,
    count: u32 = 0,
};

pub const View = struct {
    /// The row under the cursor; null: the view follows the end.
    cursor: ?u32 = null,
    /// The rows whose output shows.
    open: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    lines: std.ArrayList(Line) = .empty,
    /// The width of the cached lines.
    wrap_width: f32 = 0,
    /// Per row: its cached lines in `cached`.
    wraps: std.ArrayList(RowWrap) = .empty,
    /// The wrapped lines of the message rows.
    cached: std.ArrayList(Line) = .empty,
    /// The lines of `cached` no row names.
    stale: u32 = 0,
    /// The pieces of one wrap.
    pieces: std.ArrayList(text_wrap.Piece) = .empty,
    /// `c` came: the next frame copies the cursor's row.
    copy_pending: bool = false,
    /// The columns the cursor row's code, output, diff and script lines start to the right of
    /// their start. The frame clamps it to the longest of those lines in view.
    shift: u32 = 0,

    pub fn deinit(view: *View, gpa: Allocator) void {
        view.lines.deinit(gpa);
        view.wraps.deinit(gpa);
        view.cached.deinit(gpa);
        view.pieces.deinit(gpa);
        view.* = undefined;
    }

    pub fn reset(view: *View) void {
        view.cursor = null;
        view.open = .empty;
        view.copy_pending = false;
        view.shift = 0;
        view.lines.clearRetainingCapacity();
        view.forget_wraps();
    }

    /// Drops the cached lines: each message wraps again.
    fn forget_wraps(view: *View) void {
        @memset(view.wraps.items, .{});
        view.cached.clearRetainingCapacity();
        view.stale = 0;
    }

    pub fn key(view: *View, timeline: *const Timeline, key_command: KeyCommand) void {
        const count = timeline.row_count();
        if (count == 0) {
            view.cursor = null;
            view.shift = 0;
            return;
        }
        const before = view.cursor;
        switch (key_command) {
            .up => view.cursor = if (view.cursor) |row| row -| 1 else count - 1,
            .down => if (view.cursor) |row| {
                view.cursor = if (row + 1 < count) row + 1 else null;
            },
            .enter => if (view.cursor) |row| {
                if (row < count and openable(timeline.row(row).kind)) view.open.toggle(row);
            },
            .follow => view.cursor = null,
            .copy => view.copy_pending = view.cursor != null,
            .left => view.shift -|= SHIFT_STEP_COLUMNS,
            .right => view.shift = @min(view.shift + SHIFT_STEP_COLUMNS, LINE_BYTES_MAX),
            .toggle_sidebar, .switch_pane, .new_session => {},
        }
        if (view.cursor) |row| {
            if (row >= count) view.cursor = null;
        }
        if (!std.meta.eql(view.cursor, before)) view.shift = 0;
    }

    /// Puts the cursor on `row` (a press); another row starts at the left again.
    fn point(view: *View, row: u32) void {
        if (view.cursor != row) view.shift = 0;
        view.cursor = row;
    }

    /// A line that moves sideways with `shift`: a code, output, diff or script line of the
    /// cursor's row.
    fn shifted(view: *const View, line: Line) bool {
        if (view.cursor != line.row) return false;
        return switch (line.kind) {
            .code, .output, .diff_add, .diff_remove, .diff_context, .diff_meta, .patch_path, .script => true,
            .blank, .user, .text, .heading, .list, .tool, .note, .failure, .more => false,
        };
    }

    /// Clamps `shift` so that the longest shifted line of `lines` ends at the edge of `width`.
    fn clamp_shift(view: *View, ctx: *Context, timeline: *const Timeline, lines: []const Line, width: f32) void {
        const column = ctx.text_size(.mono, " ").width;
        var overflow: f32 = 0;
        for (lines) |line| {
            if (!view.shifted(line)) continue;
            const row = timeline.row(line.row);
            const text_width = ctx.text_size(block_role(line.kind), clip(part_of(line, row))).width;
            overflow = @max(overflow, lead_width(ctx, line, row) + text_width - width);
        }
        if (column <= 0) {
            view.shift = 0;
            return;
        }
        const columns_max: u32 = @intFromFloat(@min(@ceil(overflow / column), LINE_BYTES_MAX));
        view.shift = @min(view.shift, columns_max);
    }

    /// The lines of `timeline` now, the messages wrapped by `layout`.
    pub fn build(
        view: *View,
        gpa: Allocator,
        timeline: *const Timeline,
        layout: Layout,
    ) Allocator.Error!void {
        view.lines.clearRetainingCapacity();
        if (layout.width != view.wrap_width) {
            view.forget_wraps();
            view.wrap_width = layout.width;
        }
        const count = timeline.row_count();
        for (0..count) |index_usize| {
            const index: u32 = @intCast(index_usize);
            const row = timeline.row(index);
            const full = switch (row.kind) {
                .user_message, .agent_message => try view.add_message(gpa, row, layout),
                .tool_call, .command, .file_change => full: {
                    if (!try view.add(gpa, .{ .row = index, .kind = .tool, .first = true })) break :full false;
                    const open = view.open.isSet(index);
                    const covered = parent_shows_patch(timeline, row);
                    if (!covered) {
                        if (!try view.add_patch(gpa, row, open)) break :full false;
                    }
                    if (!try view.add_block(gpa, row, open, covered)) break :full false;
                    // A file change's body is its diff: the block shows it.
                    if (!open or row.kind == .file_change) break :full true;
                    break :full try view.add_lines(gpa, row, .output, false);
                },
                .reasoning, .request, .notice, .mail, .compaction, .reference, .worker, .@"x-ymir/custom" => try view.add(gpa, .{
                    .row = index,
                    .kind = .note,
                    .len = first_line_len(row.body),
                    .first = true,
                }),
            };
            if (!full) return;
        }
    }

    /// A message: a blank line before it (not before the first line), then its wrapped
    /// lines; false at `LINES_MAX`.
    fn add_message(view: *View, gpa: Allocator, row: RowView, layout: Layout) Allocator.Error!bool {
        if (view.lines.items.len > 0) {
            if (!try view.add(gpa, .{ .row = row.index, .kind = .blank })) return false;
        }
        const entry = try view.message_lines(gpa, row, layout);
        for (entry.start..entry.start + entry.count) |index| {
            if (!try view.add(gpa, view.cached.items[index])) return false;
        }
        return true;
    }

    /// The cached lines of a message row; a row whose text changed wraps again.
    fn message_lines(
        view: *View,
        gpa: Allocator,
        row: RowView,
        layout: Layout,
    ) Allocator.Error!RowWrap {
        const hash = message_hash(row);
        if (view.wraps.items.len <= row.index) {
            try view.wraps.appendNTimes(gpa, .{}, row.index + 1 - view.wraps.items.len);
        }
        const old = view.wraps.items[row.index];
        if (old.count > 0 and old.hash == hash) return old;
        view.wraps.items[row.index] = .{};
        if (old.count > 0) {
            if (old.start + old.count == view.cached.items.len) {
                // The last row (a streamed message): its lines go in the same place.
                view.cached.shrinkRetainingCapacity(old.start);
            } else {
                view.stale += old.count;
            }
        }
        if (view.stale > WRAP_STALE_MIN and view.stale * 2 > view.cached.items.len) {
            view.forget_wraps();
        }
        const start: u32 = @intCast(view.cached.items.len);
        errdefer view.cached.shrinkRetainingCapacity(start);
        try view.wrap_message(gpa, row, layout);
        const entry: RowWrap = .{
            .hash = hash,
            .start = start,
            .count = @intCast(view.cached.items.len - start),
        };
        std.debug.assert(entry.count > 0);
        view.wraps.items[row.index] = entry;
        return entry;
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
        var lines: markdown.Lines = .init(row.body, !user);
        while (lines.next()) |line| {
            if (view.cached.items.len - before >= LINES_MAX) break;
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
                .fence => continue,
                .code => {
                    base.kind = .code;
                    try view.cached.append(gpa, base);
                    continue;
                },
                .heading => runs: {
                    base.kind = .heading;
                    const heading = markdown.heading_of(part).?;
                    content = heading.content;
                    break :runs plain_runs(content, heading_role(heading.level), &runs_buffer);
                },
                .list => runs: {
                    base.kind = .list;
                    const item = markdown.list_item_of(part).?;
                    content = item.content;
                    var bullet_buffer: [16]u8 = undefined;
                    width -= measure_width(layout.measure, item.indent);
                    width -= measure_width(layout.measure, bullet_of(item, &bullet_buffer));
                    break :runs inline_runs(content, &runs_buffer);
                },
                .text => runs: {
                    if (!user) break :runs inline_runs(content, &runs_buffer);
                    width -= layout.user_mark;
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

    /// The body's lines; false at `LINES_MAX`.
    fn add_lines(view: *View, gpa: Allocator, row: RowView, kind: LineKind, with_markdown: bool) Allocator.Error!bool {
        var lines: markdown.Lines = .init(row.body, with_markdown);
        while (lines.next()) |line| {
            const line_kind: LineKind = switch (line.kind) {
                .fence => continue,
                .code => .code,
                .heading => .heading,
                .list => .list,
                .text => kind,
            };
            if (!try view.add(gpa, .{ .row = row.index, .kind = line_kind, .start = line.start, .len = line.len })) return false;
        }
        return true;
    }

    /// The patch of a tool row under its line: all of it when `open`, else its first
    /// `PATCH_LINES_COLLAPSED` lines and a line with the count of the others.
    fn add_patch(view: *View, gpa: Allocator, row: RowView, open: bool) Allocator.Error!bool {
        if (row.patch.len == 0) return true;
        var lines: markdown.Lines = .init(row.patch, false);
        var shown: u32 = 0;
        var hidden: u32 = 0;
        while (lines.next()) |line| {
            if (!open and shown >= PATCH_LINES_COLLAPSED) {
                hidden += 1;
                continue;
            }
            var patch_line: Line = .{
                .row = row.index,
                .kind = patch_line_kind(lines.bytes(line)),
                .start = line.start,
                .len = line.len,
                .patch = true,
            };
            if (patch_line.kind == .patch_path) {
                // The path without its mark.
                patch_line.start += 1;
                patch_line.len -= 1;
            }
            if (!try view.add(gpa, patch_line)) return false;
            shown += 1;
        }
        if (hidden == 0) return true;
        return view.add(gpa, .{ .row = row.index, .kind = .more, .len = hidden });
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
        if (kind == .none) return true;
        var lines: markdown.Lines = .init(block_of(row), false);
        var shown: u32 = 0;
        var hidden: u32 = 0;
        var script_state: lua_highlight.State = .{};
        while (lines.next()) |line| {
            if (!open and shown >= BLOCK_LINES_COLLAPSED) {
                hidden += 1;
                continue;
            }
            const bytes = lines.bytes(line);
            var block_line: Line = .{
                .row = row.index,
                .kind = .script,
                .start = line.start,
                .len = line.len,
            };
            switch (kind) {
                .none => unreachable,
                .diff => block_line.kind = diff_line_kind(bytes, row.kind == .file_change),
                .script => {
                    block_line.script_state = script_state;
                    script_state = lua_highlight.end_state(bytes, script_state);
                },
            }
            if (!try view.add(gpa, block_line)) return false;
            shown += 1;
        }
        if (hidden == 0) return true;
        return view.add(gpa, .{ .row = row.index, .kind = .more, .len = hidden });
    }

    fn add(view: *View, gpa: Allocator, line: Line) Allocator.Error!bool {
        if (view.lines.items.len >= LINES_MAX) return false;
        try view.lines.append(gpa, line);
        return true;
    }

    /// The first line of the cursor's row, or the last line when the view follows the end.
    fn reveal(view: *const View) ?u32 {
        if (view.lines.items.len == 0) return null;
        const row = view.cursor orelse return @intCast(view.lines.items.len - 1);
        for (view.lines.items, 0..) |line, index| {
            if (line.row == row and line.kind != .blank) return @intCast(index);
        }
        return null;
    }
};

fn openable(kind: wire.ItemKind) bool {
    return switch (kind) {
        .tool_call, .command, .file_change => true,
        else => false,
    };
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

/// The text and the error of a message: a change of either wraps it again.
fn message_hash(row: RowView) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    hasher.update(@tagName(row.kind));
    const body_len: u64 = row.body.len;
    hasher.update(std.mem.asBytes(&body_len));
    hasher.update(row.body);
    hasher.update(row.extra);
    return hasher.final();
}

fn measure_width(measure: MeasureText, bytes: []const u8) f32 {
    if (bytes.len == 0) return 0;
    return measure.function(measure.renderer, .ui, bytes).width;
}

/// The whole text as one run in `role`; an empty text has none.
fn plain_runs(
    bytes: []const u8,
    role: ymui.metrics.TextRole,
    buffer: *[INLINE_SPANS_MAX]text_wrap.Run,
) []const text_wrap.Run {
    buffer[0] = .{ .start = 0, .len = @intCast(bytes.len), .role = role };
    return buffer[0..@intFromBool(bytes.len > 0)];
}

/// The parts of a markdown line that show, in the roles `draw_inline` gives them.
fn inline_runs(bytes: []const u8, buffer: *[INLINE_SPANS_MAX]text_wrap.Run) []const text_wrap.Run {
    var parts: markdown.Inline = .init(bytes);
    var count: u32 = 0;
    var start: u32 = 0;
    while (parts.next()) |span| : (start = parts.position) {
        if (count + 1 == INLINE_SPANS_MAX) {
            // The rest of the line is one plain part.
            buffer[count] = .{ .start = start, .len = @as(u32, @intCast(bytes.len)) - start };
            return buffer[0 .. count + 1];
        }
        const role: ymui.metrics.TextRole = switch (span.kind) {
            .code => .mono,
            .bold => .bold,
            .text, .link => .ui,
        };
        buffer[count] = .{ .start = span.start, .len = span.len, .role = role };
        count += 1;
    }
    return buffer[0..count];
}

fn heading_role(level: u8) ymui.metrics.TextRole {
    return switch (level) {
        1 => .h1,
        2 => .h2,
        else => .h3,
    };
}

/// The marker of a list item and a space: its number, or a bullet.
fn bullet_of(item: markdown.ListItem, buffer: *[16]u8) []const u8 {
    const marker = if (item.ordered()) item.marker else "•";
    return std.mem.print(buffer, "{s} ", .{marker}) catch unreachable;
}

/// The text `c` copies of a row: its text as the model has it, with no breaks of the wrap.
pub fn copy_text(row: RowView) []const u8 {
    const text = if (row.body.len > 0) row.body else row.title;
    return markdown.clip_utf8(text, COPY_BYTES_MAX);
}

/// The piece of `content` that a wrapped line shows.
fn piece_of(content: []const u8, line: Line) []const u8 {
    return content[line.piece_start..line.piece_end];
}

fn first_line_len(text: []const u8) u32 {
    return @intCast(std.mem.findScalar(u8, text, '\n') orelse text.len);
}

pub const DrawOptions = struct {
    /// The text lines in view.
    lines: u16,
    /// The timeline takes the keys: the cursor's row shows.
    focused: bool,
    /// A session is open.
    open: bool,
    /// The width of the timeline in the frame's unit: the messages wrap to it.
    width: f32,
};

pub fn draw(view: *View, gpa: Allocator, timeline: *const Timeline, ctx: *Context, options: DrawOptions) Error!void {
    std.debug.assert(options.lines > 0);
    const user_gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    try view.build(gpa, timeline, .{
        .measure = ctx.measure.?,
        .width = options.width,
        .user_mark = ctx.text_size(.ui, "›").width + user_gap,
    });
    if (view.copy_pending) {
        view.copy_pending = false;
        if (view.cursor) |row| {
            if (row < timeline.row_count()) try ctx.copy(copy_text(timeline.row(row)));
        }
    }
    const count: u32 = @intCast(view.lines.items.len);
    if (count == 0) {
        _ = try ymui.box_begin(ctx, @src(), .{
            .tag = "timeline",
            .width = .grow,
            .height = .{ .fixed = @as(f32, @floatFromInt(options.lines)) * ctx.metrics.line },
        });
        const hint = if (options.open) "No items yet" else "Open a session, or press n for a new one";
        _ = try ymui.label(ctx, @src(), hint, .{ .color = .muted, .wrap = .none });
        ymui.box_end(ctx);
        return;
    }
    const window = try ymui.scroll.scroll_list_begin(ctx, @src(), count, .{
        .tag = "timeline",
        .rows = options.lines,
        .reveal = view.reveal(),
    });
    view.clamp_shift(ctx, timeline, view.lines.items[window.first..window.end], options.width);
    const shift_width = @as(f32, @floatFromInt(view.shift)) * ctx.text_size(.mono, " ").width;
    for (window.first..window.end) |index| {
        const line = view.lines.items[index];
        const row = timeline.row(line.row);
        const selected = options.focused and view.cursor == line.row and line.kind != .blank;
        _ = try ymui.row_begin(ctx, @src(), .{
            .key = .{ .number = index },
            // The list's width, not `.grow`: a grow row in a clipped list takes the width of
            // the longest line.
            .width = .{ .percent = 1 },
            .height = .{ .fixed = ctx.metrics.line },
            // A script line and a markdown line are their parts side by side.
            .gap = switch (line.kind) {
                .script, .text, .heading, .list => .none,
                else => .sm,
            },
            .fill = if (selected and !keeps_fill(line.kind)) .selection else fill_of(line.kind),
        });
        try draw_line(view, ctx, line, row, if (view.shifted(line)) shift_width else 0);
        ymui.row_end(ctx);
    }
    ymui.scroll.scroll_list_end(ctx);
    if (ctx.target_of(window.id)) |target| list_press(view, ctx, timeline, target, window.first);
}

/// A left press on a line of the list (in the last layout) puts the cursor on its row; the
/// second press of a double click opens or closes an openable row.
fn list_press(
    view: *View,
    ctx: *Context,
    timeline: *const Timeline,
    target: ymui.context.Target,
    first: u32,
) void {
    const line_height = ctx.metrics.line;
    for (ctx.frame_events()) |*event| {
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left or mouse.action != .press) continue;
        if (ctx.match(event, target) != .yes) continue;
        const offset = @floor((mouse.position.y - target.box.y) / line_height);
        if (offset < 0) continue;
        const index = @as(u64, first) + @as(u64, @intFromFloat(@min(offset, LINES_MAX)));
        if (index >= view.lines.items.len) continue;
        ctx.handle(event, @src());
        const line = view.lines.items[@intCast(index)];
        if (line.kind == .blank) continue;
        view.point(line.row);
        if (mouse.clicks == 2 and openable(timeline.row(line.row).kind)) view.open.toggle(line.row);
        ctx.refresh(@src());
    }
}

/// Left presses on the chevron of `row` (in the last layout) open or close the row's output;
/// the second press of a double click on it does nothing more.
fn chevron_press(view: *View, ctx: *Context, chevron: ymui.Id, row: u32) void {
    const target = ctx.target_of(chevron) orelse return;
    for (ctx.frame_events()) |*event| {
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left or mouse.action != .press) continue;
        if (ctx.match(event, target) != .yes) continue;
        ctx.handle(event, @src());
        view.point(row);
        if (mouse.clicks == 1) view.open.toggle(row);
        ctx.refresh(@src());
    }
}

fn fill_of(kind: LineKind) ColorToken {
    return switch (kind) {
        .code => .surface,
        .diff_add => .diff_add,
        .diff_remove => .diff_remove,
        else => .none,
    };
}

/// A diff line keeps its color under the cursor: the change stays readable.
fn keeps_fill(kind: LineKind) bool {
    return switch (kind) {
        .diff_add, .diff_remove => true,
        else => false,
    };
}

/// The part of the row's text that a line shows.
fn part_of(line: Line, row: RowView) []const u8 {
    return if (line.patch) row.patch[line.start..][0..line.len] else switch (line.kind) {
        .diff_add,
        .diff_remove,
        .diff_context,
        .diff_meta,
        .patch_path,
        .script,
        => block_of(row)[line.start..][0..line.len],
        .failure => row.extra[line.start..][0..line.len],
        // A count, not a part of a text.
        .more => "",
        else => row.body[line.start..][0..line.len],
    };
}

/// The text role of a line that moves sideways.
fn block_role(kind: LineKind) ymui.metrics.TextRole {
    return if (kind == .patch_path) .bold else .mono;
}

/// The width before the text of a line that moves sideways: its indent and the gap after it.
fn lead_width(ctx: *Context, line: Line, row: RowView) f32 {
    const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    return switch (line.kind) {
        .script => ctx.text_size(.ui, indent_and_space(depth_of(row) + 1)).width,
        .output, .diff_add, .diff_remove, .diff_context, .diff_meta, .patch_path => ctx.text_size(.ui, indent(depth_of(row) + 1)).width + gap,
        else => 0,
    };
}

/// The text of a line `offset` to the right of its start, from a grapheme start.
fn cut(ctx: *Context, role: ymui.metrics.TextRole, text: []const u8, offset: f32) []const u8 {
    if (offset <= 0) return text;
    return text[text_wrap.cut_start(ctx.measure.?, role, text, offset)..];
}

/// `offset`: the width the line moves sideways (a shifted line only).
fn draw_line(view: *View, ctx: *Context, line: Line, row: RowView, offset: f32) Error!void {
    const part = part_of(line, row);
    const visible = cut(ctx, block_role(line.kind), clip(part), offset);
    switch (line.kind) {
        .blank => {},
        .user => {
            if (line.first) {
                _ = try ymui.label(ctx, @src(), "›", .{ .color = .accent, .wrap = .none });
            } else {
                try app_file.blank(ctx, @src(), "›");
            }
            const options: ymui.element.LabelOptions = .{ .color = .strong, .wrap = .none };
            _ = try ymui.label(ctx, @src(), piece_of(part, line), options);
        },
        .text => try draw_inline(ctx, part, line.piece_start, line.piece_end),
        .heading => {
            const heading = markdown.heading_of(part).?;
            const options: ymui.element.LabelOptions = .{
                .role = heading_role(heading.level),
                .color = .strong,
                .wrap = .none,
            };
            _ = try ymui.label(ctx, @src(), piece_of(heading.content, line), options);
        },
        .list => {
            const item = markdown.list_item_of(part).?;
            if (item.indent.len > 0) try app_file.blank(ctx, @src(), clip(item.indent));
            var buffer: [16]u8 = undefined;
            const bullet = bullet_of(item, &buffer);
            // The later lines of an item hang under its text.
            if (line.continued) {
                try app_file.blank(ctx, @src(), bullet);
            } else {
                _ = try ymui.label(ctx, @src(), bullet, .{ .color = .accent, .wrap = .none });
            }
            try draw_inline(ctx, item.content, line.piece_start, line.piece_end);
        },
        .code => _ = try ymui.label(ctx, @src(), visible, .{ .role = .mono, .wrap = .none }),
        .failure => {
            const options: ymui.element.LabelOptions = .{ .color = .danger, .wrap = .none };
            _ = try ymui.label(ctx, @src(), piece_of(part, line), options);
        },
        .note => {
            _ = try ymui.label(ctx, @src(), @tagName(row.kind), .{ .color = .faint, .wrap = .none });
            _ = try ymui.label(ctx, @src(), clip(if (part.len > 0) part else row.title), .{ .color = .muted, .wrap = .none });
        },
        .tool => {
            if (depth_of(row) > 0) try app_file.blank(ctx, @src(), indent(depth_of(row)));
            const chevron: ymui.command.Icon = if (view.open.isSet(row.index)) .chevron_down else .chevron_right;
            // A box around the chevron: a text has no box of its own to press on.
            const chevron_id = try ymui.box_begin(ctx, @src(), .{});
            _ = try ymui.label(ctx, @src(), chevron.glyph(), .{
                .color = .muted,
                .icon = chevron,
                .wrap = .none,
            });
            ymui.box_end(ctx);
            chevron_press(view, ctx, chevron_id, row.index);
            _ = try ymui.label(ctx, @src(), state_glyph(row.state), .{ .color = state_color(row.state), .wrap = .none });
            _ = try ymui.label(ctx, @src(), clip(row.title), .{ .role = .bold, .wrap = .none });
            const summary = summary_of(row);
            if (summary.len > 0) _ = try ymui.label(ctx, @src(), clip(summary), .{ .color = .muted, .wrap = .none });
        },
        .output => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            _ = try ymui.label(ctx, @src(), visible, .{ .role = .mono, .color = .muted, .wrap = .none });
        },
        .diff_add, .diff_remove, .diff_context => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            _ = try ymui.label(ctx, @src(), visible, .{ .role = .mono, .wrap = .none });
        },
        .diff_meta => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            const options: ymui.element.LabelOptions = .{
                .role = .mono,
                .color = .faint,
                .wrap = .none,
            };
            _ = try ymui.label(ctx, @src(), visible, options);
        },
        .patch_path => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            const options: ymui.element.LabelOptions = .{
                .role = .bold,
                .color = .strong,
                .wrap = .none,
            };
            _ = try ymui.label(ctx, @src(), visible, options);
        },
        .script => {
            // The gap the other block lines have after their indent, as a space.
            try app_file.blank(ctx, @src(), indent_and_space(depth_of(row) + 1));
            const text = clip(part);
            try draw_script(ctx, text, @intCast(text.len - visible.len), line.script_state);
        },
        .more => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            var buffer: [64]u8 = undefined;
            const noun = if (line.len == 1) "line" else "lines";
            const shown = std.mem.print(&buffer, "… {d} more {s}", .{ line.len, noun }) catch
                unreachable;
            const options: ymui.element.LabelOptions = .{
                .role = .mono,
                .color = .faint,
                .wrap = .none,
            };
            _ = try ymui.label(ctx, @src(), shown, options);
        },
    }
}

/// The inline parts of a markdown line in `[from, to)` (a piece of its wrap) as labels side by
/// side: code in mono, bold text in bold, a link underlined with its target.
fn draw_inline(ctx: *Context, bytes: []const u8, from: u32, to: u32) Error!void {
    var parts: markdown.Inline = .init(bytes);
    var count: u32 = 0;
    var start: u32 = 0;
    while (parts.next()) |span| : (start = parts.position) {
        count += 1;
        var options: ymui.element.LabelOptions = .{ .key = .{ .number = count }, .wrap = .none };
        // The rest of the line is one plain part at the limit.
        const last = count == INLINE_SPANS_MAX;
        const span_start = if (last) start else span.start;
        const span_end: u32 = if (last) @intCast(bytes.len) else span.start + span.len;
        if (span_start >= to) return;
        const shown_start = @max(span_start, from);
        const shown_end = @min(span_end, to);
        if (shown_start >= shown_end) {
            if (last) return;
            continue;
        }
        const shown = bytes[shown_start..shown_end];
        if (last) {
            _ = try ymui.label(ctx, @src(), shown, options);
            return;
        }
        switch (span.kind) {
            .text => if (std.mem.trimStart(u8, shown, " ").len == 0) {
                // A label of only spaces has no height: the spaces are a blank box.
                _ = try ymui.box_begin(ctx, @src(), .{
                    .key = .{ .number = count },
                    .width = .{ .fixed = ctx.text_size(.ui, shown).width },
                    .height = .{ .fixed = ctx.metrics.line },
                });
                ymui.box_end(ctx);
                continue;
            },
            .code => {
                options.role = .mono;
                options.color = .warning;
            },
            .bold => {
                options.role = .bold;
                options.color = .strong;
            },
            .link => {
                options.color = .accent;
                options.mods = .{ .underline = true };
                options.link = parts.url(span);
            },
        }
        _ = try ymui.label(ctx, @src(), shown, options);
    }
}

/// The tokens of a script line from byte `from` as labels side by side, in the colors of their
/// kinds. The tokens come from the line's start, so a line moved sideways keeps its colors.
fn draw_script(ctx: *Context, bytes: []const u8, from: u32, state: lua_highlight.State) Error!void {
    std.debug.assert(from <= bytes.len);
    var lexer: lua_highlight.Lexer = .init(bytes, state);
    var count: u32 = 0;
    // Spaces between two tokens go with the next token: a label of only spaces has no height.
    var start: u32 = 0;
    while (lexer.next()) |token| {
        const end = token.start + token.len;
        const spaces = std.mem.trimStart(u8, bytes[token.start..end], " ").len == 0;
        if (token.kind == .plain and spaces and end < bytes.len) continue;
        var options: ymui.element.LabelOptions = .{
            .key = .{ .number = count },
            .role = .mono,
            .color = token_color(token.kind),
            .wrap = .none,
        };
        count += 1;
        if (count == SCRIPT_TOKENS_MAX) {
            options.color = .text;
            _ = try ymui.label(ctx, @src(), bytes[@max(start, from)..], options);
            return;
        }
        if (end > from) _ = try ymui.label(ctx, @src(), bytes[@max(start, from)..end], options);
        start = end;
    }
}

fn token_color(kind: lua_highlight.TokenKind) ColorToken {
    return switch (kind) {
        .plain => .text,
        .keyword => .accent,
        .string => .success,
        .comment => .faint,
        .number => .warning,
    };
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

/// The arguments of a tool call (none for a codemode call: its script shows under it); the
/// kind of a file change.
fn summary_of(row: RowView) []const u8 {
    return switch (row.detail) {
        .tool => |tool| if (tool.block_kind == .script) "" else first_line(row.extra),
        .file_change => |kind| @tagName(kind),
        else => "",
    };
}

fn first_line(text: []const u8) []const u8 {
    return text[0..first_line_len(text)];
}

fn state_glyph(state: timeline_file.State) []const u8 {
    return switch (state) {
        .pending => "○",
        .running => "◐",
        .completed => "✓",
        .failed => "✗",
    };
}

fn state_color(state: timeline_file.State) ColorToken {
    return switch (state) {
        .pending => .muted,
        .running => .accent,
        .completed => .success,
        .failed => .danger,
    };
}
