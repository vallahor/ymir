const std = @import("std");
const a = @import("inspect.zig");
const prompt = "explain the main file";

const Run = struct { rect: a.Rect, role: []const u8, color: []const u8 };

fn caption(ctx: *const a.Context, name: []const u8) ?Run {
    const pane = a.bounds(ctx, "timeline") orelse return null;
    for (ctx.commands.items) |c| {
        if (c.z != 0 or
            c.kind != .text or
            c.data == .none or
            !pane.contains(c.box.center())) continue;
        if (!std.mem.eql(u8, ctx.event_text(c.kind.text.text), name)) continue;
        const data = ctx.data.items[@backingInt(c.data)];
        return .{ .rect = c.box, .role = @tagName(data.role), .color = @tagName(data.color) };
    }
    return null;
}

fn action_band(ctx: *const a.Context) ?a.Rect {
    const body = caption(ctx, prompt) orelse return null;
    const next = caption(ctx, "Let me read it.") orelse return null;
    const tl = a.bounds(ctx, "timeline") orelse return null;
    const y = body.rect.y + body.rect.height;
    return a.box(tl.x, y, tl.width, @max(0, next.rect.y - y));
}

fn copy_icon(ctx: *const a.Context) ?a.Rect {
    const band = action_band(ctx) orelse return null;
    for (ctx.commands.items) |c| {
        if (c.data == .none or !band.contains(c.box.center())) continue;
        if (ctx.data.items[@backingInt(c.data)].icon == .copy) return c.box;
    }
    return null;
}

fn timestamp(ctx: *const a.Context) bool {
    const band = action_band(ctx) orelse return false;
    for (ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none or !band.contains(c.box.center())) continue;
        const s = ctx.event_text(c.kind.text.text);
        if (ctx.data.items[@backingInt(c.data)].role == .small and s.len == 5 and s[2] == ':' and
            std.ascii.isDigit(s[0]) and
            std.ascii.isDigit(s[1]) and
            std.ascii.isDigit(s[3]) and
            std.ascii.isDigit(s[4])) return true;
    }
    return false;
}

pub fn run(r: *a.Report, d: *a.Driver, app: *a.App, ctx: *a.Context) !void {
    const body = caption(ctx, prompt);
    const next = caption(ctx, "Let me read it.");
    const card = a.bounds(ctx, "user_bubble");
    r.draw_rect("bubble.user-run", a.box(690, 88, 128, 22), if (body) |b| b.rect else null);
    r.draw_rect("bubble.reply-run", a.box(284, 150, 93, 22), if (next) |b| b.rect else null);
    r.string("bubble.user-face", "ui", if (body) |b| b.role else "missing");
    r.string("bubble.user-ink", "strong", if (body) |b| b.color else "missing");
    r.string("bubble.reply-face", "ui", if (next) |b| b.role else "missing");
    r.string("bubble.reply-ink", "text", if (next) |b| b.color else "missing");
    r.rect("bubble.surface", a.box(678.5, 80, 153.5, 37.5), card, 0.5);
    var radius: ?f32 = null;
    var border: ?f32 = null;
    var edge_radius: ?f32 = null;
    var uniform = false;
    const card_id = ctx.find_tag("user_bubble");
    if (card) |b| for (ctx.commands.items) |c| {
        if (c.z != 0 or c.data == .none or ctx.data.items[@backingInt(c.data)].id != card_id.? or
            !std.meta.eql(c.box, b)) continue;
        switch (c.kind) {
            .rectangle => |rect| if (rect.color.a != 0) {
                radius = @import("surfaces.zig").lower_radius(rect);
            },
            .border => |edge| if (edge.color.a != 0 and
                @max(edge.width.top, edge.width.bottom, edge.width.left, edge.width.right) > 0)
            {
                edge_radius = edge.radius;
                border = @floatFromInt(edge.width.top);
                uniform = edge.width.top == edge.width.bottom and
                    edge.width.top == edge.width.left and
                    edge.width.top == edge.width.right;
            },
            else => {},
        }
    };
    r.number("bubble.outline-radius", 10, edge_radius, 0);
    r.flag("bubble.outline-all-sides", uniform);
    r.number("bubble.radius", 10, radius, 0);
    r.number("bubble.outline", 1, border, 0);
    const both = body != null and card != null;
    // No token spans in this prompt. Only the outer card may paint behind these words.
    var chip_paints: ?f32 = null;
    if (both and radius != null) {
        const b = card.?;
        const line = body.?.rect;
        chip_paints = 0;
        for (ctx.commands.items) |c| {
            if (c.z != 0 or
                c.box.x <= b.x or
                c.box.y <= b.y or
                c.box.x + c.box.width >= b.x + b.width or
                c.box.y + c.box.height >= b.y + b.height or
                !line.contains(c.box.center())) continue;
            switch (c.kind) {
                .rectangle => |v| if (v.color.a != 0) {
                    chip_paints = chip_paints.? + 1;
                },
                .border => |v| if (v.color.a != 0 and
                    @max(v.width.top, v.width.bottom, v.width.left, v.width.right) > 0)
                {
                    chip_paints = chip_paints.? + 1;
                },
                else => {},
            }
        }
    }
    r.number("bubble.plain-prompt-chip-paints", 0, chip_paints, 0);
    r.number("bubble.text-left", 12, if (both) body.?.rect.x - card.?.x else null, 0);
    r.number("bubble.text-top", 8, if (both) body.?.rect.y - card.?.y else null, 0);
    r.number(
        "bubble.text-bottom",
        8,
        if (both) card.?.y + card.?.height - body.?.rect.y - body.?.rect.height else null,
        0.5,
    );
    r.number(
        "bubble.text-right",
        13,
        if (both) card.?.x + card.?.width - body.?.rect.x - body.?.rect.width else null,
        0.5,
    );
    try d.script.press_key(.escape, .{});
    _ = try d.settle(ctx, app);
    const before = caption(ctx, "Let me read it.");
    const target = caption(ctx, prompt);
    if (target) |t| {
        try d.script.push(.{ .motion = .{ .position = t.rect.center() } });
        _ = try d.settle(ctx, app);
    }
    r.flag("bubble.hover-time", target != null and timestamp(ctx));
    const copy = copy_icon(ctx);
    r.flag("bubble.hover-copy", target != null and copy != null);
    const after = caption(ctx, "Let me read it.");
    if (before) |b| r.rect(
        "bubble.hover-keeps-next",
        b.rect,
        if (target != null and after != null) after.?.rect else null,
        0,
    ) else r.flag("bubble.hover-keeps-next", false);
    if (copy) |b| {
        try d.script.click(b.center());
        _ = try d.settle(ctx, app);
    }
    r.string(
        "bubble.copy-result",
        prompt,
        if (copy != null) d.clipboard_text() else "missing action",
    );
}
