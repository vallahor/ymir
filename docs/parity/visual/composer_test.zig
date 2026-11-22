//! Opt-in acceptance checks. A missing widget fails its check; it does not skip the scene.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const App = @import("ymir_app").App;
const scene = @import("scene.zig");
const Rect = ymui.metrics.Rect;
const Driver = ymui.testing.Driver(gui.window.Renderer);
const gpa = std.testing.allocator;

const Tag = enum {
    composer,
    prompt_card,
    prompt,
    composer_footer,
    attach,
    model,
    access,
    mic,
    send,
    menu,
    menu_selected,
    timeline,
};

fn bounds(ctx: *const ymui.Context, tag: Tag) ?Rect {
    return ctx.box_of(ctx.find_tag(@tagName(tag)) orelse return null);
}

fn right(b: Rect) f32 {
    return b.x + b.width;
}

fn bottom(b: Rect) f32 {
    return b.y + b.height;
}

fn box(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .width = w, .height = h };
}

// Keep all results from the same frame, even if its first edge is wrong.
const Report = struct {
    failed: u16 = 0,

    fn line(
        r: *Report,
        name: []const u8,
        want: []const u8,
        got: []const u8,
        tol: f32,
        pass: bool,
    ) void {
        std.debug.print("VIS\t{s}\t{s}\t{d}\t{s}\t{s}\n", .{
            name, want, tol, got, if (pass) "pass" else "fail",
        });
        if (!pass) r.failed += 1;
    }

    fn rect(r: *Report, name: []const u8, want: Rect, got: ?Rect, tol: f32) void {
        var a: [96]u8 = undefined;
        var b: [96]u8 = undefined;
        const expected = print_rect(&a, want);
        const actual = got orelse return r.line(name, expected, "missing", tol, false);
        const pass = @abs(actual.x - want.x) <= tol and @abs(actual.y - want.y) <= tol and
            @abs(right(actual) - right(want)) <= tol and @abs(bottom(actual) - bottom(want)) <= tol;
        r.line(name, expected, print_rect(&b, actual), tol, pass);
    }

    fn number(r: *Report, name: []const u8, want: f32, got: ?f32, tol: f32) void {
        var a: [32]u8 = undefined;
        var b: [32]u8 = undefined;
        const expected = std.mem.print(&a, "{d:.2}", .{want}) catch unreachable;
        const actual = got orelse return r.line(name, expected, "missing", tol, false);
        const out = std.mem.print(&b, "{d:.2}", .{actual}) catch unreachable;
        r.line(name, expected, out, tol, @abs(want - actual) <= tol);
    }

    fn string(r: *Report, name: []const u8, want: []const u8, got: []const u8) void {
        r.line(name, want, got, 0, std.mem.eql(u8, want, got));
    }

    fn flag(r: *Report, name: []const u8, actual: bool) void {
        r.line(name, "true", if (actual) "true" else "false", 0, actual);
    }
};

fn print_rect(buf: *[96]u8, b: Rect) []const u8 {
    return std.mem.print(
        buf,
        "{d:.2},{d:.2},{d:.2},{d:.2}",
        .{ b.x, b.y, b.width, b.height },
    ) catch unreachable;
}

fn card_box(ctx: *const ymui.Context) ?Rect {
    // Without a separate card the only visible bordered surface is the text field itself.
    return bounds(ctx, .prompt_card) orelse bounds(ctx, .prompt);
}

fn composer(r: *Report, ctx: *const ymui.Context) void {
    const card = card_box(ctx);
    const prompt = bounds(ctx, .prompt);
    const footer = bounds(ctx, .composer_footer);
    r.rect("card", box(268, 790, 580, 96), card, 0);
    const both = card != null and prompt != null;
    r.number("editor-inset-left", 6, if (both) prompt.?.x - card.?.x else null, 0);
    r.number("editor-inset-right", 6, if (both) right(card.?) - right(prompt.?) else null, 0);
    r.number("editor-inset-top", 4, if (both) prompt.?.y - card.?.y else null, 0);
    const separate = prompt != null and footer != null;
    r.number("editor-inset-bottom", 0, if (separate) footer.?.y - bottom(prompt.?) else null, 0);
    r.flag("editor-above-footer", separate and bottom(prompt.?) <= footer.?.y);
    r.rect("editor-hit", box(274, 794, 568, 56), prompt, 0);
    r.rect("footer", box(268, 850, 580, 36), footer, 0);
    // Only the chip edges use rounded text advances from the capture.
    r.rect("attach-hit", box(276, 850, 28, 28), bounds(ctx, .attach), 0);
    r.rect("model-hit", box(309, 850, 135, 28), bounds(ctx, .model), 0.5);
    r.rect("access-hit", box(662, 850, 110, 28), bounds(ctx, .access), 0.5);
    r.rect("mic-hit", box(773, 850, 28, 28), bounds(ctx, .mic), 0);
    r.rect("send-hit", box(812, 850, 28, 28), bounds(ctx, .send), 0);
}

const Paint = struct {
    fill_radius: ?f32 = null,
    border_radius: ?f32 = null,
};

// Match the control's own draw command, not a same-sized child or a nearby popup.
fn control_paint(ctx: *const ymui.Context, tag: Tag) Paint {
    var paint: Paint = .{};
    const id = ctx.find_tag(@tagName(tag)) orelse return paint;
    const b = ctx.box_of(id) orelse return paint;
    if (b.width <= 0 or b.height <= 0) return paint;
    for (ctx.commands.items) |cmd| {
        if (cmd.data == .none or ctx.data.items[@backingInt(cmd.data)].id != id) continue;
        if (!std.meta.eql(b, cmd.box)) continue;
        switch (cmd.kind) {
            .rectangle => |fill| {
                if (fill.color.a == 0) continue;
                const square = @hasField(@TypeOf(fill), "square_bottom") and fill.square_bottom;
                paint.fill_radius = if (square) 0 else fill.radius;
            },
            .border => |edge| {
                if (edge.color.a == 0) continue;
                const w = edge.width;
                // The GUI draws a ring only for a uniform nonzero border; other widths draw bands.
                if (w.top == 0 and w.left == 0 and w.right == 0 and w.bottom == 0) continue;
                paint.border_radius = if (w.top == w.left and w.top == w.right and
                    w.top == w.bottom) edge.radius else 0;
            },
            else => {},
        }
    }
    return paint;
}

fn composer_radii(r: *Report, d: *Driver, app: *App, ctx: *ymui.Context) !void {
    const card = control_paint(ctx, .prompt_card);
    r.number("card-fill-radius", 16, card.fill_radius, 0);
    r.number("card-focus-border-radius", 16, card.border_radius, 0);
    r.number("send-fill-radius", 14, control_paint(ctx, .send).fill_radius, 0);
    const ghosts = [_]Tag{ .attach, .model, .access, .mic };
    inline for (ghosts) |tag| {
        r.flag(
            @tagName(tag) ++ "-idle-clear",
            bounds(ctx, tag) != null and control_paint(ctx, tag).fill_radius == null,
        );
    }
    inline for (ghosts) |tag| {
        if (bounds(ctx, tag) != null) {
            try d.script.move_to(ctx, @tagName(tag));
            _ = try d.settle(ctx, app);
        }
        r.number(
            @tagName(tag) ++ "-hover-radius",
            if (tag == .attach) 14 else 7,
            control_paint(ctx, tag).fill_radius,
            0,
        );
    }
    try d.script.move_to(ctx, "prompt");
    _ = try d.settle(ctx, app);
}

// Join the displayed pieces of a command name, not its internal palette action. A renderer
// may split the slash from the name. Labels and descriptions must both be visible.
const Suggestion = enum { @"/compact", @"/btw", @"/plan" };
const Rows = struct {
    names: [16][96]u8 = undefined,
    sizes: [16]usize = undefined,
    details: [16]ymui.event.Span = undefined,
    boxes: [16]Rect = undefined,
    count: u8 = 0,

    fn read(ctx: *const ymui.Context, menu: Rect) error{ TooManyRows, LabelTooLong }!Rows {
        var rows: Rows = .{};
        var part = false;
        for (ctx.commands.items) |cmd| {
            if (cmd.kind != .text or cmd.z == 0 or !menu.contains(cmd.box.center())) continue;
            const value = ctx.event_text(cmd.kind.text.text);
            if (std.mem.startsWith(u8, value, "/")) {
                if (rows.count == rows.names.len) return error.TooManyRows;
                const i = rows.count;
                rows.count += 1;
                rows.boxes[i] = cmd.box;
                rows.details[i] = .empty;
                rows.sizes[i] = 0;
                part = value.len == 1;
            } else if (rows.count == 0) continue else if (!part) {
                rows.details[rows.count - 1] = cmd.kind.text.text;
                continue;
            } else part = false;
            const i = rows.count - 1;
            const n = rows.sizes[i];
            if (n + value.len > rows.names[i].len) return error.LabelTooLong;
            @memcpy(rows.names[i][n..][0..value.len], value);
            rows.sizes[i] += value.len;
        }
        return rows;
    }

    fn name(rows: *const Rows, i: usize) []const u8 {
        return if (i < rows.count) rows.names[i][0..rows.sizes[i]] else "missing";
    }

    fn selected(rows: *const Rows, ctx: *const ymui.Context) []const u8 {
        const region = bounds(ctx, .menu_selected) orelse return "missing";
        for (rows.boxes[0..rows.count], 0..) |b, i| {
            if (region.contains(b.center())) return rows.name(i);
        }
        return "missing";
    }
};

fn popup(r: *Report, ctx: *const ymui.Context, rows: *const Rows) void {
    const card = card_box(ctx);
    const menu = bounds(ctx, .menu);
    const caret = ctx.extras.caret;
    const both = card != null and menu != null;
    r.rect("popup", box(281, 707, 560, 86), menu, 0.5);
    r.number("popup-inset-left", 13, if (both) menu.?.x - card.?.x else null, 0.5);
    r.number("popup-inset-right", 7, if (both) right(card.?) - right(menu.?) else null, 0.5);
    // The GUI uses the text line rect as the IME anchor. Its bottom is not the anchor.
    r.number(
        "popup-anchor-gap",
        4,
        if (menu != null and caret != null) caret.?.box.y - bottom(menu.?) else null,
        0,
    );
    r.rect("selected-hit", box(285, 711, 552, 26), bounds(ctx, .menu_selected), 0.5);
    r.number("visible-rows", 3, @floatFromInt(rows.count), 0);
    const names = [_][]const u8{ "/compact", "/btw", "/plan" };
    const details = [_][]const u8{
        "Compress the context now (one summary of the older steps; not sent)",
        "Ask on the side, in a copy of this session (⌘N)",
        "Show the project's plan here (not sent)",
    };
    inline for (.{ "compact", "btw", "plan" }, 0..) |label, i| {
        r.string(label ++ "-label", names[i], rows.name(i));
        r.string(
            label ++ "-description",
            details[i],
            if (i < rows.count) ctx.event_text(rows.details[i]) else "missing",
        );
    }
    r.string("first-selection", "/compact", rows.selected(ctx));
}

fn key(d: *Driver, app: *App, ctx: *ymui.Context, code: ymui.event.KeyCode) !void {
    try d.script.press_key(code, .{});
    _ = try d.settle(ctx, app);
}

fn timeline_anchor(ctx: *const ymui.Context) ?Rect {
    const region = bounds(ctx, .timeline) orelse return null;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text or !region.contains(cmd.box.center())) continue;
        if (std.mem.eql(u8, ctx.event_text(cmd.kind.text.text), "explain the main file")) {
            return cmd.box;
        }
    }
    return null;
}

fn visible_rows(ctx: *const ymui.Context) !Rows {
    return Rows.read(ctx, bounds(ctx, .menu) orelse return .{});
}

fn exercise(r: *Report, d: *Driver, app: *App, ctx: *ymui.Context) !void {
    // Expand work where the app draws a disclosure. This is an actual pointer event.
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.startsWith(u8, ctx.event_text(cmd.kind.text.text), "Show Work")) {
            try d.script.click(cmd.box.center());
            _ = try d.settle(ctx, app);
            break;
        }
    }
    try d.script.click_tag(ctx, "prompt");
    _ = try d.settle(ctx, app);
    const before = card_box(ctx) orelse return error.MissingPrompt;
    try d.script.type_char('/');
    _ = try d.settle(ctx, app);
    var rows = try visible_rows(ctx);
    composer(r, ctx);
    popup(r, ctx, &rows);
    r.rect("opening-keeps-card", before, card_box(ctx), 0);
    try composer_radii(r, d, app, ctx);
    const anchor = timeline_anchor(ctx);
    const cursor = app.view.cursor;
    try key(d, app, ctx, .down);
    rows = try visible_rows(ctx);
    r.string("down-selects-btw", "/btw", rows.selected(ctx));
    r.flag(
        "down-keeps-timeline",
        anchor != null and std.meta.eql(anchor, timeline_anchor(ctx)) and cursor == app.view.cursor,
    );
    try key(d, app, ctx, .up);
    rows = try visible_rows(ctx);
    r.string("up-selects-compact", "/compact", rows.selected(ctx));
    try key(d, app, ctx, .up);
    rows = try visible_rows(ctx);
    r.string("up-wraps-to-plan", "/plan", rows.selected(ctx));
    r.flag(
        "up-keeps-timeline",
        anchor != null and std.meta.eql(anchor, timeline_anchor(ctx)) and cursor == app.view.cursor,
    );
    try key(d, app, ctx, .escape);
    r.flag("escape-closes", bounds(ctx, .menu) == null);
    r.string("escape-keeps-text", "/", app.composer.text());
    try d.script.type_char('b');
    _ = try d.settle(ctx, app);
    r.string("escape-returns-focus", "/b", app.composer.text());
    try key(d, app, ctx, .backspace);
    try key(d, app, ctx, .backspace);
    try d.script.type_char('/');
    _ = try d.settle(ctx, app);
    rows = try visible_rows(ctx);
    // Hit the actual displayed command, independent of its order and geometry. The order
    // assertion must not keep the click assertion from testing a click on the correct row.
    for (rows.boxes[0..rows.count], 0..) |b, i| {
        if (std.meta.stringToEnum(Suggestion, rows.name(i)) == .@"/btw") {
            try d.script.click(b.center());
            _ = try d.settle(ctx, app);
            break;
        }
    }
    r.string("click-inserts-btw", "/btw ", app.composer.text());
    r.flag("click-closes", bounds(ctx, .menu) == null);
    r.flag("click-does-not-submit", app.take_intent() != .submit);
    try d.script.type_char('x');
    _ = try d.settle(ctx, app);
    r.string("click-returns-focus", "/btw x", app.composer.text());
}

test "visual acceptance: focused composer and three slash suggestions" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    try scene.load(&app, arena.allocator());
    const ctx = try ymui.Context.create(gpa, .{ .reduce_motion = true });
    defer ctx.destroy(gpa);
    var d: Driver = .{
        .inner = undefined,
        .script = .{ .gpa = gpa },
        .clock_ms = 1000,
        .frame_ms = 0,
    };
    try d.inner.init(gpa, std.testing.io, .{
        .target = .offscreen,
        .width = 1400,
        .height = 900,
        .density = 2,
        .display = .{ .reduce_motion = true },
    });
    defer d.inner.deinit();
    defer d.script.deinit();
    _ = try d.settle(ctx, &app);
    var report: Report = .{};
    try exercise(&report, &d, &app, ctx);
    try std.testing.expectEqual(0, report.failed);
}
