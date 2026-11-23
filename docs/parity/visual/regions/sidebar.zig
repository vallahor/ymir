const std = @import("std");
const a = @import("inspect.zig");
const title = "explain the main file";
const Mark = struct { rect: a.Rect, face: []const u8, ink: []const u8 };

// Restrict observations to this pane: title and branch also occur elsewhere in the frame.
fn mark(ctx: *const a.Context, key: []const u8, is_icon: bool) ?Mark {
    for (ctx.commands.items) |c| {
        if (c.data == .none or !a.box(2, 32, 256, 866).contains(c.box.center())) continue;
        const data = ctx.data.items[@backingInt(c.data)];
        if (is_icon) {
            if (!std.mem.eql(u8, @tagName(data.icon), key)) continue;
        } else if (c.kind != .text or !std.mem.eql(u8, ctx.event_text(c.kind.text.text), key)) {
            continue;
        }
        return .{ .rect = c.box, .face = @tagName(data.role), .ink = @tagName(data.color) };
    }
    return null;
}

fn caption(
    r: *a.Report,
    ctx: *const a.Context,
    comptime name: []const u8,
    label: []const u8,
    rect: a.Rect,
    face: []const u8,
    ink: []const u8,
) void {
    const m = mark(ctx, label, false);
    r.draw_rect(name ++ ".run", rect, if (m) |v| v.rect else null);
    r.string(name ++ ".face", face, if (m) |v| v.face else "missing");
    r.string(name ++ ".ink", ink, if (m) |v| v.ink else "missing");
}

fn icon(
    r: *a.Report,
    ctx: *const a.Context,
    comptime name: []const u8,
    x: f32,
    y: f32,
    ink: []const u8,
) void {
    const m = mark(ctx, name, true);
    r.draw_rect(name ++ ".icon", a.box(x, y, 14, 14), if (m) |v| v.rect else null);
    r.string(name ++ ".ink", ink, if (m) |v| v.ink else "missing");
}

// The interaction needs the disclosure direction, not the artwork family checked above.
fn project_folded(ctx: *const a.Context) ?bool {
    const header = a.bounds(ctx, "project_0") orelse return null;
    for (ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none or !header.contains(c.box.center())) continue;
        const name = @tagName(ctx.data.items[@backingInt(c.data)].icon);
        if (std.mem.eql(u8, name, "oct_chevron_right") or std.mem.eql(u8, name, "chevron_right")) {
            return true;
        }
        if (std.mem.eql(u8, name, "oct_chevron_down") or std.mem.eql(u8, name, "chevron_down")) {
            return false;
        }
    }
    return null;
}

fn current_visible(ctx: *const a.Context) bool {
    const row = a.bounds(ctx, "session_0") orelse return false;
    const label = mark(ctx, title, false) orelse return false;
    return row.contains(label.rect.center());
}

fn click(d: *a.Driver, app: *a.App, ctx: *a.Context, x: f32, y: f32) !void {
    try d.script.click(.{ .x = x, .y = y });
    _ = try d.settle(ctx, app);
}

pub fn run(r: *a.Report, d: *a.Driver, app: *a.App, ctx: *a.Context) !void {
    r.rect("sidebar", a.box(2, 34, 256, 864), a.bounds(ctx, "sidebar"), 0);
    r.rect("search.hit", a.box(10, 34, 138, 32), a.bounds(ctx, "side_search"), 0);
    r.rect("eye.hit", a.box(150, 34, 32, 32), a.bounds(ctx, "side_active_only"), 0);
    r.rect("folder.hit", a.box(184, 34, 32, 32), a.bounds(ctx, "side_open_folder"), 0);
    r.rect("compose.hit", a.box(218, 34, 32, 32), a.bounds(ctx, "side_new_session"), 0);
    r.rect("gear.hit", a.box(10, 860, 32, 32), a.bounds(ctx, "side_settings"), 0);
    caption(r, ctx, "search", "Search", a.box(42, 39, 45, 22), "ui", "muted");
    icon(r, ctx, "oct_search", 19, 43, "muted");
    icon(r, ctx, "eye", 159, 43, "muted");
    icon(r, ctx, "folder_plus", 193, 43, "muted");
    icon(r, ctx, "square_pen", 227, 43, "muted");
    caption(r, ctx, "project", "repo", a.box(50, 77, 31, 22), "bold", "strong");
    caption(r, ctx, "branch", "feat", a.box(90, 79, 22, 18), "small", "faint");
    icon(r, ctx, "oct_folder", 25, 81, "muted");
    icon(r, ctx, "oct_chevron_down", 223, 81, "faint");
    caption(r, ctx, "session", title, a.box(58, 108, 132, 22), "medium", "strong");
    caption(r, ctx, "age", "now", a.box(214, 110, 24, 18), "small", "faint");
    icon(r, ctx, "pyramid", 33, 112, "focus");
    icon(r, ctx, "oct_gear", 19, 869, "muted");
    r.rect("project.row", a.box(14, 72, 232, 32), a.bounds(ctx, "project_0"), 0);
    const row = a.bounds(ctx, "session_0");
    r.rect("session.row", a.box(14, 104, 232, 30), row, 0);
    const surfaces = @import("surfaces.zig");
    const gpa = std.testing.allocator;
    var frame = try d.inner.capture(gpa);
    defer frame.deinit(gpa);
    const card = [4]usize{ 20, 144, 500, 276 };
    r.flag("card.top-r8", surfaces.corners(frame, card, 8, false, false));
    r.flag("card.bottom-r8", surfaces.corners(frame, card, 8, true, false));
    r.flag("card.square-join", surfaces.card_join(frame));
    r.flag("project.rest-clear", surfaces.unfilled(ctx, "project_0"));
    var radius: ?f32 = null;
    var fill: []const u8 = "missing";
    if (row) |b| for (ctx.commands.items) |c| {
        if (c.z != 0 or
            c.kind != .rectangle or c.kind.rectangle.color.a == 0 or !std.meta.eql(c.box, b))
        {
            continue;
        }
        fill = if (c.data != .none)
            @tagName(ctx.data.items[@backingInt(c.data)].color)
        else
            "untagged";
        radius = surfaces.lower_radius(c.kind.rectangle);
    };
    r.string("session.fill", "selection", fill);
    r.number("session.radius", 6, radius, 0);

    try d.script.press_key(.escape, .{});
    _ = try d.settle(ctx, app);
    if (a.bounds(ctx, "project_0") != null) {
        try d.script.move_to(ctx, "project_0");
        _ = try d.settle(ctx, app);
    }
    const project = a.bounds(ctx, "project_0");
    r.number("project.hover-r8", 8, if (project) |b| surfaces.radius(ctx, b, .lower) else null, 0);
    const open = project_folded(ctx) == false;
    const visible = current_visible(ctx);
    try click(d, app, ctx, 55, 88);
    const folded = open and project_folded(ctx) == true;
    r.flag("project.click-folds", folded);
    if (folded) {
        r.flag("project.fold-keeps-current", visible and current_visible(ctx));
        try click(d, app, ctx, 55, 88);
        r.flag("project.click-unfolds", project_folded(ctx) == false);
    }
    const all = !app.side.active_only;
    try click(d, app, ctx, 166, 50);
    r.flag("eye.click-filters", all and app.side.active_only);
    if (all and app.side.active_only) {
        r.flag("eye.filtered-icon", mark(ctx, "eye_off", true) != null);
        try click(d, app, ctx, 166, 50);
        r.flag("eye.click-restores", !app.side.active_only);
    }
    // The gear opens the settings window, not the settings navigation in the palette.
    const closed = !app.settings_window.shown;
    try click(d, app, ctx, 26, 876);
    r.flag("gear.click-settings", closed and app.settings_window.shown and !app.palette.shown);
}
