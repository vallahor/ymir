//! A bounded list and text preview of the active session's files. The host reads them.
const Files = @This();
const std = @import("std");
const ymui = @import("ymui");
const Session = @import("session_views.zig").Id;
const frame_layout = @import("frame_layout.zig");

owner: ?Session = null,
result: Result = .loading,
bytes: [PATH_BYTES_MAX]u8 = undefined,
ends: [PATHS_MAX + 1]u32 = undefined,
selected: ?PathIndex = null,
preview: Preview = .loading,
preview_bytes: [PREVIEW_BYTES_MAX]u8 = undefined,

const PathIndex = enum(u32) { _ };
pub const PREVIEW_BYTES_MAX = 4096;
const PREVIEW_LINES_MAX = 128;
const Preview = union(enum) {
    loading,
    ready: u32,
    failed: enum { refused, unavailable, not_text, too_large },
};

pub const PATHS_MAX: u32 = 12;
const PATH_BYTES_MAX = 16 * 1024;
const LIMIT_LABEL = std.fmt.comptimePrint("Up to {d} paths", .{PATHS_MAX});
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
    for (paths, 1..) |path, end| {
        if (path.len > files.bytes.len - used) return;
        @memcpy(files.bytes[used..][0..path.len], path);
        used += @intCast(path.len);
        files.ends[end] = used;
    }
    files.result = .{ .ready = @intCast(paths.len) };
}

pub fn wanted_path(files: *const Files) ?[]const u8 {
    if (files.preview != .loading) return null;
    const index = files.selected orelse return null;
    if (files.result != .ready) return null;
    const row = @backingInt(index);
    std.debug.assert(row < files.result.ready);
    return files.path_at(row);
}

fn path_at(files: *const Files, row: u32) []const u8 {
    return files.bytes[files.ends[row]..files.ends[row + 1]];
}

pub fn receive_preview(files: *Files, size: i64, text: ?[]const u8) void {
    files.preview = .{ .failed = .too_large };
    if (size > PREVIEW_BYTES_MAX) return;
    const bytes = text orelse {
        files.preview = .{ .failed = .not_text };
        return;
    };
    if (bytes.len > PREVIEW_BYTES_MAX) return;
    if (std.mem.count(u8, bytes, "\n") >= PREVIEW_LINES_MAX) return;
    files.preview = .{ .failed = .not_text };
    if (size != @as(i64, @intCast(bytes.len))) return;
    if (!std.unicode.utf8ValidateSlice(bytes)) return;
    for (bytes, 0..) |byte, position| {
        switch (byte) {
            '\n', '\t', ' '...126, 128...255 => {},
            '\r' => {
                if (position + 1 == bytes.len) return;
                if (bytes[position + 1] != '\n') return;
            },
            0...8, 11...12, 14...31, 127 => return,
        }
    }
    @memcpy(files.preview_bytes[0..bytes.len], bytes);
    files.preview = .{ .ready = @intCast(bytes.len) };
}

fn draw_preview(files: *Files, ctx: *ymui.Context, index: PathIndex) ymui.context.Error!void {
    if (try ymui.button(ctx, @src(), "Back to files", .{ .tag = "files_back" })) {
        files.selected = null;
        ctx.refresh(@src());
        return;
    }
    _ = try ymui.label(ctx, @src(), files.path_at(@backingInt(index)), .{ .wrap = .none });
    const message = switch (files.preview) {
        .loading => "Reading file…",
        .failed => |reason| switch (reason) {
            .refused => "File read refused",
            .unavailable => "File preview unavailable",
            .not_text => "Not a plain UTF-8 text file",
            .too_large => "Preview limit: 4096 bytes and 128 lines",
        },
        .ready => |length| ready: {
            if (length > 0) return draw_text(ctx, index, files.preview_bytes[0..length]);
            break :ready "Empty file";
        },
    };
    _ = try ymui.label(ctx, @src(), message, .{});
}

fn draw_text(ctx: *ymui.Context, index: PathIndex, text: []const u8) ymui.context.Error!void {
    var size: ymui.metrics.Size = .{ .width = 0, .height = 0 };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const measured = ctx.label_size(.{ .role = .mono }, preview_line(line));
        size.width = @max(size.width, measured.width);
        size.height += measured.height;
    }
    _ = try ymui.scroll_area.scroll_area_begin(ctx, @src(), .{
        .key = .{ .number = @backingInt(index) },
        .accessible_label = "File contents",
        .content_size = size,
    });
    defer ymui.scroll_area.scroll_area_end(ctx);
    lines.reset();
    for (0..PREVIEW_LINES_MAX) |row| {
        const line = lines.next() orelse break;
        _ = try ymui.label(ctx, @src(), preview_line(line), .{
            .key = .{ .number = row },
            .role = .mono,
            .wrap = .none,
        });
    }
}

fn preview_line(line: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, line, "\r");
    return if (trimmed.len == 0) " " else trimmed;
}

pub fn draw(files: *Files, ctx: *ymui.Context, session: ?[]const u8) ymui.context.Error!void {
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
    const id = session orelse {
        files.owner = null;
        _ = try ymui.label(ctx, @src(), "Open a session to list project files", .{});
        return;
    };
    if (!files.owns(id)) {
        files.owner = .of(id);
        files.result = .loading;
        files.selected = null;
    }
    if (files.selected) |index| return files.draw_preview(ctx, index);
    if (try ymui.button(ctx, @src(), "Refresh", .{ .tag = "files_refresh" })) {
        files.result = .loading;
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
                const path = files.path_at(@intCast(i));
                if (try ymui.button(ctx, @src(), path, .{
                    .key = .{ .text = path },
                    .tag = "files_path",
                    .size = .compact,
                })) {
                    files.selected = @fromBackingInt(@as(u32, @intCast(i)));
                    files.preview = .loading;
                    ctx.refresh(@src());
                }
            }
        },
    }
}
