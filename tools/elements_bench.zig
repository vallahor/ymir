//! Frame time and allocations of one screen piece in the begin/end API and in the element API
//! (`ymui.elements`): a column of status-row Skills chips (the chip of `ui/app/status.zig`),
//! each a compact subtle button with a label. Run with `zig build bench_elements
//! -Doptimize=ReleaseFast`; the arguments after `--` are the frames of a batch and the rows.

const std = @import("std");
const ymui = @import("ymui");
const titan = @import("titan");
const bench_options = @import("bench_options");
const gui = if (bench_options.has_gui) @import("gui") else struct {};

const Context = ymui.Context;
const Error = ymui.context.Error;
const elements = ymui.elements;
const Element = elements.Element;

const ROWS_MAX = 1024;
const FRAMES_MAX = 1_000_000;
const BATCHES = 100;
const LABEL_BYTES_MAX = 32;

/// Counts the allocations that pass through it.
const Counting = struct {
    inner: std.mem.Allocator,
    allocations: u64 = 0,

    fn allocator(counting: *Counting) std.mem.Allocator {
        return .{ .ptr = counting, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const counting: *Counting = @ptrCast(@alignCast(context));
        counting.allocations += 1;
        return counting.inner.rawAlloc(len, alignment, ret);
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ret: usize,
    ) bool {
        const counting: *Counting = @ptrCast(@alignCast(context));
        counting.allocations += 1;
        return counting.inner.rawResize(memory, alignment, len, ret);
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ret: usize,
    ) ?[*]u8 {
        const counting: *Counting = @ptrCast(@alignCast(context));
        counting.allocations += 1;
        return counting.inner.rawRemap(memory, alignment, len, ret);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const counting: *Counting = @ptrCast(@alignCast(context));
        counting.inner.rawFree(memory, alignment, ret);
    }
};

const Chips = struct {
    labels: [ROWS_MAX][]const u8,
    buffers: [ROWS_MAX][LABEL_BYTES_MAX]u8,
    count: u32,
    clicks: u32 = 0,
    tick: u32 = 0,
    list_state: titan.MeasuredList.State = .{},

    const Cx = elements.Cx(Chips);

    fn old_api(chips: *Chips, ctx: *Context) Error!void {
        _ = try ymui.column_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
        // Both APIs name each chip by its label.
        for (chips.labels[0..chips.count]) |label| {
            const clicked = try titan.Button.wide(ctx, @src(), label, .{
                .key = .{ .text = label },
                .role = .small,
                .variant = .subtle,
                .size = .compact,
            });
            if (clicked) chips.clicks += 1;
        }
        ymui.column_end(ctx);
    }

    fn render(chips: *Chips, window: *elements.Window, cx: *Cx) Element {
        _ = window;
        const column = elements.div().flex_col().gap(.sm).p(.sm);
        for (chips.labels[0..chips.count]) |label| {
            _ = column.child(elements.Button.new(label).control(.compact).text_role(.small)
                .label(label).on_click(cx.listener(on_click)));
        }
        return column;
    }

    /// The tree of `render` without its lowering: the cost of the build alone.
    fn render_build(chips: *Chips, window: *elements.Window, cx: *Cx) Element {
        _ = render(chips, window, cx);
        return .none;
    }

    /// One changing label beside a 200-chip column wrapped in `.cached("chips_panel", 1)`.
    fn render_cached(chips: *Chips, window: *elements.Window, cx: *Cx) Element {
        _ = window;
        chips.tick +%= 1;
        return elements.div().flex_col().gap(.sm)
            .child(cx.fmt("Frame {d}", .{chips.tick}))
            .child(elements.view(Chips, chips, Chips.render).cached("chips_panel", 1));
    }

    fn row_height_of(index: u32) f32 {
        return switch (index % 3) {
            0 => 20,
            1 => 30,
            else => 40,
        };
    }

    fn list_row_key(_: *const Chips, index: u32) u64 {
        return index;
    }

    fn list_measure_row(_: *const Chips, _: *Context, index: u32, _: f32) f32 {
        return row_height_of(index);
    }

    fn list_build_row(chips: *Chips, index: u32, height: f32) Element {
        return elements.div().w_full().h(.{ .fixed = height })
            .px(.sm).bg(.surface).child(elements.text(chips.labels[index]));
    }

    /// Variable-height virtual list of `chips.count` rows in a 600 px viewport (~20 visible).
    fn render_list(chips: *Chips, window: *elements.Window, cx: *Cx) Element {
        _ = window;
        _ = cx;
        return titan.MeasuredList.new(
            Chips,
            "list_measured",
            &chips.list_state,
            chips.count,
            chips,
            Chips.list_row_key,
            Chips.list_measure_row,
            Chips.list_build_row,
            .{ .height = 600 },
        );
    }

    fn on_click(chips: *Chips, cx: *Cx) void {
        _ = cx;
        chips.clicks += 1;
    }
};

/// `build` is the element API without the lowering into the frame; `empty` is a frame with no
/// element, the cost that both APIs share.
const Api = enum { old, new, cached, list_1000, build, empty, text_measure, text_paint };

const LINE_BYTES_MAX = 128;

const TextFixture = if (bench_options.has_gui) struct {
    fonts: gui.font.Fonts,
    atlas: gui.font.Atlas,
    scale: gui.paint.Scale,
    measure_state: gui.paint.MeasureState,
    measure_cache: gui.measure_cache.Cache = .{},
    placed_runs: gui.paint.PlacedRunCache,
    lines: [ROWS_MAX][]const u8,
    line_buffers: [ROWS_MAX][LINE_BYTES_MAX]u8,
    line_roles: [ROWS_MAX]ymui.metrics.LabelType,
    count: u32,
    shaped_runs: u64 = 0,
    painted_images: u64 = 0,
    paint_frame_index: u32 = 0,
    paint_ctx: *Context,
    paint_frame: ymui.Frame = undefined,
    paint_ready: bool = false,

    const NullBackend = struct {
        images: u64 = 0,
        fills: u64 = 0,
        pub const Error = error{};
        pub fn fill(
            b: *NullBackend,
            _: gui.paint.PixelRect,
            _: ymui.command.Rgba,
        ) NullBackend.Error!void {
            b.fills += 1;
        }
        pub fn clip(_: *NullBackend, _: ?gui.paint.PixelRect) NullBackend.Error!void {}
        pub fn upload(
            _: *NullBackend,
            _: *const gui.font.Atlas,
            _: gui.font.Area,
        ) NullBackend.Error!void {}
        pub fn image(
            b: *NullBackend,
            _: gui.font.Area,
            _: gui.paint.PixelRect,
            _: ymui.command.Rgba,
        ) NullBackend.Error!void {
            b.images += 1;
        }
        pub fn flush(_: *NullBackend) NullBackend.Error!void {}
    };

    const Measurer = struct {
        fonts: *const gui.font.Fonts,
        scale: gui.paint.Scale,
        pub fn measure_text(
            m: *Measurer,
            role: ymui.metrics.TextRole,
            text: []const u8,
        ) ymui.metrics.Size {
            return m.measure_label(.{ .role = role }, text);
        }
        pub fn measure_label(
            m: *Measurer,
            kind: ymui.metrics.LabelType,
            text: []const u8,
        ) ymui.metrics.Size {
            return gui.paint.measure_label(m.fonts, kind, text, m.scale);
        }
        pub fn measure_generation(_: *const Measurer) u32 {
            return 0;
        }
    };

    fn init(allocator: std.mem.Allocator, chips: *const Chips) !*TextFixture {
        const tf = try allocator.create(TextFixture);
        errdefer allocator.destroy(tf);
        tf.fonts = try gui.font.Fonts.init();
        errdefer tf.fonts.deinit();
        tf.atlas = try gui.font.Atlas.init(allocator);
        errdefer tf.atlas.deinit(allocator);
        tf.placed_runs = try gui.paint.PlacedRunCache.init(allocator);
        errdefer tf.placed_runs.deinit(allocator);
        tf.paint_ctx = try Context.create(allocator, .{});
        errdefer tf.paint_ctx.destroy(allocator);
        tf.scale = .{
            .logical = .{ .width = 1280, .height = 20_000 },
            .density = 2,
            .ui = 1,
        };
        tf.measure_state = .of(&tf.fonts, tf.scale);
        tf.measure_cache = .{};
        tf.count = chips.count;
        tf.shaped_runs = 0;
        tf.painted_images = 0;
        tf.paint_frame_index = 0;
        tf.paint_ready = false;
        const roles = [_]ymui.metrics.LabelType{
            .{ .role = .ui },
            .{ .role = .mono },
            .{ .role = .small },
            .{ .role = .medium },
        };
        for (0..chips.count) |i| {
            tf.lines[i] = try std.fmt.bufPrint(
                &tf.line_buffers[i],
                "Wrapped line {d}: check parser diagnostics and layout metrics for panel row {d}",
                .{ i, i % 17 },
            );
            tf.line_roles[i] = roles[i % roles.len];
        }
        try tf.build_paint_frame(chips);
        return tf;
    }

    fn deinit(tf: *TextFixture, allocator: std.mem.Allocator) void {
        tf.paint_ctx.destroy(allocator);
        tf.placed_runs.deinit(allocator);
        tf.atlas.deinit(allocator);
        tf.fonts.deinit();
        allocator.destroy(tf);
    }

    fn build_paint_frame(tf: *TextFixture, chips: *const Chips) !void {
        const no_input: ymui.EventList = .empty;
        var measurer: Measurer = .{ .fonts = &tf.fonts, .scale = tf.scale };
        try ymui.context.begin(tf.paint_ctx, .{
            .metrics = ymui.Metrics.pixels(tf.scale.logical, tf.scale.ui)
                .with_density(tf.scale.density),
            .events = &no_input,
            .support_hover = true,
            .measure = .of(&measurer),
        });
        _ = try ymui.column_begin(tf.paint_ctx, @src(), .{ .gap = .xs });
        for (0..tf.count) |i| {
            _ = try ymui.label(tf.paint_ctx, @src(), chips.labels[i], .{ .role = .small });
            const role = tf.line_roles[i].role;
            _ = try ymui.label(tf.paint_ctx, @src(), tf.lines[i], .{ .role = role });
        }
        ymui.column_end(tf.paint_ctx);
        tf.paint_frame = try ymui.context.end(tf.paint_ctx);
        tf.paint_ready = true;
    }

    noinline fn run_measure(tf: *TextFixture, chips: *const Chips) void {
        var total_width: f32 = 0;
        for (0..tf.count) |i| {
            const chip = tf.measure_cache.measure(
                &tf.measure_state,
                &tf.fonts,
                .{ .role = .small },
                chips.labels[i],
                tf.scale,
            );
            const line = tf.measure_cache.measure(
                &tf.measure_state,
                &tf.fonts,
                tf.line_roles[i],
                tf.lines[i],
                tf.scale,
            );
            tf.shaped_runs += @intFromBool(chip.outcome != .hit);
            tf.shaped_runs += @intFromBool(line.outcome != .hit);
            total_width += chip.size.width + line.size.width;
        }
        std.mem.doNotOptimizeAway(total_width);
    }

    noinline fn run_paint(tf: *TextFixture) !void {
        // Alternate hover color every frame so color changes while font + bytes stay constant.
        const hover = (tf.paint_frame_index & 1) != 0;
        tf.paint_frame_index +%= 1;
        const color: ymui.command.Rgba = if (hover)
            .{ .r = 255, .g = 210, .b = 120, .a = 255 }
        else
            .{ .r = 220, .g = 220, .b = 225, .a = 255 };
        for (@constCast(tf.paint_frame.commands)) |*cmd| {
            if (cmd.kind == .text) cmd.kind.text.color = color;
        }
        var backend: NullBackend = .{};
        try gui.paint.paint(&tf.paint_frame, &backend, .{
            .fonts = &tf.fonts,
            .atlas = &tf.atlas,
            .placed_runs = &tf.placed_runs,
        }, tf.scale, .{});
        tf.placed_runs.finish_frame();
        tf.painted_images += backend.images;
        std.mem.doNotOptimizeAway(backend.images);
    }
} else struct {
    fn init(_: std.mem.Allocator, _: *const Chips) !*TextFixture {
        unreachable;
    }
    fn deinit(_: *TextFixture, _: std.mem.Allocator) void {}
};

fn frame(ctx: *Context, recorder: *ymui.testing.Testing, chips: *Chips, api: Api) !void {
    const no_input: ymui.EventList = .empty;
    try ymui.context.begin(ctx, .{
        .metrics = recorder.frame_metrics,
        .events = &no_input,
        .support_hover = true,
        .measure = .of(recorder),
    });
    const built = switch (api) {
        .old => chips.old_api(ctx),
        .new => elements.mount(ctx, Chips, chips, Chips.render),
        .cached => elements.mount(ctx, Chips, chips, Chips.render_cached),
        .list_1000 => elements.mount(ctx, Chips, chips, Chips.render_list),
        .build => elements.mount(ctx, Chips, chips, Chips.render_build),
        .empty => {},
        .text_measure, .text_paint => unreachable,
    };
    built catch |err| {
        ymui.context.cancel(ctx);
        return err;
    };
    _ = try ymui.context.end(ctx);
}

/// One API with its own Context, recorder and allocation count.
const Arm = struct {
    api: Api,
    counting: Counting,
    ctx: *Context,
    recorder: ymui.testing.Testing,
    text: ?*TextFixture = null,
    /// The fastest batch, in ns per frame.
    best_ns: u64 = std.math.maxInt(u64),
    total_ns: u64 = 0,
    timed_frames: u64 = 0,
    allocations_before: u64 = 0,
};

fn run_one(arm: *Arm, chips: *Chips) !void {
    switch (arm.api) {
        .text_measure => if (bench_options.has_gui) arm.text.?.run_measure(chips),
        .text_paint => if (bench_options.has_gui) try arm.text.?.run_paint(),
        else => try frame(arm.ctx, &arm.recorder, chips, arm.api),
    }
}

/// Times `batch` frames of `arm`.
fn run_batch(io: std.Io, arm: *Arm, chips: *Chips, batch: u32) !void {
    const start = std.Io.Timestamp.now(io, .awake);
    for (0..batch) |_| try run_one(arm, chips);
    const elapsed: u64 = @intCast(start.untilNow(io, .awake).toNanoseconds());
    arm.best_ns = @min(arm.best_ns, elapsed / batch);
    arm.total_ns += elapsed;
    arm.timed_frames += batch;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const batch: u32 = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else 100;
    const rows: u32 = if (args.len > 2) try std.fmt.parseInt(u32, args[2], 10) else 200;
    if (batch == 0 or batch > FRAMES_MAX) return error.FramesOutOfRange;
    if (rows == 0 or rows > ROWS_MAX) return error.RowsOutOfRange;
    // A third argument names one API to run alone (for a profiler).
    const only: ?Api = if (args.len > 3) std.meta.stringToEnum(Api, args[3]) orelse
        return error.UnknownApi else null;
    const chips = try gpa.create(Chips);
    defer gpa.destroy(chips);
    chips.count = rows;
    chips.clicks = 0;
    chips.tick = 0;
    chips.list_state = .{};
    for (0..rows) |index| {
        chips.labels[index] = try std.mem.print(&chips.buffers[index], "Skills ({d})", .{index});
    }

    const apis = std.enums.values(Api);
    var arms: [apis.len]Arm = undefined;
    var arm_count: u32 = 0;
    defer for (arms[0..arm_count]) |*arm| {
        if (arm.text) |tf| tf.deinit(arm.counting.allocator());
        arm.recorder.deinit();
        arm.ctx.destroy(arm.counting.allocator());
    };
    for (apis) |api| {
        if (only != null and only != api) continue;
        if (!bench_options.has_gui and (api == .text_measure or api == .text_paint)) continue;
        const arm = &arms[arm_count];
        arm.* = .{
            .api = api,
            .counting = .{ .inner = gpa },
            .ctx = undefined,
            .recorder = undefined,
        };
        arm.ctx = try Context.create(arm.counting.allocator(), .{});
        arm.recorder = .init(arm.counting.allocator(), .pixels(.{
            .width = 1280,
            .height = 20_000,
        }, 2));
        if (bench_options.has_gui and (api == .text_measure or api == .text_paint)) {
            arm.text = try TextFixture.init(arm.counting.allocator(), chips);
        }
        arm_count += 1;
        // The first frames fill the id tables and the state store.
        for (0..4) |_| try run_one(arm, chips);
        if (bench_options.has_gui) if (arm.text) |tf| {
            tf.shaped_runs = 0;
            tf.painted_images = 0;
        };
        arm.allocations_before = arm.counting.allocations;
    }
    // The APIs take turns batch by batch in this one process, so a slow spell of the machine
    // hits each of them; the fastest batch of each is the least disturbed one.
    for (0..BATCHES) |_| {
        for (arms[0..arm_count]) |*arm| try run_batch(io, arm, chips, batch);
    }

    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    try out.print("{d} rows, {d} batches of {d} frames, interleaved\n", .{ rows, BATCHES, batch });
    for (arms[0..arm_count]) |*arm| {
        if (bench_options.has_gui and arm.api == .text_measure) {
            try out.print("{t}: {d} shaped_runs, best {d} ns/frame, mean {d} ns/frame, " ++
                "{d} allocations in {d} frames\n", .{
                arm.api,
                arm.text.?.shaped_runs,
                arm.best_ns,
                arm.total_ns / arm.timed_frames,
                arm.counting.allocations - arm.allocations_before,
                arm.timed_frames,
            });
        } else if (bench_options.has_gui and arm.api == .text_paint) {
            try out.print("{t}: {d} images/frame, best {d} ns/frame, mean {d} ns/frame, " ++
                "{d} allocations in {d} frames\n", .{
                arm.api,
                arm.text.?.painted_images / arm.timed_frames,
                arm.best_ns,
                arm.total_ns / arm.timed_frames,
                arm.counting.allocations - arm.allocations_before,
                arm.timed_frames,
            });
        } else {
            try out.print("{t}: {d} ids, best {d} ns/frame, mean {d} ns/frame, " ++
                "{d} allocations in {d} frames\n", .{
                arm.api,
                arm.ctx.ids.count(),
                arm.best_ns,
                arm.total_ns / arm.timed_frames,
                arm.counting.allocations - arm.allocations_before,
                arm.timed_frames,
            });
        }
    }
    try out.flush();
    return 0;
}
