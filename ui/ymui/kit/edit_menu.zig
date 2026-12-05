//! The right-click edit menu of a text surface: a card that opens at the press point and stays
//! inside the window. The caller gives the rows (Cut, Copy, Paste, Select All and its own) and
//! runs the picked one; the menu owns where it is, its dismissal and its card.
const EditMenu = @This();
const std = @import("std");
const assert = std.debug.assert;
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Id = @import("../id.zig").Id;
const metrics = @import("../metrics.zig");
const Overlay = @import("../layer.zig").Overlay;
const component = @import("../component.zig");

/// The most rows a menu shows.
pub const ROWS_MAX = 16;

pub const Row = struct {
    label: []const u8,
    tag: []const u8,
    enabled: bool = true,
};

open: bool = false,
/// The press point, in window coordinates.
at: metrics.Point = .{ .x = 0, .y = 0 },
card: Id = .none,

pub fn open_at(menu: *EditMenu, at: metrics.Point) void {
    menu.open = true;
    menu.at = at;
}

pub fn close(menu: *EditMenu) void {
    menu.open = false;
}

/// While open: Escape, a press outside the card and a lost focus close the menu, and the keys,
/// pastes and presses of the frame go to no other surface. True while it stays open.
pub fn take_input(menu: *EditMenu, ctx: *Context) bool {
    for (ctx.frame_events()) |*event| {
        if (event.handled or !menu.open) continue;
        switch (event.data) {
            .mouse => |mouse| {
                if (mouse.action != .press) continue;
                if (ctx.box_of(menu.card)) |box| {
                    if (box.contains(mouse.position)) continue;
                }
                menu.open = false;
                ctx.drop_presses(@src());
                ctx.refresh(@src());
            },
            .key, .paste, .compose => {
                if (event.data == .key and event.data.key.code == .escape) {
                    menu.open = false;
                    ctx.refresh(@src());
                }
                ctx.handle(event, @src());
            },
            .focus_lost => menu.open = false,
            else => {},
        }
    }
    return menu.open;
}

/// The card's top-left corner: on the press point when the card fits there, else flipped to
/// end at it (as a system context menu does), and moved inside the window when neither fits.
pub fn origin(at: metrics.Point, card: metrics.Size, window: metrics.Size) metrics.Point {
    return .{
        .x = place_axis(at.x, card.width, window.width),
        .y = place_axis(at.y, card.height, window.height),
    };
}

fn place_axis(at: f32, extent: f32, window: f32) f32 {
    if (at + extent <= window) return @max(0, at);
    if (at - extent >= 0) return at - extent;
    return std.math.clamp(window - extent, 0, @max(0, window));
}

/// Draws the open menu; returns the index of the picked row and closes the menu.
pub fn draw(
    menu: *EditMenu,
    ctx: *Context,
    src: std.lang.SourceLocation,
    tag: []const u8,
    rows: []const Row,
) Error!?u32 {
    assert(rows.len <= ROWS_MAX);
    if (!menu.open) return null;
    var widest: f32 = 0;
    for (rows) |row| widest = @max(widest, ctx.text_size(.ui, row.label).width);
    const width = widest + 2 * ctx.metrics.line;
    // The card's height comes from its last layout; a first frame draws it once to measure.
    const height = if (ctx.box_of(menu.card)) |box| box.height else blk: {
        ctx.refresh(@src());
        break :blk 0;
    };
    const window = ctx.metrics.size;
    menu.card = try Overlay.new()
        .origin(origin(menu.at, .{ .width = width, .height = height }, window))
        .card(.{
            .tag = tag,
            .direction = .column,
            .width = .{ .fixed = width },
            .padding = .menu_hover_inset,
            .gap = .menu_row_gap,
            .fill = .surface,
            .border = .thin,
            .radius = .round,
        })
        .begin(ctx, src);
    defer Overlay.end(ctx);
    var picked: ?u32 = null;
    for (rows, 0..) |row, index| {
        if (try component.list_item(ctx, @src(), row.label, .{
            .key = .{ .number = index },
            .tag = row.tag,
            .disabled = !row.enabled,
        })) picked = @intCast(index);
    }
    if (picked != null) {
        menu.open = false;
        ctx.refresh(@src());
    }
    return picked;
}

const TestHost = struct {
    menu: EditMenu = .{},
    picked: ?u32 = null,

    const ROWS = [_]Row{
        .{ .label = "Cut", .tag = "edit_cut", .enabled = false },
        .{ .label = "Copy", .tag = "edit_copy" },
        .{ .label = "Paste", .tag = "edit_paste" },
        .{ .label = "Select All", .tag = "edit_select_all" },
    };

    pub fn run(host: *TestHost, ctx: *Context) Error!void {
        if (host.menu.open) _ = host.menu.take_input(ctx);
        if (try host.menu.draw(ctx, @src(), "edit_menu", &ROWS)) |index| host.picked = index;
    }
};

// no reference test: the user asked for a menu at the pointer (2026-12-04, lesson 203)
test "kit edit_menu: the card opens at the press point and stays inside the window" {
    const gpa = std.testing.allocator;
    const Testing = @import("../testing.zig").Testing;
    for ([_]f32{ 1, 2 }) |scale| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, scale));
        defer t.deinit();
        var host: TestHost = .{};
        _ = try t.settle(ctx, &host);
        const window = ctx.metrics.size;
        host.menu.open_at(.{ .x = 30 * scale, .y = 20 * scale });
        _ = try t.settle(ctx, &host);
        const card = ctx.box_of(ctx.find_tag("edit_menu") orelse return error.TagNotFound).?;
        try std.testing.expectEqual(30 * scale, card.x);
        try std.testing.expectEqual(20 * scale, card.y);

        // Near the bottom-right corner the card ends at the point, inside the window.
        const corner: metrics.Point = .{ .x = window.width - 4, .y = window.height - 4 };
        host.menu.open_at(corner);
        _ = try t.settle(ctx, &host);
        const flipped = ctx.box_of(ctx.find_tag("edit_menu").?).?;
        try std.testing.expectEqual(corner.x, flipped.x + flipped.width);
        try std.testing.expectEqual(corner.y, flipped.y + flipped.height);

        // A disabled row does not pick; Escape closes the menu.
        try t.click_tag(ctx, "edit_cut");
        _ = try t.settle(ctx, &host);
        try std.testing.expectEqual(null, host.picked);
        try t.press_key(.escape, .{});
        _ = try t.settle(ctx, &host);
        try std.testing.expect(ctx.find_tag("edit_menu") == null);

        host.menu.open_at(.{ .x = 30 * scale, .y = 20 * scale });
        _ = try t.settle(ctx, &host);
        try t.click_tag(ctx, "edit_select_all");
        _ = try t.settle(ctx, &host);
        try std.testing.expectEqual(3, host.picked.?);
        try std.testing.expect(!host.menu.open);
    }
}

test "kit edit_menu: a card larger than the window starts at its corner" {
    const window: metrics.Size = .{ .width = 100, .height = 80 };
    const card: metrics.Size = .{ .width = 120, .height = 50 };
    const at = origin(.{ .x = 60, .y = 40 }, card, window);
    try std.testing.expectEqual(0, at.x);
    try std.testing.expectEqual(30, at.y);
}
