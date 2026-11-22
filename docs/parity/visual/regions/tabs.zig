const std = @import("std");
const a = @import("inspect.zig");

const Mark = struct { rect: a.Rect, role: []const u8, color: []const u8 };

fn mark(ctx: *const a.Context, area: a.Rect, label: []const u8, plus: bool) ?Mark {
    for (ctx.commands.items) |c| {
        if (c.data == .none or !area.contains(c.box.center())) continue;
        const data = ctx.data.items[@backingInt(c.data)];
        if (plus) {
            if (data.icon != .plus) continue;
        } else {
            if (c.kind != .text or
                !std.mem.eql(u8, label, ctx.event_text(c.kind.text.text))) continue;
        }
        return .{ .rect = c.box, .role = @tagName(data.role), .color = @tagName(data.color) };
    }
    return null;
}

pub fn centers(r: *a.Report, d: *a.Driver, ctx: *const a.Context) !void {
    const center = a.bounds(ctx, "center_tabs");
    const main = if (center) |c| mark(ctx, c, "Main", false) else null;
    const plus = if (center) |c| mark(ctx, c, "", true) else null;
    const ink = @import("glyph_ink.zig");
    var frame = try d.inner.capture(std.testing.allocator);
    defer frame.deinit(std.testing.allocator);
    inline for (.{ main, plus }, .{ "Main", "plus" }) |glyph, name| {
        const box = if (glyph) |g| g.rect else null;
        const want: f32 = if (frame.width == 1920) -0.5 else 0;
        const got = ink.center_offset(frame, center, box);
        r.number("tabs." ++ name ++ "-ink-center-pt", want, got, 0.5);
    }
}

pub fn run(r: *a.Report, d: *a.Driver, app: *a.App, ctx: *a.Context) !void {
    const center = a.box(260, 32, 596, 32);
    const main = mark(ctx, center, "Main", false);
    const tab = a.bounds(ctx, "main_tab");
    r.rect("tabs.strip", center, a.bounds(ctx, "center_tabs"), 0);
    r.rect("tabs.active-tab", a.box(260, 34, 48, 30), tab, 0.5);
    r.draw_rect("tabs.Main", a.box(270, 39, 28, 18), if (main) |m| m.rect else null);
    r.string("tabs.Main-face", "small", if (main) |m| m.role else "missing");
    var fill: []const u8 = "missing";
    var radius: ?f32 = null;
    if (tab) |t| for (ctx.commands.items) |c| {
        if (c.kind != .rectangle or c.data == .none or !std.meta.eql(c.box, t)) continue;
        fill = @tagName(ctx.data.items[@backingInt(c.data)].color);
        radius = c.kind.rectangle.radius;
    };
    r.string("tabs.active-surface", "surface", fill);
    r.number("tabs.active-radius", 6, radius, 0);
    try @import("tab_pixels.zig").inspect(
        r,
        d,
        ctx,
        "tabs.frozen-main-active",
        if (main != null and tab != null and tab.?.contains(main.?.rect.center())) tab else null,
        .active,
        true,
    );
    const plus = mark(ctx, center, "", true);
    r.flag(
        "tabs.plus-after-Main",
        if (plus != null and tab != null)
            plus.?.rect.x >= tab.?.x + tab.?.width and
                plus.?.rect.x <= tab.?.x + tab.?.width + 32
        else
            false,
    );
    r.string("tabs.plus-ink", "muted", if (plus) |p| p.color else "missing");
    const right = mark(ctx, a.box(858, 32, 540, 32), "", true);
    r.draw_rect(
        "tabs.right-plus-not-launcher",
        a.box(1352, 39, 14, 14),
        if (right) |p| p.rect else null,
    );

    try centers(r, d, ctx);

    try d.script.press_key(.escape, .{});
    _ = try d.settle(ctx, app);
    const target = mark(ctx, center, "", true);
    const pane = a.box(260, 32, 596, 866);
    const was_closed = mark(ctx, pane, "Files", false) == null and
        mark(ctx, pane, "Plan", false) == null;
    if (target) |p| {
        try d.script.click(p.rect.center());
        _ = try d.settle(ctx, app);
    }
    const opened = target != null and
        was_closed and mark(ctx, pane, "Files", false) != null and
        mark(ctx, pane, "Plan", false) != null;
    r.flag("tabs.click-opens-view-menu", opened);
    if (opened) {
        try d.script.press_key(.escape, .{});
        _ = try d.settle(ctx, app);
        r.flag(
            "tabs.escape-closes-view-menu",
            mark(ctx, pane, "Files", false) == null and mark(ctx, pane, "Plan", false) == null,
        );
    }
    try @import("tab_states.zig").run(r, d, app, ctx);
}
