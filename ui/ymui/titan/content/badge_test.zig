//! Badges and key caps through whole frames: tones, the chip look, no events and no tab
//! stop, and the geometry in cells and pixels.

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

const badges = @import("badges.zig");
const KeyHint = @import("../controls/key_hint.zig");
const Badge = @import("kit_badge.zig");
const KitTag = @import("tag.zig");

const Chips = struct {
    disabled: bool = false,

    pub fn run(screen: Chips, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
        try Badge.draw(ctx, @src(), "n", .{ .tag = "neutral", .disabled = screen.disabled });
        try Badge.draw(ctx, @src(), "3", .{
            .tag = "accent",
            .tone = .accent,
            .disabled = screen.disabled,
        });
        const look: KeyHint.Look = .{ .tag = "kbd", .disabled = screen.disabled };
        try KeyHint.put(ctx, @src(), "Cmd+K", look);
        element.box_end(ctx);
    }
};

test "ymui badge: the tones are theme tokens" {
    const tokens = [_]command.ColorToken{ .muted, .accent, .success, .warning, .danger };
    for (std.enums.values(badges.Tone), tokens) |tone, token| {
        try std.testing.expectEqual(token, badges.tone_color(tone));
    }
}

test "ymui badge: the geometry and the looks in pixels" {
    var probe: Probe(Chips) = try .init(pixels, .{});
    defer probe.deinit();
    _ = try probe.settle(Chips{});
    // A pill as high as a compact control: small text (7 per glyph) and md on each side.
    const neutral = try probe.box_of("neutral");
    try std.testing.expectEqual(Rect{ .x = 4, .y = 4, .width = 23, .height = 18 }, neutral);
    const accent = try probe.box_of("accent");
    try std.testing.expectEqual(Rect{ .x = 31, .y = 4, .width = 23, .height = 18 }, accent);
    try std.testing.expectEqual(accent.center().y, probe.shown("3").?.center().y);
    // A key cap: mono text (8 per glyph) and sm on each side.
    const cap = try probe.box_of("kbd");
    try std.testing.expectEqual(Rect{ .x = 58, .y = 4, .width = 48, .height = 18 }, cap);
    try std.testing.expect(probe.recorded_has("radius=pill tag=neutral"));
    try std.testing.expect(probe.recorded_has("role=small color=text \"n\""));
    try std.testing.expect(probe.recorded_has("color=accent kind=thin radius=pill"));
    try std.testing.expect(probe.recorded_has("role=small color=accent_text \"3\""));
    try std.testing.expect(probe.recorded_has("radius=chip tag=kbd"));
    try std.testing.expect(probe.recorded_has("role=mono color=text \"Cmd+K\""));
}

test "ymui badge: the geometry in cells, one line and no frame" {
    var probe: Probe(Chips) = try .init(cells, .{});
    defer probe.deinit();
    _ = try probe.settle(Chips{});
    const neutral = try probe.box_of("neutral");
    try std.testing.expectEqual(Rect{ .x = 1, .y = 1, .width = 3, .height = 1 }, neutral);
    const accent = try probe.box_of("accent");
    try std.testing.expectEqual(Rect{ .x = 5, .y = 1, .width = 3, .height = 1 }, accent);
    const cap = try probe.box_of("kbd");
    try std.testing.expectEqual(Rect{ .x = 9, .y = 1, .width = 5, .height = 1 }, cap);
    try std.testing.expect(!probe.recorded_has("border "));
    try std.testing.expect(probe.recorded_has("role=small color=accent_text \"3\""));
}

test "ymui badge: no click, no focus, no tab stop and no ring" {
    for ([_]Metrics{ cells, pixels }) |frame_metrics| {
        var probe: Probe(Chips) = try .init(frame_metrics, .{});
        defer probe.deinit();
        _ = try probe.settle(Chips{});
        try probe.t.click_tag(probe.ctx, "accent");
        _ = try probe.settle(Chips{});
        try std.testing.expectEqual(Id.none, probe.ctx.focus);
        try probe.t.press_key(.tab, .{});
        try probe.t.press_key(.enter, .{});
        _ = try probe.settle(Chips{});
        try std.testing.expectEqual(Id.none, probe.ctx.focus);
        try std.testing.expect(!probe.ring_shown());
    }
}

test "ymui badge: disabled is faint in every tone" {
    var probe: Probe(Chips) = try .init(pixels, .{});
    defer probe.deinit();
    _ = try probe.settle(Chips{ .disabled = true });
    try std.testing.expect(probe.recorded_has("role=small color=faint \"n\""));
    try std.testing.expect(probe.recorded_has("role=small color=faint \"3\""));
    try std.testing.expect(probe.recorded_has("role=mono color=faint \"Cmd+K\""));
    try std.testing.expect(!probe.recorded_has("color=accent"));
}
const Tag = struct {
    fired: *u32,
    disabled: bool = false,
    removable: bool = true,

    pub fn run(screen: Tag, ctx: *Context) Error!void {
        if ((try KitTag.draw(ctx, @src(), "Zig", .{
            .tag = "chip",
            .remove_tag = "remove",
            .remove_label = "Remove Zig",
            .disabled = screen.disabled,
            .removable = screen.removable,
        })).removed) screen.fired.* += 1;
    }
};

test "ymui badge: a tag lays out its close button and removes only on activation" {
    const sizes = [_]Metrics{ cells, pixels };
    for (sizes, [_]f32{ 1, 18 }, [_]f32{ 7, 59 }) |frame_metrics, height, width| {
        var probe: Probe(Tag) = try .init(frame_metrics, .{});
        defer probe.deinit();
        var fired: u32 = 0;
        const screen: Tag = .{ .fired = &fired };
        _ = try probe.settle(screen);
        const chip = try probe.box_of("chip");
        const remove = try probe.box_of("remove");
        try std.testing.expectEqual(height, chip.height);
        try std.testing.expectEqual(width, chip.width);
        try std.testing.expectEqual(chip.center().y, remove.center().y);
        try std.testing.expect(probe.shown("Zig").?.x < remove.x);
        try probe.t.click_tag(probe.ctx, "remove");
        _ = try probe.settle(screen);
        try std.testing.expectEqual(1, fired);
        try probe.t.press_key(.enter, .{});
        _ = try probe.settle(screen);
        try std.testing.expectEqual(2, fired);
        try probe.t.type_char(' ');
        _ = try probe.settle(screen);
        try std.testing.expectEqual(3, fired);
    }
}

test "ymui badge: a disabled or fixed tag does not take focus or request removal" {
    var probe: Probe(Tag) = try .init(cells, .{});
    defer probe.deinit();
    var fired: u32 = 0;
    var screen: Tag = .{ .fired = &fired, .disabled = true };
    _ = try probe.settle(screen);
    try probe.t.click_tag(probe.ctx, "remove");
    try probe.t.press_key(.tab, .{});
    try probe.t.press_key(.enter, .{});
    _ = try probe.settle(screen);
    try std.testing.expectEqual(0, fired);
    try std.testing.expectEqual(Id.none, probe.ctx.focus);
    screen.removable = false;
    _ = try probe.settle(screen);
    try std.testing.expect(probe.ctx.find_tag("remove") == null);
}

test "ymui badge: tag keeps symmetric md horizontal insets at s1 and s2" {
    for ([_]f32{ 1, 2 }) |density| {
        const frame_metrics = Metrics.pixels(.{ .width = 400, .height = 200 }, 1)
            .with_density(density);
        var probe: Probe(Tag) = try .init(frame_metrics, .{});
        defer probe.deinit();
        var fired: u32 = 0;
        _ = try probe.settle(.{ .fired = &fired, .removable = false });
        const chip = try probe.box_of("chip");
        const label = probe.shown("Zig") orelse return error.MissingLabel;
        const left = label.x - chip.x;
        const right = (chip.x + chip.width) - (label.x + label.width);
        const expected: f32 = @floatFromInt(frame_metrics.space(.md));
        try std.testing.expectApproxEqAbs(expected, left, 1.0 / density);
        try std.testing.expectApproxEqAbs(expected, right, 1.0 / density);
        try std.testing.expectApproxEqAbs(left, right, 1.0 / density);
    }
}

test "ymui kit: toggle uses toggle_on tokens and primary shortcut uses btn_primary_kbd_fg" {
    const KitToggle = @import("../controls/kit_toggle.zig");
    const KitButton = @import("../controls/kit_button.zig");
    const themes = @import("ymui").themes;
    const ControlsScreen = struct {
        on: *bool,
        pub fn run(self: @This(), ctx: *Context) Error!void {
            _ = try @import("ymui").element.box_begin(ctx, @src(), .{ .gap = .sm });
            defer @import("ymui").element.box_end(ctx);
            _ = try KitToggle.draw(ctx, @src(), "Active", self.on, .{ .tag = "tog" });
            _ = try KitButton.draw(ctx, @src(), "Send", .{
                .tag = "btn",
                .variant = .primary,
                .shortcut = "⌘↵",
            });
        }
    };
    const frame_metrics = Metrics.pixels(.{ .width = 400, .height = 120 }, 1);
    const light = themes.canonical_theme(.ymir_light);
    const sem = themes.canonical_tokens(.ymir_light);
    const ctx = try Context.create(gpa, .{ .theme = light });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var on = true;
    const screen: ControlsScreen = .{ .on = &on };
    _ = try t.settle(ctx, screen);
    const frame = try renderer.run_frame(ctx, &t, screen);
    try std.testing.expect(ctx.find_tag("tog") != null);
    try std.testing.expect(ctx.find_tag("btn") != null);
    var saw_toggle_bg = false;
    var saw_toggle_knob = false;
    var saw_kbd_bg = false;
    var saw_kbd_fg = false;
    for (frame.commands) |cmd| switch (cmd.kind) {
        .rectangle => |rect| {
            if (std.meta.eql(rect.color, sem.toggle_on_bg)) saw_toggle_bg = true;
            if (std.meta.eql(rect.color, sem.toggle_on_knob)) saw_toggle_knob = true;
            if (std.meta.eql(rect.color, sem.btn_primary_kbd_bg)) saw_kbd_bg = true;
        },
        .text => |txt| {
            if (std.mem.eql(u8, frame.bytes(txt.text), "⌘↵")) {
                try std.testing.expectEqual(sem.btn_primary_kbd_fg, txt.color);
                saw_kbd_fg = true;
            }
        },
        else => {},
    };
    try std.testing.expect(saw_toggle_bg);
    try std.testing.expect(saw_toggle_knob);
    try std.testing.expect(saw_kbd_bg);
    try std.testing.expect(saw_kbd_fg);
}

test "ymui badge: failed inline chip keeps chip radius" {
    const FailedChip = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try KitTag.draw(ctx, @src(), "bad/path.zig", .{
                .tag = "failed_chip",
                .chip_kind = .file,
                .chip_state = .failed,
            });
        }
    };
    const frame_metrics = Metrics.pixels(.{ .width = 320, .height = 100 }, 1);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, FailedChip{});
    const frame = try renderer.run_frame(ctx, &t, FailedChip{});
    const chip_radius = frame_metrics.radius(.chip);
    var saw_chip_rect = false;
    for (frame.commands) |cmd| switch (cmd.kind) {
        .rectangle => |rect| {
            if (rect.radius == chip_radius) saw_chip_rect = true;
        },
        else => {},
    };
    try std.testing.expect(saw_chip_rect);
}
