//! The number input through whole frames: the step buttons and their limits, the typed text
//! (Enter, the loss of the focus, a bad text and Escape), the step keys in the field, the
//! disabled input, the focus ring after Tab only, and the geometry in cells and pixels.

const std = @import("std");
const metrics = @import("ymui").metrics;
const context = @import("ymui").context;
const component = @import("ymui").component;
const renderer = @import("ymui").renderer;
const number_file = @import("number_input.zig");
const NumberInput = number_file;
const Id = @import("ymui").id.Id;
const Testing = @import("ymui").testing.Testing;

const Context = context.Context;
const Error = context.Error;
const Metrics = metrics.Metrics;
const KeyCode = @import("ymui").event.KeyCode;
const gpa = std.testing.allocator;

const pixels: Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
const cells: Metrics = .cells(40, 5);
const tolerance = 0.000001;

const Screen = struct {
    value: *f64,
    changed: *bool,
    input: NumberInput = NumberInput.new(.none).max(10),

    pub fn run(screen: Screen, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{});
        const input = screen.input.value(screen.value).tag("n");
        screen.changed.* = try input.show(ctx, @src());
        component.column_end(ctx);
    }
};

const Probe = struct {
    ctx: *Context,
    t: Testing,
    screen: Screen,

    fn init(frame_metrics: Metrics, screen: Screen) !Probe {
        var probe: Probe = .{
            .ctx = try Context.create(gpa, .{}),
            .t = .init(gpa, frame_metrics),
            .screen = screen,
        };
        errdefer probe.deinit();
        _ = try probe.t.settle(probe.ctx, screen);
        return probe;
    }

    fn deinit(probe: *Probe) void {
        probe.t.deinit();
        probe.ctx.destroy(gpa);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.t.settle(probe.ctx, probe.screen);
    }

    fn key(probe: *Probe, code: KeyCode) !void {
        try probe.t.press_key(code, .{});
        try probe.settle();
    }

    fn write(probe: *Probe, text: []const u8) !void {
        try probe.t.write_text(text);
        try probe.settle();
    }

    fn bounds(probe: *Probe) !metrics.Rect {
        const id = probe.ctx.find_tag("n") orelse return error.TagNotFound;
        return probe.ctx.box_of(id) orelse error.BoxNotFound;
    }

    /// A click on the − button (the first), the field or the + button (the last).
    fn click(probe: *Probe, part: enum { less, field, more }) !void {
        const box = try probe.bounds();
        const side = box.height / 2;
        const x = switch (part) {
            .less => box.x + side,
            .field => box.x + box.width / 2,
            .more => box.x + box.width - side,
        };
        try probe.t.click(.{ .x = x, .y = box.y + side });
        try probe.settle();
    }

    fn has(probe: *Probe, line: []const u8) bool {
        return std.mem.find(u8, probe.t.recorded(), line) != null;
    }
};

test "ymui number_input: the geometry in pixels" {
    var value: f64 = 5;
    var changed = false;
    var probe: Probe = try .init(pixels, .{ .value = &value, .changed = &changed });
    defer probe.deinit();
    const box = try probe.bounds();
    const gap: f32 = @floatFromInt(probe.ctx.metrics.space(.sm));
    try std.testing.expectEqual(28 + gap + 64 + gap + 28, box.width);
    try std.testing.expectEqual(28, box.height);
    try std.testing.expect(probe.has("border 0,0 28x28 color=border kind=thin radius=group"));
    try std.testing.expect(probe.has("\"−\""));
    try std.testing.expect(probe.has("\"+\""));
    try std.testing.expect(probe.has("\"5\""));
}

test "ymui number_input: the geometry in cells" {
    var value: f64 = 5;
    var changed = false;
    var probe: Probe = try .init(cells, .{ .value = &value, .changed = &changed });
    defer probe.deinit();
    const box = try probe.bounds();
    try std.testing.expectEqual(3 + 6 + 3, box.width);
    try std.testing.expectEqual(1, box.height);
    try std.testing.expect(probe.has("text 0,0 3x1 role=ui color=text \"[−]\""));
    try std.testing.expect(probe.has("text 9,0 3x1 role=ui color=text \"[+]\""));
}

test "ymui number_input: the buttons step the value and stop at the limits" {
    var value: f64 = 9;
    var changed = false;
    var probe: Probe = try .init(pixels, .{ .value = &value, .changed = &changed });
    defer probe.deinit();
    try probe.click(.more);
    try std.testing.expectApproxEqAbs(10, value, tolerance);
    try std.testing.expect(probe.has("\"10\""));
    // At the limit the + button is faint and takes no click.
    try std.testing.expect(probe.has("role=ui color=faint \"+\""));
    try probe.click(.more);
    try std.testing.expectApproxEqAbs(10, value, tolerance);
    try std.testing.expect(!changed);
    try probe.click(.less);
    try std.testing.expectApproxEqAbs(9, value, tolerance);
    value = 0;
    try probe.settle();
    try std.testing.expect(probe.has("role=ui color=faint \"−\""));
    try probe.click(.less);
    try std.testing.expectApproxEqAbs(0, value, tolerance);
}

test "ymui number_input: a button at its limit is not a tab stop" {
    var value: f64 = 10;
    var changed = false;
    var probe: Probe = try .init(pixels, .{ .value = &value, .changed = &changed });
    defer probe.deinit();
    try probe.key(.tab);
    const less = probe.ctx.focus;
    try probe.key(.tab);
    const field = probe.ctx.focus;
    try std.testing.expect(less != Id.none);
    try std.testing.expect(field != less);
    // The + button is at its limit: Tab goes back to the − button.
    try probe.key(.tab);
    try std.testing.expectEqual(less, probe.ctx.focus);
}

test "ymui number_input: Enter parses, clamps and formats the text" {
    var value: f64 = 5;
    var changed = false;
    var probe: Probe = try .init(pixels, .{ .value = &value, .changed = &changed });
    defer probe.deinit();
    try probe.click(.field);
    try probe.key(.backspace);
    try probe.write("150");
    try std.testing.expectApproxEqAbs(5, value, tolerance);
    try probe.key(.enter);
    try std.testing.expectApproxEqAbs(10, value, tolerance);
    try std.testing.expect(probe.has("\"10\""));
    try probe.key(.backspace);
    try probe.key(.backspace);
    try probe.write("-3");
    try probe.key(.enter);
    try std.testing.expectApproxEqAbs(0, value, tolerance);
}

test "ymui number_input: the loss of the focus parses the text" {
    var value: f64 = 5;
    var changed = false;
    var probe: Probe = try .init(pixels, .{ .value = &value, .changed = &changed });
    defer probe.deinit();
    try probe.click(.field);
    try probe.key(.backspace);
    try probe.write("7");
    try probe.key(.tab);
    try std.testing.expectApproxEqAbs(7, value, tolerance);
}

test "ymui number_input: a bad text is invalid until it is fixed or Escape restores it" {
    var value: f64 = 5;
    var changed = false;
    var probe: Probe = try .init(pixels, .{ .value = &value, .changed = &changed });
    defer probe.deinit();
    try probe.click(.field);
    try probe.write("x");
    try probe.key(.enter);
    try std.testing.expectApproxEqAbs(5, value, tolerance);
    try std.testing.expect(probe.has("color=danger"));
    try std.testing.expect(probe.has("\"5x\""));
    try probe.key(.escape);
    try std.testing.expect(!probe.has("color=danger"));
    try std.testing.expect(probe.has("\"5\""));
    // A fixed text drops the invalid look.
    try probe.write("y");
    try probe.key(.enter);
    try std.testing.expect(probe.has("color=danger"));
    try probe.key(.backspace);
    try std.testing.expect(!probe.has("color=danger"));
    try std.testing.expectApproxEqAbs(5, value, tolerance);
    // A bad text stays after the loss of the focus.
    try probe.write("z");
    try probe.key(.tab);
    try std.testing.expect(probe.has("color=danger"));
    try std.testing.expectApproxEqAbs(5, value, tolerance);
}

// no reference test: `git grep -il number_input a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui number_input: the step keys in the field" {
    var value: f64 = 5;
    var changed = false;
    var probe: Probe = try .init(pixels, .{
        .value = &value,
        .changed = &changed,
        .input = NumberInput.new(.none).max(100),
    });
    defer probe.deinit();
    try probe.click(.field);
    const cases = [_]struct { code: KeyCode, value: f64 }{
        .{ .code = .up, .value = 6 },
        .{ .code = .page_up, .value = 16 },
        .{ .code = .down, .value = 15 },
        .{ .code = .page_down, .value = 5 },
        .{ .code = .page_down, .value = 0 },
        .{ .code = .down, .value = 0 },
    };
    for (cases) |case| {
        try probe.key(case.code);
        try std.testing.expectApproxEqAbs(case.value, value, tolerance);
    }
    try std.testing.expect(probe.has("\"0\""));
}

// no reference test: `git grep -il number_input a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui number_input: decimals format the value" {
    var value: f64 = 0.25;
    var changed = false;
    var probe: Probe = try .init(pixels, .{
        .value = &value,
        .changed = &changed,
        .input = NumberInput.new(.none).max(1).step(0.05).decimals(2),
    });
    defer probe.deinit();
    try std.testing.expect(probe.has("\"0.25\""));
    try probe.click(.field);
    try probe.key(.up);
    try std.testing.expectApproxEqAbs(0.3, value, tolerance);
    try std.testing.expect(probe.has("\"0.30\""));
    try probe.key(.page_up);
    try std.testing.expectApproxEqAbs(0.8, value, tolerance);
    try probe.click(.more);
    try std.testing.expectApproxEqAbs(0.85, value, tolerance);
    try std.testing.expect(probe.has("\"0.85\""));
}

// no reference test: `git grep -il number_input a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui number_input: a disabled input takes no events and no tab stop" {
    var value: f64 = 5;
    var changed = false;
    var probe: Probe = try .init(pixels, .{
        .value = &value,
        .changed = &changed,
        .input = NumberInput.new(.none).max(10).disabled(true),
    });
    defer probe.deinit();
    try probe.click(.more);
    try probe.click(.less);
    try probe.click(.field);
    try probe.key(.tab);
    try probe.key(.up);
    try std.testing.expectEqual(Id.none, probe.ctx.focus);
    try std.testing.expectApproxEqAbs(5, value, tolerance);
    try std.testing.expect(!changed);
    try std.testing.expect(probe.has("role=ui color=faint \"+\""));
}

test "ymui number_input: the focus ring of a button shows after Tab only" {
    var value: f64 = 5;
    var changed = false;
    var probe: Probe = try .init(pixels, .{ .value = &value, .changed = &changed });
    defer probe.deinit();
    try probe.click(.more);
    try std.testing.expect(probe.ctx.focus != Id.none);
    try std.testing.expect(!probe.has("color=focus"));
    // From the + button, Tab goes round to the − button.
    try probe.key(.tab);
    try std.testing.expect(probe.has("border 0,0 28x28 color=focus kind=focus radius=group"));
}

fn input_step(value: f64, direction: number_file.Direction) f64 {
    if (direction == .decrease) return 2;
    return if (value < 10) 3 else 5;
}

fn print_ratio(bytes: *[number_file.text_bytes_max]u8, value: f64) ?u8 {
    const result = std.mem.print(bytes, "{d:.0}%", .{value}) catch return null;
    return @intCast(result.len);
}

fn parse_ratio(text: []const u8) ?f64 {
    const number = std.mem.cutSuffix(u8, text, "%") orelse return null;
    return std.fmt.parseFloat(f64, number) catch null;
}

// no reference test: `git grep -il number_input a0301b53d -- 'src/*_test.odin'` finds none.
test "ymui wave8 number_input: policy sets button and key steps, and a codec round trips" {
    var value: f64 = 8;
    var changed = false;
    var probe: Probe = try .init(pixels, .{
        .value = &value,
        .changed = &changed,
        .input = NumberInput.new(.none).step_at(input_step)
            .codec(.{ .print = print_ratio, .parse = parse_ratio })
            .prefix("Mix").suffix("wet").size(.compact),
    });
    defer probe.deinit();
    try std.testing.expectEqual(18, (try probe.bounds()).height);
    try std.testing.expect(probe.has("\"Mix\""));
    try std.testing.expect(probe.has("\"wet\""));
    try std.testing.expect(probe.has("\"8%\""));
    try probe.click(.more);
    try std.testing.expectEqual(11, value);
    try probe.click(.more);
    try std.testing.expectEqual(16, value);
    try probe.click(.less);
    try std.testing.expectEqual(14, value);
    try probe.click(.field);
    try probe.key(.down);
    try std.testing.expectEqual(12, value);
    try probe.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'a',
        .mods = .{ .ctrl = true },
    } });
    try probe.write("27%");
    try probe.key(.enter);
    try std.testing.expectEqual(27, value);
    try std.testing.expect(probe.has("\"27%\""));
}

test "ymui number_input: part tags address less, field, and more" {
    var value: f64 = 10;
    var changed = false;
    var probe: Probe = try .init(pixels, .{
        .value = &value,
        .changed = &changed,
        .input = NumberInput.new(.none).min(1).max(30).step(1).label("Delay"),
    });
    defer probe.deinit();
    try std.testing.expect(probe.ctx.find_tag("n.less") != null);
    try std.testing.expect(probe.ctx.find_tag("n.field") != null);
    try std.testing.expect(probe.ctx.find_tag("n.more") != null);
    try probe.t.click_tag(probe.ctx, "n.more");
    try probe.settle();
    try std.testing.expectEqual(11, value);
    try probe.t.click_tag(probe.ctx, "n.less");
    try probe.settle();
    try std.testing.expectEqual(10, value);
}

test "ymui number_input: bounded slider+input (.both) and direct input with quick-pick presets" {
    const preset_values = [_]f64{ 3000, 5173, 8080, 9090 };
    var port: f64 = 3000;
    var changed = false;
    var preset_probe: Probe = try .init(pixels, .{
        .value = &port,
        .changed = &changed,
        .input = NumberInput.new(.none)
            .min(1024)
            .max(65535)
            .step(1)
            .mode(.input)
            .presets(&preset_values)
            .label("Port"),
    });
    defer preset_probe.deinit();
    try std.testing.expect(preset_probe.ctx.find_tag("n.preset_2") != null);
    try preset_probe.t.click_tag(preset_probe.ctx, "n.preset_2");
    try preset_probe.settle();
    try std.testing.expectEqual(@as(f64, 8080), port);
    try std.testing.expect(preset_probe.has("\"8080\""));

    var level: f64 = 20;
    var both_changed = false;
    var both_probe: Probe = try .init(pixels, .{
        .value = &level,
        .changed = &both_changed,
        .input = NumberInput.new(.none)
            .min(0)
            .max(100)
            .step(5)
            .mode(.both)
            .label("Budget"),
    });
    defer both_probe.deinit();
    try std.testing.expect(both_probe.ctx.find_tag("n.slider") != null);
    try std.testing.expect(both_probe.ctx.find_tag("n.field") != null);
    try both_probe.click(.more);
    try std.testing.expectEqual(@as(f64, 25), level);
    try std.testing.expect(both_probe.has("\"25\""));
}
