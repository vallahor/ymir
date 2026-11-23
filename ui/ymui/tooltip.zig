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

pub const Side = enum { above, below };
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
        @floatFromInt(element.box_padding(&ctx.metrics, .xs, .thin));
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
    for (lines.items) |line| {
        const size = ctx.text_size(.small, bytes[line.start..line.end]);
        width = @max(width, size.width);
        height += size.height;
    }
    width = @min(limit, width) + 2 * pad;
    const below = ask.box.y + ask.box.height + gap;
    const above = ask.box.y - gap - height;
    const room_above = ask.box.y - 2 * gap;
    const room_below = window.height - gap - below;
    const use_above = switch (ask.side) {
        .above => room_above >= height or room_above >= room_below,
        .below => room_below < height and room_above > room_below,
    };
    const card: element.BoxOptions = .{
        .direction = .column,
        .width = .{ .fixed = width },
        .padding = .xs,
        .padding_x = .md,
        .fill = if (subtle) .background else .raised,
        .border = .thin,
        .border_color = if (subtle) .raised else .focus,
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
            .x = @max(gap, @min(ask.box.center().x - width / 2, window.width - width - gap)),
            .y = @max(gap, @min(if (use_above) above else below, window.height - height - gap)),
        },
        .z_index = Layer.tooltip.z(),
        .pointer_capture_mode = .passthrough,
    };
    const id = try ctx.make_id(@src(), .none);
    // This float is paint only: unlike a menu it must not occlude its own owner.
    try ctx.open(id, decl, .{
        .tag = if (subtle) try ctx.add_tag(id, "subtle_tooltip") else .empty,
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
