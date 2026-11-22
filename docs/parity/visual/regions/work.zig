const std = @import("std");
const a = @import("inspect.zig");

const caption = "Hide Work · 2 tools · 0 retained calls · 0 running shown";
const Run = struct { box: a.Rect, role: []const u8, text: []const u8 };

fn label(ctx: *const a.Context, prefix: []const u8) ?Run {
    const pane = a.bounds(ctx, "timeline") orelse return null;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.z != 0 or !pane.contains(cmd.box.center())) continue;
        const t = ctx.event_text(cmd.kind.text.text);
        if (!std.mem.startsWith(u8, t, prefix)) continue;
        return .{
            .box = cmd.box,
            .text = t,
            .role = if (cmd.data == .none)
                "missing"
            else
                @tagName(ctx.data.items[@backingInt(cmd.data)].role),
        };
    }
    return null;
}

fn inspect_label(
    r: *a.Report,
    ctx: *const a.Context,
    comptime name: []const u8,
    prefix: []const u8,
    want: []const u8,
    rect: a.Rect,
) ?a.Rect {
    const drawn = label(ctx, prefix);
    r.string(name ++ "-text", want, if (drawn) |v| v.text else "missing");
    r.string(name ++ "-face", "ui", if (drawn) |v| v.role else "missing");
    const actual = if (drawn) |v| v.box else null;
    r.draw_rect(name ++ "-rect", rect, actual);
    return actual;
}

fn icon_box(ctx: *const a.Context, row: ?a.Rect, icon: []const u8) ?a.Rect {
    const b = row orelse return null;
    const pane = a.bounds(ctx, "timeline") orelse return null;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text or
            cmd.z != 0 or
            cmd.data == .none or
            !pane.contains(cmd.box.center())) continue;
        if (@abs(cmd.box.center().y - b.center().y) > b.height / 2) continue;
        if (std.mem.eql(u8, @tagName(ctx.data.items[@backingInt(cmd.data)].icon), icon))
            return cmd.box;
    }
    return null;
}

// The header paints the path as icon + label. A path-sized paint operation, including a
// square one, is extra. Do not count the timeline pane, the verb or the icon's own box.
fn subject_paint(
    r: *a.Report,
    ctx: *const a.Context,
    comptime key: []const u8,
    row: ?a.Rect,
    subject: ?a.Rect,
) void {
    var fills: ?f32 = null;
    var borders: ?f32 = null;
    if (row != null and
        subject != null and
        @abs(row.?.center().y - subject.?.center().y) <= 1 and
        subject.?.x >= row.?.x + row.?.width)
    {
        const b = subject.?;
        fills = 0;
        borders = 0;
        for (ctx.commands.items) |c| {
            if (c.z != 0 or !c.box.contains(b.center()) or c.box.height > b.height + 16) continue;
            const lead = b.x - c.box.x;
            const trail = c.box.x + c.box.width - (b.x + b.width);
            if (lead < -1 or lead > 40 or trail < -1 or trail > 20) continue;
            switch (c.kind) {
                .rectangle => |v| if (v.color.a > 0) {
                    fills = fills.? + 1;
                },
                .border => |v| if (v.color.a > 0 and
                    @max(v.width.top, v.width.bottom, v.width.left, v.width.right) > 0)
                {
                    borders = borders.? + 1;
                },
                else => {},
            }
        }
    }
    r.number(key ++ "-subject-fills", 0, fills, 0);
    r.number(key ++ "-subject-outlines", 0, borders, 0);
}

pub fn run(r: *a.Report, d: *a.Driver, app: *a.App, ctx: *a.Context) !void {
    const head = inspect_label(
        r,
        ctx,
        "work-header",
        "Hide Work",
        caption,
        a.box(312, 196, 351, 22),
    );
    const read = inspect_label(r, ctx, "work-read", "Read", "Read", a.box(312, 220, 33, 22));
    const path = inspect_label(
        r,
        ctx,
        "work-path",
        "src/main.odin",
        "src/main.odin",
        a.box(375, 220, 87, 22),
    );
    const list = inspect_label(r, ctx, "work-list", "Listed", "Listed", a.box(312, 243, 40, 22));
    const directory = inspect_label(r, ctx, "work-directory", ".", ".", a.box(360, 243, 4, 22));
    r.draw_rect(
        "work-leading-disclosure",
        a.box(288, 199, 16, 16),
        icon_box(ctx, head, "chevron_left"),
    );
    r.draw_rect(
        "work-trailing-disclosure",
        a.box(817, 199, 16, 16),
        icon_box(ctx, head, "chevron_down"),
    );
    r.draw_rect("work-read-eye", a.box(288, 222, 16, 16), icon_box(ctx, read, "eye"));
    r.draw_rect("work-file-icon", a.box(353, 222, 16, 16), icon_box(ctx, read, "file"));
    r.draw_rect("work-list-search", a.box(288, 246, 16, 16), icon_box(ctx, list, "search"));
    subject_paint(r, ctx, "work-read", read, path);
    subject_paint(r, ctx, "work-listed", list, directory);
    try d.script.press_key(.escape, .{});
    _ = try d.settle(ctx, app);
    const before = label(ctx, "Summary");
    const header = label(ctx, "Hide Work");
    r.flag("work-collapse-target", header != null);
    if (header == null) return;
    try d.script.click(header.?.box.center());
    _ = try d.settle(ctx, app);
    const closed = label(ctx, "Show Work");
    r.flag("work-collapsed-caption", closed != null);
    if (read != null) r.flag("work-read-removed", label(ctx, "Read") == null);
    if (list != null) r.flag("work-listed-removed", label(ctx, "Listed") == null);
    const after = label(ctx, "Summary");
    r.flag(
        "work-collapse-reclaims-space",
        if (before) |b| if (after) |v| v.box.y < b.box.y else false else false,
    );
    if (closed == null) return;
    try d.script.click(closed.?.box.center());
    _ = try d.settle(ctx, app);
    r.flag("work-restored-caption", label(ctx, "Hide Work") != null);
    inline for (
        .{ read, list, if (before) |v| @as(?a.Rect, v.box) else null },
        .{ "Read", "Listed", "Summary" },
    ) |saved, name| {
        if (saved) |b| r.rect(
            "work-restored-" ++ name,
            b,
            if (label(ctx, name)) |v| v.box else null,
            0,
        );
    }
}
