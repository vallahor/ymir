//! Retained memory of a session switch. It opens a large session (thousands of rows and a few
//! decoded images), scrolls it, switches to a small session and reports, after each phase, the
//! process memory (resident and physical footprint, from `task_info` on macOS) and the live
//! bytes of the app allocator. The allocator is the C allocator, as in a ReleaseFast build of
//! ymir-gui with libc, so that the macOS malloc pools keep or return pages as in the app.
//!
//! zig build bench_memory -Doptimize=ReleaseFast
const std = @import("std");
const builtin = @import("builtin");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const wire = @import("ymir_client").wire;

const Renderer = gui.window.Renderer;
const Command = ymui.command.Command;
const CountingAllocator = gui.frame_stats.CountingAllocator;

/// Rows of the large session: a long working session, below `ROWS_MAX`.
const LARGE_ITEMS = 6000;
const SMALL_ITEMS = 8;
/// Decoded images over the large session; each is `IMAGE_WIDTH * IMAGE_HEIGHT * 4` bytes.
const IMAGES = 4;
const IMAGE_WIDTH = 1600;
const IMAGE_HEIGHT = 1200;
/// Frames drawn after each open; the large session scrolls up by one wheel step per frame.
const FRAMES = 40;
const WHEEL_STEP = -30;
const WIDTH = 1440;
const HEIGHT = 900;
const MIB = 1024 * 1024;

const Phase = enum { start, large, switched };

const Usage = struct {
    resident: u64 = 0,
    footprint: u64 = 0,
    live: usize = 0,
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;
    // The gpa of the GUI (main.zig `main`).
    var large = gui.LargePageAllocator.init(std.heap.c_allocator);
    var counter = CountingAllocator.init(io, large.allocator());
    const gpa = counter.allocator();

    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, .{
        .target = .offscreen,
        .paint_mode = .cached,
        .width = WIDTH,
        .height = HEIGHT,
        .display = .{ .reduce_motion = true },
    });
    defer renderer.deinit();
    var app: ymir_app.App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_large", .title = "Large session", .status = .idle },
        .{ .id = "s_small", .title = "Small session", .status = .idle },
    });
    app.focus = .composer;
    const ctx = try ymui.Context.create(gpa, renderer.display.context_options());
    defer ctx.destroy(gpa);
    // The frame arena of the app loop (main.zig `app_loop`): a session opens in it.
    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    var commands: std.ArrayList(Command) = .empty;
    defer commands.deinit(gpa);
    var usage: std.EnumArray(Phase, Usage) = .initFill(.{});
    try draw_frames(&renderer, ctx, &app, &commands, 1, &.{});
    usage.set(.start, measure(&counter));

    try open(gpa, &frame_arena, &app, "s_large", LARGE_ITEMS);
    var images: [IMAGES]ymui.command.ImageId = undefined;
    for (&images, 0..) |*image, index| image.* = try sample_image(&renderer, @intCast(index));
    try draw_frames(&renderer, ctx, &app, &commands, FRAMES, &images);
    usage.set(.large, measure(&counter));
    try report_sizes(out, "large", &renderer, &app, &frame_arena);

    try open(gpa, &frame_arena, &app, "s_small", SMALL_ITEMS);
    // The small session draws past the idle frames of the large session's images.
    const switched_frames = @max(FRAMES, gui.ImageStore.TEXTURE_IDLE_FRAMES + 1);
    try draw_frames(&renderer, ctx, &app, &commands, switched_frames, &.{});
    usage.set(.switched, measure(&counter));
    try report_sizes(out, "switched", &renderer, &app, &frame_arena);

    try out.print("bench_memory large_items={d} small_items={d} images={d}x{d}x{d}\n", .{
        LARGE_ITEMS, SMALL_ITEMS, IMAGES, IMAGE_WIDTH, IMAGE_HEIGHT,
    });
    for (std.enums.values(Phase)) |phase| {
        const value = usage.get(phase);
        try out.print("{t:<9} resident_mib={d:.1} footprint_mib={d:.1} live_mib={d:.1}\n", .{
            phase, mib(value.resident), mib(value.footprint), mib(value.live),
        });
    }
    try out.flush();
    return 0;
}

fn mib(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / MIB;
}

fn measure(counter: *CountingAllocator) Usage {
    var usage: Usage = .{ .live = counter.snapshot().live_bytes };
    if (builtin.os.tag != .macos) return usage;
    var info: std.c.task_vm_info_data_t = undefined;
    var count: std.c.mach_msg_type_number_t = std.c.TASK.VM.INFO_COUNT;
    const task = std.c.mach_task_self();
    const status = std.c.task_info(task, std.c.TASK.VM.INFO, @ptrCast(&info), &count);
    if (status != 0) return usage;
    usage.resident = info.resident_size;
    usage.footprint = info.phys_footprint;
    return usage;
}

/// The retained sizes that the switch should release, by owner.
fn report_sizes(
    out: *std.Io.Writer,
    phase: []const u8,
    renderer: *const Renderer,
    app: *const ymir_app.App,
    frame_arena: *const std.heap.ArenaAllocator,
) !void {
    const Line = @typeInfo(@TypeOf(app.view.cached.items)).pointer.child;
    try out.print("{s:<9} timeline_store_mib={d:.1} code_spans={d} view_lines={d}" ++
        " view_lines_mib={d:.1} frame_arena_mib={d:.1} image_encoded_mib={d:.1}" ++
        " image_textures_mib={d:.1} image_entries={d} code_scrolls={d}\n", .{
        phase,
        mib(app.timeline.store.capacity),
        app.timeline.code_spans.capacity,
        app.view.cached.capacity,
        mib(app.view.cached.capacity * @sizeOf(Line)),
        mib(frame_arena.queryCapacity()),
        mib(renderer.images.encoded.capacity),
        mib(renderer.images.texture_bytes),
        renderer.images.entries.len,
        app.view.code_scrolls.count(),
    });
}

/// Opens session `id` as the host link does: the snapshot JSON comes in one buffer, decodes
/// into the frame arena and loads; the buffer goes, and the frame arena resets as at the end
/// of an app loop frame.
fn open(
    gpa: std.mem.Allocator,
    frame_arena: *std.heap.ArenaAllocator,
    app: *ymir_app.App,
    id: []const u8,
    items: u32,
) !void {
    var json: std.Io.Writer.Allocating = .init(gpa);
    defer json.deinit();
    try write_snapshot(&json.writer, id, items);
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const arena = frame_arena.allocator();
    const bytes = json.written();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, bytes, options);
    try app.load_current(arena, id, &snapshot, .existing);
    // The reset of main.zig `app_loop` after each frame.
    _ = frame_arena.reset(.{ .retain_with_limit = gui.memory_limits.FRAME_ARENA_KEPT_BYTES });
}

/// User prompts and long agent answers with paragraphs, a list and a code fence.
fn write_snapshot(w: *std.Io.Writer, id: []const u8, items: u32) !void {
    try w.print("{{\"snapshot_seq\":{d},\"session\":{{\"id\":\"{s}\",\"status\":\"idle\"," ++
        "\"last_seq\":{d}}},\"items\":[", .{ items, id, items });
    for (0..items) |i| {
        if (i != 0) try w.writeByte(',');
        if (i % 2 == 0) {
            try w.print("{{\"id\":\"i_{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Question {d}: why does the parser stop " ++
                "at line {d}?\"}}}}", .{
                i, i, i * 7,
            });
            continue;
        }
        try w.print("{{\"id\":\"i_{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"", .{i});
        for (0..8) |part| {
            try w.print("The parser reads **{d} tokens** in part {d} before it stops. " ++
                "The cause is the `skip` call in the loop:\\n\\n- it reads the next byte\\n" ++
                "- it does not check the end\\n\\n```zig\\nwhile (i < n) : (i += 1) {{\\n" ++
                "    if (text[i] == '\\\\n') break;\\n}}\\n```\\n\\n", .{ i * 13, part });
        }
        try w.writeAll("After the fix the parser reads the whole file.\"}}");
    }
    try w.writeAll("]}");
}

fn draw_frames(
    renderer: *Renderer,
    ctx: *ymui.Context,
    app: *ymir_app.App,
    commands: *std.ArrayList(Command),
    frames: u32,
    images: []const ymui.command.ImageId,
) !void {
    const gpa = renderer.gpa;
    for (0..frames) |_| {
        if (ctx.find_tag("timeline")) |id| if (ctx.box_of(id)) |list| {
            try renderer.event_list.append(gpa, .{ .wheel = .{
                .position = .{ .x = list.x + 2, .y = list.y + 2 },
                .delta = .{ .x = 0, .y = WHEEL_STEP },
            } });
        };
        try renderer.begin_frame();
        var frame = try ymir_app.frame(app, ctx, .{
            .metrics = renderer.metrics(),
            .measure = .of(renderer),
            .events = renderer.events(),
            .now_ms = 1000,
        });
        if (images.len > 0) {
            commands.clearRetainingCapacity();
            try commands.appendSlice(gpa, frame.commands);
            for (images, 0..) |source, index| {
                const x: f32 = @floatFromInt(40 + index * 340);
                try commands.append(gpa, .{
                    .box = .{ .x = x, .y = 140, .width = 320, .height = 240 },
                    .z = ymui.layer.Layer.toast.z(),
                    .kind = .{ .image = .{ .source = source } },
                });
            }
            frame.commands = commands.items;
        }
        try renderer.end_frame(&frame);
    }
}

/// An `IMAGE_WIDTH` x `IMAGE_HEIGHT` PNG, decoded by the image store like a pasted image.
fn sample_image(renderer: *Renderer, seed: u8) !ymui.command.ImageId {
    const gpa = renderer.gpa;
    var sample: gui.png.Image = try .init(gpa, IMAGE_WIDTH, IMAGE_HEIGHT);
    defer sample.deinit(gpa);
    for (0..IMAGE_HEIGHT) |y| {
        for (0..IMAGE_WIDTH) |x| {
            const band: u8 = @truncate(@divFloor(x + 2 * y, 40));
            const red = band *% 31 +% seed;
            sample.pixel(@intCast(x), @intCast(y)).* = .{ red, band *% 7, seed *% 50, 255 };
        }
    }
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try gui.png.encode(gpa, sample, &encoded.writer);
    return renderer.register_image(encoded.written());
}
