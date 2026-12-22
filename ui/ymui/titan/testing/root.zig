//! titan testing: the deterministic test engine (design: docs/design/titan-testing.md).
//! L1 simulation (`ymui.sim`) gives the clock and the input driver; this layer adds the test
//! scheduler, frame snapshots and queries, the windowless harness, animation and idle checks,
//! and the frame-level cache equivalence oracle.

const std = @import("std");
const ymui = @import("ymui");

pub const sim = ymui.sim;
pub const VirtualClock = sim.VirtualClock;
pub const InputDriver = sim.InputDriver;
pub const InputOp = sim.InputOp;
pub const EnvEvent = sim.EnvEvent;
pub const ScrollUnit = sim.ScrollUnit;
pub const KeyTransition = sim.KeyTransition;

pub const Testing = ymui.testing.Testing;
pub const Script = ymui.testing.Script;
pub const Driver = ymui.testing.Driver;
pub const record = ymui.testing.record;
pub const settle_frames = ymui.testing.settle_frames;
pub const settle_frames_max = ymui.testing.settle_frames_max;
pub const clipboard_bytes_max = ymui.testing.clipboard_bytes_max;
pub const clock = @import("clock.zig");
pub const TestScheduler = clock.TestScheduler;
pub const TaskKind = clock.TaskKind;
pub const TaskId = clock.TaskId;

pub const query = @import("query.zig");
pub const FrameSnapshot = query.FrameSnapshot;
pub const NodeView = query.NodeView;
pub const Query = query.Query;
pub const NodeExpectation = query.NodeExpectation;
pub const Provenance = query.Provenance;

pub const diagnostics = @import("diagnostics.zig");
pub const Diagnostics = diagnostics.Diagnostics;

pub const harness = @import("harness.zig");
pub const TestHarness = harness.TestHarness;
pub const SimRenderer = harness.SimRenderer;

pub const animation = @import("animation.zig");
pub const lint = @import("lint.zig");
pub const oracle = @import("oracle.zig");
pub const story = @import("story.zig");
pub const perf = @import("perf.zig");

const Context = ymui.Context;
const Error = ymui.context.Error;
const elements = ymui.elements;
const components = @import("../components.zig");

test {
    std.testing.refAllDecls(@This());
}

/// The time of one component test against the 10 ms budget: `start` is before the harness
/// init, `body` after it (the frames, input and checks). The budget holds for the body; the
/// total with the context setup is printed next to it.
fn report_time(name: []const u8, start: std.Io.Timestamp, body: std.Io.Timestamp) !void {
    const io = std.testing.io;
    const total_us = @divFloor(start.untilNow(io, .awake).toNanoseconds(), std.time.ns_per_us);
    const body_us = @divFloor(body.untilNow(io, .awake).toNanoseconds(), std.time.ns_per_us);
    std.debug.print("titan testing: {s}: body {d} us, with init {d} us\n", .{
        name,
        body_us,
        total_us,
    });
    try std.testing.expect(body_us < 10 * std.time.us_per_ms);
}

const CheckboxApp = struct {
    checked: bool = false,
    toggles: u32 = 0,

    pub fn run(app: *CheckboxApp, ctx: *Context) Error!void {
        _ = try ymui.component.column_begin(ctx, @src(), .{ .tag = "column" });
        const toggled = try @import("../controls/checkbox.zig").new(.none)
            .label("Label")
            .checked(&app.checked)
            .tag("check")
            .show(ctx, @src());
        if (toggled) app.toggles += 1;
        ymui.component.column_end(ctx);
    }
};

test "TestHarness: a real checkbox reacts to a click; queries name the node" {
    const start: std.Io.Timestamp = .now(std.testing.io, .awake);
    var h: TestHarness(CheckboxApp) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    const body: std.Io.Timestamp = .now(std.testing.io, .awake);
    var app: CheckboxApp = .{};
    _ = try h.settle(&app);

    const check: Query = .{ .path_suffix = "check", .role = .checkbox };
    try h.expect(check, .{ .name = "Label", .on = false, .visible = true }, null);
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.checkbox, "Label")));
    _ = try h.click(&app, check);
    try std.testing.expect(app.checked);
    try std.testing.expectEqual(1, app.toggles);
    try h.expect(check, .{ .on = true, .provenance = .semantic }, null);

    // A wrong expectation names the node path and both values.
    var d: Diagnostics = .{};
    try std.testing.expectError(error.ExpectationFailed, h.expect(check, .{ .on = false }, &d));
    try std.testing.expect(std.mem.indexOf(u8, d.message(), "check\": on expected false") != null);
    try std.testing.expectError(error.NodeNotFound, h.find(.by_tag("missing"), &d));
    try report_time("checkbox component", start, body);
}

const TimerApp = struct {
    started_ms: u64 = 0,
    done_ms: u64 = 0,
    typed: u32 = 0,

    pub fn run(app: *TimerApp, ctx: *Context) Error!void {
        const id = ymui.id.make(.none, @src(), .none);
        if (app.started_ms == 0) app.started_ms = ctx.now_ms;
        try ymui.animation.timer(ctx, @src(), id, 0, 300);
        const done = try ymui.animation.timer_done(ctx, id, 0);
        if (app.done_ms == 0 and done) app.done_ms = ctx.now_ms;
        for (ctx.events.items) |item| {
            if (item.data == .key) app.typed += 1;
        }
    }
};

test "TestHarness: virtual clock drives a component timer and a debounce exactly" {
    const start: std.Io.Timestamp = .now(std.testing.io, .awake);
    var h: TestHarness(TimerApp) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    const body: std.Io.Timestamp = .now(std.testing.io, .awake);
    var app: TimerApp = .{};
    _ = try h.settle(&app);
    try std.testing.expectEqual(0, app.done_ms);
    // The timer's wake_at is the only pending task: one jump, one frame, at 300 ms exactly.
    try std.testing.expectEqual(1, try h.advance_to_next_timer(&app));
    try std.testing.expectEqual(300, app.done_ms - app.started_ms);

    _ = try h.type_text(&app, "ab");
    _ = try h.debounce(7, 250);
    _ = try h.advance(&app, 100);
    _ = try h.type_text(&app, "c");
    _ = try h.debounce(7, 250);
    _ = try h.advance(&app, 249);
    try std.testing.expectEqual(0, h.fired.items.len);
    _ = try h.advance(&app, 1);
    try std.testing.expectEqual(1, h.fired.items.len);
    try std.testing.expectEqual(TaskKind.debounce, h.fired.items[0].kind);
    try std.testing.expectEqual(3, app.typed);
    try report_time("timer and debounce", start, body);
}

const FadeApp = struct {
    on: bool = false,
    value: f32 = 0,

    pub fn run(app: *FadeApp, ctx: *Context) Error!void {
        const id = ymui.id.make(.none, @src(), .none);
        app.value = try ymui.animation.fade(ctx, @src(), id, 0, app.on, 160);
    }

    fn probe(app: *const FadeApp) f32 {
        return app.value;
    }
};

test "TestHarness: a fade samples to its end without overshoot, then idles" {
    const start: std.Io.Timestamp = .now(std.testing.io, .awake);
    var h: TestHarness(FadeApp) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    const body: std.Io.Timestamp = .now(std.testing.io, .awake);
    var app: FadeApp = .{};
    _ = try h.settle(&app);
    app.on = true;
    _ = try h.frame(&app);
    var samples: [16]animation.Sample = undefined;
    const trace = try h.sample(&app, FadeApp.probe, &samples);
    var d: Diagnostics = .{};
    try animation.expect_end(trace, 1, 0.001, &d);
    try animation.expect_no_overshoot(trace, 0, 1, 0.001, &d);
    try animation.expect_duration(trace, 160, 16, 0.001, &d);
    _ = try h.run_until_idle(&app);
    try h.expect_idle(&app, 1000, &d);
    try std.testing.expectEqual(0, d.failures);
    try report_time("fade and idle", start, body);
}

test "TestHarness: reduce motion shows the end of a fade at once" {
    const start: std.Io.Timestamp = .now(std.testing.io, .awake);
    var d: Diagnostics = .{};
    const options: harness.Options = .{ .reduce_motion = true };
    var reduced: TestHarness(FadeApp) = try .init(std.testing.allocator, options);
    defer reduced.deinit();
    const body: std.Io.Timestamp = .now(std.testing.io, .awake);
    var still: FadeApp = .{};
    _ = try reduced.settle(&still);
    still.on = true;
    _ = try reduced.frame(&still);
    var few: [4]animation.Sample = undefined;
    const trace = try reduced.sample(&still, FadeApp.probe, &few);
    try animation.expect_reduced_motion(trace, 1, 0.001, &d);
    try report_time("reduce motion", start, body);
}

const InputApp = struct {
    composes: u32 = 0,
    cursor: u32 = 0,
    keys: u32 = 0,
    drag_moves: u32 = 0,
    wheel_y: f32 = 0,
    resizes: u32 = 0,

    pub fn run(app: *InputApp, ctx: *Context) Error!void {
        for (ctx.events.items) |item| switch (item.data) {
            .compose => |c| {
                app.composes += 1;
                app.cursor = c.cursor;
            },
            .key => app.keys += 1,
            .motion => |m| if (m.button != null) {
                app.drag_moves += 1;
            },
            .wheel => |w| app.wheel_y += w.delta.y,
            .resize => app.resizes += 1,
            else => {},
        };
    }
};

test "TestHarness: IME composition, pointer drag and precise scroll reach the app" {
    const start: std.Io.Timestamp = .now(std.testing.io, .awake);
    var h: TestHarness(InputApp) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    const body: std.Io.Timestamp = .now(std.testing.io, .awake);
    var app: InputApp = .{};
    _ = try h.settle(&app);
    _ = try h.settle_with(&app, &.{
        .{ .ime_preedit = .{ .text = "ka", .cursor_bytes = 1 } },
        .{ .ime_commit = "か" },
    });
    try std.testing.expectEqual(2, app.composes);
    try std.testing.expectEqual(1, app.keys);
    try h.sim.driver.drag(h.gpa, .{ .x = 10, .y = 10 }, .{ .x = 90, .y = 30 }, .{ .steps = 4 });
    _ = try h.settle(&app);
    try std.testing.expectEqual(4, app.drag_moves);
    _ = try h.settle_with(&app, &.{
        .{ .scroll = .{ .position = .{ .x = 5, .y = 5 }, .dy = 3.5 } },
        .{ .scroll = .{ .position = .{ .x = 5, .y = 5 }, .dy = 24, .unit = .pixels } },
    });
    try std.testing.expectApproxEqAbs(5.0, app.wheel_y, 0.0001);
    _ = try h.resize(&app, 640, 480);
    try std.testing.expectEqual(1, app.resizes);
    try std.testing.expectEqual(640, h.sim.testing.frame_metrics.size.width);
    try report_time("ime, drag and scroll", start, body);
}

test "oracle: a warm context and a cold one draw the same frame" {
    const gpa = std.testing.allocator;
    var warm: TestHarness(CheckboxApp) = try .init(gpa, .{});
    defer warm.deinit();
    var cold: TestHarness(CheckboxApp) = try .init(gpa, .{});
    defer cold.deinit();
    var app: CheckboxApp = .{};
    _ = try warm.settle(&app);
    app.checked = true;
    _ = try warm.settle(&app);
    var copy: CheckboxApp = .{ .checked = app.checked };
    _ = try cold.settle(&copy);
    const a = try warm.frame(&app);
    const b = try cold.frame(&copy);
    var d: Diagnostics = .{};
    const warm_capture: oracle.Capture = .{
        .frame = &a,
        .ctx = warm.ctx,
        .snapshot = &warm.snapshot,
    };
    const cold_capture: oracle.Capture = .{
        .frame = &b,
        .ctx = cold.ctx,
        .snapshot = &cold.snapshot,
    };
    try oracle.expect_equivalent(warm_capture, cold_capture, .{}, &d);
    const everything: ymui.metrics.Rect = .{ .x = 0, .y = 0, .width = 800, .height = 600 };
    try oracle.expect_damage_equivalent(gpa, &a, &b, everything, &d);

    // A changed state is a mismatch that names the aspect.
    copy.checked = !copy.checked;
    const c = try cold.frame(&copy);
    var changed = cold_capture;
    changed.frame = &c;
    const result = oracle.expect_equivalent(warm_capture, changed, .{}, &d);
    try std.testing.expectError(error.OracleMismatch, result);
    try std.testing.expect(d.failures > 0);
    // A stale payload (same kind, box and user data; other color) is a mismatch too.
    const stale_commands = try gpa.dupe(ymui.command.Command, a.commands);
    defer gpa.free(stale_commands);
    var text_index: ?usize = null;
    for (stale_commands, 0..) |*item, index| {
        switch (item.kind) {
            .text => |*payload| {
                payload.color.r +%= 1;
                text_index = index;
                break;
            },
            else => {},
        }
    }
    try std.testing.expect(text_index != null);
    var stale = a;
    stale.commands = stale_commands;
    var stale_diag: Diagnostics = .{};
    const stale_result = oracle.expect_damage_equivalent(gpa, &a, &stale, everything, &stale_diag);
    try std.testing.expectError(error.OracleMismatch, stale_result);
    try std.testing.expectEqual(1, stale_diag.failures);
    try std.testing.expect(std.mem.find(u8, stale_diag.message(), "command[") != null);

    const Case = struct { value: u32 };
    const Table = oracle.ConformanceTable(Case, error{CaseFailed});
    const cases = [_]Case{ .{ .value = 1 }, .{ .value = 2 }, .{ .value = 3 } };
    const report = Table.run(&cases, struct {
        fn check(case: *const Case, _: *Diagnostics) error{CaseFailed}!void {
            if (case.value == 2) return error.CaseFailed;
        }
    }.check, &d);
    try std.testing.expectEqual(2, report.passed);
    try std.testing.expectEqual(1, report.first_failed.?);
}

/// A popover on its opener button, and two fields.
const LayerView = struct {
    open: bool = false,
    /// The fault of `expect_escape_returns`: the button opens nothing.
    dead: bool = false,
    name: components.TextField.TextBuffer,
    note: components.TextField.TextBuffer,

    pub const Cx = elements.Cx(LayerView);
    const Root = elements.Root(LayerView);

    pub fn render(view: *LayerView, _: *elements.Window, cx: *Cx) elements.Element {
        return elements.div().flex_col().gap(.md)
            .child(components.Popover.new().tag("card").width(160).height(60).element(
                "popover",
                &view.open,
                components.Button.new("open").tag("open").label("Open")
                    .on_click(cx.listener(LayerView.toggle)),
            )
                .child(components.Label.new("Body"))
                .on_close(cx.listener(LayerView.close)))
            .child(components.TextField.new(.{ .text = "name" }).value(&view.name).tag("name")
                .accessible_name("Name").element())
            .child(components.TextField.new(.{ .text = "note" }).value(&view.note).tag("note")
            .accessible_name("Note").element());
    }

    fn toggle(view: *LayerView, cx: *Cx) void {
        view.open = !view.open and !view.dead;
        cx.notify();
    }

    fn close(view: *LayerView, cx: *Cx) void {
        view.open = false;
        cx.notify();
    }
};

test "harness: Tab walks the stops in order, Shift+Tab in reverse, and text goes to its field" {
    var h: TestHarness(LayerView.Root) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    var name_bytes: [32]u8 = undefined;
    var note_bytes: [32]u8 = undefined;
    var view: LayerView = .{ .name = .init(&name_bytes), .note = .init(&note_bytes) };
    var root: LayerView.Root = .{ .view = &view };
    var diag: Diagnostics = .{};
    _ = try h.settle(&root);

    var stops: [8]ymui.Id = undefined;
    const walk = try h.focus_walk(&root, .forward, &stops);
    try std.testing.expectEqual(3, walk.len);
    for (walk, [_][]const u8{ "open", "name", "note" }) |id, tag| {
        try std.testing.expectEqualStrings(tag, h.ctx.tag_of(id).?);
    }
    // The walk ends on its first stop again.
    var back: [8]ymui.Id = undefined;
    const reverse = try h.focus_walk(&root, .backward, &back);
    try std.testing.expectEqualSlices(ymui.Id, &.{ walk[2], walk[1], walk[0] }, reverse);
    var short: [2]ymui.Id = undefined;
    try std.testing.expectError(error.FocusWalkFull, h.focus_walk(&root, .forward, &short));

    _ = try h.click(&root, .by_tag("name"));
    try h.expect_typed(&root, .by_tag("name"), "Ada", &diag);
    try std.testing.expectError(
        error.ExpectationFailed,
        h.expect_typed(&root, .by_tag("note"), "Ada", &diag),
    );
}

test "harness: Escape closes the popover and gives the focus back to its opener" {
    var h: TestHarness(LayerView.Root) = try .init(std.testing.allocator, .{});
    defer h.deinit();
    var bytes: [32]u8 = undefined;
    var view: LayerView = .{ .name = .init(&bytes), .note = .init(&bytes) };
    var root: LayerView.Root = .{ .view = &view };
    var diag: Diagnostics = .{};
    _ = try h.settle(&root);
    _ = try h.key(&root, .tab, .none);
    try h.expect_escape_returns(&root, .by_tag("open"), &diag);

    view.dead = true;
    try std.testing.expectError(
        error.ExpectationFailed,
        h.expect_escape_returns(&root, .by_tag("open"), &diag),
    );
}
