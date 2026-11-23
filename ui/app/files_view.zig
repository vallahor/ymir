//! A bounded project path list and its open source preview.
const Files = @This();
const std = @import("std");
const ymui = @import("ymui");
const Session = @import("session_views.zig").Id;
const frame_layout = @import("frame_layout.zig");

backend: enum { host, local } = .host,
owner: ?Session = null,
result: Result = .loading,
selected: ?Path = null,
preview: Preview = .loading,
source: std.ArrayList(u8) = .empty,
lines: std.ArrayList(u32) = .empty,
bytes: [PATH_BYTES_MAX]u8 = undefined,
ends: [PATHS_MAX + 1]u32 = undefined,

pub const PATHS_MAX: u32 = 12;
const PATH_BYTES_MAX = 16 * 1024;
pub const SOURCE_BYTES_MAX = 4 << 20;
const LIMIT_LABEL = std.fmt.comptimePrint("Up to {d} paths", .{PATHS_MAX});
const LINE_BYTES_MAX = 4096;
const VISIBLE_ROWS_MAX = 128;
const Path = enum(u32) { _ };
const Error = ymui.context.Error;
const Preview = union(enum) {
    loading,
    ready: bool, // More bytes exist after the preview.
    binary: u64,
    unavailable,
};

pub fn deinit(files: *Files, gpa: std.mem.Allocator) void {
    files.lines.deinit(gpa);
    files.source.deinit(gpa);
    files.* = undefined;
}

pub fn wanted_path(files: *const Files) ?[]const u8 {
    if (files.preview != .loading) return null;
    return files.path(files.selected orelse return null);
}

fn path(files: *const Files, index: Path) []const u8 {
    const at = @backingInt(index);
    std.debug.assert(files.result == .ready);
    std.debug.assert(at < files.result.ready);
    return files.bytes[files.ends[at]..files.ends[at + 1]];
}

pub fn missing(files: *Files) void {
    std.debug.assert(files.wanted_path() != null);
    files.preview = .unavailable;
}

/// Takes the file bytes from the reader's scratch storage. Close or switch paths to read again.
pub fn receive_source(
    files: *Files,
    gpa: std.mem.Allocator,
    bytes: []const u8,
    file_size: u64,
) std.mem.Allocator.Error!void {
    std.debug.assert(files.wanted_path() != null);
    if (bytes.len > SOURCE_BYTES_MAX) return files.missing();
    if (std.mem.findScalar(u8, bytes[0..@min(8192, bytes.len)], 0) != null) {
        files.preview = .{ .binary = file_size };
        return;
    }
    const cut = file_size > bytes.len;
    const end = if (cut) if (std.mem.findLast(u8, bytes, "\n")) |last|
        last + 1
    else
        bytes.len else bytes.len;
    const text = bytes[0..end];
    if (!std.unicode.utf8ValidateSlice(text)) {
        files.preview = .{ .binary = file_size };
        return;
    }
    const line_count = std.mem.countScalar(u8, text, '\n') + @intFromBool(
        text.len != 0 and text[text.len - 1] != '\n',
    );
    try files.source.ensureTotalCapacity(gpa, text.len);
    try files.lines.ensureTotalCapacity(gpa, line_count + 1);
    errdefer comptime unreachable;
    files.source.clearRetainingCapacity();
    files.source.appendSliceAssumeCapacity(text);
    files.lines.clearRetainingCapacity();
    files.lines.appendAssumeCapacity(0);
    for (text, 1..) |byte, at| {
        if (byte == '\n') files.lines.appendAssumeCapacity(@intCast(at));
    }
    if (files.lines.getLast() < text.len) files.lines.appendAssumeCapacity(@intCast(text.len));
    files.preview = .{ .ready = cut };
}
const Result = union(enum) {
    loading,
    ready: u32,
    failed: enum { refused, unavailable, too_large },
};

pub fn owns(files: *const Files, session: []const u8) bool {
    const owner = files.owner orelse return false;
    return std.mem.eql(u8, owner.text(), session);
}

pub fn receive(files: *Files, paths: []const []const u8) void {
    std.debug.assert(files.result == .loading);
    files.result = .{ .failed = .too_large };
    if (paths.len > PATHS_MAX) return;
    var used: u32 = 0;
    files.ends[0] = 0;
    for (paths, 1..) |name, end| {
        if (name.len > files.bytes.len - used) return;
        @memcpy(files.bytes[used..][0..name.len], name);
        used += @intCast(name.len);
        files.ends[end] = used;
    }
    files.result = .{ .ready = @intCast(paths.len) };
}

pub fn draw(files: *Files, ctx: *ymui.Context, session: ?[]const u8, font: i32) Error!void {
    if (ctx.metrics.unit == .pixel) try frame_layout.body_begin(ctx, @src());
    defer if (ctx.metrics.unit == .pixel) ymui.column_end(ctx);
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "files_view",
        .width = .grow,
        .height = .grow,
        .padding = .sm,
        .gap = .xs,
        .clip_x = true,
        .clip_y = true,
    });
    defer ymui.column_end(ctx);
    if (files.backend == .host) {
        const id = session orelse {
            files.owner = null;
            _ = try ymui.label(ctx, @src(), "Open a session to list project files", .{});
            return;
        };
        if (!files.owns(id)) {
            files.owner = .of(id);
            files.result = .loading;
        }
    }
    if (files.selected) |index| return files.draw_preview(ctx, index, font);
    if (try ymui.button(ctx, @src(), "Refresh", .{ .tag = "files_refresh" })) {
        files.result = .loading;
        ctx.refresh(@src());
    }
    _ = try ymui.label(ctx, @src(), LIMIT_LABEL, .{ .color = .muted });
    switch (files.result) {
        .loading => _ = try ymui.label(ctx, @src(), "Loading paths…", .{}),
        .failed => |reason| {
            const message = switch (reason) {
                .refused => "File search refused",
                .unavailable => "File search unavailable",
                .too_large => "Path list exceeds display limit",
            };
            _ = try ymui.label(ctx, @src(), message, .{});
        },
        .ready => |count| {
            if (count == 0) _ = try ymui.label(ctx, @src(), "No project files found", .{});
            for (0..count) |i| {
                const index: Path = @fromBackingInt(@as(u32, @intCast(i)));
                const name = files.path(index);
                if (files.backend == .host) {
                    _ = try ymui.label(ctx, @src(), name, .{
                        .key = .{ .number = @backingInt(index) },
                        .wrap = .none,
                    });
                    continue;
                }
                if (try ymui.list_item(ctx, @src(), name, .{
                    .key = .{ .number = @backingInt(index) },
                    .tag = "files_path",
                    .icon = .file,
                })) {
                    files.selected = index;
                    files.preview = .loading;
                    ctx.refresh(@src());
                }
            }
        },
    }
}
fn draw_preview(files: *Files, ctx: *ymui.Context, index: Path, font: i32) Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .sm });
    const back = try ymui.button(ctx, @src(), "Back to files", .{ .tag = "files_back" });
    _ = try ymui.label(ctx, @src(), files.path(index), .{ .color = .strong, .wrap = .none });
    ymui.row_end(ctx);
    if (back) {
        files.selected = null;
        ctx.refresh(@src());
        return;
    }
    switch (files.preview) {
        .loading => _ = try ymui.label(ctx, @src(), "Loading file…", .{}),
        .unavailable => _ = try ymui.label(ctx, @src(), "Cannot read file", .{}),
        .binary => |size| {
            var buffer: [64]u8 = undefined;
            const message = std.mem.print(&buffer, "Binary file, {B:.1}", .{size}) catch
                unreachable;
            _ = try ymui.label(ctx, @src(), message, .{});
        },
        .ready => |cut| {
            if (cut) _ = try ymui.label(ctx, @src(), "Showing the start of this file", .{});
            try files.draw_lines(ctx, index, font);
        },
    }
}

fn draw_lines(files: *const Files, ctx: *ymui.Context, index: Path, font: i32) Error!void {
    const pane = try ymui.column_begin(ctx, @src(), .{
        .width = .grow,
        .height = .grow,
        .clip_x = true,
        .clip_y = true,
        .fill = .code,
    });
    defer ymui.column_end(ctx);
    const height = if (ctx.box_of(pane)) |box| box.height else ctx.metrics.size.height;
    const pitch = @import("diff_body.zig").Geometry.of(ctx, font).pitch;
    const rows: u16 = @intFromFloat(@min(VISIBLE_ROWS_MAX, @max(1, @floor(height / pitch))));
    const count: u32 = @intCast(files.lines.items.len - 1);
    const window = try ymui.scroll.scroll_list_begin(ctx, @src(), count, .{
        .key = .{ .number = @backingInt(index) },
        .tag = "file_source",
        .row_height = pitch,
        .rows = rows,
    });
    defer ymui.scroll.scroll_list_end(ctx);
    for (window.first..window.end) |line| try files.draw_line(ctx, line, pitch);
}

fn draw_line(files: *const Files, ctx: *ymui.Context, line: usize, pitch: f32) Error!void {
    const start = files.lines.items[line];
    const end = files.lines.items[line + 1];
    const text = std.mem.trimEnd(u8, files.source.items[start..end], "\r\n");
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = @intCast(line) },
        .width = .grow,
        .height = .{ .fixed = pitch },
        .padding = .xs,
        .gap = .md,
    });
    defer ymui.row_end(ctx);
    var number: [7]u8 = undefined; // At most SOURCE_BYTES_MAX lines.
    const label = std.mem.print(&number, "{d}", .{line + 1}) catch unreachable;
    _ = try ymui.label(ctx, @src(), label, .{ .role = .mono, .color = .muted, .wrap = .none });
    _ = try ymui.label(ctx, @src(), @import("markdown.zig").clip_utf8(text, LINE_BYTES_MAX), .{
        .role = .mono,
        .wrap = .none,
    });
}
