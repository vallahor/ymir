//! Frame time and allocations of one screen piece in the begin/end API and in the element API
//! (`ymui.elements`): a column of status-row Skills chips (the chip of `ui/app/status.zig`),
//! each a compact subtle button with a label. Run with `zig build bench_elements
//! -Doptimize=ReleaseFast`; the arguments after `--` are the frames of a batch and the rows.

const std = @import("std");
const ymui = @import("ymui");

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

    const Cx = elements.Cx(Chips);

    fn old_api(chips: *Chips, ctx: *Context) Error!void {
        _ = try ymui.column_begin(ctx, @src(), .{ .gap = .sm, .padding = .sm });
        // Both APIs name each chip by its label.
        for (chips.labels[0..chips.count]) |label| {
            const clicked = try ymui.button(ctx, @src(), label, .{
                .key = .{ .text = label },
                .role = .small,
                .style = .subtle,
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

    fn on_click(chips: *Chips, cx: *Cx) void {
        _ = cx;
        chips.clicks += 1;
    }
};

/// `build` is the element API without the lowering into the frame; `empty` is a frame with no
/// element, the cost that both APIs share.
const Api = enum { old, new, build, empty };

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
        .build => elements.mount(ctx, Chips, chips, Chips.render_build),
        .empty => {},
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
    /// The fastest batch, in ns per frame.
    best_ns: u64 = std.math.maxInt(u64),
    total_ns: u64 = 0,
    timed_frames: u64 = 0,
    allocations_before: u64 = 0,
};

/// Times `batch` frames of `arm`.
fn run_batch(io: std.Io, arm: *Arm, chips: *Chips, batch: u32) !void {
    const start = std.Io.Timestamp.now(io, .awake);
    for (0..batch) |_| try frame(arm.ctx, &arm.recorder, chips, arm.api);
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
    for (0..rows) |index| {
        chips.labels[index] = try std.mem.print(&chips.buffers[index], "Skills ({d})", .{index});
    }

    const apis = std.enums.values(Api);
    var arms: [apis.len]Arm = undefined;
    var arm_count: u32 = 0;
    defer for (arms[0..arm_count]) |*arm| {
        arm.recorder.deinit();
        arm.ctx.destroy(arm.counting.allocator());
    };
    for (apis) |api| {
        if (only != null and only != api) continue;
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
        arm_count += 1;
        // The first frames fill the id tables and the state store.
        for (0..4) |_| try frame(arm.ctx, &arm.recorder, chips, api);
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
    try out.flush();
    return 0;
}
