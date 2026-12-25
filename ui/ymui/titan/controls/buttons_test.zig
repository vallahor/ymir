//! The buttons through whole frames: pointer, keys, disabled and loading, the focus ring
//! after Tab only, the heights of the sizes, and the geometry in cells and pixels.

const std = @import("std");
const metrics = @import("ymui").metrics;
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const renderer = @import("ymui").renderer;
const Id = @import("ymui").id.Id;
const Testing = @import("ymui").testing.Testing;

const Context = context.Context;
const Error = context.Error;
const Metrics = metrics.Metrics;
const Rect = metrics.Rect;
const gpa = std.testing.allocator;

const pixels: Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
const cells: Metrics = .cells(40, 10);

/// A context and the testing renderer, running `Screen`.
fn Probe(comptime Screen: type) type {
    return struct {
        const P = @This();

        ctx: *Context,
        t: Testing,

        fn init(frame_metrics: Metrics, options: context.Options) !P {
            return .{ .ctx = try Context.create(gpa, options), .t = .init(gpa, frame_metrics) };
        }

        fn deinit(probe: *P) void {
            probe.t.deinit();
            probe.ctx.destroy(gpa);
        }

        fn settle(probe: *P, screen: Screen) !u32 {
            return probe.t.settle(probe.ctx, screen);
        }

        /// One frame at `clock_ms`.
        fn frame_at(probe: *P, clock_ms: u64, screen: Screen) !command.Frame {
            probe.t.clock_ms = clock_ms;
            return renderer.run_frame(probe.ctx, &probe.t, screen);
        }

        fn id_of(probe: *const P, tag: []const u8) !Id {
            return probe.ctx.find_tag(tag) orelse error.TagNotFound;
        }

        fn box_of(probe: *const P, tag: []const u8) !Rect {
            return probe.ctx.box_of(try probe.id_of(tag)) orelse error.TagNotFound;
        }

        fn recorded_has(probe: *P, part: []const u8) bool {
            return std.mem.find(u8, probe.t.recorded(), part) != null;
        }

        /// A focus ring: a border in the focus color or of the focus kind.
        fn ring_shown(probe: *P) bool {
            return probe.recorded_has("color=focus kind=") or probe.recorded_has("kind=focus");
        }

        /// The box of the first text command that shows `label`.
        fn shown(probe: *P, label: []const u8) ?Rect {
            std.debug.assert(label.len <= label_bytes_max);
            var buffer: [label_bytes_max + 2]u8 = undefined;
            const quoted = std.mem.print(&buffer, "\"{s}\"", .{label}) catch unreachable;
            return record_box(probe.t.recorded(), "text ", quoted);
        }

        /// The box of the first rectangle in the color `token`.
        fn rect_in(probe: *P, token: command.ColorToken) ?Rect {
            var buffer: [label_bytes_max]u8 = undefined;
            const part = std.mem.print(&buffer, "color={t} ", .{token}) catch unreachable;
            return record_box(probe.t.recorded(), "rectangle ", part);
        }
    };
}

const label_bytes_max = 32;
const record_lines_max = 4096;

/// The box on the first record line that starts with `head` and holds `part`.
fn record_box(recorded: []const u8, head: []const u8, part: []const u8) ?Rect {
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    for (0..record_lines_max) |_| {
        const line = lines.next() orelse return null;
        if (!std.mem.startsWith(u8, line, head)) continue;
        if (std.mem.find(u8, line, part) == null) continue;
        var words = std.mem.tokenizeAny(u8, line[head.len..], " ,x");
        var values: [4]f32 = undefined;
        for (&values) |*value| {
            const word = words.next() orelse return null;
            value.* = std.fmt.parseFloat(f32, word) catch return null;
        }
        return .{ .x = values[0], .y = values[1], .width = values[2], .height = values[3] };
    }
    std.debug.panic("the record has more than {d} lines", .{record_lines_max});
}

const Button = @import("kit_button.zig");
const IconButton = @import("icon_button.zig");

/// The button under test (`first`) and a plain one after it (`second`).
const Pair = struct {
    options: Button.Options = .{},
    fired: *u32,
    second_fired: *u32,

    pub fn run(screen: Pair, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
        var options = screen.options;
        options.tag = "first";
        if (try Button.draw(ctx, @src(), "Save", options)) screen.fired.* += 1;
        if (try Button.draw(ctx, @src(), "Next", .{ .tag = "second" })) {
            screen.second_fired.* += 1;
        }
        element.box_end(ctx);
    }
};

test "ymui buttons: each variant has its style" {
    const expected = [_]@import("ymui").style.StyleId{
        .tinted, .filled, .subtle, .danger, .icon, .link,
    };
    for (std.enums.values(Button.Variant), expected) |variant, style| {
        try std.testing.expectEqual(style, variant.style());
    }
}

test "ymui buttons: a click fires once and gives the focus without a ring" {
    for ([_]Metrics{ cells, pixels }) |frame_metrics| {
        var probe: Probe(Pair) = try .init(frame_metrics, .{});
        defer probe.deinit();
        var fired: u32 = 0;
        var second: u32 = 0;
        const screen: Pair = .{ .fired = &fired, .second_fired = &second };
        _ = try probe.settle(screen);
        try std.testing.expectEqual(0, fired);
        try probe.t.click_tag(probe.ctx, "first");
        _ = try probe.settle(screen);
        try std.testing.expectEqual(1, fired);
        try std.testing.expectEqual(0, second);
        try std.testing.expectEqual(try probe.id_of("first"), probe.ctx.focus);
        try std.testing.expect(!probe.ctx.tabs.visible);
        try std.testing.expect(!probe.ring_shown());
        // A press outside and a release on the button is no click.
        const size = frame_metrics.size;
        try probe.t.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = .{ .x = size.width - 1, .y = size.height - 1 },
        } });
        try probe.t.push(.{ .mouse = .{
            .button = .left,
            .action = .release,
            .position = try Testing.center_of(probe.ctx, "first"),
        } });
        _ = try probe.settle(screen);
        try std.testing.expectEqual(1, fired);
    }
}

test "ymui buttons: Enter and Space fire after Tab; other keys do not; Tab moves on" {
    var probe: Probe(Pair) = try .init(pixels, .{});
    defer probe.deinit();
    var fired: u32 = 0;
    var second: u32 = 0;
    const screen: Pair = .{ .fired = &fired, .second_fired = &second };
    _ = try probe.settle(screen);
    const before = try probe.box_of("first");
    try std.testing.expect(!probe.ring_shown());
    try probe.t.press_key(.tab, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(try probe.id_of("first"), probe.ctx.focus);
    try std.testing.expect(probe.ctx.tabs.visible);
    // The ring shows after Tab, and the box does not move.
    try std.testing.expect(probe.ring_shown());
    try std.testing.expectEqual(before, try probe.box_of("first"));
    try probe.t.press_key(.enter, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(1, fired);
    try probe.t.type_char(' ');
    _ = try probe.settle(screen);
    try std.testing.expectEqual(2, fired);
    try probe.t.press_key(.left, .{});
    try probe.t.press_key(.down, .{});
    try probe.t.type_char('x');
    _ = try probe.settle(screen);
    try std.testing.expectEqual(2, fired);
    try probe.t.press_key(.tab, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(try probe.id_of("second"), probe.ctx.focus);
    try probe.t.press_key(.enter, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(2, fired);
    try std.testing.expectEqual(1, second);
}

test "ymui buttons: disabled and loading take no click and no tab stop" {
    const cases = [_]Button.Options{ .{ .disabled = true }, .{ .loading = true } };
    for (cases) |options| {
        var probe: Probe(Pair) = try .init(cells, .{});
        defer probe.deinit();
        var fired: u32 = 0;
        var second: u32 = 0;
        const screen: Pair = .{ .options = options, .fired = &fired, .second_fired = &second };
        _ = try probe.frame_at(0, screen);
        _ = try probe.frame_at(0, screen);
        try probe.t.click_tag(probe.ctx, "first");
        _ = try probe.frame_at(0, screen);
        try std.testing.expectEqual(0, fired);
        try std.testing.expect(probe.ctx.focus != try probe.id_of("first"));
        try probe.t.press_key(.tab, .{});
        _ = try probe.frame_at(0, screen);
        try std.testing.expectEqual(try probe.id_of("second"), probe.ctx.focus);
        try probe.t.press_key(.tab, .{});
        _ = try probe.frame_at(0, screen);
        try std.testing.expectEqual(try probe.id_of("second"), probe.ctx.focus);
        try std.testing.expect(probe.recorded_has("color=faint \"Save\""));
        // Loading shows the loader circle in place of the leading icon.
        try std.testing.expectEqual(options.loading, probe.recorded_has("icon=loader_circle"));
    }
}

test "ymui buttons: danger tints use calm Targino tokens under normal, hover, pressed and loading" {
    var probe: Probe(Pair) = try .init(pixels, .{});
    defer probe.deinit();
    var fired: u32 = 0;
    var second: u32 = 0;
    var screen: Pair = .{
        .options = .{ .variant = .danger },
        .fired = &fired,
        .second_fired = &second,
    };
    const sem = @import("ymui").themes.tokens_of(&command.Theme.default);
    _ = try probe.frame_at(0, screen);
    try expect_danger_rgba(try probe.frame_at(0, screen), sem.btn_danger_bg, sem.btn_danger_fg);

    const position = try Testing.center_of(probe.ctx, "first");
    try probe.t.move_to(probe.ctx, "first");
    try expect_danger_rgba(
        try probe.frame_at(0, screen),
        sem.btn_danger_hover_bg,
        sem.btn_danger_hover_fg,
    );
    try probe.t.push(.{ .mouse = .{ .action = .press, .button = .left, .position = position } });
    try expect_danger(try probe.frame_at(0, screen), 90, .strong, 255);
    try probe.t.push(.{ .mouse = .{ .action = .release, .button = .left, .position = position } });
    try expect_danger_rgba(
        try probe.frame_at(0, screen),
        sem.btn_danger_hover_bg,
        sem.btn_danger_hover_fg,
    );
    try std.testing.expectEqual(1, fired);

    screen.options.disabled = true;
    try expect_danger(try probe.frame_at(0, screen), 8, .muted, 180);
    try probe.t.click_tag(probe.ctx, "first");
    try expect_danger(try probe.frame_at(0, screen), 8, .muted, 180);
    try std.testing.expectEqual(1, fired);

    screen.options.disabled = false;
    screen.options.loading = true;
    try expect_danger_rgba(try probe.frame_at(0, screen), sem.btn_danger_bg, sem.btn_danger_fg);
    try probe.t.click_tag(probe.ctx, "first");
    try expect_danger_rgba(try probe.frame_at(0, screen), sem.btn_danger_bg, sem.btn_danger_fg);
    try std.testing.expect(probe.recorded_has("icon=loader_circle"));
    try std.testing.expectEqual(1, fired);
}

fn expect_danger_rgba(
    frame: command.Frame,
    fill: command.Rgba,
    ink: command.Rgba,
) !void {
    var saw_fill = false;
    var saw_ink = false;
    for (frame.commands) |*item| switch (item.kind) {
        .rectangle => |rect| {
            const data = frame.user_data(item) orelse continue;
            if (!std.mem.eql(u8, frame.bytes(data.tag), "first")) continue;
            try std.testing.expectEqual(fill, rect.color);
            saw_fill = true;
        },
        .text => |label| {
            if (!std.mem.eql(u8, frame.bytes(label.text), "Save")) continue;
            try std.testing.expectEqual(ink, label.color);
            saw_ink = true;
        },
        else => {},
    };
    try std.testing.expect(saw_fill);
    try std.testing.expect(saw_ink);
}

fn expect_danger(
    frame: command.Frame,
    fill_alpha: u8,
    ink_token: command.ColorToken,
    ink_alpha: u8,
) !void {
    const theme = &command.Theme.default;
    var fill = theme.rgba(.danger);
    fill.a = fill_alpha;
    var ink = theme.rgba(ink_token);
    ink.a = ink_alpha;
    try expect_danger_rgba(frame, fill, ink);
}

test "ymui buttons: a terminal has no tint, so a danger button keeps the danger ink" {
    const theme = @import("ymui").themes.theme(.terminal);
    var probe: Probe(Pair) = try .init(cells, .{ .theme = theme });
    defer probe.deinit();
    for ([_]@import("ymui").style.States{ .{}, .{ .hover = true }, .{ .on = true } }) |states| {
        const resolved = element.resolve(probe.ctx, .danger, .none, states);
        try std.testing.expectEqual(command.ColorToken.danger, resolved.text());
        try std.testing.expectEqual(command.ColorToken.clear, resolved.look.fill);
    }
    const off = element.resolve(probe.ctx, .danger, .none, .{ .disabled = true });
    try std.testing.expectEqual(command.ColorToken.muted, off.text());
}

test "ymui buttons: a link underlines its text while hovered" {
    var probe: Probe(Pair) = try .init(pixels, .{});
    defer probe.deinit();
    var fired: u32 = 0;
    var second: u32 = 0;
    const screen: Pair = .{
        .options = .{ .variant = .link },
        .fired = &fired,
        .second_fired = &second,
    };
    _ = try probe.settle(screen);
    try std.testing.expect(!probe.recorded_has("underline"));
    try probe.t.move_to(probe.ctx, "first");
    _ = try probe.settle(screen);
    try std.testing.expect(probe.recorded_has("\"Save\" underline"));
}

test "ymui buttons: the sizes give the control heights and their side padding" {
    const heights = [_]f32{ 18, 22, 28, 32 };
    for (std.enums.values(metrics.ControlSize), heights) |size, height| {
        var probe: Probe(Pair) = try .init(pixels, .{});
        defer probe.deinit();
        var fired: u32 = 0;
        var second: u32 = 0;
        const screen: Pair = .{
            .options = .{ .variant = .subtle, .size = size },
            .fired = &fired,
            .second_fired = &second,
        };
        _ = try probe.settle(screen);
        const box = try probe.box_of("first");
        const label = probe.shown("Save").?;
        const side: metrics.Space = switch (size) {
            .compact => .sm,
            .default => .toolbar_pad,
            .medium, .large => .md,
        };
        try std.testing.expectEqual(height, box.height);
        try std.testing.expectEqual(pixels.gap(side), label.x - box.x);
        try std.testing.expectEqual(pixels.gap(side), box.x + box.width - label.x - label.width);
        try std.testing.expectEqual(box.center().y, label.center().y);
    }
    // Cells: one line for a frameless variant, three for a framed one.
    for ([_]Button.Variant{ .subtle, .secondary }, [_]f32{ 1, 3 }) |variant, height| {
        var probe: Probe(Pair) = try .init(cells, .{});
        defer probe.deinit();
        var fired: u32 = 0;
        var second: u32 = 0;
        const screen: Pair = .{
            .options = .{ .variant = variant, .size = .large },
            .fired = &fired,
            .second_fired = &second,
        };
        _ = try probe.settle(screen);
        try std.testing.expectEqual(height, (try probe.box_of("first")).height);
    }
}

// no reference test: ymui framed button geometry (Zig-only kit; commit f705cf4e)
test "ymui buttons: the geometry of a button with icons in pixels" {
    var probe: Probe(Pair) = try .init(pixels, .{});
    defer probe.deinit();
    var fired: u32 = 0;
    var second: u32 = 0;
    const screen: Pair = .{
        .options = .{ .icon = .check, .trailing_icon = .chevron_down },
        .fired = &fired,
        .second_fired = &second,
    };
    _ = try probe.settle(screen);
    const box = try probe.box_of("first");
    const leading = probe.shown(command.Icon.check.glyph()).?;
    const label = probe.shown("Save").?;
    const trailing = probe.shown(command.Icon.chevron_down.glyph()).?;
    // Secondary keeps 6 px of clear side padding inside its 1 px border (7 px from outer edge).
    try std.testing.expectEqual(Rect{ .x = 4, .y = 4, .width = 78, .height = 22 }, box);
    try std.testing.expectEqual(7, leading.x - box.x);
    try std.testing.expectEqual(4, label.x - leading.x - leading.width);
    try std.testing.expectEqual(4, trailing.x - label.x - label.width);
    try std.testing.expectEqual(7, box.x + box.width - trailing.x - trailing.width);
    try std.testing.expectEqual(box.center().y, leading.center().y);
    try std.testing.expectEqual(box.center().y, label.center().y);
}

test "ymui buttons: the geometry of a button with an icon in cells" {
    var probe: Probe(Pair) = try .init(cells, .{});
    defer probe.deinit();
    var fired: u32 = 0;
    var second: u32 = 0;
    const screen: Pair = .{
        .options = .{ .variant = .subtle, .icon = .check },
        .fired = &fired,
        .second_fired = &second,
    };
    _ = try probe.settle(screen);
    const box = try probe.box_of("first");
    try std.testing.expectEqual(Rect{ .x = 1, .y = 1, .width = 8, .height = 1 }, box);
    const glyph = command.Icon.check.glyph();
    const leading = probe.shown(glyph).?;
    try std.testing.expectEqual(Rect{ .x = 2, .y = 1, .width = 1, .height = 1 }, leading);
    const label = probe.shown("Save").?;
    try std.testing.expectEqual(Rect{ .x = 4, .y = 1, .width = 4, .height = 1 }, label);
}

const Square = struct {
    fired: *u32,
    disabled: bool = false,

    pub fn run(screen: Square, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .padding = .sm });
        if (try IconButton.button(ctx, @src(), .settings, .{
            .tag = "gear",
            .disabled = screen.disabled,
            .tooltip_text = "Settings",
        })) screen.fired.* += 1;
        element.box_end(ctx);
    }
};

test "ymui buttons: an icon-only button is square, fires and shows its tooltip" {
    var probe: Probe(Square) = try .init(pixels, .{});
    defer probe.deinit();
    var fired: u32 = 0;
    const screen: Square = .{ .fired = &fired };
    _ = try probe.settle(screen);
    const box = try probe.box_of("gear");
    const face = probe.shown(command.Icon.settings.glyph()).?;
    try std.testing.expectEqual(
        Rect{ .x = 4, .y = 4, .width = IconButton.DEFAULT_SIDE, .height = IconButton.DEFAULT_SIDE },
        box,
    );
    try std.testing.expectEqual(box.center(), face.center());
    // The tooltip shows after the hover delay only.
    try probe.t.move_to(probe.ctx, "gear");
    _ = try probe.frame_at(10_000, screen);
    _ = try probe.frame_at(10_100, screen);
    try std.testing.expect(probe.shown("Settings") == null);
    _ = try probe.frame_at(12_000, screen);
    _ = try probe.frame_at(12_000, screen);
    try std.testing.expect(probe.shown("Settings") != null);
    try std.testing.expect(!probe.ring_shown());
    try probe.t.press_key(.tab, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(try probe.id_of("gear"), probe.ctx.focus);
    try std.testing.expect(probe.ring_shown());
    try probe.t.press_key(.enter, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(1, fired);
    // A click fires and hides the ring.
    try probe.t.click_tag(probe.ctx, "gear");
    _ = try probe.settle(screen);
    try std.testing.expectEqual(2, fired);
    try std.testing.expect(!probe.ring_shown());
}

test "ymui buttons: an icon-only button in cells is one cell, and disabled takes nothing" {
    var probe: Probe(Square) = try .init(cells, .{});
    defer probe.deinit();
    var fired: u32 = 0;
    const screen: Square = .{ .fired = &fired, .disabled = true };
    _ = try probe.settle(screen);
    const box = try probe.box_of("gear");
    try std.testing.expectEqual(Rect{ .x = 1, .y = 1, .width = 1, .height = 1 }, box);
    try probe.t.click_tag(probe.ctx, "gear");
    try probe.t.press_key(.tab, .{});
    try probe.t.press_key(.enter, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(0, fired);
    try std.testing.expectEqual(Id.none, probe.ctx.focus);
    try std.testing.expect(!probe.ring_shown());
}

test "ymui buttons: IconButton pixel sides follow 18/20/24/28 at 1x and 2x with centered icons" {
    const Sized = struct {
        size: metrics.ControlSize,
        pub fn run(screen: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .padding = .sm });
            _ = try IconButton.button(ctx, @src(), .settings, .{
                .tag = "btn",
                .size = screen.size,
            });
            element.box_end(ctx);
        }
    };
    const sizes = [_]metrics.ControlSize{ .compact, .default, .medium, .large };
    const sides_1x = [_]f32{ 18, IconButton.DEFAULT_SIDE, 24, 28 };
    for ([_]f32{ 1, 2 }) |scale| {
        const frame = metrics.Metrics.pixels(
            .{ .width = 240 * scale, .height = 120 * scale },
            scale,
        );
        for (sizes, sides_1x) |size, side_1x| {
            var probe: Probe(Sized) = try .init(frame, .{});
            defer probe.deinit();
            _ = try probe.settle(.{ .size = size });
            const box = try probe.box_of("btn");
            const face = probe.shown(command.Icon.settings.glyph()).?;
            const expected = side_1x * scale;
            try std.testing.expectEqual(expected, box.width);
            try std.testing.expectEqual(expected, box.height);
            try std.testing.expectEqual(expected, IconButton.side_of(&frame, size));
            try std.testing.expect(face.width < box.width);
            try std.testing.expect(face.height < box.height);
            try std.testing.expectEqual(box.center(), face.center());
        }
    }
    for (sizes) |size| {
        var probe: Probe(Sized) = try .init(cells, .{});
        defer probe.deinit();
        _ = try probe.settle(.{ .size = size });
        const box = try probe.box_of("btn");
        try std.testing.expectEqual(@as(f32, 1), box.width);
        try std.testing.expectEqual(@as(f32, 1), box.height);
        try std.testing.expectEqual(@as(f32, 1), IconButton.side_of(&cells, size));
    }
}

const HoverReveal = struct {
    fired: *u32,
    disabled: bool = false,

    pub fn run(screen: HoverReveal, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .padding = .sm });
        if (try IconButton.button(ctx, @src(), .chevron_down, .{
            .tag = "nav_next",
            .accessible_label = "Next turn",
            .shape = .fixed,
            .side = 20,
            .radius = .chip,
            .icon_size = .normal,
            .tooltip_text = "Next turn",
            .tab = false,
            .disabled = screen.disabled,
            .hover_reveal = true,
        })) screen.fired.* += 1;
        element.box_end(ctx);
    }
};

test "ymui buttons: hover_reveal stays hidden at rest and shows icon and tip on hover" {
    var probe: Probe(HoverReveal) = try .init(pixels, .{});
    defer probe.deinit();
    var fired: u32 = 0;
    var screen: HoverReveal = .{ .fired = &fired };
    _ = try probe.settle(screen);
    const box = try probe.box_of("nav_next");
    try std.testing.expectEqual(Rect{ .x = 4, .y = 4, .width = 20, .height = 20 }, box);
    try std.testing.expect(!probe.recorded_has("icon=chevron_down"));
    try std.testing.expect(!probe.recorded_has("color=hover"));

    try probe.t.move_to(probe.ctx, "nav_next");
    _ = try probe.frame_at(10_000, screen);
    try std.testing.expect(probe.recorded_has("icon=chevron_down"));
    try std.testing.expect(probe.recorded_has("color=hover radius=chip tag=nav_next"));
    _ = try probe.frame_at(10_600, screen);
    _ = try probe.frame_at(10_600, screen);
    try std.testing.expect(probe.shown("Next turn") != null);

    try probe.t.click_tag(probe.ctx, "nav_next");
    _ = try probe.settle(screen);
    try std.testing.expectEqual(1, fired);

    // Disabled: leave to clear the post-click mute, then hover reveals dimmed icon and tip.
    screen.disabled = true;
    try probe.t.push(.{ .motion = .{ .position = .{ .x = 200, .y = 100 } } });
    _ = try probe.frame_at(15_000, screen);
    try probe.t.move_to(probe.ctx, "nav_next");
    _ = try probe.frame_at(20_000, screen);
    try std.testing.expect(probe.recorded_has("color=faint \"▾\" icon=chevron_down"));
    try std.testing.expect(!probe.recorded_has("color=hover"));
    _ = try probe.frame_at(20_600, screen);
    _ = try probe.frame_at(20_600, screen);
    try std.testing.expect(probe.shown("Next turn") != null);
    try probe.t.click_tag(probe.ctx, "nav_next");
    _ = try probe.settle(screen);
    try std.testing.expectEqual(1, fired);
}

test "ymui buttons: pixel primary keeps focus ring, active fill, and loading disabled look" {
    var probe: Probe(Pair) = try .init(pixels, .{});
    defer probe.deinit();
    var fired: u32 = 0;
    var second: u32 = 0;
    var screen: Pair = .{
        .options = .{ .variant = .primary, .shortcut = "Enter" },
        .fired = &fired,
        .second_fired = &second,
    };
    const sem = probe.ctx.options.theme;
    const sem_tok = @import("ymui").themes.tokens_of(&sem);

    // 1. Resting primary paints btn_primary_bg and btn_primary_border.
    _ = try probe.settle(screen);
    const rest = try probe.frame_at(100, screen);
    var saw_rest_fill = false;
    var saw_rest_border = false;
    for (rest.commands) |cmd| {
        if (cmd.kind == .rectangle and
            std.meta.eql(cmd.kind.rectangle.color, sem_tok.btn_primary_bg))
        {
            saw_rest_fill = true;
        }
        if (cmd.kind == .border and
            std.meta.eql(cmd.kind.border.color, sem_tok.btn_primary_border))
        {
            saw_rest_border = true;
        }
    }
    try std.testing.expect(saw_rest_fill);
    try std.testing.expect(saw_rest_border);

    // 2. Keyboard focus ring uses the tinted focus border (.strong), not btn_primary_border.
    try probe.t.press_key(.tab, .{});
    _ = try probe.settle(screen);
    const focused = try probe.frame_at(200, screen);
    var saw_focus_border = false;
    for (focused.commands) |cmd| {
        if (cmd.kind == .border and std.meta.eql(cmd.kind.border.color, sem.rgba(.strong))) {
            saw_focus_border = true;
        }
    }
    try std.testing.expect(saw_focus_border);

    // 3. Pressing shows the tinted active fill (.accent_active).
    const box = try probe.box_of("first");
    const pos = box.center();
    try probe.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = pos } });
    _ = try probe.settle(screen);
    const pressed = try probe.frame_at(300, screen);
    var saw_active_fill = false;
    for (pressed.commands) |cmd| {
        if (cmd.kind == .rectangle and
            std.meta.eql(cmd.kind.rectangle.color, sem.rgba(.accent_active)))
        {
            saw_active_fill = true;
        }
    }
    try std.testing.expect(saw_active_fill);
    try probe.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = pos } });
    _ = try probe.settle(screen);

    // 4. Loading primary uses disabled_look (selection fill, never full active btn_primary_bg).
    screen.options.loading = true;
    const loading = try probe.frame_at(400, screen);
    var saw_active_primary_while_loading = false;
    for (loading.commands) |cmd| {
        if (cmd.kind == .rectangle and
            std.meta.eql(cmd.kind.rectangle.color, sem_tok.btn_primary_bg))
        {
            saw_active_primary_while_loading = true;
        }
    }
    try std.testing.expect(!saw_active_primary_while_loading);
}
