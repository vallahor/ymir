const std = @import("std");
const a = @import("inspect.zig");

const Run = struct { rect: a.Rect, role: []const u8, code: []const u8 };

// Ordinal is among matching timeline runs, not among labels in the whole window.
fn find(ctx: *const a.Context, text: []const u8, ordinal: usize) ?Run {
    const tl = a.bounds(ctx, "timeline") orelse return null;
    var i: usize = 0;
    for (ctx.commands.items) |c| {
        if (c.z != 0 or
            c.kind != .text or
            c.data == .none or
            !tl.contains(c.box.center())) continue;
        const s = std.mem.trim(u8, ctx.event_text(c.kind.text.text), " ");
        if (!std.mem.eql(u8, s, text)) continue;
        if (i == ordinal) {
            const data = ctx.data.items[@backingInt(c.data)];
            return .{ .rect = c.box, .role = @tagName(data.role), .code = @tagName(data.code) };
        }
        i += 1;
    }
    return null;
}

const Expected = struct {
    name: []const u8,
    text: []const u8,
    role: []const u8,
    rect: a.Rect,
    ordinal: usize = 0,
    code: ?[]const u8 = null,
};
const runs = [_]Expected{
    .{ .name = "heading", .text = "Summary", .role = "h2", .rect = a.box(284, 274, 81, 28) },
    .{ .name = "paragraph", .text = "The file", .role = "ui", .rect = a.box(284, 312, 48, 22) },
    .{ .name = "one", .text = "one", .role = "bold", .rect = a.box(485, 312, 25, 22) },
    .{ .name = "bullet-1", .text = "•", .role = "ui", .rect = a.box(288, 344, 6, 22) },
    .{
        .name = "bullet-2",
        .text = "•",
        .role = "ui",
        .ordinal = 1,
        .rect = a.box(288, 369, 6, 22),
    },
    .{ .name = "bullet-code", .text = "main", .role = "mono", .rect = a.box(313, 344, 32, 20) },
    .{
        .name = "bullet-tail",
        .text = "prints two lines",
        .role = "ui",
        .rect = a.box(350, 344, 101, 22),
    },
    .{
        .name = "bullet-body",
        .text = "it has no imports",
        .role = "ui",
        .rect = a.box(308, 369, 108, 22),
    },
    .{ .name = "language", .text = "odin", .role = "small", .rect = a.box(298, 405, 24, 18) },
    .{
        .name = "keyword",
        .text = "proc",
        .role = "mono",
        .code = "keyword",
        .rect = a.box(362, 428, 32, 20),
    },
    .{
        .name = "call-1",
        .text = "println",
        .role = "mono",
        .code = "function",
        .rect = a.box(330, 448, 56, 20),
    },
    .{
        .name = "literal-1",
        .text = "\"hello\"",
        .role = "mono",
        .code = "string",
        .rect = a.box(394, 448, 56, 20),
    },
    .{
        .name = "call-2",
        .text = "println",
        .role = "mono",
        .code = "function",
        .ordinal = 1,
        .rect = a.box(330, 468, 56, 20),
    },
    .{
        .name = "literal-2",
        .text = "\"world\"",
        .role = "mono",
        .code = "string",
        .rect = a.box(394, 468, 56, 20),
    },
    .{ .name = "end", .text = "}", .role = "mono", .rect = a.box(298, 487, 8, 20) },
    .{ .name = "table-key", .text = "Name", .role = "bold", .rect = a.box(296, 534, 39, 22) },
    .{ .name = "table-value", .text = "Kind", .role = "bold", .rect = a.box(360, 534, 30, 22) },
};

// The expanded work and the paragraph both name the file. The adjacent word distinguishes them.
fn same_line(ctx: *const a.Context, name: []const u8, row: ?Run) ?Run {
    const anchor = row orelse return null;
    for (0..8) |i| {
        const item = find(ctx, name, i) orelse return null;
        if (@abs(item.rect.y - anchor.rect.y) < 2) return item;
    }
    return null;
}

// Find the smallest local paint around the actual content. Do not filter on the expected
// radius: a painted square is a measured zero, not a missing rounded rectangle.
const Shape = struct { box: a.Rect, radius: f32 };
const Paint = struct {
    fill: ?Shape = null,
    outline: ?Shape = null,
    thin: bool = false,

    fn fill_box(p: Paint) ?a.Rect {
        return if (p.fill) |f| f.box else null;
    }

    fn report(p: Paint, r: *a.Report, comptime name: []const u8, radius: f32, outlined: bool) void {
        r.number(name ++ "-fill-radius", radius, if (p.fill) |f| f.radius else null, 0);
        if (outlined) {
            r.number(name ++ "-outline-radius", radius, if (p.outline) |o| o.radius else null, 0);
            r.flag(name ++ "-one-point-outline", p.thin);
            r.flag(name ++ "-matching-bounds", p.fill != null and p.outline != null and
                std.meta.eql(p.fill.?.box, p.outline.?.box));
        } else {
            r.number(
                name ++ "-outline-present",
                0,
                if (p.outline != null) 1 else if (p.fill != null) 0 else null,
                0,
            );
        }
    }
};

fn smaller(box: a.Rect, other: ?Shape) bool {
    return other == null or box.width * box.height < other.?.box.width * other.?.box.height;
}

fn surface(ctx: *const a.Context, first: ?Run, last: ?Run, max_w: f32, max_h: f32) Paint {
    const top = (first orelse return .{}).rect;
    const end = (last orelse return .{}).rect;
    var p: Paint = .{};
    for (ctx.commands.items) |c| {
        if (c.z != 0 or
            c.box.width > max_w or
            c.box.height > max_h or
            c.box.height < top.height / 2) continue;
        if (!c.box.contains(top.center()) or !c.box.contains(end.center()) or
            c.box.x > top.x + 1 or c.box.x + c.box.width < end.x + end.width - 1) continue;
        switch (c.kind) {
            .rectangle => |v| if (v.color.a > 0 and smaller(c.box, p.fill)) {
                p.fill = .{ .box = c.box, .radius = @import("surfaces.zig").lower_radius(v) };
            },
            .border => |v| if (v.color.a > 0 and
                @max(v.width.top, v.width.bottom, v.width.left, v.width.right) > 0 and
                smaller(c.box, p.outline))
            {
                p.outline = .{ .box = c.box, .radius = v.radius };
                p.thin = v.width.top == 1 and
                    v.width.bottom == 1 and
                    v.width.left == 1 and
                    v.width.right == 1;
            },
            else => {},
        }
    }
    return p;
}

fn fence_paint(ctx: *const a.Context) Paint {
    const lang = find(ctx, "odin", 0);
    const line = find(ctx, "main :: proc() {", 0);
    const token = find(ctx, "\"hello\"", 0);
    return surface(ctx, lang orelse line orelse token, find(ctx, "}", 0), 1000, 350);
}

fn fence(ctx: *const a.Context) ?a.Rect {
    return fence_paint(ctx).fill_box();
}

fn icon(ctx: *const a.Context, area: a.Rect, comptime name: []const u8) ?a.Rect {
    for (ctx.commands.items) |c| {
        if (c.data == .none or !area.contains(c.box.center())) continue;
        if (std.mem.eql(u8, @tagName(ctx.data.items[@backingInt(c.data)].icon), name)) return c.box;
    }
    return null;
}

fn small_fill(ctx: *const a.Context, control: a.Rect) bool {
    for (ctx.commands.items) |c| {
        if (c.kind == .rectangle and
            c.kind.rectangle.color.a > 0 and
            c.box.width <= 28 and
            c.box.height <= 28 and
            c.box.contains(control.center())) return true;
    }
    return false;
}

fn controls(r: *a.Report, d: *a.Driver, app: *a.App, ctx: *a.Context) !void {
    const pre = fence(ctx);
    // A flat code line still receives a real hover; it cannot pass for the block's surface.
    const flat = find(ctx, "main :: proc() {", 0);
    const target = pre orelse if (flat) |l| l.rect else a.box(284, 400.5, 548, 118);
    try d.script.push(.{ .motion = .{ .position = target.center() } });
    _ = try d.settle(ctx, app);
    const region = fence(ctx) orelse target;
    const copy = icon(ctx, region, "copy");
    if (copy) |c| {
        try d.script.click(c.center());
        _ = try d.settle(ctx, app);
    }
    r.string(
        "rich.copy-body",
        "main :: proc() {\n\tprintln(\"hello\")\n\tprintln(\"world\")\n}",
        if (copy != null) d.clipboard_text() else "missing action",
    );
    const wrap = icon(ctx, region, "wrap");
    var toggled = false;
    if (wrap) |w| {
        const was_on = small_fill(ctx, w);
        try d.script.click(w.center());
        _ = try d.settle(ctx, app);
        try d.script.push(.{ .motion = .{ .position = target.center() } });
        _ = try d.settle(ctx, app);
        if (icon(ctx, region, "wrap")) |now| toggled = was_on != small_fill(ctx, now);
    }
    r.flag("rich.wrap-changes-state", toggled);
}

fn grid(r: *a.Report, ctx: *const a.Context) void {
    const name = find(ctx, "Name", 0);
    const kind = find(ctx, "Kind", 0);
    // Find the first UI 'main' below Name, not the inline-code or syntax span above it.
    var body: ?Run = null;
    if (name) |n| for (0..8) |i| {
        const v = find(ctx, "main", i) orelse break;
        if (v.rect.y > n.rect.y) {
            body = v;
            break;
        }
    };
    const value = same_line(ctx, "proc", body);
    r.draw_rect("rich.table-main", a.box(296, 568, 31, 22), if (body) |b| b.rect else null);
    r.draw_rect("rich.table-proc", a.box(360, 568, 29, 22), if (value) |b| b.rect else null);
    r.string("rich.table-main-face", "ui", if (body) |b| b.role else "missing");
    r.string("rich.table-proc-face", "ui", if (value) |b| b.role else "missing");
    const table = surface(ctx, name, value, 240, 150);
    table.report(r, "rich.table", 6, true);
    var horizontal = false;
    var vertical = false;
    if (name != null and kind != null and body != null and value != null) {
        for (ctx.commands.items) |c| {
            if (c.z != 0) continue;
            if (c.kind != .rectangle or c.kind.rectangle.color.a == 0) continue;
            if (c.box.height == 1 and
                c.box.y > name.?.rect.center().y and
                c.box.y < body.?.rect.center().y and
                c.box.x <= name.?.rect.x and
                c.box.x + c.box.width >= kind.?.rect.x + kind.?.rect.width) horizontal = true;
            if (c.box.width == 1 and
                c.box.x >= name.?.rect.x + name.?.rect.width and
                c.box.x < kind.?.rect.x and
                c.box.y <= name.?.rect.y and
                c.box.y + c.box.height >= body.?.rect.y + body.?.rect.height) vertical = true;
        }
    }
    r.rect(
        "rich.table-border",
        a.box(284, 528.5, 120, 67.5),
        if (table.outline) |o| o.box else null,
        0.5,
    );
    r.flag("rich.row-rule", horizontal);
    r.flag("rich.column-rule", vertical);
}

fn file_link(r: *a.Report, d: *a.Driver, app: *a.App, ctx: *a.Context) !void {
    var closed = false;
    for (0..app.diff.count) |i| {
        if (!std.mem.eql(u8, app.diff.path(@intCast(i)), "src/main.odin")) continue;
        var buf: [32]u8 = undefined;
        const header = a.bounds(ctx, try std.mem.print(&buf, "file_{d}", .{i}));
        if (header) |h| {
            try d.script.click(h.center());
            _ = try d.settle(ctx, app);
            closed = !app.diff.files[i].open;
        }
        const row = find(ctx, "The file", 0);
        const link = same_line(ctx, "main.odin", row) orelse same_line(ctx, "src/main.odin", row);
        if (link) |l| {
            try d.script.click(l.rect.center());
            _ = try d.settle(ctx, app);
        }
        r.flag("rich.link-opens-changed-file", closed and link != null and app.diff.files[i].open);
        return;
    }
    r.flag("rich.link-opens-changed-file", false);
}

pub fn run(r: *a.Report, d: *a.Driver, app: *a.App, ctx: *a.Context) !void {
    inline for (runs) |e| {
        const hit = find(ctx, e.text, e.ordinal);
        r.draw_rect("rich." ++ e.name ++ "-run", e.rect, if (hit) |h| h.rect else null);
        r.string("rich." ++ e.name ++ "-face", e.role, if (hit) |h| h.role else "missing");
        if (e.code) |want| r.string(
            "rich." ++ e.name ++ "-syntax",
            want,
            if (hit) |h| h.code else "missing",
        );
    }
    const paragraph = find(ctx, "The file", 0);
    const heading = find(ctx, "Summary", 0);
    r.number(
        "rich.heading-after",
        10,
        if (paragraph != null and heading != null)
            paragraph.?.rect.y - heading.?.rect.y - heading.?.rect.height
        else
            null,
        0.5,
    );
    const chip = same_line(ctx, "main.odin", paragraph);
    r.draw_rect("rich.file-label", a.box(362, 312, 63, 22), if (chip) |v| v.rect else null);
    const file = surface(ctx, chip, chip, 150, 32);
    file.report(r, "rich.file-chip", 4, true);
    const pill = file.fill_box();
    const code = same_line(ctx, "main", find(ctx, "prints two lines", 0));
    surface(ctx, code, code, 80, 32).report(r, "rich.inline-code", 4, false);
    fence_paint(ctx).report(r, "rich.fence", 8, false);
    r.flag(
        "rich.file-chip",
        pill != null and pill.?.x < chip.?.rect.x - 16 and pill.?.width > chip.?.rect.width + 16,
    );
    r.rect("rich.fence-surface", a.box(284, 400.5, 548, 118), fence(ctx), 0.5);
    grid(r, ctx);
    try d.script.press_key(.escape, .{});
    _ = try d.settle(ctx, app);
    try controls(r, d, app, ctx);
    try file_link(r, d, app, ctx);
}
