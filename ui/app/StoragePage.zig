//! Storage information received from the GUI's state directory.
const StoragePage = @This();
const std = @import("std");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");

pub const Size = union(enum) { bytes: u64, missing, unreadable, limit };
pub const Sizes = struct { state: Size, pastes: Size };
state: union(enum) { idle, requested, ready: Sizes } = .idle,

pub fn draw(page: *StoragePage, ctx: *ymui.Context) ymui.context.Error!void {
    if (page.state == .idle) page.state = .requested;
    try controls.section_header(ctx, @src(), "Disk use", .{});
    const sizes: ?Sizes = switch (page.state) {
        .idle => unreachable,
        .requested => null,
        .ready => |sizes| sizes,
    };
    try row(
        ctx,
        @src(),
        "Ymir data",
        "State and session data on this computer.",
        if (sizes) |found| found.state else null,
    );
    try row(
        ctx,
        @src(),
        "Pastes",
        "Text saved for use in prompts.",
        if (sizes) |found| found.pastes else null,
    );
    if (try controls.text_button(ctx, @src(), "Refresh sizes", .{ .tag = "storage_refresh" })) {
        page.state = .requested;
        ctx.refresh(@src());
    }
}

fn row(
    ctx: *ymui.Context,
    src: std.lang.SourceLocation,
    title: []const u8,
    description: []const u8,
    size: ?Size,
) ymui.context.Error!void {
    _ = try controls.settings_row_begin(ctx, src, .{ .title = title, .description = description });
    defer controls.settings_row_end(ctx);
    var buffer: [32]u8 = undefined;
    const value = if (size) |item| switch (item) {
        .bytes => |bytes| std.mem.print(&buffer, "{B:.1}", .{bytes}) catch unreachable,
        .missing => "Not on disk",
        .unreadable => "Cannot read folder",
        .limit => "Folder exceeds scan limit",
    } else "Measuring…";
    _ = try ymui.label(ctx, @src(), value, .{ .role = .small, .color = .muted });
}
