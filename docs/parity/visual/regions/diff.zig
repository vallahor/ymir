const std = @import("std");
const a = @import("inspect.zig");
const Hit = struct { box: a.Rect, color: []const u8, role: []const u8, code: []const u8 };
const note = "Review the main procedure.";
const Change = enum { added, removed, context };

// Restrict searches to the actual right pane. The conversation repeats the code and path.
fn find(ctx: *const a.Context, value: []const u8, near: ?a.Rect, icon: bool, substring: bool) ?Hit {
    const pane = a.bounds(ctx, "diff_view") orelse return null;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text or
            cmd.z != 0 or cmd.data == .none or !pane.contains(cmd.box.center()))
        {
            continue;
        }
        if (near) |b| if (@abs(cmd.box.center().y - b.center().y) > b.height / 2) continue;
        const data = ctx.data.items[@backingInt(cmd.data)];
        const text = if (icon) @tagName(data.icon) else ctx.event_text(cmd.kind.text.text);
        const missing = if (substring)
            std.mem.find(u8, text, value) == null
        else
            !std.mem.eql(u8, text, value);
        if (missing) continue;
        return .{
            .box = cmd.box,
            .color = @tagName(data.color),
            .role = @tagName(data.role),
            .code = @tagName(data.code),
        };
    }
    return null;
}

fn hit_box(hit: ?Hit) ?a.Rect {
    return if (hit) |v| v.box else null;
}
fn text_box(ctx: *const a.Context, value: []const u8) ?a.Rect {
    return hit_box(find(ctx, value, null, false, false));
}

fn compare(
    r: *a.Report,
    ctx: *const a.Context,
    comptime id: []const u8,
    text: []const u8,
    rect: a.Rect,
    role: []const u8,
    color: ?[]const u8,
    near: ?a.Rect,
) void {
    const h = find(ctx, text, near, false, false);
    r.draw_rect(id, rect, hit_box(h));
    r.string(id ++ "-face", role, if (h) |v| v.role else "missing");
    if (color) |c| r.string(id ++ "-color", c, if (h) |v| v.color else "missing");
}

fn hunk(
    r: *a.Report,
    ctx: *const a.Context,
    comptime id: []const u8,
    marker: []const u8,
    line: []const u8,
    n: []const u8,
    y: f32,
    change: Change,
) void {
    const ink: []const u8 = switch (change) {
        .added => "success",
        .removed => "danger",
        .context => "faint",
    };
    // The declaration is the only line 3 in this patch. Its code can split anywhere.
    // Use the drawn gutter for its baseline, then compare the complete row below.
    const anchor = if (std.mem.eql(u8, marker, "proc"))
        find(ctx, n, null, false, false) orelse find(ctx, marker, null, false, false)
    else
        find(ctx, marker, null, false, false) orelse find(ctx, marker, null, false, true);
    const g = if (anchor) |v| find(ctx, n, v.box, false, false) else null;
    r.draw_rect(id ++ "-gutter", a.box(869, y, 8, 20), hit_box(g));
    r.string(id ++ "-gutter-color", ink, if (g) |v| v.color else "missing");
    var bytes: [128]u8 = undefined;
    var used: usize = 0;
    var first: ?a.Rect = null;
    var mono = true;
    const pane = a.bounds(ctx, "diff_view");
    if (anchor) |v| for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.z != 0 or pane == null or !pane.?.contains(cmd.box.center())) {
            continue;
        }
        if (@abs(cmd.box.center().y - v.box.center().y) > 0.5) continue;
        if (g) |num| if (cmd.box.x <= num.box.x) continue;
        const span = ctx.event_text(cmd.kind.text.text);
        if (span.len > bytes.len - used) {
            mono = false;
            break;
        }
        if (first == null) first = cmd.box;
        @memcpy(bytes[used..][0..span.len], span);
        used += span.len;
        mono = mono and cmd.data != .none and ctx.data.items[@backingInt(cmd.data)].role == .mono;
    };
    r.string(id ++ "-line", line, bytes[0..used]);
    r.number(id ++ "-code-x", 895, if (first) |b| b.x else null, 0.5);
    r.number(id ++ "-code-y", y, if (first) |b| b.y else null, 0.5);
    r.flag(id ++ "-mono", used != 0 and mono);
    if (change == .context) return;
    // A text background behind one token does not tint the empty part of the row.
    var filled = false;
    if (first != null and pane != null) for (ctx.commands.items) |cmd| {
        if (cmd.kind != .rectangle or cmd.data == .none or cmd.kind.rectangle.color.a == 0) {
            continue;
        }
        const token = ctx.data.items[@backingInt(cmd.data)].color;
        if (token != (if (change == .added) @as(@TypeOf(token), .diff_add) else .diff_remove)) {
            continue;
        }
        const line_center = first.?.center();
        if (cmd.box.contains(line_center) and cmd.box.contains(.{
            .x = pane.?.x + pane.?.width - 24,
            .y = line_center.y,
        })) filled = true;
    };
    r.flag(id ++ "-row-fill", filled);
}

fn toggle(
    r: *a.Report,
    d: *a.Driver,
    app: *a.App,
    ctx: *a.Context,
    comptime id: []const u8,
    name: []const u8,
    material: []const u8,
    other: []const u8,
) !void {
    const header = text_box(ctx, name);
    r.flag(id ++ "-click-target", header != null);
    if (header == null) return;
    const before = hit_box(find(ctx, material, null, false, true));
    const sibling = find(ctx, other, null, false, true) != null;
    try d.script.click(header.?.center());
    _ = try d.settle(ctx, app);
    const closed = text_box(ctx, name);
    r.rect(id ++ "-stable-header", header.?, closed, 0);
    r.flag(
        id ++ "-closed-chevron",
        closed != null and find(ctx, "chevron_right", closed, true, false) != null,
    );
    if (before != null) r.flag(
        id ++ "-hides-material",
        find(ctx, material, null, false, true) == null,
    );
    if (sibling) r.flag(id ++ "-keeps-sibling", find(ctx, other, null, false, true) != null);
    if (closed == null) return;
    try d.script.click(closed.?.center());
    _ = try d.settle(ctx, app);
    const opened = text_box(ctx, name);
    r.flag(
        id ++ "-restores-chevron",
        opened != null and find(ctx, "chevron_down", opened, true, false) != null,
    );
    if (before) |b| r.rect(
        id ++ "-restores-material",
        b,
        hit_box(find(ctx, material, null, false, true)),
        0,
    );
}

pub fn run(r: *a.Report, d: *a.Driver, app: *a.App, ctx: *a.Context) !void {
    const surfaces = @import("surfaces.zig");
    const gpa = std.testing.allocator;
    var frame = try d.inner.capture(gpa);
    defer frame.deinit(gpa);
    const label = text_box(ctx, "Diff");
    const target = a.bounds(ctx, "panel_tab");
    const identified = label != null and target != null and target.?.contains(label.?.center()) and
        @abs(target.?.x - 858) <= 0.5 and target.?.y == 34 and target.?.height == 30 and
        target.?.width >= 12 and target.?.x + target.?.width < 1398;
    var top_curve = false;
    var square_base = false;
    if (identified) {
        const t = target.?;
        const tab = [4]usize{
            @intFromFloat(@round(t.x * 2)),
            68,
            @intFromFloat(@round((t.x + t.width) * 2)),
            128,
        };
        top_curve = surfaces.corners(frame, tab, 6, false, false);
        square_base = surfaces.corners(frame, tab, 6, true, true);
    }
    r.flag("diff-tab-top-r6", top_curve);
    r.flag("diff-tab-square-base", square_base);
    r.number("diff-views-well", 8, surfaces.radius(ctx, a.box(1262, 69, 46, 24), .lower), 0);
    inline for (
        .{ "stacked", "wrap", "ws" },
        .{ 1264, 1312, 1340 },
        .{ 71, 69, 69 },
        .{ 20, 24, 24 },
    ) |key, x, y, size| {
        r.number("diff-on-" ++ key, 6, surfaces.radius(ctx, a.box(x, y, size, size), .lower), 0);
    }
    inline for (
        .{
            "source",
            "base",
            "refresh",
            "all",
            "split",
            "tree",
            "copy_0",
            "open_0",
            "copy_1",
            "open_1",
        },
    ) |key| {
        r.flag("diff-rest-clear-" ++ key, surfaces.unfilled(ctx, key));
    }
    inline for (.{ "notes", "main" }, .{ 98, 150 }) |name, y| {
        r.number(
            "diff-square-head-" ++ name,
            0,
            surfaces.radius(ctx, a.box(858, y, 540, 32), .upper),
            0,
        );
    }
    @import("diff_sizes.zig").inspect(r, d, ctx, frame);
    const bar = text_box(ctx, "Changes");
    compare(r, ctx, "diff-tab", "Diff", a.box(887, 39, 20, 18), "small", null, null);
    compare(r, ctx, "diff-source", "Changes", a.box(871, 70, 57, 22), "ui", null, null);
    compare(r, ctx, "diff-head", "feat", a.box(953, 72, 22, 18), "small", null, bar);
    compare(r, ctx, "diff-base", "main", a.box(1003, 72, 28, 18), "small", null, bar);
    compare(r, ctx, "diff-total-add", "+3", a.box(1164, 72, 14, 17), "mono", "success", bar);
    compare(r, ctx, "diff-total-del", "-1", a.box(1182, 72, 14, 17), "mono", "danger", bar);
    inline for (
        .{ "collapse_all", "stacked", "split", "wrap", "whitespace", "tree" },
        .{ 1239, 1267, 1289, 1317, 1345, 1373 },
    ) |icon, x| {
        r.draw_rect(
            "diff-toolbar-" ++ icon,
            a.box(x, 74, 14, 14),
            if (bar != null) hit_box(find(ctx, icon, bar, true, false)) else null,
        );
    }
    const notes = text_box(ctx, "notes.txt");
    const main = text_box(ctx, "main.odin");
    compare(r, ctx, "diff-added-file", "notes.txt", a.box(904, 103, 57, 22), "ui", "success", null);
    compare(r, ctx, "diff-folder", "src/", a.box(904, 155, 24, 22), "ui", "muted", main);
    compare(r, ctx, "diff-name", "main.odin", a.box(928, 155, 63, 22), "ui", null, null);
    compare(r, ctx, "diff-notes-add", "+1", a.box(1371, 106, 14, 17), "mono", "success", notes);
    compare(r, ctx, "diff-main-add", "+2", a.box(1350, 157, 14, 17), "mono", "success", main);
    compare(r, ctx, "diff-main-del", "-1", a.box(1371, 157, 14, 17), "mono", "danger", main);
    inline for (
        .{ notes, main },
        .{ "diff-notes", "diff-main" },
        .{ 106, 158 },
        .{ 970, 1000 },
    ) |row, id, y, copy_x| {
        inline for (
            .{ "chevron_down", "file", "copy" },
            .{ "arrow", "file-icon", "copy" },
            .{ 866, 882, copy_x },
            .{ 16, 16, 12 },
            .{ 0, 0, 2 },
        ) |icon, key, x, side, dy| {
            r.draw_rect(
                id ++ "-" ++ key,
                a.box(x, y + dy, side, side),
                if (row != null) hit_box(find(ctx, icon, row, true, false)) else null,
            );
        }
    }
    hunk(r, ctx, "diff-note", note, note, "1", 130, .added);
    hunk(r, ctx, "diff-context", "package", "package main", "1", 182, .context);
    hunk(r, ctx, "diff-declaration", "proc", "main :: proc() {", "3", 220, .context);
    hunk(r, ctx, "diff-removed", "\"hi\"", "    println(\"hi\")", "4", 240, .removed);
    hunk(r, ctx, "diff-added-hello", "\"hello\"", "    println(\"hello\")", "4", 260, .added);
    hunk(r, ctx, "diff-added-world", "\"world\"", "    println(\"world\")", "5", 279, .added);
    hunk(r, ctx, "diff-end", "}", "}", "6", 298, .context);
    compare(r, ctx, "diff-blank-gutter", "2", a.box(869, 201, 8, 20), "mono", "faint", null);
    inline for (
        .{ "package", "\"hi\"", "\"hello\"", "\"world\"" },
        .{ "keyword_import", "string", "string", "string" },
        .{ "package", "hi", "hello", "world" },
    ) |token, role, id| {
        const hit = find(ctx, token, null, false, false);
        r.string("diff-syntax-" ++ id, role, if (hit) |v| v.code else "missing");
    }
    try d.script.press_key(.escape, .{});
    _ = try d.settle(ctx, app);
    inline for (.{ "copy_0", "open_0", "copy_1", "open_1" }) |key| {
        if (a.bounds(ctx, key) != null) {
            try d.script.move_to(ctx, key);
            _ = try d.settle(ctx, app);
        }
        const b = a.bounds(ctx, key);
        r.number(
            "diff-hover-r4-" ++ key,
            4,
            if (b) |box| surfaces.radius(ctx, box, .lower) else null,
            0,
        );
    }
    try toggle(r, d, app, ctx, "diff-notes", "notes.txt", note, "\"world\"");
    try toggle(r, d, app, ctx, "diff-main", "main.odin", "\"world\"", note);
    if (text_box(ctx, note)) |b| {
        const start = .{ .x = b.x + 0.1, .y = b.center().y };
        const end = .{ .x = b.x + b.width - 0.1, .y = b.center().y };
        try d.script.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = .{ .x = start.x, .y = start.y },
        } });
        try d.script.push(.{ .motion = .{
            .button = .left,
            .position = .{ .x = end.x, .y = end.y },
        } });
        try d.script.push(.{ .mouse = .{
            .button = .left,
            .action = .release,
            .position = .{ .x = end.x, .y = end.y },
        } });
        _ = try d.settle(ctx, app);
        try d.script.push(.{ .key = .{
            .code = .codepoint,
            .codepoint = 'c',
            .mods = .{ .super = true },
        } });
        _ = try d.settle(ctx, app);
        r.string("diff-copy-code-only", note, d.clipboard_text());
    }
}
