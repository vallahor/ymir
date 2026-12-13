//! A tagged box locates a control. Only the final SDL pixels establish its shape.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const wire = @import("ymir_client").wire;

const App = ymir_app.App;
const Context = ymui.Context;
const Driver = ymui.testing.Driver(gui.window.Renderer);
const Rect = ymui.metrics.Rect;
const Image = gui.png.Image;
const Color = [4]u8;
const expect = std.testing.expect;
const gpa = std.testing.allocator;
const DENSITY = 2;

fn box(ctx: *Context, tag: []const u8) !Rect {
    return ctx.box_of(ctx.find_tag(tag) orelse return error.MissingTag) orelse error.MissingBox;
}

fn caption(ctx: *Context, tab: Rect, label: []const u8) !Rect {
    for (ctx.commands.items) |c| {
        if (c.kind == .text and tab.contains(c.box.center()) and
            std.mem.eql(u8, ctx.event_text(c.kind.text.text), label)) return c.box;
    }
    return error.MissingTabCaption;
}

fn sample(image: Image, x: f32, y: f32) Color {
    return image.pixel(@intFromFloat(x * DENSITY), @intFromFloat(y * DENSITY)).*;
}

fn expect_pixel(image: Image, x: f32, y: f32, color: Color) !void {
    const actual = sample(image, x, y);
    if (!std.mem.eql(u8, &actual, &color)) {
        std.debug.print("tab pixel at ({d}, {d}): expected {any}, got {any}\n", .{
            x, y, color, actual,
        });
        return error.TestExpectedEqual;
    }
}

/// Find foreground ink without choosing a pixel on an antialiased glyph edge.
fn expect_ink(image: Image, rect: Rect, ground: Color) !void {
    const left: usize = @intFromFloat(@ceil(rect.x * DENSITY));
    const top: usize = @intFromFloat(@ceil(rect.y * DENSITY));
    const right: usize = @intFromFloat((rect.x + rect.width) * DENSITY);
    const bottom: usize = @intFromFloat((rect.y + rect.height) * DENSITY);
    try expect(right > left and bottom > top);
    var pixels: usize = 0;
    for (top..bottom) |y| for (left..right) |x| {
        const pixel = image.pixel(@intCast(x), @intCast(y));
        if (!std.mem.eql(u8, pixel, &ground)) pixels += 1;
    };
    try expect(pixels >= DENSITY * DENSITY);
}

fn expect_no_ink(image: Image, rect: Rect, ground: Color) !void {
    const left: usize = @intFromFloat(@ceil(rect.x * DENSITY));
    const top: usize = @intFromFloat(@ceil(rect.y * DENSITY));
    const right: usize = @intFromFloat((rect.x + rect.width) * DENSITY);
    const bottom: usize = @intFromFloat((rect.y + rect.height) * DENSITY);
    for (top..bottom) |y| for (left..right) |x| {
        try expect(std.mem.eql(u8, image.pixel(@intCast(x), @intCast(y)), &ground));
    };
}

/// Check the circular profile, not just the extreme corner. Only the one-device-pixel
/// antialiasing band can mix the two colors. Use doubled pixel centers for the distance.
fn expect_radius(image: Image, x: f32, y: f32, points: u32, strip: Color, fill: Color) !void {
    const r = points * DENSITY;
    const col: u32 = @intFromFloat(@round(x * DENSITY));
    const row: u32 = @intFromFloat(@round(y * DENSITY));
    const inner = (2 * r - 1) * (2 * r - 1);
    const outer = (2 * r + 1) * (2 * r + 1);
    for (0..r) |dy| for (0..r) |dx| {
        const i: u32 = @intCast(dx);
        const j: u32 = @intCast(dy);
        const rx = 2 * (r - i) - 1;
        const ry = 2 * (r - j) - 1;
        const d2 = rx * rx + ry * ry;
        const px = image.pixel(col + i, row + j).*;
        if (d2 >= outer) try std.testing.expectEqual(strip, px);
        if (d2 <= inner) try std.testing.expectEqual(fill, px);
    };
}

/// Font measurement only: this frame needs no window, atlas or SDL initialization.
const StatusMeasure = struct {
    fonts: gui.font.Fonts,
    scale: gui.paint.Scale,

    pub fn measure_text(
        m: *StatusMeasure,
        role: ymui.metrics.TextRole,
        bytes: []const u8,
    ) ymui.metrics.Size {
        return gui.paint.measure(&m.fonts, role, bytes, m.scale);
    }

    pub fn measure_label(
        m: *StatusMeasure,
        kind: ymui.metrics.LabelType,
        bytes: []const u8,
    ) ymui.metrics.Size {
        return gui.paint.measure_label(&m.fonts, kind, bytes, m.scale);
    }

    pub fn cap_ink(
        m: *StatusMeasure,
        kind: ymui.metrics.LabelType,
        slot: Rect,
    ) ?ymui.context.InkBand {
        return gui.paint.cap_ink(&m.fonts, kind, slot, m.scale);
    }
};

test "status ink: the timeline ends one painted cap gap above the status" {
    const size: ymui.metrics.Size = .{ .width = 490, .height = 601 };
    var m: StatusMeasure = .{ .fonts = try .init(), .scale = .{ .logical = size, .density = 1 } };
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("cap");
    app.status.cost = 1.37;
    app.timeline.turn_status = .running;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const events: ymui.EventList = .empty;
    for ([_]f32{ 1, 2 }) |density| {
        var metrics = ymui.Metrics.pixels(size, 1);
        metrics.density = density;
        m.scale.density = density;
        try ymui.context.begin(ctx, .{ .metrics = metrics, .events = &events, .measure = .of(&m) });
        try app.run(ctx);
        const frame = try ymui.context.end(ctx);
        const row = try box(ctx, "status");
        const field = try caption(ctx, row, "$1.37");
        const ink = m.cap_ink(.{ .role = .small }, field).?;
        const prompt = try box(ctx, "prompt_card");
        const timeline = try box(ctx, "timeline");
        for (frame.commands) |cmd| {
            if (cmd.kind == .scissor_start and std.meta.eql(cmd.box, timeline)) break;
        } else return error.MissingTimelineClip;
        const gap = prompt.y - (field.y + ink.bottom);
        try expect(gap > 0);
        const above = field.y + ink.top - timeline.y - timeline.height;
        try std.testing.expectApproxEqAbs(gap, above, 0.01);
    }
}

const State = enum { active, hover, idle };

fn check_tab(ctx: *Context, image: Image, tab: Rect, state: State, first: bool) !Color {
    const x = tab.x;
    const y = tab.y;
    const right = x + tab.width;
    const bottom = y + tab.height;
    const mid = tab.center().x;
    const strip = try box(ctx, "center_tabs");
    const ground = sample(image, strip.x + strip.width - 10, strip.y + 1);
    const panel = ctx.options.theme.rgba(.tab_active);
    const active = Color{ panel.r, panel.g, panel.b, panel.a };
    const inset: f32 = 0.75; // 1.5 device pixels: inside the box, outside the rounded corner.
    // An active Main tab over an empty timeline paints an accent line on its bottom edge.
    const accent = ctx.options.theme.rgba(.accent);
    const line = if (ctx.find_tag("active_tab_line")) |_| try box(ctx, "active_tab_line") else null;
    const edge = if (line != null and tab.contains(line.?.center()))
        Color{ accent.r, accent.g, accent.b, accent.a }
    else
        active;
    try std.testing.expectApproxEqAbs(@as(f32, 30), tab.height, 0.01);
    switch (state) {
        // reference: src/gui/app_tabs.odin:285 (the tab runs TAB_STRIP_H - TAB_TOP = 30 pt
        // down to the strip bottom), :288 (panel_color fill, radius TAB_R 6 on the top
        // corners, square bottom) and :466-538 (tab_feet_draw: the feet join the card).
        .active => {
            // Targino: the tab takes the content pane fill (user decision 12-02).
            const pane = ctx.options.theme.rgba(ctx.options.theme.panel_fill);
            try std.testing.expectEqual(Color{ pane.r, pane.g, pane.b, pane.a }, active);
            try expect_radius(image, x, y, 6, ground, active);
            try expect_pixel(image, mid, y + inset, active);
            for ([_]f32{ x + inset, right - inset }) |side| {
                try expect_pixel(image, side, y + inset, ground);
                try expect_pixel(image, side, y + 6, active);
                try expect_pixel(image, side, bottom - inset, edge);
            }
            // A concave 5 pt foot: panel below the arc, strip above it. A square
            // extension paints both probes; a plain round rectangle paints neither.
            try expect_pixel(image, right + inset, bottom - inset, active);
            try expect_pixel(image, right + 3, bottom - 2, ground);
            if (first) {
                try std.testing.expectApproxEqAbs(strip.x, x, 0.01);
                try expect_pixel(image, x + inset, bottom + 1, active);
            } else {
                try expect_pixel(image, x - inset, bottom - inset, active);
                try expect_pixel(image, x - 3, bottom - 2, ground);
            }
            return active;
        },
        .hover, .idle => {
            const fill = sample(image, mid, y + 3);
            if (state == .hover) {
                const hover = ctx.options.theme.rgba(.hover);
                try std.testing.expectEqual(Color{ hover.r, hover.g, hover.b, hover.a }, fill);
                try expect(!std.mem.eql(u8, &fill, &ground));
                try expect(!std.mem.eql(u8, &fill, &active));
            } else try std.testing.expectEqual(ground, fill);
            const top = y + 2;
            if (state == .hover) try expect_radius(image, x, top, 5, ground, fill);
            const end = top + 25;
            try expect_pixel(image, mid, top - inset, ground);
            try expect_pixel(image, mid, top + inset, fill);
            try expect_pixel(image, mid, end - inset, fill);
            try expect_pixel(image, mid, end + inset, ground);
            for ([_]f32{ x + inset, right - inset }) |side| {
                try expect_pixel(image, side, top + inset, ground);
                try expect_pixel(image, side, top + 5, fill);
                try expect_pixel(image, side, end - 5, fill);
                try expect_pixel(image, side, end - inset, ground);
            }
            return fill;
        },
    }
}

fn check_frame(driver: *Driver, ctx: *Context, app: *App, main: State, subagent: State) !void {
    _ = try driver.settle(ctx, app);
    var image = try driver.inner.capture(gpa);
    defer image.deinit(gpa);
    const m = try box(ctx, "main_tab");
    const w = try box(ctx, "subagent_tab_0");
    const main_fill = try check_tab(ctx, image, m, main, true);
    try expect_ink(image, try caption(ctx, m, "Main"), main_fill);
    const subagent_fill = try check_tab(ctx, image, w, subagent, false);
    const label = try caption(ctx, w, app.subagent_label(0));
    const close = try box(ctx, "subagent_close");
    try expect(w.contains(close.center()) and label.x + label.width <= close.x);
    try expect_ink(image, label, subagent_fill);
    try expect_ink(image, close, subagent_fill);
    // A plain subagent shows its role icon, the diamond, before the caption (lesson 205, user
    // decision 2026-12-04); a pinned tab also shows its pin there. Stay inside the straight
    // sides and middle height, so the tab edge or its foot cannot supply ink.
    const lead = w.x + 6;
    try expect(label.x > lead + 2);
    try expect_ink(
        image,
        .{ .x = lead, .y = w.center().y - 6, .width = label.x - lead - 2, .height = 12 },
        subagent_fill,
    );
}

fn toggle_pin(driver: *Driver, ctx: *Context, app: *App) !void {
    const at = (try box(ctx, "subagent_tab_0")).center();
    inline for (.{ .press, .release }) |action| {
        try driver.script.push(.{
            .mouse = .{ .button = .right, .action = action, .position = at },
        });
    }
    _ = try driver.settle(ctx, app);
    try driver.script.click_tag(ctx, "subagent_pin");
    _ = try driver.settle(ctx, app);
}

test "app paint: a menu with Shadows off leaves no pixels outside its border" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_1");
    app.focus = .timeline;
    var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
    try driver.inner.init(gpa, std.testing.io, .{
        .width = 1280,
        .height = 800,
        .density = DENSITY,
        .target = .offscreen,
    });
    defer driver.inner.deinit();
    defer driver.script.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    _ = try driver.settle(ctx, &app);

    try driver.script.click_tag(ctx, "status_more");
    _ = try driver.settle(ctx, &app);
    const border = gui.paint.pixel_rect(try box(ctx, "status_more_menu"), DENSITY);
    var on = try driver.inner.capture(gpa);
    defer on.deinit(gpa);
    app.shadows = false;
    _ = try driver.settle(ctx, &app);
    var off = try driver.inner.capture(gpa);
    defer off.deinit(gpa);

    // Leave the pointer over the opener in all three frames.
    try driver.script.click_tag(ctx, "status_more");
    _ = try driver.settle(ctx, &app);
    try expect(ctx.find_tag("status_more_menu") == null);
    var baseline = try driver.inner.capture(gpa);
    defer baseline.deinit(gpa);

    const margin = 20 * DENSITY;
    var outside_on: u32 = 0;
    var inside_off: u32 = 0;
    for (@intCast(border.y - margin)..@intCast(border.y + border.height + margin)) |y| {
        for (@intCast(border.x - margin)..@intCast(border.x + border.width + margin)) |x| {
            const px: i32 = @intCast(x);
            const py: i32 = @intCast(y);
            const ground = baseline.pixel(@intCast(x), @intCast(y)).*;
            const plain = off.pixel(@intCast(x), @intCast(y)).*;
            const shaded = on.pixel(@intCast(x), @intCast(y)).*;
            if (px >= border.x and px < border.x + border.width and
                py >= border.y and py < border.y + border.height)
            {
                if (!std.meta.eql(ground, plain)) inside_off += 1;
            } else {
                if (!std.meta.eql(ground, shaded)) outside_on += 1;
                try std.testing.expectEqual(ground, plain);
            }
        }
    }
    try expect(outside_on > 0);
    try expect(inside_off > 0);
}

fn expect_centered_caption(
    driver: *Driver,
    ctx: *Context,
    tag: []const u8,
    text: []const u8,
    density: f32,
    cap_prefix: ?[]const u8,
) !void {
    const row = try box(ctx, tag);
    const label = try caption(ctx, row, text);
    var image = try driver.inner.capture(gpa);
    defer image.deinit(gpa);
    const fill = gui.paint.pixel_rect(row, density);
    const text_box = gui.paint.pixel_rect(label, density);
    const top: u32 = @intCast(fill.y);
    const end: u32 = @intCast(fill.y + fill.height);
    const background = image.pixel(@intCast(fill.x + @divTrunc(fill.width, 2)), top).*;
    const left: u32 = @intCast(text_box.x);
    const width = if (cap_prefix) |prefix|
        driver.inner.measure_text(.ui, prefix).width
    else
        label.width;
    const right: u32 = @intFromFloat(@floor((label.x + width) * density));
    var first = end;
    var last = top;
    for (top..end) |y| {
        for (left..right) |x| {
            if (std.meta.eql(image.pixel(@intCast(x), @intCast(y)).*, background)) continue;
            first = @min(first, @as(u32, @intCast(y)));
            last = @max(last, @as(u32, @intCast(y)));
        }
    }
    try expect(first > top and first <= last);
    try expect(last < end - 1);
    if (cap_prefix != null) {
        const band = driver.inner.cap_ink(.{ .role = .ui }, label) orelse
            return error.MissingCapBand;
        const cap_top = @ceil((label.y + band.top) * density);
        const baseline = @round((label.y + band.bottom) * density);
        // The raster can extend beyond the font's capital band at the antialiased edge.
        try expect(@as(f32, @floatFromInt(first)) < baseline);
        try expect(@as(f32, @floatFromInt(last + 1)) > cap_top);
        try std.testing.expectApproxEqAbs(
            cap_top - @as(f32, @floatFromInt(top)),
            @as(f32, @floatFromInt(end)) - baseline,
            1,
        );
        return;
    }
    try std.testing.expectApproxEqAbs(
        @as(f32, @floatFromInt(first - top)),
        @as(f32, @floatFromInt(end - 1 - last)),
        1,
    );
}

test "palette paint: search opens under the tabs and close and session rows receive input" {
    for ([_]u8{ 1, 2 }) |density| {
        var app: App = .init(gpa);
        defer app.deinit();
        app.set_project("Workshop");
        try app.set_sessions(&.{
            .{ .id = "s_a", .title = "Build a shelf", .status = .idle, .last_active = "" },
            .{ .id = "s_b", .title = "Paint a shelf", .status = .idle, .last_active = "" },
        });
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1400,
            .height = 900,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        app.palette.open_command();
        _ = try driver.settle(ctx, &app);
        const palette = try box(ctx, "palette");
        const search = try box(ctx, "palette_filter");
        const close = try box(ctx, "palette_close");
        try std.testing.expectEqual(72, palette.y);
        try std.testing.expectEqual(560, palette.width);
        try std.testing.expectEqual(20, close.height);
        const selected = try box(ctx, "palette_selected");
        try std.testing.expectEqual(28, selected.height);
        try std.testing.expectEqual(4, selected.x - palette.x);
        // The results scroll here: the rows end before the scrollbar's gutter.
        try expect(ctx.find_tag("vbar_thumb") != null);
        const gutter = ymui.scroll.VerticalBar.gutter_width(ctx);
        try std.testing.expectEqual(
            4 + gutter,
            palette.x + palette.width - selected.x - selected.width,
        );
        try expect(search.x + search.width < close.x);
        _ = try caption(ctx, search, "Search sessions (title or project) and actions");
        _ = try caption(ctx, palette, "Recent");
        _ = try caption(ctx, palette, "Actions");
        const scale: f32 = @floatFromInt(density);
        const tag = "palette_selected";
        try expect_centered_caption(&driver, ctx, tag, "Build a shelf", scale, "B");
        try std.testing.expectError(error.MissingTabCaption, caption(ctx, palette, "⌘K"));
        const hint = "type to filter · ↑↓ · Enter run · Esc close";
        try std.testing.expectError(error.MissingTabCaption, caption(ctx, palette, hint));
        try driver.script.click_tag(ctx, "palette_close");
        _ = try driver.settle(ctx, &app);
        try expect(ctx.find_tag("palette") == null);
        try expect(app.intent == .none);

        app.palette.open_command();
        _ = try driver.settle(ctx, &app);
        try driver.script.write_text("Workshop");
        _ = try driver.settle(ctx, &app);
        _ = try caption(ctx, try box(ctx, "palette"), "Sessions");
        try driver.script.press_key(.down, .{});
        try driver.script.press_key(.enter, .{});
        _ = try driver.settle(ctx, &app);
        try expect(ctx.find_tag("palette") == null);
        try expect(app.intent == .open);
        try std.testing.expectEqual(@as(u32, 1), app.intent.open);
    }
}

// no reference test: git grep -n -e status_more -e skills_menu a0301b53d -- 'src/gui/*_test.odin'
// (none).
test "palette paint: Skills action and submenu center their ink at both densities" {
    for ([_]u8{ 1, 2 }) |density| {
        const scale: f32 = @floatFromInt(density);
        var app: App = .init(gpa);
        defer app.deinit();
        // A session: before one, the start view fills the tab and the status row is not drawn.
        try app.set_current("s_1");
        app.palette.skill_rows = false;
        app.skills.removable = true;
        try app.palette.fill(gpa, .{ .skills = &.{
            .{ .name = "Pdf" },
            .{ .name = "Lint", .on = true },
        } }, .{}, &.{});
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1400,
            .height = 900,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        _ = try driver.settle(ctx, &app);
        app.palette.open_command();
        _ = try driver.settle(ctx, &app);
        try driver.script.write_text("skills");
        _ = try driver.settle(ctx, &app);
        _ = try caption(ctx, try box(ctx, "palette_selected"), "Skills");
        try driver.script.click_tag(ctx, "palette_selected");
        _ = try driver.settle(ctx, &app);
        try expect(ctx.find_tag("status_skills") == null);
        _ = try box(ctx, "status_more_skills");
        const bar = try box(ctx, "status_more_menu");
        const skills = try box(ctx, "skills");
        try expect(ctx.find_tag("palette") == null);
        try std.testing.expectEqual(bar.y - 4, skills.y + skills.height);
        try driver.script.click_tag(ctx, "skill_remove");
        _ = try driver.settle(ctx, &app);
        try expect(app.take_intent() == .remove_skill);
        try expect(app.skills.shown);
        try driver.script.press_key(.down, .{});
        try driver.script.press_key(.right, .{});
        _ = try driver.settle(ctx, &app);
        const sub = try box(ctx, "skills_sub");
        try expect(sub.x + sub.width <= skills.x or sub.x >= skills.x + skills.width);
        try expect_centered_caption(&driver, ctx, "skill_selected", "Pdf", scale, "P");
        try driver.script.click_tag(ctx, "skill_inject");
        _ = try driver.settle(ctx, &app);
        try expect(app.take_intent() == .inject_skill);
        try expect(app.skills.shown);
        try driver.script.click_tag(ctx, "skill_selected");
        _ = try driver.settle(ctx, &app);
        try expect(!app.skills.shown);
        try std.testing.expectEqualStrings("/skill:Pdf ", app.composer.text());
        try driver.script.click_tag(ctx, "status_more");
        _ = try driver.settle(ctx, &app);
        try expect(ctx.find_tag("skills") == null);
        try driver.script.click_tag(ctx, "status_more_skills");
        _ = try driver.settle(ctx, &app);
        try expect(ctx.find_tag("skills") != null);
        try driver.script.click_tag(ctx, "status_more_skills");
        _ = try driver.settle(ctx, &app);
        try expect(ctx.find_tag("skills") == null);
        try driver.script.press_key(.escape, .{});
        _ = try driver.settle(ctx, &app);
        app.status_format.restore("{skills} {fill} {more}");
        _ = try driver.settle(ctx, &app);
        _ = try box(ctx, "status_skills");
        try driver.script.click_tag(ctx, "status_skills");
        _ = try driver.settle(ctx, &app);
        try expect(ctx.find_tag("skills") != null);
        try expect(ctx.find_tag("status_more_menu") == null);
    }
}

/// The device rows of `area` that hold any pixel other than `ground`.
fn ink_rows(image: Image, area: gui.paint.PixelRect, ground: Color) ![2]i32 {
    var first: i32 = area.y + area.height;
    var last: i32 = area.y - 1;
    var y = area.y;
    while (y < area.y + area.height) : (y += 1) {
        var x = area.x;
        while (x < area.x + area.width) : (x += 1) {
            if (std.mem.eql(u8, &pixel_at(image, x, y), &ground)) continue;
            first = @min(first, y);
            last = @max(last, y);
        }
    }
    try expect(first <= last);
    return .{ first, last };
}

/// The box of the first icon `icon` inside `row`.
fn icon_in(ctx: *Context, row: Rect, icon: ymui.command.Icon) !Rect {
    for (ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none) continue;
        const data = ctx.data.items[@backingInt(c.data)];
        if (data.icon == icon and row.contains(c.box.center())) return c.box;
    }
    return error.MissingIcon;
}

// no reference test: lesson 205 (sidebar-role-icons), user decision 2026-12-04: the role
// icon sits on the name line; its ink centers on the title's capitals (the reference's
// subagent arrow does so: src/gui/app_sidebar.odin:599-612), not on the two-line row.
test "sidebar paint: the role icon ink centers on the title's capitals at both densities" {
    for ([_]u8{ 1, 2 }) |density| {
        const scale: f32 = @floatFromInt(density);
        var app: App = .init(gpa);
        defer app.deinit();
        try app.set_sessions(&.{.{ .id = "root", .status = .idle }});
        try app.set_current("root");
        try app.subagents.update(.{ .session = "child", .state = "failed" });
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1400,
            .height = 900,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        _ = try driver.settle(ctx, &app);
        const row = try box(ctx, "child_0_0");
        const tile = gui.paint.pixel_rect(try icon_in(ctx, row, .square), scale);
        const title = gui.paint.pixel_rect(try caption(ctx, row, "Unnamed subagent"), scale);
        var image = try driver.inner.capture(gpa);
        defer image.deinit(gpa);
        const ground = pixel_at(image, tile.x - 2, gui.paint.pixel_rect(row, scale).y + 1);
        const icon_rows = try ink_rows(image, tile, ground);
        // The "U" of "Unnamed": a capital with no descender, the title's first 4 px.
        const capital: gui.paint.PixelRect = .{
            .x = title.x,
            .y = title.y,
            .width = @intFromFloat(4 * scale),
            .height = title.height,
        };
        const cap_rows = try ink_rows(image, capital, ground);
        const icon_middle = @as(f32, @floatFromInt(icon_rows[0] + icon_rows[1] + 1)) / 2;
        const cap_middle = @as(f32, @floatFromInt(cap_rows[0] + cap_rows[1] + 1)) / 2;
        // Icons snap to whole device pixels: the nearest realizable center.
        try std.testing.expectApproxEqAbs(cap_middle, icon_middle, 0.5);
        const row_middle = (row.y + row.height / 2) * scale;
        try expect(@abs(row_middle - icon_middle) > 4 * scale);
    }
}

/// From (x, y), steps by (dx, dy) over the pixels of `line`, then expects icon ink: a pixel
/// that is neither the line nor the ground. The line touches the drawing with no gap.
fn expect_line_meets_ink(
    image: Image,
    start_x: i32,
    start_y: i32,
    dx: i32,
    dy: i32,
    line: Color,
    ground: Color,
) !void {
    var x = start_x;
    var y = start_y;
    try std.testing.expectEqual(line, pixel_at(image, x, y));
    var steps: u32 = 0;
    while (std.mem.eql(u8, &pixel_at(image, x, y), &line)) : (steps += 1) {
        if (steps == 200) return error.LineWithoutEnd;
        x += dx;
        y += dy;
    }
    const end = pixel_at(image, x, y);
    if (std.mem.eql(u8, &end, &ground)) {
        std.debug.print("tree line ends at ({d}, {d}) on the ground\n", .{ x, y });
        return error.LineGap;
    }
}

const IconInkBounds = struct { left: i32, right: i32, top: i32, bottom: i32 };

/// Tight device-pixel bounding box of icon ink inside `area` (pixels that are neither `line`
/// nor `ground`).
fn icon_ink_bounds(
    image: Image,
    area: gui.paint.PixelRect,
    line: Color,
    ground: Color,
) !IconInkBounds {
    var left: i32 = std.math.maxInt(i32);
    var right: i32 = std.math.minInt(i32);
    var top: i32 = std.math.maxInt(i32);
    var bottom: i32 = std.math.minInt(i32);
    var y = area.y;
    while (y < area.y + area.height) : (y += 1) {
        var x = area.x;
        while (x < area.x + area.width) : (x += 1) {
            const c = pixel_at(image, x, y);
            if (std.mem.eql(u8, &c, &ground) or std.mem.eql(u8, &c, &line)) continue;
            if (x < left) left = x;
            if (x > right) right = x;
            if (y < top) top = y;
            if (y > bottom) bottom = y;
        }
    }
    if (left > right or top > bottom) return error.NoIconInk;
    return .{ .left = left, .right = right, .top = top, .bottom = bottom };
}

/// For notched glyphs like `layers_2` whose middle row sits between two protruding left wings,
/// verifies the horizontal branch stops cleanly at the glyph's outer left ink edge (no stab
/// inside the notch and no detached gap).
fn expect_line_meets_outer_left(
    image: Image,
    start_x: i32,
    y: i32,
    area: gui.paint.PixelRect,
    line: Color,
    ground: Color,
) !void {
    var x = start_x;
    try std.testing.expectEqual(line, pixel_at(image, x, y));
    var steps: u32 = 0;
    while (std.mem.eql(u8, &pixel_at(image, x, y), &line)) : (steps += 1) {
        if (steps == 200) return error.LineWithoutEnd;
        x += 1;
    }
    const bounds = try icon_ink_bounds(image, area, line, ground);
    try std.testing.expect(@abs(x - bounds.left) <= 1);
}
// no reference test: lesson 205 (sidebar-role-icons), user decision 2026-12-04: icon tree
// lines go to the icon's drawing and leave from it ("devem ir ate o desenho do icon e sair
// dele tambem"); the reference draws no lines.
test "sidebar paint: tree lines touch the icon ink at both densities" {
    for ([_]u8{ 1, 2 }) |density| {
        const scale: f32 = @floatFromInt(density);
        var app: App = .init(gpa);
        defer app.deinit();
        app.subagents_cleanup_s = -1;
        try app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .running }});
        try app.set_current("root");
        try expect(!app.load_subagents(&.{
            .{ .session = "lead", .state = "running", .parent_id = "sup:root" },
            .{ .session = "sub", .state = "failed", .parent_id = "lead", .depth = 1 },
            .{ .session = "sub_two", .state = "done", .parent_id = "lead", .depth = 1 },
        }));
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1400,
            .height = 900,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        _ = try driver.settle(ctx, &app);
        var image = try driver.inner.capture(gpa);
        defer image.deinit(gpa);
        const line = rgba_color(ctx.options.theme.rgba(.faint));
        const session = gui.paint.pixel_rect(try box(ctx, "session_0"), scale);
        const lead_box = try box(ctx, "child_0_0");
        const lead = gui.paint.pixel_rect(lead_box, scale);
        const session_box = try box(ctx, "session_0");
        const pyramid = gui.paint.pixel_rect(try icon_in(ctx, session_box, .pyramid), scale);
        const square = gui.paint.pixel_rect(try icon_in(ctx, lead_box, .square), scale);
        const ground = pixel_at(image, lead.x + 1, lead.y + 1);
        // The pyramid's line, from the session row's bottom up into the pyramid.
        const trunk = column_of(image, pyramid, session.y + session.height - 1, line) orelse
            return error.MissingTrunk;
        const session_ground = pixel_at(image, session.x + 1, session.y + session.height - 1);
        const session_bottom = session.y + session.height - 1;
        try expect_line_meets_ink(image, trunk, session_bottom, 0, -1, line, session_ground);
        // The trunk goes on into the lead's row, then the elbow runs right into the square.
        try std.testing.expectEqual(line, pixel_at(image, trunk, lead.y));
        var elbow_rows: u32 = 0;
        var y = lead.y;
        while (y < lead.y + lead.height) : (y += 1) {
            if (!std.mem.eql(u8, &pixel_at(image, square.x - 1, y), &line)) continue;
            elbow_rows += 1;
            try expect_line_meets_ink(image, square.x - 1, y, 1, 0, line, ground);
        }
        try std.testing.expectEqual(density, elbow_rows);
        // The lead's line to its children leaves the square's bottom.
        const down = column_of(image, square, lead.y + lead.height - 1, line) orelse
            return error.MissingChildLine;
        try expect_line_meets_ink(image, down, lead.y + lead.height - 1, 0, -1, line, ground);
    }
}

test "sidebar paint: workflow layers_2 row connects tree tick and child trunk at both densities" {
    for ([_]u8{ 1, 2 }) |density| {
        const scale: f32 = @floatFromInt(density);
        var app: App = .init(gpa);
        defer app.deinit();
        app.subagents_cleanup_s = -1;
        try app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .running }});
        try app.set_current("root");
        try expect(!app.load_subagents(&.{
            .{ .session = "wf", .state = "running", .role = "workflow", .parent_id = "sup:root" },
            .{
                .session = "sub",
                .state = "running",
                .role = "subagent",
                .parent_id = "wf",
                .depth = 1,
            },
        }));
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1400,
            .height = 900,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        _ = try driver.settle(ctx, &app);
        var image = try driver.inner.capture(gpa);
        defer image.deinit(gpa);
        const line = rgba_color(ctx.options.theme.rgba(.faint));
        const wf_box = try box(ctx, "child_0_0");
        const wf = gui.paint.pixel_rect(wf_box, scale);
        const layers = gui.paint.pixel_rect(try icon_in(ctx, wf_box, .layers_2), scale);
        const ground = pixel_at(image, wf.x + 1, wf.y + 1);
        var elbow_rows: u32 = 0;
        var y = wf.y;
        while (y < wf.y + wf.height) : (y += 1) {
            if (!std.mem.eql(u8, &pixel_at(image, layers.x - 1, y), &line)) continue;
            elbow_rows += 1;
            try expect_line_meets_outer_left(image, layers.x - 1, y, layers, line, ground);
        }
        const down = column_of(image, layers, wf.y + wf.height - 1, line) orelse
            return error.MissingChildLine;
        try expect_line_meets_ink(image, down, wf.y + wf.height - 1, 0, -1, line, ground);
    }
}

// no reference test: lesson 206 (sidebar-role-icons), user decisions 2026-12-04: icon tree
// with one child of each role under a session; the reference draws no lines.
test "sidebar paint: each role's child gets its icon, a tick into it and one indent" {
    const roles = [_]struct { role: []const u8, icon: ymui.command.Icon }{
        .{ .role = "orchestrator", .icon = .diamond },
        .{ .role = "workflow", .icon = .layers_2 },
        .{ .role = "subagent", .icon = .square },
        .{ .role = "reviewer", .icon = .circle },
        .{ .role = "oracle", .icon = .triangle },
    };
    for ([_]u8{ 1, 2 }) |density| {
        const scale: f32 = @floatFromInt(density);
        var app: App = .init(gpa);
        defer app.deinit();
        app.subagents_cleanup_s = -1;
        try app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .running }});
        try app.set_current("root");
        try expect(!app.load_subagents(&.{
            .{
                .session = "w_sup",
                .state = "running",
                .role = "orchestrator",
                .parent_id = "sup:root",
            },
            .{
                .session = "w_wf",
                .state = "running",
                .role = "workflow",
                .parent_id = "sup:root",
            },
            .{
                .session = "w_plain",
                .state = "running",
                .role = "subagent",
                .parent_id = "sup:root",
            },
            .{
                .session = "w_review",
                .state = "done",
                .role = "reviewer",
                .parent_id = "sup:root",
            },
            .{
                .session = "w_oracle",
                .state = "running",
                .role = "oracle",
                .parent_id = "sup:root",
            },
        }));
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1400,
            .height = 900,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        _ = try driver.settle(ctx, &app);
        var image = try driver.inner.capture(gpa);
        defer image.deinit(gpa);
        const line = rgba_color(ctx.options.theme.rgba(.faint));
        const session_box = try box(ctx, "session_0");
        const session = gui.paint.pixel_rect(session_box, scale);
        const pyramid = gui.paint.pixel_rect(try icon_in(ctx, session_box, .pyramid), scale);
        // The line starts just under the pyramid: up from the session row's bottom it meets
        // the pyramid's ink.
        const trunk = column_of(image, pyramid, session.y + session.height - 1, line) orelse
            return error.MissingTrunk;
        const session_ground = pixel_at(image, session.x + 1, session.y + session.height - 1);
        const session_bottom = session.y + session.height - 1;
        try expect_line_meets_ink(image, trunk, session_bottom, 0, -1, line, session_ground);
        const trunk_middle = @as(f32, @floatFromInt(trunk)) + scale / 2;
        for (roles, 0..) |role, index| {
            var tag_buffer: [16]u8 = undefined;
            const tag = try std.mem.print(&tag_buffer, "child_0_{d}", .{index});
            const row_box = try box(ctx, tag);
            const row = gui.paint.pixel_rect(row_box, scale);
            // Each role its icon.
            const tile = gui.paint.pixel_rect(try icon_in(ctx, row_box, role.icon), scale);
            const ground = pixel_at(image, row.x + 1, row.y + 1);
            // The line comes down into each child's row.
            try std.testing.expectEqual(line, pixel_at(image, trunk, row.y));
            // One tick, one logical pixel thick, from the line into the icon's ink.
            var tick_rows: u32 = 0;
            var y = row.y;
            while (y < row.y + row.height) : (y += 1) {
                if (!std.mem.eql(u8, &pixel_at(image, tile.x - 1, y), &line)) continue;
                tick_rows += 1;
                if (role.icon == .layers_2) {
                    try expect_line_meets_outer_left(image, tile.x - 1, y, tile, line, ground);
                } else {
                    try expect_line_meets_ink(image, tile.x - 1, y, 1, 0, line, ground);
                }
            }
            const tile_middle = @as(f32, @floatFromInt(tile.x)) +
                @as(f32, @floatFromInt(tile.width)) / 2;
            try std.testing.expectApproxEqAbs(14 * scale, tile_middle - trunk_middle, 1);
            // The line runs on past every child but the last.
            const bottom = pixel_at(image, trunk, row.y + row.height - 1);
            try std.testing.expectEqual(index + 1 < roles.len, std.mem.eql(u8, &bottom, &line));
        }
    }
}

test "sidebar paint: tree connectors align across densities, ui_scale, and icon sizes" {
    const Case = struct { ui_scale: i32, sidebar_icon: i32 };
    const cases = [_]Case{
        .{ .ui_scale = 100, .sidebar_icon = 10 },
        .{ .ui_scale = 100, .sidebar_icon = 14 },
        .{ .ui_scale = 100, .sidebar_icon = 18 },
        .{ .ui_scale = 125, .sidebar_icon = 14 },
        .{ .ui_scale = 125, .sidebar_icon = 18 },
    };
    const child_icons = [_]ymui.command.Icon{ .square, .circle, .diamond };
    for ([_]u8{ 1, 2 }) |density| {
        const scale: f32 = @floatFromInt(density);
        for (cases) |tc| {
            var app: App = .init(gpa);
            defer app.deinit();
            app.subagents_cleanup_s = -1;
            app.spacing.sidebar_icon = tc.sidebar_icon;
            try app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .running }});
            try app.set_current("root");
            try expect(!app.load_subagents(&.{
                .{
                    .session = "wf",
                    .state = "running",
                    .role = "workflow",
                    .parent_id = "sup:root",
                },
                .{
                    .session = "c_sq",
                    .state = "running",
                    .role = "subagent",
                    .parent_id = "wf",
                    .depth = 1,
                },
                .{
                    .session = "c_ci",
                    .state = "done",
                    .role = "reviewer",
                    .parent_id = "wf",
                    .depth = 1,
                },
                .{
                    .session = "c_di",
                    .state = "running",
                    .role = "orchestrator",
                    .parent_id = "wf",
                    .depth = 1,
                },
            }));
            var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
            try driver.inner.init(gpa, std.testing.io, .{
                .width = 1400,
                .height = 900,
                .density = density,
                .target = .offscreen,
            });
            defer driver.inner.deinit();
            defer driver.script.deinit();
            driver.inner.set_ui_scale(tc.ui_scale);
            const ctx = try Context.create(gpa, .{ .reduce_motion = true });
            defer ctx.destroy(gpa);
            _ = try driver.settle(ctx, &app);
            var image = try driver.inner.capture(gpa);
            defer image.deinit(gpa);

            const line = rgba_color(ctx.options.theme.rgba(.faint));
            const ui_f: f32 = @as(f32, @floatFromInt(tc.ui_scale)) / 100.0;
            const sess_side: f32 = @as(f32, @floatFromInt(tc.sidebar_icon + 2)) * ui_f;
            const child_side: f32 = @as(f32, @floatFromInt(tc.sidebar_icon)) * ui_f;

            const session_box = try box(ctx, "session_0");
            const session = gui.paint.pixel_rect(session_box, scale);
            const pyr_c = (try icon_in(ctx, session_box, .pyramid)).center();
            const pyramid = gui.paint.pixel_rect(.{
                .x = pyr_c.x - sess_side / 2,
                .y = pyr_c.y - sess_side / 2,
                .width = sess_side,
                .height = sess_side,
            }, scale);
            const session_ground = pixel_at(image, session.x + 1, session.y + session.height - 1);
            const trunk = column_of(image, pyramid, session.y + session.height - 1, line) orelse
                return error.MissingTrunk;
            try expect_line_meets_ink(
                image,
                trunk,
                session.y + session.height - 1,
                0,
                -1,
                line,
                session_ground,
            );
            const pyr_ink = try icon_ink_bounds(image, pyramid, line, session_ground);
            const trunk_center = @as(f32, @floatFromInt(trunk)) + scale / 2;
            const pyr_center_x = @as(f32, @floatFromInt(pyr_ink.left + pyr_ink.right + 1)) / 2;
            try std.testing.expectApproxEqAbs(pyr_center_x, trunk_center, 1);

            // Workflow layers_2 row: Y-centered elbow, outer left edge, X-centered child trunk.
            const wf_box = try box(ctx, "child_0_0");
            const wf = gui.paint.pixel_rect(wf_box, scale);
            const layers_c = (try icon_in(ctx, wf_box, .layers_2)).center();
            const layers = gui.paint.pixel_rect(.{
                .x = layers_c.x - child_side / 2,
                .y = layers_c.y - child_side / 2,
                .width = child_side,
                .height = child_side,
            }, scale);
            const wf_ground = pixel_at(image, wf.x + 1, wf.y + 1);
            const wf_ink = try icon_ink_bounds(image, layers, line, wf_ground);
            const wf_probe_x = trunk + @as(i32, density);
            var elbow_top: i32 = std.math.maxInt(i32);
            var elbow_bottom: i32 = std.math.minInt(i32);
            var elbow_rows: u32 = 0;
            var y = wf.y;
            while (y < wf.y + wf.height) : (y += 1) {
                if (!std.mem.eql(u8, &pixel_at(image, wf_probe_x, y), &line)) continue;
                elbow_rows += 1;
                if (y < elbow_top) elbow_top = y;
                if (y > elbow_bottom) elbow_bottom = y;
                try expect_line_meets_outer_left(image, wf_probe_x, y, layers, line, wf_ground);
            }
            try std.testing.expectEqual(density, elbow_rows);
            try std.testing.expect(
                @abs((elbow_top - wf_ink.top) - (wf_ink.bottom - elbow_bottom)) <= 1,
            );
            const wf_down = column_of(image, layers, wf.y + wf.height - 1, line) orelse
                return error.MissingChildLine;
            try expect_line_meets_ink(
                image,
                wf_down,
                wf.y + wf.height - 1,
                0,
                -1,
                line,
                wf_ground,
            );
            const wf_down_center = @as(f32, @floatFromInt(wf_down)) + scale / 2;
            const wf_center_x = @as(f32, @floatFromInt(wf_ink.left + wf_ink.right + 1)) / 2;
            try std.testing.expectApproxEqAbs(wf_center_x, wf_down_center, 1);

            // Nested child rows: square, circle, diamond.
            const child_probe_x = wf_down + @as(i32, density);
            for (child_icons, 0..) |icon, idx| {
                var tag_buf: [16]u8 = undefined;
                const tag = try std.mem.print(&tag_buf, "child_0_{d}", .{idx + 1});
                const row_box = try box(ctx, tag);
                const row = gui.paint.pixel_rect(row_box, scale);
                const tile_c = (try icon_in(ctx, row_box, icon)).center();
                const tile = gui.paint.pixel_rect(.{
                    .x = tile_c.x - child_side / 2,
                    .y = tile_c.y - child_side / 2,
                    .width = child_side,
                    .height = child_side,
                }, scale);
                const ground = pixel_at(image, row.x + 1, row.y + 1);
                const ink = try icon_ink_bounds(image, tile, line, ground);
                var top_row: i32 = std.math.maxInt(i32);
                var bot_row: i32 = std.math.minInt(i32);
                var tick_rows: u32 = 0;
                var ry = row.y;
                while (ry < row.y + row.height) : (ry += 1) {
                    if (!std.mem.eql(u8, &pixel_at(image, child_probe_x, ry), &line)) continue;
                    tick_rows += 1;
                    if (ry < top_row) top_row = ry;
                    if (ry > bot_row) bot_row = ry;
                    try expect_line_meets_ink(image, child_probe_x, ry, 1, 0, line, ground);
                }
                try std.testing.expectEqual(density, tick_rows);
                try std.testing.expect(
                    @abs((top_row - ink.top) - (ink.bottom - bot_row)) <= 1,
                );
            }
        }
    }
}

// no reference test: user decision 2026-12-05 (subagent rows in the preview): a subagent row's
// fill has the same room above the name's capitals as below the state line's baseline, and
test "sidebar paint: a subagent row has equal insets and a gap parts subagent rows" {
    for ([_]u8{ 1, 2 }) |density| {
        const scale: f32 = @floatFromInt(density);
        var app: App = .init(gpa);
        defer app.deinit();
        app.subagents_cleanup_s = -1;
        try app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .running }});
        try app.set_current("root");
        try expect(!app.load_subagents(&.{
            .{ .session = "one", .state = "failed", .parent_id = "sup:root" },
            .{ .session = "two", .state = "failed", .parent_id = "sup:root" },
            .{ .session = "three", .state = "failed", .parent_id = "sup:root" },
        }));
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1400,
            .height = 900,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        _ = try driver.settle(ctx, &app);
        var image = try driver.inner.capture(gpa);
        defer image.deinit(gpa);
        const line = rgba_color(ctx.options.theme.rgba(.faint));
        var gaps: [2]i32 = undefined;
        var previous_bottom: ?i32 = null;
        var trunk: ?i32 = null;
        for (0..3) |index| {
            var tag_buffer: [16]u8 = undefined;
            const tag = try std.mem.print(&tag_buffer, "child_0_{d}", .{index});
            const row_box = try box(ctx, tag);
            // The row's hover and selection fill takes the row's box.
            const row = gui.paint.pixel_rect(row_box, scale);
            const ground = pixel_at(image, row.x + 1, row.y + 1);
            const title = gui.paint.pixel_rect(
                try caption(ctx, row_box, "Unnamed subagent"),
                scale,
            );
            // The "U" of "Unnamed": a capital, the title's first 4 px.
            const capital: gui.paint.PixelRect = .{
                .x = title.x,
                .y = title.y,
                .width = @intFromFloat(4 * scale),
                .height = title.height,
            };
            const cap_top = (try ink_rows(image, capital, ground))[0];
            // "Failed" has no descender: its last ink row sits on the baseline.
            const state = gui.paint.pixel_rect(try caption(ctx, row_box, "Failed"), scale);
            const baseline = (try ink_rows(image, state, ground))[1] + 1;
            const top_inset = cap_top - row.y;
            const bottom_inset = row.y + row.height - baseline;
            if (@abs(top_inset - bottom_inset) > 1) {
                std.debug.print("density {d} {s}: top inset {d}, bottom inset {d}\n", .{
                    density, tag, top_inset, bottom_inset,
                });
                return error.InsetsDiffer;
            }
            if (previous_bottom) |bottom| {
                gaps[index - 1] = row.y - bottom;
                // The tree line runs on through the gap.
                const x = trunk orelse return error.MissingTrunk;
                var y = bottom;
                while (y < row.y) : (y += 1) {
                    try std.testing.expectEqual(line, pixel_at(image, x, y));
                }
            }
            previous_bottom = row.y + row.height;
            if (trunk == null) {
                const search: gui.paint.PixelRect = .{
                    .x = row.x,
                    .y = row.y,
                    .width = title.x - row.x,
                    .height = 1,
                };
                trunk = column_of(image, search, row.y, line);
            }
        }
        try expect(gaps[0] > 0);
        try std.testing.expectEqual(gaps[0], gaps[1]);
    }
}

/// The first device column of `area`'s width with the `line` color at row `y`.
fn column_of(image: Image, area: gui.paint.PixelRect, y: i32, line: Color) ?i32 {
    var x = area.x;
    while (x < area.x + area.width) : (x += 1) {
        if (std.mem.eql(u8, &pixel_at(image, x, y), &line)) return x;
    }
    return null;
}

fn pixel_at(image: Image, x: i32, y: i32) Color {
    return image.pixel(@intCast(x), @intCast(y)).*;
}

fn rgba_color(rgba: ymui.command.Rgba) Color {
    return .{ rgba.r, rgba.g, rgba.b, rgba.a };
}

// no reference test: git grep -n -e outline -e tab_bar a0301b53d -- src/gui/app_tabs.odin
// (none): the user decision of 12-02 (Targino Option A) defines the notebook outline.
test "tab paint: a theme with tab_outline draws a notebook outline of one physical pixel" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const event = try std.json.parseFromSliceLeaky(
        wire.Event,
        arena.allocator(),
        "{\"session\":\"s_1\",\"type\":\"subagent.updated\"," ++
            "\"data\":{\"session\":\"yw_parser\",\"state\":\"running\"}}",
        .{},
    );
    const ids = [_]ymui.themes.ThemeId{ .macos_classic_dark, .targino };
    for (ids) |id| for ([_]u8{ 1, 2 }) |density| {
        const d: f32 = @floatFromInt(density);
        var app = App.init(gpa);
        defer app.deinit();
        try app.set_current("s_1");
        app.take_setting(.{ .key = "theme", .value = .{ .string = @tagName(id) } });
        _ = try ymir_app.link.apply(&app, arena.allocator(), .{ .event = event });
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1280,
            .height = 800,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{
            .reduce_motion = true,
            .theme = ymui.themes.theme(id),
        });
        defer ctx.destroy(gpa);
        _ = try driver.settle(ctx, &app);
        try driver.script.click_tag(ctx, "center_plus");
        _ = try driver.settle(ctx, &app);
        try driver.script.click_tag(ctx, "subagent_open_0");
        _ = try driver.settle(ctx, &app);
        try driver.script.push(.{ .motion = .{ .position = .{ .x = 1, .y = 1 } } });
        _ = try driver.settle(ctx, &app);
        var image = try driver.inner.capture(gpa);
        defer image.deinit(gpa);
        const theme = ctx.options.theme;
        const outline = rgba_color(theme.rgba(.tab_outline));
        const strip = gui.paint.pixel_rect(try box(ctx, "center_tabs"), d);
        const tab = gui.paint.pixel_rect(try box(ctx, "subagent_tab_0"), d);
        const idle = gui.paint.pixel_rect(try box(ctx, "main_tab"), d);
        const bottom = strip.y + strip.height - 1;
        try std.testing.expectEqual(strip.y + strip.height, tab.y + tab.height);
        const mid_x = tab.x + @divTrunc(tab.width, 2);
        const mid_y = tab.y + @divTrunc(tab.height, 2);
        const idle_x = idle.x + @divTrunc(idle.width, 2);
        if (id == .targino) {
            // Off: the strip, the tabs and the strip bottom are one surface.
            try std.testing.expectEqual(0, outline[3]);
            const ground = pixel_at(image, idle_x, bottom - 2);
            try std.testing.expectEqual(ground, pixel_at(image, idle_x, bottom));
            const fill = rgba_color(theme.rgba(.tab_active));
            try std.testing.expectEqual(fill, pixel_at(image, mid_x, bottom));
            try std.testing.expectEqual(fill, pixel_at(image, tab.x + 1, mid_y));
            continue;
        }
        try expect(outline[3] != 0);
        // The left side, the top and the right side, each one physical pixel wide.
        try std.testing.expectEqual(outline, pixel_at(image, tab.x, mid_y));
        try expect(!std.meta.eql(outline, pixel_at(image, tab.x + 1, mid_y)));
        try std.testing.expectEqual(outline, pixel_at(image, tab.x + tab.width - 1, mid_y));
        try expect(!std.meta.eql(outline, pixel_at(image, tab.x + tab.width - 2, mid_y)));
        try std.testing.expectEqual(outline, pixel_at(image, mid_x, tab.y));
        try expect(!std.meta.eql(outline, pixel_at(image, mid_x, tab.y + 1)));
        // The active tab is open at the bottom: its own fill, no line.
        const active = rgba_color(theme.rgba(.tab_active));
        try std.testing.expectEqual(active, pixel_at(image, mid_x, bottom));
        // The sides meet the strip line, which runs under the inactive tab.
        try std.testing.expectEqual(outline, pixel_at(image, tab.x, bottom));
        try std.testing.expectEqual(outline, pixel_at(image, tab.x + tab.width - 1, bottom));
        try std.testing.expectEqual(outline, pixel_at(image, idle_x, bottom));
        try expect(!std.meta.eql(outline, pixel_at(image, idle_x, bottom - 1)));
        try std.testing.expectEqual(outline, pixel_at(image, strip.x + strip.width - 2, bottom));
    };
}

// no reference test: git grep -nE 'test.*(pin|hover|close).*tab|tab.*(pin|hover|close)' a0301b53d
// -- 'src/gui/*_test.odin' finds tab open and close behavior, no tab paint; the subagent tab opens
// on selection (lesson 19, user decision 2026-12-02).
test "tab paint: Main and a wire subagent select, hover, pin and close" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var app = App.init(gpa);
    defer app.deinit();
    try app.set_current("s_1");
    const event = try std.json.parseFromSliceLeaky(
        wire.Event,
        arena.allocator(),
        "{\"session\":\"s_1\",\"type\":\"subagent.updated\"," ++
            "\"data\":{\"session\":\"yw_parser\",\"state\":\"running\"}}",
        .{},
    );
    _ = try ymir_app.link.apply(&app, arena.allocator(), .{ .event = event });
    try std.testing.expectEqual(1, app.subagent_count());
    var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
    try driver.inner.init(gpa, std.testing.io, .{
        .width = 1280,
        .height = 800,
        .density = DENSITY,
        .target = .offscreen,
    });
    defer driver.inner.deinit();
    defer driver.script.deinit();
    const ctx = try Context.create(gpa, .{ .reduce_motion = true });
    defer ctx.destroy(gpa);
    _ = try driver.settle(ctx, &app);
    // The reference gives a running subagent a tab at once (src/gui/app_subagents.odin:662,
    // wtabs_adopt). User decision 2026-11-22 (lesson 19), applied 2026-12-02: a subagent tab
    // opens only when the user selects the subagent.
    try expect(ctx.find_tag("subagent_tab_0") == null);
    try driver.script.click_tag(ctx, "center_plus");
    _ = try driver.settle(ctx, &app);
    try driver.script.click_tag(ctx, "subagent_open_0");
    _ = try driver.settle(ctx, &app);
    try expect(!app.subagent_tab_pinned(0));
    try driver.script.push(.{ .motion = .{ .position = .{ .x = 1, .y = 1 } } });
    try check_frame(&driver, ctx, &app, .idle, .active);
    try driver.script.push(.{ .motion = .{ .position = (try box(ctx, "main_tab")).center() } });
    try check_frame(&driver, ctx, &app, .hover, .active);
    // Leaving an unpinned tab closes it (user decision 2026-12-02): pin it to keep it.
    try toggle_pin(&driver, ctx, &app);
    try expect(app.subagent_tab_pinned(0));
    try driver.script.click_tag(ctx, "main_tab");
    try check_frame(&driver, ctx, &app, .active, .idle);
    try driver.script.push(.{
        .motion = .{ .position = (try box(ctx, "subagent_tab_0")).center() },
    });
    try check_frame(&driver, ctx, &app, .active, .hover);
    try driver.script.click_tag(ctx, "subagent_tab_0");
    try check_frame(&driver, ctx, &app, .idle, .active);
    try expect(app.subagent_tab_pinned(0));
    try toggle_pin(&driver, ctx, &app);
    try expect(!app.subagent_tab_pinned(0));
    try toggle_pin(&driver, ctx, &app);
    try expect(app.subagent_tab_pinned(0));
    try toggle_pin(&driver, ctx, &app);
    try expect(!app.subagent_tab_pinned(0));
    try driver.script.click_tag(ctx, "subagent_close");
    _ = try driver.settle(ctx, &app);
    try expect(ctx.find_tag("subagent_tab_0") == null);
    try expect(ctx.find_tag("subagent_close") == null);
    // A closed tab stays closed while the subagent still runs.
    _ = try ymir_app.link.apply(&app, arena.allocator(), .{ .event = event });
    _ = try driver.settle(ctx, &app);
    try expect(ctx.find_tag("subagent_tab_0") == null);
    var image = try driver.inner.capture(gpa);
    defer image.deinit(gpa);
    _ = try check_tab(ctx, image, try box(ctx, "main_tab"), .active, true);
}

const ButtonInsets = struct {
    outer_left: u32,
    outer_right: u32,
    outer_top: u32,
    outer_bottom: u32,
    inner_left: u32,
    inner_right: u32,
    inner_top: u32,
    inner_bottom: u32,
    ink_left: u32,
    ink_right: u32,
    ink_top: u32,
    ink_bottom: u32,
    pad_left: u32,
    pad_right: u32,
    pad_top: u32,
    pad_bottom: u32,
};

fn measure_button_insets(
    image: Image,
    rect: Rect,
    density: u8,
    bg: Color,
    fill: Color,
    border: ?Color,
) !ButtonInsets {
    const d: f32 = @floatFromInt(density);
    const est_left: u32 = @intFromFloat(@round(rect.x * d));
    const est_top: u32 = @intFromFloat(@round(rect.y * d));
    const est_right: u32 = @intFromFloat(@round((rect.x + rect.width) * d));
    const est_bottom: u32 = @intFromFloat(@round((rect.y + rect.height) * d));
    const margin: u32 = 4 * @as(u32, density);
    const scan_l = est_left -| margin;
    const scan_r = @min(image.width, est_right + margin);
    const scan_t = est_top -| margin;
    const scan_b = @min(image.height, est_bottom + margin);
    const scan_mid_y = (est_top + est_bottom) / 2;
    const scan_mid_x = (est_left + est_right) / 2;
    var outer_left = scan_l;
    while (outer_left < scan_r and std.meta.eql(image.pixel(outer_left, scan_mid_y).*, bg)) {
        outer_left += 1;
    }
    var outer_right = scan_r;
    while (outer_right > outer_left and std.meta.eql(image.pixel(outer_right - 1, scan_mid_y).*, bg)) {
        outer_right -= 1;
    }
    var outer_top = scan_t;
    while (outer_top < scan_b and std.meta.eql(image.pixel(scan_mid_x, outer_top).*, bg)) {
        outer_top += 1;
    }
    var outer_bottom = scan_b;
    while (outer_bottom > outer_top and std.meta.eql(image.pixel(scan_mid_x, outer_bottom - 1).*, bg)) {
        outer_bottom -= 1;
    }
    try expect(outer_right > outer_left and outer_bottom > outer_top);

    const mid_y = (outer_top + outer_bottom) / 2;
    const mid_x = (outer_left + outer_right) / 2;
    var inner_left = outer_left;
    var inner_right = outer_right;
    var inner_top = outer_top;
    var inner_bottom = outer_bottom;
    if (border) |stroke| {
        while (inner_left < outer_right and
            std.meta.eql(image.pixel(inner_left, mid_y).*, stroke))
        {
            inner_left += 1;
        }
        while (inner_right > inner_left and
            std.meta.eql(image.pixel(inner_right - 1, mid_y).*, stroke))
        {
            inner_right -= 1;
        }
        while (inner_top < outer_bottom and
            std.meta.eql(image.pixel(mid_x, inner_top).*, stroke))
        {
            inner_top += 1;
        }
        while (inner_bottom > inner_top and
            std.meta.eql(image.pixel(mid_x, inner_bottom - 1).*, stroke))
        {
            inner_bottom -= 1;
        }
    }
    try expect(inner_right > inner_left and inner_bottom > inner_top);

    var ink_left = inner_right;
    var ink_right = inner_left;
    var ink_top = inner_bottom;
    var ink_bottom = inner_top;
    for (inner_top..inner_bottom) |y| {
        for (inner_left..inner_right) |x| {
            const px = image.pixel(@intCast(x), @intCast(y)).*;
            if (std.meta.eql(px, fill)) continue;
            if (border) |stroke| {
                if (std.meta.eql(px, stroke)) continue;
            }
            // Skip rounded corner exterior pixels near the button corners.
            const xi: u32 = @intCast(x);
            const yi: u32 = @intCast(y);
            const near_x = (xi - outer_left) < 6 * @as(u32, density) or
                (outer_right - 1 - xi) < 6 * @as(u32, density);
            const near_y = (yi - outer_top) < 6 * @as(u32, density) or
                (outer_bottom - 1 - yi) < 6 * @as(u32, density);
            if (near_x and near_y) continue;
            ink_left = @min(ink_left, xi);
            ink_right = @max(ink_right, xi + 1);
            ink_top = @min(ink_top, yi);
            ink_bottom = @max(ink_bottom, yi + 1);
        }
    }
    try expect(ink_left < ink_right and ink_top < ink_bottom);
    return .{
        .outer_left = outer_left,
        .outer_right = outer_right,
        .outer_top = outer_top,
        .outer_bottom = outer_bottom,
        .inner_left = inner_left,
        .inner_right = inner_right,
        .inner_top = inner_top,
        .inner_bottom = inner_bottom,
        .ink_left = ink_left,
        .ink_right = ink_right,
        .ink_top = ink_top,
        .ink_bottom = ink_bottom,
        .pad_left = ink_left - inner_left,
        .pad_right = inner_right - ink_right,
        .pad_top = ink_top - inner_top,
        .pad_bottom = inner_bottom - ink_bottom,
    };
}

// no reference test: git grep -n -i 'Start worktree' a0301b53d -- src/gui finds none;
// item 6 (user 2026-12-02): Start chat and Start worktree share height and inner padding.
test "start view paint: Start chat and Start worktree share height and inner padding at s1 and s2" {
    for ([_]u8{ 1, 2 }) |density| {
        var app: App = .init(gpa);
        defer app.deinit();
        app.set_project("ymir");
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 0 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1086,
            .height = 781,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        _ = try driver.settle(ctx, &app);

        const chat = try box(ctx, "start_chat");
        const worktree = try box(ctx, "start_worktree");
        try std.testing.expectEqual(chat.height, worktree.height);
        try std.testing.expectEqual(chat.y, worktree.y);

        var image = try driver.inner.capture(gpa);
        defer image.deinit(gpa);
        const theme = &ctx.options.theme;
        const rgba_bytes = struct {
            fn f(c: ymui.command.Rgba) Color {
                return .{ c.r, c.g, c.b, c.a };
            }
        }.f;
        const accent = rgba_bytes(theme.rgba(.accent));
        const input_fill = rgba_bytes(theme.rgba(.input));
        const border_col = rgba_bytes(theme.rgba(.border));
        const d: f32 = @floatFromInt(density);
        const bg = image.pixel(
            @intFromFloat(@round(chat.x * d)),
            @as(u32, @intFromFloat(@round(chat.y * d))) - 4 * @as(u32, density),
        ).*;

        var chat_rect_cmd: ?ymui.command.Command = null;
        var wt_rect_cmd: ?ymui.command.Command = null;
        var chat_text_cmd: ?ymui.command.Command = null;
        var wt_text_cmd: ?ymui.command.Command = null;
        for (ctx.commands.items) |c| {
            switch (c.kind) {
                .rectangle => {
                    if (std.meta.eql(c.box, chat)) chat_rect_cmd = c;
                    if (std.meta.eql(c.box, worktree)) wt_rect_cmd = c;
                },
                .text => |t| {
                    if (chat.contains(c.box.center()) and
                        std.mem.eql(u8, ctx.event_text(t.text), "Start chat"))
                    {
                        chat_text_cmd = c;
                    }
                    if (worktree.contains(c.box.center()) and
                        std.mem.eql(u8, ctx.event_text(t.text), "Start worktree"))
                    {
                        wt_text_cmd = c;
                    }
                },
                else => {},
            }
        }
        const chat_r = chat_rect_cmd orelse return error.MissingBox;
        const wt_r = wt_rect_cmd orelse return error.MissingBox;
        const chat_t = chat_text_cmd orelse return error.MissingTabCaption;
        const wt_t = wt_text_cmd orelse return error.MissingTabCaption;
        // Same corner radius and font role; only fill differs (accent vs secondary input).
        try std.testing.expectEqual(chat_r.kind.rectangle.radius, wt_r.kind.rectangle.radius);
        try std.testing.expectEqual(theme.rgba(.accent), chat_r.kind.rectangle.color);
        try std.testing.expectEqual(theme.rgba(.input), wt_r.kind.rectangle.color);
        try std.testing.expectEqual(chat_t.box.height, wt_t.box.height);
        try std.testing.expectEqual(
            ctx.data.items[@backingInt(chat_t.data)].role,
            ctx.data.items[@backingInt(wt_t.data)].role,
        );

        const chat_label = chat_t.box;
        const wt_label = wt_t.box;
        const chat_m = try measure_button_insets(image, chat, density, bg, accent, null);
        const wt_m = try measure_button_insets(image, worktree, density, bg, input_fill, border_col);
        // Drawn outer vertical bounds and ink vertical bounds match exactly.
        try std.testing.expectEqual(chat_m.outer_top, wt_m.outer_top);
        try std.testing.expectEqual(chat_m.outer_bottom, wt_m.outer_bottom);
        try std.testing.expectEqual(chat_m.ink_top, wt_m.ink_top);
        try std.testing.expectEqual(chat_m.ink_bottom, wt_m.ink_bottom);
        // Rendered top-left corner silhouette matches pixel-for-pixel across the corner radius.
        const corner_rows: u32 = @intFromFloat(@ceil(chat_r.kind.rectangle.radius * d));
        for (0..corner_rows) |dy| {
            var chat_dx: u32 = 0;
            while (chat_dx < corner_rows and
                std.meta.eql(image.pixel(chat_m.outer_left + chat_dx, chat_m.outer_top + @as(u32, @intCast(dy))).*, bg))
            {
                chat_dx += 1;
            }
            var wt_dx: u32 = 0;
            while (wt_dx < corner_rows and
                std.meta.eql(image.pixel(wt_m.outer_left + wt_dx, wt_m.outer_top + @as(u32, @intCast(dy))).*, bg))
            {
                wt_dx += 1;
            }
            try std.testing.expectEqual(chat_dx, wt_dx);
        }
        // Layout label insets from the drawn inner edge match symmetrically within 1 physical px.
        const chat_box_l = chat_label.x * d - @as(f32, @floatFromInt(chat_m.inner_left));
        const chat_box_r = @as(f32, @floatFromInt(chat_m.inner_right)) -
            (chat_label.x + chat_label.width) * d;
        const wt_box_l = wt_label.x * d - @as(f32, @floatFromInt(wt_m.inner_left));
        const wt_box_r = @as(f32, @floatFromInt(wt_m.inner_right)) -
            (wt_label.x + wt_label.width) * d;
        try std.testing.expectApproxEqAbs(chat_box_l, chat_box_r, 1);
        try std.testing.expectApproxEqAbs(wt_box_l, wt_box_r, 1);
        try std.testing.expectApproxEqAbs(chat_box_l, wt_box_l, 1);
        try std.testing.expectApproxEqAbs(chat_box_r, wt_box_r, 1);
        // Rendered ink insets from the drawn inner edge match within 1 physical px.
        try std.testing.expectApproxEqAbs(
            @as(f32, @floatFromInt(chat_m.pad_left)),
            @as(f32, @floatFromInt(wt_m.pad_left)),
            1,
        );
        try std.testing.expectApproxEqAbs(
            @as(f32, @floatFromInt(chat_m.pad_right)),
            @as(f32, @floatFromInt(wt_m.pad_right)),
            1,
        );
    }
}

/// Layout and system-font measurement renderer without SDL software surface rasterization.
/// Matches `gui.window.Renderer` metrics, support flags, and font shaping for wrap checks.
const MeasureRenderer = struct {
    fonts: gui.font.Fonts,
    scale: gui.paint.Scale,
    measure_state: gui.paint.MeasureState,
    event_list: ymui.EventList = .empty,

    pub const support_mouse = true;
    pub const support_hover = true;
    pub const support_images = true;
    pub const support_ime_rect = true;

    fn init(width: u16, height: u16, density: u8) gui.font.Error!MeasureRenderer {
        var fonts = try gui.font.Fonts.init_system();
        const scale: gui.paint.Scale = .{
            .logical = .{ .width = @floatFromInt(width), .height = @floatFromInt(height) },
            .density = @floatFromInt(density),
        };
        return .{
            .fonts = fonts,
            .scale = scale,
            .measure_state = .of(&fonts, scale),
        };
    }

    fn deinit(r: *MeasureRenderer) void {
        r.event_list.deinit(gpa);
        r.fonts.deinit();
    }

    pub fn metrics(r: *const MeasureRenderer) ymui.Metrics {
        return ymui.Metrics.pixels(r.scale.logical, r.scale.ui).with_density(r.scale.density);
    }

    pub fn cap_ink(
        r: *const MeasureRenderer,
        kind: ymui.metrics.LabelType,
        slot: Rect,
    ) ?ymui.context.InkBand {
        return gui.paint.cap_ink(&r.fonts, kind, slot, r.scale);
    }

    pub fn measure_text(
        r: *MeasureRenderer,
        role: ymui.metrics.TextRole,
        bytes: []const u8,
    ) ymui.metrics.Size {
        return r.measure_label(.{ .role = role }, bytes);
    }

    pub fn measure_label(
        r: *MeasureRenderer,
        kind: ymui.metrics.LabelType,
        bytes: []const u8,
    ) ymui.metrics.Size {
        return gui.paint.measure_label(&r.fonts, kind, bytes, r.scale);
    }

    pub fn measure_generation(r: *const MeasureRenderer) u32 {
        return r.measure_state.generation;
    }

    pub fn begin_frame(r: *MeasureRenderer) error{}!void {
        r.measure_state.update(&r.fonts, r.scale);
    }

    pub fn end_frame(_: *MeasureRenderer, _: *const ymui.Frame) error{}!void {}

    pub fn events(r: *const MeasureRenderer) *const ymui.EventList {
        return &r.event_list;
    }

    pub fn wait(
        _: *MeasureRenderer,
        _: ?u32,
        _: []const u32,
    ) error{}!ymui.renderer.Wake {
        return .timeout;
    }

    pub fn clipboard_set(_: *MeasureRenderer, _: []const u8) ymui.CopyError!void {}
    pub fn title_set(_: *MeasureRenderer, _: []const u8) void {}
};

const MeasureDriver = ymui.testing.Driver(MeasureRenderer);

fn field_overflow(
    ctx: *Context,
    fonts: *const gui.font.Fonts,
    scale: gui.paint.Scale,
    step: []const u8,
) !u32 {
    const field = try box(ctx, "prompt");
    var count: u32 = 0;
    for (ctx.commands.items) |c| {
        if (c.kind != .text or !field.contains(c.box.center())) continue;
        const bytes = ctx.event_text(c.kind.text.text);
        const kind = ctx.data.items[@backingInt(c.data)];
        const size = gui.paint.measure_label(fonts, .{
            .role = kind.role,
            .style = kind.type_style,
        }, bytes, scale);
        if (c.box.width + 1 < size.width or c.box.x + c.box.width > field.x + field.width + 0.5) {
            std.debug.print("{s}: field {d}..{d} text x {d} w {d} '{s}'\n", .{
                step, field.x, field.x + field.width, c.box.x, c.box.width, bytes,
            });
            count += 1;
        }
    }
    return count;
}

// no reference test: git grep -i -E 'test.*(composer|text_area).*(resize|narrow|width)'
// a0301b53d -- src found none; the wrap rule is src/gui/app_center.odin:291 and
// src/ui/text_area.odin:175 (the wrap width is the drawn field's inner width)
test "composer paint: a narrower window rewraps the text with a cite chip in the first frame" {
    const quote = "> UI:** a API nova e os componentes ficaram prontos";
    const typed = "mas isso tudo ficou pronto tao rapido? entao ja insira na main e " ++
        "converta toda a ui pra essa nova versao";
    // Entry 0 types after the chip, 1 adds the chip after the text, 2 pastes after the chip.
    // Width 0 opens the right pane instead of a resize. Reuse one system-font renderer across
    // every density, entry path, and width, then verify one density-2 offscreen SDL paint pass.
    var hits: u32 = 0;
    var driver: MeasureDriver = .{
        .inner = try .init(1800, 900, 1),
        .script = .{ .gpa = gpa },
        .frame_ms = 16,
    };
    defer driver.inner.deinit();
    defer driver.script.deinit();
    for ([_]u8{ 1, 2 }) |density| {
        driver.inner.scale.density = @floatFromInt(density);
        for ([_]u8{ 0, 1, 2 }) |entry| {
            const cite_after = entry == 1;
            for ([_]u16{ 0, 1500, 1200, 1000, 800 }) |narrow| {
                driver.inner.scale.logical.width = 1800;
                driver.script.deinit();
                driver.script = .{ .gpa = gpa };
                driver.clock_ms = 0;
                driver.frame_ms = 16;
                driver.clipboard_len = 0;
                var app: App = .init(gpa);
                defer app.deinit();
                try app.set_current("s_1");
                const ctx = try Context.create(gpa, .{ .reduce_motion = true });
                defer ctx.destroy(gpa);
                _ = try driver.settle(ctx, &app);
                if (!cite_after) _ = try app.composer.append_cite(gpa, quote, 0);
                _ = try driver.settle(ctx, &app);
                try driver.script.click_tag(ctx, "prompt");
                try driver.script.press_key(.end, .{});
                if (entry == 2)
                    try driver.script.paste(typed)
                else
                    try driver.script.write_text(typed);
                _ = try driver.settle(ctx, &app);
                if (cite_after) {
                    _ = try app.composer.append_cite(gpa, quote, 0);
                    ctx.refresh(@src());
                    _ = try driver.settle(ctx, &app);
                }
                hits += try field_overflow(ctx, &driver.inner.fonts, driver.inner.scale, "wide");
                if (narrow == 0) {
                    app.panels.toggle(.right);
                    ctx.refresh(@src());
                } else {
                    driver.inner.scale.logical.width = @floatFromInt(narrow);
                }
                for (0..4) |frame| {
                    const result = try ymui.renderer.run_frame(ctx, &driver, &app);
                    var step_buffer: [64]u8 = undefined;
                    const step = try std.mem.print(&step_buffer, "d{d} w{d} entry {d} f{d}", .{
                        density, narrow, entry, frame,
                    });
                    hits += try field_overflow(ctx, &driver.inner.fonts, driver.inner.scale, step);
                    if (result.refresh == null) break;
                }
            }
        }
    }
    // End-to-end density-2 offscreen SDL check: verify the real renderer path on a pane narrow.
    {
        var app: App = .init(gpa);
        defer app.deinit();
        try app.set_current("s_1");
        var sdl: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 16 };
        try sdl.inner.init(gpa, std.testing.io, .{
            .width = 1200,
            .height = 500,
            .density = 2,
            .target = .offscreen,
        });
        defer sdl.inner.deinit();
        defer sdl.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        _ = try sdl.settle(ctx, &app);
        _ = try app.composer.append_cite(gpa, quote, 0);
        _ = try sdl.settle(ctx, &app);
        try sdl.script.click_tag(ctx, "prompt");
        try sdl.script.press_key(.end, .{});
        try sdl.script.write_text(typed);
        _ = try sdl.settle(ctx, &app);
        hits += try field_overflow(ctx, &sdl.inner.fonts, sdl.inner.scale, "sdl-wide");
        app.panels.toggle(.right);
        ctx.refresh(@src());
        for (0..4) |frame| {
            const result = try ymui.renderer.run_frame(ctx, &sdl, &app);
            var step_buffer: [64]u8 = undefined;
            const step = try std.mem.print(&step_buffer, "sdl d2 f{d}", .{frame});
            hits += try field_overflow(ctx, &sdl.inner.fonts, sdl.inner.scale, step);
            if (result.refresh == null) break;
        }
    }
    try std.testing.expectEqual(0, hits);
}
// reference: src/ui/text_area.odin:390-393 (a composition is spliced in at the caret and the
// text wraps again), :438 (the chips draw over that text) and :447 (the underline)
test "composer paint: a composition on the chip line wraps again and keeps the chip" {
    const quote = "> UI:** a API nova e os componentes ficaram prontos";
    const typed = "mas isso tudo ficou pronto tao rapido? entao ja insira na main e " ++
        "converta toda a ui pra essa nova versao";
    // An inline prediction: the IME shows the rest of a word as marked text.
    const pending = "ntemente ainda";
    for ([_]u8{ 1, 2 }) |density| {
        var app: App = .init(gpa);
        defer app.deinit();
        try app.set_current("s_1");
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 16 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1800,
            .height = 900,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        _ = try driver.settle(ctx, &app);
        _ = try app.composer.append_cite(gpa, quote, 0);
        _ = try driver.settle(ctx, &app);
        try driver.script.click_tag(ctx, "prompt");
        try driver.script.press_key(.end, .{});
        try driver.script.write_text(typed);
        _ = try driver.settle(ctx, &app);
        // The caret goes to the end of the first row, after "converta".
        try driver.script.press_key(.up, .{});
        try driver.script.press_key(.end, .{});
        try driver.script.press_key(.left, .{});
        _ = try driver.settle(ctx, &app);
        const span = try driver.script.events.append_text(gpa, pending);
        try driver.script.push(.{ .compose = .{ .text = span, .cursor = pending.len } });
        _ = try driver.settle(ctx, &app);
        const field = try box(ctx, "prompt");
        const inner_right = field.x + field.width - ctx.metrics.gap(.toolbar_pad);
        var chip_label = false;
        var raw_token = false;
        var drawn_pending = false;
        for (ctx.commands.items) |c| {
            if (c.kind != .text or !field.contains(c.box.center())) continue;
            const bytes = ctx.event_text(c.kind.text.text);
            // The chip label joins "Quote" and its dot with no-break spaces.
            if (std.mem.startsWith(u8, bytes, "Quote\u{a0}·\u{a0}UI:**")) chip_label = true;
            if (std.mem.find(u8, bytes, "      Quote") != null) raw_token = true;
            if (std.mem.find(u8, bytes, pending) != null) drawn_pending = true;
            const kind = ctx.data.items[@backingInt(c.data)];
            const size = driver.inner.measure_label(.{
                .role = kind.role,
                .style = kind.type_style,
            }, bytes);
            try expect(c.box.width + 1 >= size.width);
            try expect(c.box.x + c.box.width <= inner_right + 0.5);
        }
        try expect(chip_label);
        try expect(!raw_token);
        try expect(drawn_pending);
    }
}

test "composer paint: inline file chip keeps line pitch and horizontal gap at density 1 and 2" {
    for ([_]u8{ 1, 2 }) |density| {
        var app: App = .init(gpa);
        defer app.deinit();
        try app.set_current("s_1");
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa }, .frame_ms = 16 };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = 1200,
            .height = 700,
            .density = density,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        const ctx = try Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        _ = try driver.settle(ctx, &app);
        app.composer.set_text("see @a.zig ok\nnext line");
        _ = try driver.settle(ctx, &app);

        const field = try box(ctx, "prompt");
        const chip = try box(ctx, "file_mention_chip");
        var before: ?ymui.metrics.Rect = null;
        var after: ?ymui.metrics.Rect = null;
        var next: ?ymui.metrics.Rect = null;
        for (ctx.commands.items) |c| {
            if (c.kind != .text or !field.contains(c.box.center())) continue;
            const bytes = ctx.event_text(c.kind.text.text);
            if (std.mem.eql(u8, bytes, "see ")) before = c.box;
            if (std.mem.eql(u8, bytes, " ok")) after = c.box;
            if (std.mem.eql(u8, bytes, "next line")) next = c.box;
        }
        const b = before orelse return error.MissingBefore;
        const a = after orelse return error.MissingAfter;
        const n = next orelse return error.MissingNext;
        const chip_mid = chip.y + chip.height / 2;
        try std.testing.expectApproxEqAbs(ctx.metrics.chat.body_line, chip.height, 0.5);
        try std.testing.expectApproxEqAbs(b.x + b.width, chip.x, 1.0);
        try std.testing.expectApproxEqAbs(chip.x + chip.width + 2, a.x, 1.0);
        try std.testing.expectApproxEqAbs(chip_mid, b.y + b.height / 2, 1.0);
        try std.testing.expectApproxEqAbs(chip_mid, a.y + a.height / 2, 1.0);
        try expect(n.y >= chip.y + chip.height);
        // One chip pitch and one line gap below the chip.
        const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
        try std.testing.expectApproxEqAbs(
            chip.y + 1.5 * chip.height + gap,
            n.y + n.height / 2,
            1.0,
        );
    }
}

test "layout error: duplicate id drops the frame, logs once, and draws the next good frame" {
    const Screen = struct {
        step: u32 = 0,

        pub fn run(self: *@This(), ctx: *Context) ymui.context.Error!void {
            defer self.step += 1;
            switch (self.step) {
                0 => {
                    _ = try ymui.box_begin(ctx, @src(), .{
                        .width = .grow,
                        .height = .grow,
                        .fill = .accent,
                    });
                    ymui.box_end(ctx);
                },
                1, 2 => {
                    const dup = try ctx.make_id(@src(), .none);
                    try ctx.open(dup, .{}, .{});
                    ctx.close();
                    try ctx.open(dup, .{}, .{});
                    ctx.close();
                },
                else => {
                    _ = try ymui.box_begin(ctx, @src(), .{
                        .width = .grow,
                        .height = .grow,
                        .fill = .surface,
                    });
                    ymui.box_end(ctx);
                },
            }
        }
    };

    var renderer: gui.window.Renderer = undefined;
    try renderer.init(gpa, std.testing.io, .{
        .width = 128,
        .height = 64,
        .density = 1,
        .target = .offscreen,
    });
    defer renderer.deinit();
    const ctx = try Context.create(gpa, .{ .reduce_motion = true });
    defer ctx.destroy(gpa);
    var screen: Screen = .{};
    var err_buf: [1024]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);

    // Frame 1 draws `.accent`; frames 2 and 3 hit duplicate_id and keep `.accent` on screen.
    const first_run = try gui.window.run(&renderer, ctx, &screen, 3, null, &err_writer);
    try std.testing.expectEqual(gui.exit_report.QuitReason.frames_max, first_run);
    try std.testing.expectEqual(@as(u32, 3), screen.step);
    var kept = try renderer.capture(gpa);
    defer kept.deinit(gpa);
    const accent = ctx.options.theme.colors.get(.accent);
    try std.testing.expectEqual(
        [4]u8{ accent.r, accent.g, accent.b, accent.a },
        kept.pixel(32, 32).*,
    );

    // Logged exactly once despite two failing frames.
    const logged = err_writer.buffered();
    try expect(std.mem.startsWith(u8, logged, "ymir: layout error: duplicate_id: "));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, logged, "\n"));

    // Frame 4 draws `.surface` cleanly and replaces the kept frame.
    const second_run = try gui.window.run(&renderer, ctx, &screen, 1, null, &err_writer);
    try std.testing.expectEqual(gui.exit_report.QuitReason.frames_max, second_run);
    try std.testing.expectEqual(@as(u32, 4), screen.step);
    try std.testing.expectEqual(.flush, renderer.last_paint.output);
    var recovered = try renderer.capture(gpa);
    defer recovered.deinit(gpa);
    const surface = ctx.options.theme.colors.get(.surface);
    try std.testing.expectEqual(
        [4]u8{ surface.r, surface.g, surface.b, surface.a },
        recovered.pixel(32, 32).*,
    );
}

test "layout error: text measurement overflow grows capacity and recovers on the next frame" {
    const Screen = struct {
        step: u32 = 0,

        pub fn run(self: *@This(), ctx: *Context) ymui.context.Error!void {
            self.step += 1;
            _ = try ymui.box_begin(ctx, @src(), .{
                .width = .grow,
                .height = .grow,
                .direction = .column,
                .fill = .accent,
            });
            defer ymui.box_end(ctx);
            var line_buf: [512]u8 = undefined;
            for (0..260) |row| {
                var pos: usize = 0;
                const prefix = std.fmt.bufPrint(line_buf[pos..], "r{d}", .{row}) catch unreachable;
                pos += prefix.len;
                for (0..64) |_| {
                    @memcpy(line_buf[pos .. pos + 2], " w");
                    pos += 2;
                }
                _ = try ymui.label(ctx, @src(), line_buf[0..pos], .{
                    .key = .{ .number = row },
                    .wrap = .none,
                });
            }
        }
    };

    var renderer: gui.window.Renderer = undefined;
    try renderer.init(gpa, std.testing.io, .{
        .width = 320,
        .height = 200,
        .density = 1,
        .target = .offscreen,
    });
    defer renderer.deinit();
    const ctx = try Context.create(gpa, .{ .reduce_motion = true });
    defer ctx.destroy(gpa);
    var screen: Screen = .{};
    var err_buf: [1024]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);
    // Frame 1 overflows Clay's default 16384-word cache and is dropped while capacity grows.
    const first_run = try gui.window.run(&renderer, ctx, &screen, 1, null, &err_writer);
    try std.testing.expectEqual(gui.exit_report.QuitReason.frames_max, first_run);
    try std.testing.expectEqual(@as(u32, 1), screen.step);
    try std.testing.expectEqual(.none, renderer.last_paint.output);
    try std.testing.expectEqual(
        ymui.context.CLAY_MEASURE_WORDS_DEFAULT * 2,
        ctx.clay_measure_words_max,
    );

    // Frame 2 retries the exact same heavy screen and paints cleanly.
    const second_run = try gui.window.run(&renderer, ctx, &screen, 1, null, &err_writer);
    try std.testing.expectEqual(gui.exit_report.QuitReason.frames_max, second_run);
    try std.testing.expectEqual(@as(u32, 2), screen.step);
    try std.testing.expectEqual(.flush, renderer.last_paint.output);
    try std.testing.expectEqual(@as(u32, 0), ctx.clay_error_count);
    const logged = err_writer.buffered();
    try expect(std.mem.startsWith(
        u8,
        logged,
        "ymir: layout error: text_measurement_capacity_exceeded: ",
    ));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, logged, "\n"));
}

test "layout error: capacity at max bound keeps dropping frames with one log line" {
    const Screen = struct {
        step: u32 = 0,

        pub fn run(self: *@This(), ctx: *Context) ymui.context.Error!void {
            defer self.step += 1;
            if (self.step == 2) {
                _ = try ymui.box_begin(ctx, @src(), .{
                    .width = .grow,
                    .height = .grow,
                    .fill = .surface,
                });
                ymui.box_end(ctx);
                return;
            }
            // Exceed CLAY_MEASURE_WORDS_MAX (131072) in one frame: 1024 labels x 130 words.
            _ = try ymui.box_begin(ctx, @src(), .{
                .width = .grow,
                .height = .grow,
                .direction = .column,
            });
            defer ymui.box_end(ctx);
            var line_buf: [512]u8 = undefined;
            for (0..1024) |row| {
                var pos: usize = 0;
                const prefix = std.fmt.bufPrint(
                    line_buf[pos..],
                    "s{d}_{d}",
                    .{ self.step, row },
                ) catch unreachable;
                pos += prefix.len;
                for (0..129) |_| {
                    @memcpy(line_buf[pos .. pos + 2], " w");
                    pos += 2;
                }
                _ = try ymui.label(ctx, @src(), line_buf[0..pos], .{
                    .key = .{ .number = row },
                    .wrap = .none,
                });
            }
        }
    };

    var renderer: gui.window.Renderer = undefined;
    try renderer.init(gpa, std.testing.io, .{
        .width = 320,
        .height = 200,
        .density = 1,
        .target = .offscreen,
    });
    defer renderer.deinit();
    const ctx = try Context.create(gpa, .{
        .reduce_motion = true,
        .clay_measure_words_max = ymui.context.CLAY_MEASURE_WORDS_MAX,
    });
    defer ctx.destroy(gpa);
    var screen: Screen = .{};
    var err_buf: [1024]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);
    // Two overflowing frames at the max bound both drop with only one log line.
    const dropped_run = try gui.window.run(&renderer, ctx, &screen, 2, null, &err_writer);
    try std.testing.expectEqual(gui.exit_report.QuitReason.frames_max, dropped_run);
    try std.testing.expectEqual(@as(u32, 2), screen.step);
    try std.testing.expectEqual(.none, renderer.last_paint.output);
    try std.testing.expectEqual(
        ymui.context.CLAY_MEASURE_WORDS_MAX,
        ctx.clay_measure_words_max,
    );
    const logged = err_writer.buffered();
    try expect(std.mem.startsWith(
        u8,
        logged,
        "ymir: layout error: text_measurement_capacity_exceeded: ",
    ));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, logged, "\n"));

    // A subsequent good frame still draws cleanly.
    const good_run = try gui.window.run(&renderer, ctx, &screen, 1, null, &err_writer);
    try std.testing.expectEqual(gui.exit_report.QuitReason.frames_max, good_run);
    try std.testing.expectEqual(@as(u32, 3), screen.step);
    try std.testing.expectEqual(.flush, renderer.last_paint.output);
    var recovered = try renderer.capture(gpa);
    defer recovered.deinit(gpa);
    const surface = ctx.options.theme.colors.get(.surface);
    try std.testing.expectEqual(
        [4]u8{ surface.r, surface.g, surface.b, surface.a },
        recovered.pixel(32, 32).*,
    );
}
