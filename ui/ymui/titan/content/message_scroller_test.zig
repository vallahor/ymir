const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const scroll = @import("message_scroller.zig");
const measured = @import("ymui").measured_list;
const Testing = @import("ymui").testing.Testing;
const gpa = std.testing.allocator;

const Messages = struct {
    model: scroll.Model = .{ .key = key, .measure = measure },
    cache: scroll.Cache = .{},
    line: f32,
    count: u32 = 4,
    prepended: u32 = 0,
    window: scroll.Window = undefined,

    fn key(model: *scroll.Model, row: u32) measured.RowKey {
        const messages: *Messages = @fieldParentPtr("model", model);
        return .{
            .view_id = @fromBackingInt(1),
            .row_id = @bitCast(@as(i64, row) - messages.prepended),
            .generation = @bitCast(@as(f64, messages.line)),
        };
    }

    fn measure(model: *scroll.Model, row: u32, _: f32) f32 {
        const messages: *Messages = @fieldParentPtr("model", model);
        return messages.line * if (row % 2 == messages.prepended % 2) @as(f32, 2) else 1;
    }

    pub fn run(messages: *Messages, ctx: *context.Context) scroll.Error!void {
        const window = try scroll.message_scroller_begin(
            ctx,
            @src(),
            &messages.cache,
            &messages.model,
            messages.count,
            .{
                .tag = "viewport",
                .jump_tag = "jump",
                .width = ctx.metrics.size.width,
                .height = 3 * messages.line,
                .prepended = messages.prepended,
            },
        );
        defer scroll.message_scroller_end(ctx);
        messages.window = window;
        std.debug.assert(window.end - window.first <= scroll.WINDOW_ROWS_MAX);
        for (window.first..window.end) |index| {
            const row: u32 = @intCast(index);
            _ = try element.box_begin(ctx, @src(), .{
                .key = .{ .number = index },
                .tag = if (row + 1 == messages.count) "last" else "",
                .height = .{ .fixed = window.row_height(row) },
                .width = .grow,
            });
            element.box_end(ctx);
        }
    }
};

fn geometry(frame_metrics: metrics.Metrics) !void {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var ui: Testing = .init(gpa, frame_metrics);
    defer ui.deinit();
    var messages: Messages = .{ .line = frame_metrics.line };
    _ = try ui.settle(ctx, &messages);
    try std.testing.expectEqual(2, messages.window.first);
    try std.testing.expect(messages.window.following);
    try last_at_bottom(ctx);
    // A two-line row slides the previous one up but leaves the new row at the bottom.
    messages.count += 1;
    _ = try ui.settle(ctx, &messages);
    try std.testing.expectEqual(3, messages.window.first);
    try std.testing.expect(messages.window.following);
    try last_at_bottom(ctx);
    try std.testing.expect(ctx.find_tag("jump") == null);
    // A short log still ends at the foot of the viewport.
    messages.count = 1;
    _ = try ui.settle(ctx, &messages);
    try std.testing.expectEqual(0, messages.window.first);
    try last_at_bottom(ctx);
}

fn last_at_bottom(ctx: *context.Context) !void {
    const clip = ctx.box_of(ctx.find_tag("viewport").?).?;
    const last = ctx.box_of(ctx.find_tag("last").?).?;
    try std.testing.expectEqual(clip.y + clip.height, last.y + last.height);
}

test "ymui message_scroller: measured tail and append in cells" {
    try geometry(.cells(42, 12));
}

test "ymui message_scroller: measured tail and append in pixels" {
    try geometry(.pixels(.{ .width = 360, .height = 240 }, 1));
}

test "ymui message_scroller: keep history in place and jump to the newest row" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var ui: Testing = .init(gpa, .cells(42, 12));
    defer ui.deinit();
    var messages: Messages = .{ .line = 1, .count = 8 };
    _ = try ui.settle(ctx, &messages);
    try ui.push(.{ .wheel = .{
        .position = ctx.box_of(ctx.find_tag("viewport").?).?.center(),
        .delta = .{ .x = 0, .y = -2 },
    } });
    _ = try ui.settle(ctx, &messages);
    try std.testing.expect(!messages.window.following);
    try std.testing.expect(ctx.find_tag("jump") != null);
    const first = messages.window.first;
    messages.count += 1;
    _ = try ui.settle(ctx, &messages);
    try std.testing.expectEqual(first, messages.window.first);
    try std.testing.expectEqual(1, messages.window.unread);
    messages.count += 1;
    messages.prepended += 1;
    _ = try ui.settle(ctx, &messages);
    try std.testing.expectEqual(first + 1, messages.window.first);
    try std.testing.expectEqual(1, messages.window.unread);
    try ui.click_tag(ctx, "jump");
    _ = try ui.settle(ctx, &messages);
    try std.testing.expect(messages.window.following);
    try std.testing.expectEqual(0, messages.window.unread);
    try std.testing.expect(ctx.find_tag("jump") == null);
    try last_at_bottom(ctx);
}
