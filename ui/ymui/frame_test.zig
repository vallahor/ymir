//! Frames through the whole layer: the golden box with a label in both metric sets, the cell
//! rules on real layouts, and the id, event and refresh rules.

const std = @import("std");
const Button = @import("kit/button.zig");
const metrics = @import("metrics.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const renderer = @import("renderer.zig");
const cells = @import("cells.zig");
const Testing = @import("testing.zig").Testing;
const Id = @import("id.zig").Id;
const Key = @import("id.zig").Key;
const Event = @import("event.zig").Event;

const Context = context.Context;
const Error = context.Error;
const Metrics = metrics.Metrics;
const TextRole = metrics.TextRole;
const Size = metrics.Size;
const gpa = std.testing.allocator;

const BoxWithLabel = struct {
    pub fn run(_: BoxWithLabel, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{
            .padding = .md,
            .border = .thin,
            .fill = .surface,
            .radius = .round,
        });
        _ = try element.label(ctx, @src(), "save", .{});
        element.box_end(ctx);
    }
};

fn expect_golden(frame_metrics: Metrics, build: anytype, golden: []const u8) !void {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try renderer.run_frame(ctx, &t, build);
    try std.testing.expectEqualStrings(golden, t.recorded());
}

test "ymui frame: a box with a label in cells" {
    try expect_golden(.cells(20, 5), BoxWithLabel{}, @embedFile("testdata/box_label_cells.txt"));
}

test "ymui frame: a box with a label in pixels" {
    const size: metrics.Size = .{ .width = 320, .height = 200 };
    try expect_golden(.pixels(size, 1), BoxWithLabel{}, @embedFile("testdata/box_label_pixels.txt"));
}

const ClippedRow = struct {
    index: u32,

    pub fn run(row: ClippedRow, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{
            .key = .{ .number = row.index },
            .clip_x = true,
        });
        _ = try element.label(ctx, @src(), "row", .{});
        element.box_end(ctx);
    }
};

// no reference test: Clay clip bookkeeping is specific to the Zig renderer.
test "ymui frame: virtual rows retire unused clip containers" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view: Testing = .init(gpa, .cells(20, 5));
    defer view.deinit();
    const rows_max = 120; // Clay reserves 100 clip containers.
    for (0..rows_max) |index| {
        _ = try renderer.run_frame(ctx, &view, ClippedRow{ .index = @intCast(index) });
    }
}

const ThreeColumns = struct {
    pub fn run(_: ThreeColumns, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
        for (0..3) |index| {
            _ = try element.box_begin(ctx, @src(), .{
                .key = .{ .number = index },
                .width = .grow,
                .height = .grow,
                .fill = .surface,
            });
            element.box_end(ctx);
        }
        element.box_end(ctx);
    }
};

test "ymui frame: rule 1, grow splits in floats and the cell edges meet" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(10, 1));
    defer t.deinit();
    const frame = try renderer.run_frame(ctx, &t, ThreeColumns{});
    try std.testing.expectEqual(3, frame.commands.len);
    var next_x: i32 = 0;
    var fractional: u32 = 0;
    for (frame.commands) |item| {
        if (item.box.width != @round(item.box.width)) fractional += 1;
        const cell = cells.round_edges(item.box);
        try std.testing.expectEqual(next_x, cell.x);
        next_x = cell.x + cell.width;
    }
    try std.testing.expect(fractional > 0);
    try std.testing.expectEqual(10, next_x);
}

const BorderNoPadding = struct {
    pub fn run(_: BorderNoPadding, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .border = .thin });
        _ = try element.label(ctx, @src(), "ok", .{});
        element.box_end(ctx);
    }
};

test "ymui frame: rule 2, a bordered box keeps its border width inside" {
    const cell_metrics: Metrics = .cells(10, 3);
    try std.testing.expectEqual(1, element.box_padding(&cell_metrics, .none, .thin));
    try std.testing.expectEqual(2, element.box_padding(&cell_metrics, .lg, .thin));
    try std.testing.expectEqual(0, element.box_padding(&cell_metrics, .none, .none));
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, cell_metrics);
    defer t.deinit();
    const frame = try renderer.run_frame(ctx, &t, BorderNoPadding{});
    for (frame.commands) |item| {
        switch (item.kind) {
            .text => {
                try std.testing.expectEqual(1, item.box.x);
                try std.testing.expectEqual(1, item.box.y);
            },
            .border => try std.testing.expectEqual(4, item.box.width),
            else => {},
        }
    }
}

test "ymui frame: compact typography keeps one row and the semantic role in cells" {
    const Labels = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{});
            _ = try element.label(ctx, @src(), "abc", .{ .type_style = .body });
            _ = try element.label(ctx, @src(), "abc", .{ .type_style = .caption, .role = .small });
            _ = try element.label(ctx, @src(), "abc", .{ .type_style = .stat, .role = .mono });
            element.box_end(ctx);
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 24));
    defer t.deinit();
    const frame = try renderer.run_frame(ctx, &t, Labels{});
    const roles = [_]TextRole{ .ui, .small, .mono };
    var count: usize = 0;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        try std.testing.expectEqual(roles[count], frame.user_data(cmd).?.role);
        try std.testing.expectEqual(3, cmd.box.width);
        try std.testing.expectEqual(1, cmd.box.height);
        count += 1;
    }
    try std.testing.expectEqual(roles.len, count);
}

const Wrapped = struct {
    pub fn run(_: Wrapped, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .width = .grow });
        _ = try element.label(ctx, @src(), "ab cd", .{});
        element.box_end(ctx);
    }
};

test "ymui frame: rule 4, text wraps by words with the cell measure" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(3, 4));
    defer t.deinit();
    const frame = try renderer.run_frame(ctx, &t, Wrapped{});
    var lines: [2][]const u8 = undefined;
    var count: u32 = 0;
    for (frame.commands) |*item| {
        switch (item.kind) {
            .text => |text| {
                try std.testing.expect(count < lines.len);
                lines[count] = frame.bytes(text.text);
                try std.testing.expectEqual(@as(f32, @floatFromInt(count)), item.box.y);
                count += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(2, count);
    try std.testing.expectEqualStrings("ab", lines[0]);
    try std.testing.expectEqualStrings("cd", lines[1]);
}

/// The testing renderer with a measure that a test scales: a new factor comes with a new
/// generation, as from a renderer whose density or font changed.
const ScaledRenderer = struct {
    t: Testing,
    factor: f32 = 1,
    generation: u32 = 0,

    pub fn metrics(s: *ScaledRenderer) Metrics {
        return s.t.metrics();
    }

    pub fn measure_text(s: *ScaledRenderer, role: TextRole, text: []const u8) Size {
        var size = s.t.measure_text(role, text);
        size.width *= s.factor;
        return size;
    }

    pub fn measure_generation(s: *const ScaledRenderer) u32 {
        return s.generation;
    }

    pub fn begin_frame(s: *ScaledRenderer) !void {
        try s.t.begin_frame();
    }

    pub fn end_frame(s: *ScaledRenderer, frame: anytype) !void {
        try s.t.end_frame(frame);
    }

    pub fn events(s: *ScaledRenderer) @TypeOf(s.t.events()) {
        return s.t.events();
    }

    pub fn wait(s: *ScaledRenderer, timeout_ms: u32, handles: []const u32) renderer.Wake {
        return s.t.wait(timeout_ms, handles);
    }

    pub fn clipboard_set(s: *ScaledRenderer, text: []const u8) context.CopyError!void {
        try s.t.clipboard_set(text);
    }

    pub fn title_set(s: *ScaledRenderer, text: []const u8) void {
        s.t.title_set(text);
    }
};

/// The width of the frame's first text command.
fn first_text_width(frame: anytype) !f32 {
    for (frame.commands) |*item| {
        if (item.kind == .text) return item.box.width;
    }
    return error.NoText;
}

test "ymui frame: a new measure generation drops the text measures Clay keeps" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var scaled: ScaledRenderer = .{ .t = .init(gpa, .pixels(.{ .width = 320, .height = 200 }, 1)) };
    defer scaled.t.deinit();
    const first = try renderer.run_frame(ctx, &scaled, BoxWithLabel{});
    try std.testing.expectEqual(32, try first_text_width(first));
    // The same text, measured twice as wide from now on.
    scaled.factor = 2;
    scaled.generation = 1;
    const second = try renderer.run_frame(ctx, &scaled, BoxWithLabel{});
    try std.testing.expectEqual(64, try first_text_width(second));
}

test "ymui frame: round a no-wrap label once, not once per word" {
    const Screen = struct {
        bytes: []const u8,
        wrap: element.Wrap = .none,

        pub fn run(s: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{});
            _ = try element.label(ctx, @src(), s.bytes, .{ .wrap = s.wrap });
            element.box_end(ctx);
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var m: Metrics = .pixels(.{ .width = 200, .height = 60 }, 1);
    m.density = 2;
    // One glyph advances 8.2 points. The half-point grid applies after the run.
    var scaled: ScaledRenderer = .{ .t = .init(gpa, m), .factor = 1.025 };
    defer scaled.t.deinit();
    const single = try renderer.run_frame(ctx, &scaled, Screen{ .bytes = "a" });
    try std.testing.expectApproxEqAbs(8.5, try first_text_width(single), 0.001);
    const wrapped = try renderer.run_frame(ctx, &scaled, Screen{ .bytes = "a b", .wrap = .words });
    try std.testing.expectApproxEqAbs(24.6, try first_text_width(wrapped), 0.001);
    const words = try renderer.run_frame(ctx, &scaled, Screen{ .bytes = "a b" });
    try std.testing.expectApproxEqAbs(25.0, try first_text_width(words), 0.001);
}

test "ymui frame: a button fits its complete caption on the pixel grid" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var m: Metrics = .pixels(.{ .width = 200, .height = 60 }, 1);
    m.density = 2;
    var scaled: ScaledRenderer = .{ .t = .init(gpa, m), .factor = 1.025 };
    defer scaled.t.deinit();
    var clicks: u32 = 0;
    const frame = try renderer.run_frame(ctx, &scaled, OneButton{ .clicks = &clicks });
    // "go" advances 16.4 logical points before the completed caption is rounded.
    try std.testing.expectApproxEqAbs(16.5, try first_text_width(frame), 0.001);
}

const OneButton = struct {
    clicks: *u32,

    pub fn run(screen: OneButton, ctx: *Context) Error!void {
        if (try Button.wide(ctx, @src(), "go", .{})) screen.clicks.* += 1;
    }
};

test "ymui frame: rule 5 and G2, a press and its release in one frame are one click, in cells" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    var clicks: u32 = 0;
    const screen: OneButton = .{ .clicks = &clicks };
    // The first frame lays the button out: 2 cells of text with no frame, at 0,0 to 2,1.
    _ = try renderer.run_frame(ctx, &t, screen);
    try t.type_char('a');
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = 0, .y = 0 },
    } });
    try t.type_char('b');
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = 1, .y = 0 },
    } });
    try t.type_char('c');
    _ = try renderer.run_frame(ctx, &t, screen);
    try std.testing.expectEqual(1, clicks);
    try std.testing.expectEqual(Id.none, ctx.capture);
    // The keys typed during the click stay for the key map, in their order.
    var typed: [3]u21 = undefined;
    var count: u32 = 0;
    for (ctx.frame_events()) |item| {
        if (item.handled) continue;
        typed[count] = item.data.key.codepoint;
        count += 1;
    }
    try std.testing.expectEqual(3, count);
    try std.testing.expectEqualSlices(u21, &.{ 'a', 'b', 'c' }, &typed);
    // A click outside the button is no click.
    try t.click(.{ .x = 10, .y = 4 });
    _ = try renderer.run_frame(ctx, &t, screen);
    try std.testing.expectEqual(1, clicks);
}

test "ymui frame: a pointer move draws over a hover edge, in a drag and in a capture" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    var clicks: u32 = 0;
    const screen: OneButton = .{ .clicks = &clicks };
    const away: metrics.Point = .{ .x = 10, .y = 4 };
    const on: metrics.Point = .{ .x = 0.5, .y = 0.5 };
    try t.push(.{ .motion = .{ .position = away } });
    _ = try renderer.run_frame(ctx, &t, screen);
    // The first frame read the pointer before the button had a box: each move draws.
    try std.testing.expect(ctx.motion_matters(.{ .position = .{ .x = 12, .y = 3 } }));
    _ = try renderer.run_frame(ctx, &t, screen);
    // Hover on: the move onto the button changes its hover.
    try std.testing.expect(ctx.motion_matters(.{ .position = on }));
    // A move over nothing the frame read needs no frame; the pointer still moves.
    const elsewhere: metrics.Point = .{ .x = 12, .y = 3 };
    try std.testing.expect(!ctx.motion_matters(.{ .position = elsewhere }));
    ctx.pointer_move(.{ .position = elsewhere });
    try std.testing.expectEqual(elsewhere, ctx.pointer_position);
    // A drag draws each move, also over nothing.
    try std.testing.expect(ctx.motion_matters(.{ .position = away, .button = .left }));
    try t.push(.{ .motion = .{ .position = on } });
    _ = try renderer.run_frame(ctx, &t, screen);
    // Inside the button the hover stays; hover off changes it.
    try std.testing.expect(!ctx.motion_matters(.{ .position = .{ .x = 1.5, .y = 0.5 } }));
    try std.testing.expect(ctx.motion_matters(.{ .position = away }));
    try std.testing.expect(ctx.motion_matters(.{ .position = on, .mods = .{ .shift = true } }));
    ctx.capture = @fromBackingInt(7);
    try std.testing.expect(ctx.motion_matters(.{ .position = .{ .x = 1.5, .y = 0.5 } }));
}

test "ymui frame: G2, the match rules" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const a: Id = @fromBackingInt(1);
    const b: Id = @fromBackingInt(2);
    const target: context.Target = .{
        .id = a,
        .box = .{ .x = 0, .y = 0, .width = 4, .height = 2 },
        .clip = .{ .x = 0, .y = 0, .width = 2, .height = 2 },
    };
    const inside: metrics.Point = .{ .x = 1, .y = 1 };
    const press: Event = .{ .data = .{ .mouse = .{ .button = .left, .action = .press, .position = inside } } };
    try std.testing.expectEqual(context.Match.yes, ctx.match(&press, target, @src()));
    var handled = press;
    handled.handled = true;
    try std.testing.expectEqual(context.Match.handled, ctx.match(&handled, target, @src()));
    const key: Event = .{ .data = .{ .key = .{ .code = .enter } } };
    try std.testing.expectEqual(context.Match.not_focused, ctx.match(&key, target, @src()));
    ctx.focus = a;
    try std.testing.expectEqual(context.Match.yes, ctx.match(&key, target, @src()));
    const outside: Event = .{ .data = .{ .motion = .{ .position = .{ .x = 9, .y = 9 } } } };
    try std.testing.expectEqual(context.Match.outside, ctx.match(&outside, target, @src()));
    const clipped: Event = .{ .data = .{ .motion = .{ .position = .{ .x = 3, .y = 1 } } } };
    try std.testing.expectEqual(context.Match.clipped, ctx.match(&clipped, target, @src()));
    // The holder of the capture gets the pointer outside its box, but not the wheel.
    ctx.capture = a;
    try std.testing.expectEqual(context.Match.yes, ctx.match(&outside, target, @src()));
    const wheel: Event = .{ .data = .{ .wheel = .{ .position = .{ .x = 9, .y = 9 }, .delta = .{ .x = 0, .y = 1 } } } };
    try std.testing.expectEqual(context.Match.outside, ctx.match(&wheel, target, @src()));
    ctx.capture = b;
    try std.testing.expectEqual(context.Match.captured, ctx.match(&press, target, @src()));
}

const Loop = struct {
    keyed: bool,

    pub fn run(screen: Loop, ctx: *Context) Error!void {
        for (0..3) |index| {
            const key: Key = if (screen.keyed) .{ .number = index } else .none;
            _ = try element.label(ctx, @src(), "x", .{ .key = key });
        }
    }
};

test "ymui frame: G1, a call in a loop needs a key" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    t.allow_duplicate_ids = true;
    _ = try renderer.run_frame(ctx, &t, Loop{ .keyed = false });
    try std.testing.expectEqualStrings("run", ctx.duplicate_source.?.fn_name);
    try std.testing.expectEqual(2, ctx.duplicate_ids);
    var snapshot = try @import("capture.zig").Capture.take(gpa, ctx);
    defer snapshot.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, snapshot.json, "\"duplicate_ids\":2") != null);
    t.allow_duplicate_ids = false;
    _ = try renderer.run_frame(ctx, &t, Loop{ .keyed = true });
}

test "ymui frame: the testing renderer fails a frame with two equal ids" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    t.log_duplicate_id = false;
    try std.testing.expectError(
        error.DuplicateId,
        renderer.run_frame(ctx, &t, Loop{ .keyed = false }),
    );
    try std.testing.expectEqualStrings("run", ctx.duplicate_source.?.fn_name);
    t.log_duplicate_id = true;
    _ = try renderer.run_frame(ctx, &t, Loop{ .keyed = true });
}

test "ymui frame: duplicate id fails by default and succeeds only with opt-in flag" {
    const Pair = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            for (0..2) |_| _ = try element.label(ctx, @src(), "dup", .{});
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    t.log_duplicate_id = false;
    try std.testing.expectError(error.DuplicateId, t.settle(ctx, Pair{}));
    try std.testing.expectEqual(@as(u32, 0), t.frames);
    try std.testing.expectEqual(@as(u32, 1), ctx.duplicate_ids);

    t.allow_duplicate_ids = true;
    _ = try t.settle(ctx, Pair{});
    try std.testing.expectEqual(@as(u32, 1), t.frames);
    try std.testing.expectEqual(@as(u32, 1), ctx.duplicate_ids);

    t.allow_duplicate_ids = false;
    try std.testing.expectError(error.DuplicateId, t.settle(ctx, Pair{}));

    const Driver = @import("testing.zig").Driver(Testing);
    var driver: Driver = .{
        .inner = .init(gpa, .cells(20, 5)),
        .script = .{ .gpa = gpa },
        .log_duplicate_id = false,
    };
    defer driver.inner.deinit();
    defer driver.script.deinit();
    driver.inner.allow_duplicate_ids = true;
    try std.testing.expectError(error.DuplicateId, driver.settle(ctx, Pair{}));
    try std.testing.expectEqual(@as(u32, 0), driver.inner.frames);
    driver.allow_duplicate_ids = true;
    _ = try driver.settle(ctx, Pair{});
    try std.testing.expectEqual(@as(u32, 1), driver.inner.frames);
}

test "ymui frame: two unnamed trees at the root have equal ids" {
    const Scene = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            const elements = @import("elements.zig");
            for (0..2) |_| {
                var tree = elements.open(ctx);
                defer tree.close();
                try tree.lower(ctx, elements.div());
            }
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    t.log_duplicate_id = false;
    try std.testing.expectError(error.DuplicateId, renderer.run_frame(ctx, &t, Scene{}));
    try std.testing.expectEqualStrings("position_src", ctx.duplicate_source.?.fn_name);
}

const Counter = struct {
    pub fn run(_: Counter, ctx: *Context) Error!void {
        const id = try element.box_begin(ctx, @src(), .{});
        element.box_end(ctx);
        const steps = try ctx.state(u32, id, 0, 0);
        if (steps.* < 3) {
            steps.* += 1;
            ctx.refresh(@src());
        }
    }
};

test "ymui frame: G5 and G8, a refresh names its source and settle runs until none" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    const first = try renderer.run_frame(ctx, &t, Counter{});
    const source = first.refresh.?;
    try std.testing.expectEqualStrings("run", source.fn_name);
    try std.testing.expect(std.mem.endsWith(u8, source.file, "frame_test.zig"));
    // Two more frames step the counter to 3; the next one asks for nothing.
    try std.testing.expectEqual(3, try t.settle(ctx, Counter{}));
    try std.testing.expectEqual(1, try t.settle(ctx, BoxWithLabel{}));
    try std.testing.expectEqual(0, ctx.store.count());
}

const Decoration = struct {
    sample: ?u64 = null,
    angle: f32 = 0,

    pub fn run(screen: *Decoration, ctx: *Context) Error!void {
        const animation = @import("animation.zig");
        screen.sample = animation.anim_step(ctx, @src());
        screen.angle = animation.spin_angle(ctx, @src(), 1000);
        try (BoxWithLabel{}).run(ctx);
    }
};

test "ymui animation: quantized steps share a deadline and slow down without focus" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    var screen: Decoration = .{};
    for ([_]u64{ 33, 47, 65 }) |now| {
        t.clock_ms = now;
        const frame = try renderer.run_frame(ctx, &t, &screen);
        try std.testing.expectEqual(33, screen.sample.?);
        try std.testing.expectEqual(66, frame.wake_at_ms.?);
        try std.testing.expectEqual(null, frame.refresh);
    }
    try t.push(.focus_lost);
    t.clock_ms = 109;
    const background = try renderer.run_frame(ctx, &t, &screen);
    try std.testing.expectEqual(99, screen.sample.?);
    try std.testing.expectEqual(198, background.wake_at_ms.?);
    try t.push(.focus_gained);
    const focused = try renderer.run_frame(ctx, &t, &screen);
    try std.testing.expectEqual(132, focused.wake_at_ms.?);
}

test "ymui animation: spin wraps, reduced motion and idle do not request frames" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    var screen: Decoration = .{};
    for ([_]u64{ 990, 1023 }, [_]f32{ 0.990, 0.023 }) |now, turns| {
        t.clock_ms = now;
        _ = try renderer.run_frame(ctx, &t, &screen);
        try std.testing.expectApproxEqAbs(turns * (2 * std.math.pi), screen.angle, 0.00001);
    }
    ctx.reduce_motion = true;
    const still = try renderer.run_frame(ctx, &t, &screen);
    try std.testing.expectEqual(null, screen.sample);
    try std.testing.expectEqual(0, screen.angle);
    try std.testing.expectEqual(null, still.wake_at_ms);
    try std.testing.expectEqual(null, still.refresh);
    ctx.reduce_motion = false;
    const idle = try renderer.run_frame(ctx, &t, BoxWithLabel{});
    const schedule: renderer.Schedule = .after_frame(&idle, t.clock_ms);
    try std.testing.expectEqual(null, schedule.timeout_ms(t.clock_ms));
    try std.testing.expect(!schedule.due(t.clock_ms + 5000));
}

const Forever = struct {
    pub fn run(_: Forever, ctx: *Context) Error!void {
        ctx.refresh(@src());
    }
};

test "ymui frame: settle stops at its limit" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    try std.testing.expectError(error.NotSettled, t.settle(ctx, Forever{}));
    try std.testing.expectEqual(100, t.frames);
}

/// Clipped boxes with the keys `first ..< first + count`, as a list of truncated rows.
const ClipRows = struct {
    first: u32,
    count: u32,

    pub fn run(rows: ClipRows, ctx: *Context) Error!void {
        _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
        for (rows.first..rows.first + rows.count) |key| {
            _ = try element.box_begin(ctx, @src(), .{
                .key = .{ .number = key },
                .width = .{ .fixed = 4 },
                .height = .{ .fixed = 1 },
                .clip_x = true,
            });
            element.box_end(ctx);
        }
        element.box_end(ctx);
    }
};

// no reference test: git grep -n -E 'scroll_container|clip' a0301b53d -- src/gui
//   (the reference draws with no Clay layer; audit 1202 B1 restart crash is the source)
test "ymui frame: clip elements of a full page and of a changed page lay out" {
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 400));
    defer t.deinit();
    // A view change: the clips of the last frame and of this frame are open together.
    _ = try renderer.run_frame(ctx, &t, ClipRows{ .first = 0, .count = 80 });
    _ = try renderer.run_frame(ctx, &t, ClipRows{ .first = 80, .count = 80 });
    try std.testing.expectEqual(0, ctx.clay_error_count);
    _ = try renderer.run_frame(ctx, &t, ClipRows{ .first = 0, .count = 300 });
    try std.testing.expectEqual(0, ctx.clay_error_count);
}

test "ymui frame: hashmap capacity overflow grows bounded clay capacity and recovers" {
    const ManyKeys = struct {
        base: u32,
        count: u32,

        pub fn run(self: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .direction = .column });
            for (self.base..self.base + self.count) |key| {
                _ = try element.box_begin(ctx, @src(), .{
                    .key = .{ .number = key },
                    .width = .{ .fixed = 1 },
                    .height = .{ .fixed = 1 },
                });
                element.box_end(ctx);
            }
            element.box_end(ctx);
        }
    };

    const ctx = try Context.create(gpa, .{
        .elements_max = 128,
        .clay_elements_max = 128,
        .clay_measure_words_max = 256,
    });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 40));
    defer t.deinit();

    // Frame 1 inserts 80 ids; frame 2 inserts 80 different ids before Clay prunes frame 1,
    // overflowing the 128-slot Clay hashmap.
    _ = try renderer.run_frame(ctx, &t, ManyKeys{ .base = 0, .count = 80 });
    try std.testing.expectError(
        error.LayoutFailed,
        renderer.run_frame(ctx, &t, ManyKeys{ .base = 1000, .count = 80 }),
    );
    try std.testing.expectEqual(.hash_map_capacity_exceeded, ctx.clay_error.?);

    var err_buf: [1024]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);
    try std.testing.expect(ctx.recover_layout_error(gpa, &err_writer));
    try std.testing.expectEqual(@as(u32, 256), ctx.clay_elements_max);
    try std.testing.expect(std.mem.startsWith(
        u8,
        err_writer.buffered(),
        "ymir: layout error: hash_map_capacity_exceeded: ",
    ));

    // Retrying the same frame succeeds with the grown Clay context.
    _ = try renderer.run_frame(ctx, &t, ManyKeys{ .base = 1000, .count = 80 });
    try std.testing.expectEqual(0, ctx.clay_error_count);
}

test "ymui frame: non-capacity clay errors do not grow capacity and log once per kind" {
    const BadPercent = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .width = .{ .percent = 1.5 } });
            element.box_end(ctx);
        }
    };
    const DupId = struct {
        pub fn run(_: @This(), ctx: *Context) Error!void {
            const dup = try ctx.make_id(@src(), .none);
            try ctx.open(dup, .{}, .{});
            ctx.close();
            try ctx.open(dup, .{}, .{});
            ctx.close();
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    var err_buf: [2048]u8 = undefined;
    var err_writer: std.Io.Writer = .fixed(&err_buf);

    for (0..2) |_| {
        try std.testing.expectError(error.LayoutFailed, renderer.run_frame(ctx, &t, BadPercent{}));
        try std.testing.expect(!ctx.recover_layout_error(gpa, &err_writer));
    }
    for (0..2) |_| {
        try std.testing.expectError(error.LayoutFailed, renderer.run_frame(ctx, &t, DupId{}));
        try std.testing.expect(!ctx.recover_layout_error(gpa, &err_writer));
    }

    try std.testing.expectEqual(context.CLAY_ELEMENTS_DEFAULT, ctx.clay_elements_max);
    try std.testing.expectEqual(context.CLAY_MEASURE_WORDS_DEFAULT, ctx.clay_measure_words_max);
    const logged = err_writer.buffered();
    try std.testing.expect(
        std.mem.indexOf(u8, logged, "ymir: layout error: percentage_over_1: ") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, logged, "ymir: layout error: duplicate_id: ") != null,
    );
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, logged, "\n"));
}
