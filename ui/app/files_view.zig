//! A bounded list of the active session's project paths. The host owns the search.
const Files = @This();
const std = @import("std");
const ymui = @import("ymui");
const Session = @import("session_views.zig").Id;
const frame_layout = @import("frame_layout.zig");

owner: ?Session = null,
result: Result = .loading,
bytes: [PATH_BYTES_MAX]u8 = undefined,
ends: [PATHS_MAX + 1]u32 = undefined,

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
    }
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
                const path = files.bytes[files.ends[i]..files.ends[i + 1]];
                _ = try ymui.label(ctx, @src(), path, .{
                    .key = .{ .text = path },
                    .wrap = .none,
                });
            }
        },
    }
}
