//! Titan tooltip overlay facade over the L1 frame-level tooltip runtime (`ymui.layer.tooltip`).
const std = @import("std");
const ymui = @import("ymui");
const core = ymui.layer.tooltip;
const command = ymui.command;
const context = ymui.context;
const element = ymui.element;
const elements = ymui.elements;
const event = ymui.event;
const id_file = ymui.id;
const metrics = ymui.metrics;

const Id = id_file.Id;
const Context = context.Context;
const Error = context.Error;
const Rect = metrics.Rect;

pub const COLD_MS = core.COLD_MS;
pub const WARM_MS = core.WARM_MS;
pub const CLOSE_MS = core.CLOSE_MS;
pub const Side = core.Side;
pub const Appearance = core.Appearance;
pub const Notation = core.Notation;
pub const Shortcut = core.Shortcut;
pub const Options = core.Options;
pub const Request = core.Request;
pub const State = core.State;
pub const Tooltip = core.Tooltip;
pub const clear_state = core.clear_state;
pub const finish = core.finish;

test "ymui tooltip: real commands bound and flip all sides, then a press mutes the owner" {
    const testing = std.testing;
    const frame_run = @import("ymui").renderer.run_frame;
    const Screen = struct {
        side: Side,
        x: element.Align = .center,
        y: element.Align = .center,
        hint: []const u8 = "Tip\nTwo",
        height: f32 = 120,

        pub fn run(screen: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .width = .grow,
                .height = .grow,
                .align_x = screen.x,
                .align_y = screen.y,
            });
            defer element.box_end(ctx);
            const id = try element.box_begin(ctx, @src(), .{
                .tag = "owner",
                .width = .{ .fixed = 30 },
                .height = .{ .fixed = 20 },
            });
            defer element.box_end(ctx);
            try Tooltip.new(id).text(screen.hint).side(screen.side).show(ctx);
        }
    };
    const long_hint: [800]u8 = @splat('w');
    const many_lines =
        "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n21";
    const cases = [_]Screen{
        .{ .side = .below },
        .{ .side = .above },
        .{ .side = .beside },
        .{ .side = .beside, .x = .end },
        .{ .side = .above, .x = .start, .y = .start },
        .{ .side = .below, .hint = &long_hint },
        .{ .side = .above, .hint = many_lines, .height = 700 },
    };
    for (cases) |screen| {
        const ctx = try Context.create(testing.allocator, .{});
        defer ctx.destroy(testing.allocator);
        const size: metrics.Size = .{ .width = 800, .height = screen.height };
        var t: @import("ymui").testing.Testing = .init(testing.allocator, .pixels(size, 1));
        defer t.deinit();
        t.frame_ms = 0;
        _ = try frame_run(ctx, &t, screen);
        try t.move_to(ctx, "owner");
        const waiting = try frame_run(ctx, &t, screen);
        try testing.expectEqual(500, waiting.wake_at_ms.?);
        t.clock_ms = 499;
        const cold = try frame_run(ctx, &t, screen);
        try testing.expectEqual(0, cold.commands.len);
        t.clock_ms = 500;
        const frame = try frame_run(ctx, &t, screen);
        const theme = &ctx.options.theme;
        const owner = ctx.box_of(ctx.find_tag("owner").?).?;
        var box: Rect = undefined;
        var edges: u32 = 0;
        var fills: u32 = 0;
        var labels: u32 = 0;
        for (frame.commands) |cmd| switch (cmd.kind) {
            .rectangle => |rect| {
                try testing.expectEqual(theme.rgba(.bubble), rect.color);
                try testing.expectEqual(7, rect.radius);
                box = cmd.box;
                fills += 1;
            },
            .border => |edge| {
                try testing.expectEqual(theme.rgba(.border_focus), edge.color);
                try testing.expectEqual(1, edge.width.left);
                edges += 1;
            },
            .text => |ink| {
                try testing.expectEqual(1, fills);
                try testing.expectEqual(theme.rgba(.strong), ink.color);
                const role = frame.user_data(&cmd).?.role;
                try testing.expectEqual(metrics.TextRole.small, role);
                try testing.expectEqual(box.x + 8, cmd.box.x);
                const row: f32 = @floatFromInt(labels);
                try testing.expectEqual(box.y + 3 + row * 14, cmd.box.y);
                labels += 1;
            },
            else => return error.UnexpectedTooltipCommand,
        };
        try testing.expectEqual(1, fills);
        try testing.expectEqual(1, edges);
        try testing.expect(box.x >= 4 and box.x + box.width <= 796);
        try testing.expect(box.y >= 4 and box.y + box.height <= size.height - 4);
        if (screen.hint.len <= 7) {
            try testing.expectEqual(2, labels);
            try testing.expectEqual(34, box.height);
            try testing.expectEqual(37, box.width);
            switch (screen.side) {
                .above, .below => {
                    if (screen.x == .start) try testing.expectEqual(4, box.x);
                    if (screen.side == .below or screen.y == .start) {
                        try testing.expectEqual(owner.y + owner.height + 4, box.y);
                    } else try testing.expectEqual(owner.y - 4 - box.height, box.y);
                },
                .beside => {
                    try testing.expectEqual(owner.center().y, box.center().y);
                    if (screen.x == .end) {
                        try testing.expectEqual(owner.x - 12 - box.width, box.x);
                    } else try testing.expectEqual(owner.x + owner.width + 12, box.x);
                },
            }
        } else if (screen.height == 700) {
            try testing.expectEqual(20, labels);
            try testing.expectEqual(286, box.height);
        } else {
            try testing.expect(labels > 2);
            try testing.expect(box.width <= 560);
        }
        if (screen.side == .below and screen.hint.len <= 7) {
            for ([_]u64{ 299, 300 }) |elapsed| {
                try t.push(.{ .motion = .{ .position = .{ .x = 0, .y = 0 } } });
                _ = try frame_run(ctx, &t, screen);
                t.clock_ms += elapsed;
                try t.move_to(ctx, "owner");
                const resumed = try frame_run(ctx, &t, screen);
                if (elapsed == 299) {
                    try testing.expectEqual(null, resumed.wake_at_ms);
                    try testing.expect(resumed.commands.len != 0);
                } else {
                    try testing.expectEqual(t.clock_ms + COLD_MS, resumed.wake_at_ms.?);
                    try testing.expectEqual(0, resumed.commands.len);
                }
            }
        }
        try t.click(owner.center());
        const muted = try frame_run(ctx, &t, screen);
        try testing.expectEqual(0, muted.commands.len);
        try testing.expectEqual(null, muted.wake_at_ms);
    }
}

test "ymui tooltip: shortcut text uses the reference's platform notation" {
    const testing = std.testing;
    var buffer: [Shortcut.BYTES_MAX]u8 = undefined;
    const chord: Shortcut = .{
        .codepoint = 'k',
        .mods = .{ .ctrl = true, .alt = true, .shift = true, .super = true },
    };
    try testing.expectEqualStrings("⌃⌥⇧⌘K", chord.display(.mac, &buffer));
    try testing.expectEqualStrings("Ctrl+Alt+Shift+Win+K", chord.display(.named, &buffer));
    const arrow: Shortcut = .{ .code = .left, .mods = .{ .alt = true } };
    try testing.expectEqualStrings("⌥←", arrow.display(.mac, &buffer));
    try testing.expectEqualStrings("Alt+Left", arrow.display(.named, &buffer));
    const function: Shortcut = .{ .code = .f12, .mods = .{ .shift = true } };
    try testing.expectEqualStrings("Shift+F12", function.display(.named, &buffer));
    const invalid: Shortcut = .{ .codepoint = 0xd800 };
    try testing.expectEqualStrings("", invalid.display(.mac, &buffer));
}

// no reference test: src/ymui/tooltip_test.odin tests delay, mute, anchor and keys only;
//   git grep -i shortcut a0301b53d -- src/ymui/tooltip_test.odin finds none.
test "ymui tooltip: a muted shortcut stays beside the hint at both densities" {
    const testing = std.testing;
    const frame_run = @import("ymui").renderer.run_frame;
    const Screen = struct {
        hint: []const u8,

        pub fn run(screen: @This(), ctx: *Context) Error!void {
            const id = try element.box_begin(ctx, @src(), .{
                .tag = "owner",
                .width = .{ .fixed = 30 },
                .height = .{ .fixed = 20 },
            });
            defer ctx.close();
            try Tooltip.new(id)
                .text(screen.hint)
                .shortcut(.{ .codepoint = 'c', .mods = .{ .super = true } })
                .notation(.mac)
                .show(ctx);
        }
    };
    const cases = [_]struct { width: f32, hint: []const u8, show_shortcut: bool }{
        .{ .width = 320, .hint = "Copy selection", .show_shortcut = true },
        .{ .width = 320, .hint = "Copy selection\nFrom this pane", .show_shortcut = true },
        .{ .width = 74, .hint = "Copy", .show_shortcut = false },
    };
    for ([_]f32{ 1, 2 }) |density| for (cases) |case| {
        const ctx = try Context.create(testing.allocator, .{});
        defer ctx.destroy(testing.allocator);
        const gpa = testing.allocator;
        const Metrics = metrics.Metrics;
        const size: metrics.Size = .{ .width = case.width, .height = 120 };
        var t: @import("ymui").testing.Testing = .init(gpa, Metrics.pixels(size, 1)
            .with_density(density));
        defer t.deinit();
        const screen: Screen = .{ .hint = case.hint };
        _ = try frame_run(ctx, &t, screen);
        try t.move_to(ctx, "owner");
        const waiting = try frame_run(ctx, &t, screen);
        t.clock_ms = waiting.wake_at_ms.?;
        const frame = try frame_run(ctx, &t, screen);
        const theme = &ctx.options.theme;
        var card: ?Rect = null;
        var first: ?Rect = null;
        var second: ?Rect = null;
        var binding: ?Rect = null;
        for (frame.commands) |cmd| switch (cmd.kind) {
            .rectangle => card = cmd.box,
            .text => |ink| {
                const bytes = frame.bytes(ink.text);
                if (std.mem.eql(u8, bytes, "⌘C")) {
                    try testing.expectEqual(theme.rgba(.muted), ink.color);
                    binding = cmd.box;
                } else if (std.mem.eql(u8, bytes, "From this pane")) {
                    second = cmd.box;
                } else {
                    const end = std.mem.findScalar(u8, case.hint, '\n') orelse case.hint.len;
                    try testing.expectEqualStrings(case.hint[0..end], bytes);
                    try testing.expectEqual(theme.rgba(.strong), ink.color);
                    first = cmd.box;
                }
            },
            .border => {},
            else => return error.UnexpectedTooltipCommand,
        };
        const bubble = card orelse return error.MissingTooltip;
        const label = first orelse return error.MissingTooltipLabel;
        try testing.expect(bubble.x + bubble.width <= case.width - frame.metrics.gap(.sm));
        try testing.expectEqual(case.show_shortcut, binding != null);
        if (binding) |key| {
            try testing.expect(key.x >= label.x + label.width + frame.metrics.gap(.lg));
            const pad: f32 = @floatFromInt(element.box_padding(&frame.metrics, .md, .thin));
            try testing.expect(key.x + key.width <= bubble.x + bubble.width - pad);
            if (second) |line| {
                try testing.expect(line.y > label.y);
                try testing.expect(key.x >= line.x + line.width + frame.metrics.gap(.lg));
                try testing.expectEqual((label.center().y + line.center().y) / 2, key.center().y);
            } else try testing.expectEqual(label.center().y, key.center().y);
        }
    };
}
