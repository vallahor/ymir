//! A window shows one passive tooltip. Resolve requests after building the page so the
//! last hovered control wins and the delay arms only one wake on the renderer clock.
const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const id_file = @import("id.zig");
const Layer = @import("layer.zig").Layer;
const wrap = @import("text_wrap.zig");
const Id = id_file.Id;
const Context = context.Context;
const Error = context.Error;
const COLD_MS = 500;
const WARM_MS = 300;
const LINES_MAX = 20;

pub const Side = enum { above, below, beside };
pub const Appearance = enum { standard, subtle };
pub const Request = struct {
    appearance: Appearance,
    owner: Id,
    box: @import("metrics.zig").Rect,
    text: @import("event.zig").Span,
    side: Side,
};
const State = struct {
    owner: Id = .none,
    phase: enum { idle, waiting, visible, muted } = .idle,
    deadline_ms: u64 = 0,
};

/// Call while building the control. Its text need not outlive this call.
pub fn request(ctx: *Context, owner: Id, text: []const u8, side: Side) Error!void {
    return request_styled(ctx, owner, text, side, .standard);
}

pub fn request_styled(
    ctx: *Context,
    owner: Id,
    text: []const u8,
    side: Side,
    appearance: Appearance,
) Error!void {
    if (!ctx.support_hover or text.len == 0) return;
    const target = ctx.target_of(owner) orelse return;
    if (!ctx.hovered(target)) return;
    ctx.tooltip_request = .{
        .appearance = appearance,
        .owner = owner,
        .box = target.box,
        .text = try ctx.add_text(text),
        .side = side,
    };
}

pub fn finish(ctx: *Context) Error!void {
    const key: @import("state.zig").Key = .{ .id = .none, .slot = 1 };
    const ask = ctx.tooltip_request orelse {
        const state = try ctx.store.find(State, key) orelse return;
        if (state.phase == .visible) state.deadline_ms = ctx.now_ms +| WARM_MS;
        if (state.phase == .waiting) state.deadline_ms = 0;
        state.owner = .none;
        state.phase = .idle;
        return;
    };
    const state = try ctx.store.get(State, key, .{});
    if (ask.owner != state.owner) {
        const warm = switch (state.phase) {
            .visible => true,
            .idle => ctx.now_ms < state.deadline_ms,
            .waiting, .muted => false,
        };
        state.owner = ask.owner;
        state.phase = if (warm) .visible else .waiting;
        state.deadline_ms = ctx.now_ms +| COLD_MS;
    }
    if (ctx.pointer_focus.items.len != 0) {
        state.phase = .muted;
        state.deadline_ms = 0;
    }
    switch (state.phase) {
        .idle => unreachable,
        .muted => return,
        .waiting => if (ctx.now_ms < state.deadline_ms) {
            ctx.wake_at(state.deadline_ms, @src());
            return;
        },
        .visible => {},
    }
    state.phase = .visible;
    try draw(ctx, ask);
}

fn draw(ctx: *Context, ask: Request) Error!void {
    const window = ctx.metrics.size;
    const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const pad: f32 = @floatFromInt(element.box_padding(&ctx.metrics, .md, .thin));
    const subtle = ask.appearance == .subtle and ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    const pad_y: f32 = if (subtle)
        @round(3 * scale)
    else
        @floatFromInt(element.box_padding(&ctx.metrics, .tab_gap, .thin));
    const limit = @min(28 * ctx.metrics.line, window.width - 2 * gap) - 2 * pad;
    if (limit <= 0) return;
    const bytes = ctx.event_text(ask.text);
    var buffer: [LINES_MAX]wrap.Piece = undefined;
    var scratch: std.heap.FixedBufferAllocator = .init(std.mem.asBytes(&buffer));
    const arena = scratch.allocator();
    var lines = std.ArrayList(wrap.Piece).initCapacity(arena, LINES_MAX) catch unreachable;
    var start: u32 = 0;
    var chunks = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.items.len < LINES_MAX) {
        const chunk = chunks.next() orelse break;
        const run: wrap.Run = .{ .start = start, .len = @intCast(chunk.len), .role = .small };
        // The fixed buffer keeps exactly the first LINES_MAX lines of a longer hint.
        wrap.wrap(arena, ctx.measure.?, bytes, &.{run}, limit, &lines) catch break;
        start +|= run.len +| 1;
    }
    var width: f32 = 0;
    var height: f32 = 2 * pad_y;
    for (lines.items, 0..) |line, i| {
        const size = ctx.text_size(.small, bytes[line.start..line.end]);
        if (height + size.height > window.height - 2 * gap) {
            lines.shrinkRetainingCapacity(i);
            break;
        }
        width = @max(width, size.width);
        height += size.height;
    }
    if (lines.items.len == 0) return;
    width = @min(limit, width) + 2 * pad;
    const beside = ctx.metrics.gap(.lg);
    const right = ask.box.x + ask.box.width + beside;
    const below = ask.box.y + ask.box.height + gap;
    const above = ask.box.y - gap - height;
    const room_above = ask.box.y - 2 * gap;
    const room_below = window.height - gap - below;
    const use_above = switch (ask.side) {
        .beside => false,
        .above => room_above >= height or room_above >= room_below,
        .below => room_below < height and room_above > room_below,
    };
    const x = switch (ask.side) {
        .above, .below => ask.box.center().x - width / 2,
        .beside => if (right + width <= window.width - gap) right else ask.box.x - beside - width,
    };
    const y = if (ask.side == .beside) ask.box.center().y - height / 2 else if (use_above)
        above
    else
        below;
    const card: element.BoxOptions = .{
        .direction = .column,
        .width = .{ .fixed = width },
        .padding_y = .tab_gap,
        .padding_x = .md,
        .fill = if (subtle) .background else .bubble,
        .border = .thin,
        .border_color = .border_focus,
        .radius = .chip,
    };
    var decl = element.box_declaration(ctx, card);
    if (subtle) {
        decl.layout.padding.top = @intFromFloat(pad_y);
        decl.layout.padding.bottom = @intFromFloat(pad_y);
        const stroke: u16 = @intFromFloat(@max(1, @round(scale)));
        decl.border.width = .{ .top = stroke, .bottom = stroke, .left = stroke, .right = stroke };
    }
    decl.floating = .{
        .attach_to = .root,
        .offset = .{
            .x = @max(gap, @min(x, window.width - width - gap)),
            .y = @max(gap, @min(y, window.height - height - gap)),
        },
        .z_index = Layer.tooltip.z(),
        .pointer_capture_mode = .passthrough,
    };
    const id = try ctx.make_id(@src(), .none);
    // This float is paint only: unlike a menu it must not occlude its own owner.
    try ctx.open(id, decl, .{
        .color = card.fill,
        .border = card.border,
        .border_color = card.border_color,
        .radius = card.radius,
    });
    defer ctx.close();
    for (lines.items, 0..) |line, i| {
        _ = try element.label(ctx, @src(), bytes[line.start..line.end], .{
            .key = .{ .number = i },
            .role = .small,
            .color = if (subtle) .text else .strong,
            .wrap = .none,
        });
    }
}

test "ymui tooltip: real commands bound and flip all sides, then a press mutes the owner" {
    const testing = std.testing;
    const frame_run = @import("renderer.zig").run_frame;
    const Rect = @import("metrics.zig").Rect;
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
            try request(ctx, id, screen.hint, screen.side);
        }
    };
    const long_hint: [800]u8 = @splat('w');
    const many_lines = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n21";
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
        const size: @import("metrics.zig").Size = .{ .width = 800, .height = screen.height };
        var t: @import("testing.zig").Testing = .init(testing.allocator, .pixels(size, 1));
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
                try testing.expectEqual(4, rect.radius);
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
                try testing.expectEqual(@import("metrics.zig").TextRole.small, role);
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
