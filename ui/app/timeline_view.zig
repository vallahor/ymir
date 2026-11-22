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

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");
const markdown = @import("markdown.zig");
const lua_highlight = @import("lua_highlight.zig");

const wire = ymir_client.wire;
const timeline_file = ymir_client.timeline;
const Allocator = std.mem.Allocator;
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
};

pub const View = struct {
    /// The row under the cursor; null: the view follows the end.
    cursor: ?u32 = null,
    /// The rows whose output shows.
    open: std.bit_set.Static(timeline_file.ROWS_MAX) = .empty,
    lines: std.ArrayList(Line) = .empty,

    pub fn deinit(view: *View, gpa: Allocator) void {
        view.lines.deinit(gpa);
        view.* = undefined;
    }

    pub fn reset(view: *View) void {
        view.cursor = null;
        view.open = .empty;
        view.lines.clearRetainingCapacity();
    }

    pub fn key(view: *View, timeline: *const Timeline, key_command: KeyCommand) void {
        const count = timeline.row_count();
        if (count == 0) {
            view.cursor = null;
            return;
        }
        switch (key_command) {
            .up => view.cursor = if (view.cursor) |row| row -| 1 else count - 1,
            .down => if (view.cursor) |row| {
                view.cursor = if (row + 1 < count) row + 1 else null;
            },
            .enter => if (view.cursor) |row| {
                if (row < count and openable(timeline.row(row).kind)) view.open.toggle(row);
            },
            .follow => view.cursor = null,
            .toggle_sidebar, .switch_pane, .new_session => {},
        }
        if (view.cursor) |row| {
            if (row >= count) view.cursor = null;
        }
    }

    /// The lines of `timeline` now.
    pub fn build(view: *View, gpa: Allocator, timeline: *const Timeline) Allocator.Error!void {
        view.lines.clearRetainingCapacity();
        const count = timeline.row_count();
        for (0..count) |index_usize| {
            const index: u32 = @intCast(index_usize);
            const row = timeline.row(index);
            const full = switch (row.kind) {
                .user_message => try view.add_text(gpa, row, .user, false),
                .agent_message => full: {
                    if (!try view.add_text(gpa, row, .text, true)) break :full false;
                    // Each line of the error: its later lines say what to do next.
                    var lines = std.mem.splitScalar(u8, row.extra, '\n');
                    while (lines.next()) |part| {
                        if (part.len == 0) continue;
                        const start: u32 = @intCast(part.ptr - row.extra.ptr);
                        const failure: Line = .{
                            .row = index,
                            .kind = .failure,
                            .start = start,
                            .len = @intCast(part.len),
                        };
                        if (!try view.add(gpa, failure)) break :full false;
                    }
                    break :full true;
                },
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

    /// A message: a blank line before it (not before the first line), then its lines.
    fn add_text(view: *View, gpa: Allocator, row: RowView, kind: LineKind, with_markdown: bool) Allocator.Error!bool {
        if (view.lines.items.len > 0) {
            if (!try view.add(gpa, .{ .row = row.index, .kind = .blank })) return false;
        }
        const before = view.lines.items.len;
        if (!try view.add_lines(gpa, row, kind, with_markdown)) return false;
        if (view.lines.items.len == before) {
            if (!try view.add(gpa, .{ .row = row.index, .kind = kind })) return false;
        }
        view.lines.items[before].first = true;
        return true;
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
};

pub fn draw(view: *View, gpa: Allocator, timeline: *const Timeline, ctx: *Context, options: DrawOptions) Error!void {
    std.debug.assert(options.lines > 0);
    try view.build(gpa, timeline);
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
        try draw_line(view, ctx, line, row);
        ymui.row_end(ctx);
    }
    ymui.scroll.scroll_list_end(ctx);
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

fn draw_line(view: *const View, ctx: *Context, line: Line, row: RowView) Error!void {
    const part = if (line.patch) row.patch[line.start..][0..line.len] else switch (line.kind) {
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
    switch (line.kind) {
        .blank => {},
        .user => {
            if (line.first) {
                _ = try ymui.label(ctx, @src(), "›", .{ .color = .accent, .wrap = .none });
            } else {
                try app_file.blank(ctx, @src(), "›");
            }
            _ = try ymui.label(ctx, @src(), clip(part), .{ .color = .strong, .wrap = .none });
        },
        .text => try draw_inline(ctx, clip(part)),
        .heading => {
            const heading = markdown.heading_of(part).?;
            const role: ymui.metrics.TextRole = switch (heading.level) {
                1 => .h1,
                2 => .h2,
                else => .h3,
            };
            const options: ymui.element.LabelOptions = .{
                .role = role,
                .color = .strong,
                .wrap = .none,
            };
            _ = try ymui.label(ctx, @src(), clip(heading.content), options);
        },
        .list => {
            const item = markdown.list_item_of(part).?;
            if (item.indent.len > 0) try app_file.blank(ctx, @src(), clip(item.indent));
            var buffer: [16]u8 = undefined;
            const marker = if (item.ordered()) item.marker else "•";
            const bullet = std.mem.print(&buffer, "{s} ", .{marker}) catch unreachable;
            _ = try ymui.label(ctx, @src(), bullet, .{ .color = .accent, .wrap = .none });
            try draw_inline(ctx, clip(item.content));
        },
        .code => _ = try ymui.label(ctx, @src(), clip(part), .{ .role = .mono, .wrap = .none }),
        .failure => {
            const options: ymui.element.LabelOptions = .{ .color = .danger, .wrap = .none };
            _ = try ymui.label(ctx, @src(), clip(part), options);
        },
        .note => {
            _ = try ymui.label(ctx, @src(), @tagName(row.kind), .{ .color = .faint, .wrap = .none });
            _ = try ymui.label(ctx, @src(), clip(if (part.len > 0) part else row.title), .{ .color = .muted, .wrap = .none });
        },
        .tool => {
            if (depth_of(row) > 0) try app_file.blank(ctx, @src(), indent(depth_of(row)));
            const chevron: ymui.command.Icon = if (view.open.isSet(row.index)) .chevron_down else .chevron_right;
            _ = try ymui.label(ctx, @src(), chevron.glyph(), .{ .color = .muted, .icon = chevron, .wrap = .none });
            _ = try ymui.label(ctx, @src(), state_glyph(row.state), .{ .color = state_color(row.state), .wrap = .none });
            _ = try ymui.label(ctx, @src(), clip(row.title), .{ .role = .bold, .wrap = .none });
            const summary = summary_of(row);
            if (summary.len > 0) _ = try ymui.label(ctx, @src(), clip(summary), .{ .color = .muted, .wrap = .none });
        },
        .output => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            _ = try ymui.label(ctx, @src(), clip(part), .{ .role = .mono, .color = .muted, .wrap = .none });
        },
        .diff_add, .diff_remove, .diff_context => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            _ = try ymui.label(ctx, @src(), clip(part), .{ .role = .mono, .wrap = .none });
        },
        .diff_meta => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            const options: ymui.element.LabelOptions = .{
                .role = .mono,
                .color = .faint,
                .wrap = .none,
            };
            _ = try ymui.label(ctx, @src(), clip(part), options);
        },
        .patch_path => {
            try app_file.blank(ctx, @src(), indent(depth_of(row) + 1));
            const options: ymui.element.LabelOptions = .{
                .role = .bold,
                .color = .strong,
                .wrap = .none,
            };
            _ = try ymui.label(ctx, @src(), clip(part), options);
        },
        .script => {
            // The gap the other block lines have after their indent, as a space.
            try app_file.blank(ctx, @src(), indent_and_space(depth_of(row) + 1));
            try draw_script(ctx, clip(part), line.script_state);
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

/// The inline parts of a markdown line as labels side by side: code in mono, bold text in
/// bold, a link underlined with its target.
fn draw_inline(ctx: *Context, bytes: []const u8) Error!void {
    var parts: markdown.Inline = .init(bytes);
    var count: u32 = 0;
    var start: u32 = 0;
    while (parts.next()) |span| : (start = parts.position) {
        count += 1;
        var options: ymui.element.LabelOptions = .{ .key = .{ .number = count }, .wrap = .none };
        if (count == INLINE_SPANS_MAX) {
            _ = try ymui.label(ctx, @src(), bytes[start..], options);
            return;
        }
        const shown = parts.bytes(span);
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

/// The tokens of a script line as labels side by side, in the colors of their kinds.
fn draw_script(ctx: *Context, bytes: []const u8, state: lua_highlight.State) Error!void {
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
            _ = try ymui.label(ctx, @src(), bytes[start..], options);
            return;
        }
        _ = try ymui.label(ctx, @src(), bytes[start..end], options);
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
