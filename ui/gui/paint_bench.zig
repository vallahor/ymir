//! Replay bench of the paint path: the same scripted frames in paint_mode .full and .cached.
//! Each scenario reports CPU ms per frame (process CPU time of begin_frame..end_frame), the
//! frames that reached the output (present or surface flush), dirty tiles, repainted pixels
//! and SDL texture calls. On the offscreen target it also hashes every captured frame, so a
//! run before and after a paint change shows whether any pixel changed.
//!
//! zig build bench_paint -Doptimize=ReleaseFast -- [FRAMES] [window]
//! FRAMES is the measured frames per scenario (default 60). `window` paints a real window
//! (Metal on macOS) instead of the offscreen software renderer; it reports no pixel hashes.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const wire = @import("ymir_client").wire;

const Renderer = gui.window.Renderer;
const Mode = gui.window.PaintMode;
const Command = ymui.command.Command;

const FRAMES_MAX = 100_000;
const WARM_FRAMES = 4;
const ITEMS = 160;
const WIDTH = 1440;
const HEIGHT = 900;
const DENSITY = 2;

const Scenario = enum {
    /// No input: the frame is the same as the last one.
    idle,
    /// One character per frame in the composer.
    type,
    /// One wheel step per frame on the timeline, up then down.
    wheel,
    /// No input, with a decoded image over the timeline.
    image_idle,
    /// One character per frame, with a decoded image over the timeline.
    image_type,
    /// One character per frame, under toast cards that cast shadows over the composer.
    toast_type,
};

const TOAST_COUNT = 3;

const Totals = struct {
    frames: u32 = 0,
    cpu_ns: u64 = 0,
    paint_ns: u64 = 0,
    delivered: u32 = 0,
    composites: u32 = 0,
    dirty_tiles: u64 = 0,
    total_tiles: u64 = 0,
    repaint_pixels: u64 = 0,
    replay_regions: u64 = 0,
    replay_visits: u64 = 0,
    texture_calls: u64 = 0,
    geometry_calls: u64 = 0,
    fill_calls: u64 = 0,
    flush_calls: u64 = 0,
    fallbacks: u32 = 0,
    pixels: u64 = 0,
};

const Results = std.EnumArray(Scenario, std.EnumArray(Mode, Totals));

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var frames: u32 = 60;
    var target: gui.window.Target = .offscreen;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "window")) {
            target = .window;
        } else {
            frames = std.fmt.parseInt(u32, arg, 10) catch return usage();
            if (frames == 0 or frames > FRAMES_MAX) return usage();
        }
    }
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const snapshot = try make_snapshot(arena.allocator());
    var results: Results = .initFill(.initFill(.{}));
    for ([_]Mode{ .full, .cached }) |mode| {
        for (std.enums.values(Scenario)) |scenario| {
            results.getPtr(scenario).set(mode, try run(gpa, io, .{
                .mode = mode,
                .target = target,
                .scenario = scenario,
                .frames = frames,
                .snapshot = snapshot,
            }));
        }
    }
    try out.print("bench_paint target={t} size={d}x{d} density={d} frames={d}\n", .{
        target, WIDTH, HEIGHT, DENSITY, frames,
    });
    var mismatch = false;
    for (std.enums.values(Scenario)) |scenario| {
        const row = results.get(scenario);
        for ([_]Mode{ .full, .cached }) |mode| try report(out, scenario, mode, row.get(mode));
        if (target == .offscreen) {
            const same = row.get(.full).pixels == row.get(.cached).pixels;
            mismatch = mismatch or !same;
            try out.print("  pixels full {s} cached\n", .{if (same) "==" else "!="});
        }
    }
    try out.flush();
    return @intFromBool(mismatch);
}

fn usage() u8 {
    std.debug.print("usage: bench_paint [FRAMES 1..{d}] [window]\n", .{FRAMES_MAX});
    return 2;
}

fn report(out: *std.Io.Writer, scenario: Scenario, mode: Mode, t: Totals) !void {
    const n: f64 = @floatFromInt(t.frames);
    const ms = 1.0 / 1_000_000.0;
    try out.print("{t:<10} {t:<6} cpu_ms={d:.3} paint_ms={d:.3} delivered={d}/{d}" ++
        " composites={d} dirty_tiles={d:.1}/{d:.0} repaint_px={d:.0} regions={d:.1}" ++
        " visits={d:.0} texture={d:.1} geometry={d:.1}" ++
        " fill={d:.1} flush={d:.1} fallback={d} pixels={x:0>16}\n", .{
        scenario,
        mode,
        @as(f64, @floatFromInt(t.cpu_ns)) * ms / n,
        @as(f64, @floatFromInt(t.paint_ns)) * ms / n,
        t.delivered,
        t.frames,
        t.composites,
        @as(f64, @floatFromInt(t.dirty_tiles)) / n,
        @as(f64, @floatFromInt(t.total_tiles)) / n,
        @as(f64, @floatFromInt(t.repaint_pixels)) / n,
        @as(f64, @floatFromInt(t.replay_regions)) / n,
        @as(f64, @floatFromInt(t.replay_visits)) / n,
        @as(f64, @floatFromInt(t.texture_calls)) / n,
        @as(f64, @floatFromInt(t.geometry_calls)) / n,
        @as(f64, @floatFromInt(t.fill_calls)) / n,
        @as(f64, @floatFromInt(t.flush_calls)) / n,
        t.fallbacks,
        t.pixels,
    });
}

/// Alternating user prompts and agent answers with paragraphs, a list and a code fence.
fn make_snapshot(arena: std.mem.Allocator) !wire.Snapshot {
    var json: std.Io.Writer.Allocating = .init(arena);
    const w = &json.writer;
    try w.print("{{\"snapshot_seq\":{d},\"session\":{{\"id\":\"s_bench\",\"status\":\"idle\"," ++
        "\"last_seq\":{d}}},\"items\":[", .{ ITEMS, ITEMS });
    for (0..ITEMS) |i| {
        if (i != 0) try w.writeByte(',');
        if (i % 2 == 0) {
            try w.print("{{\"id\":\"i_{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Question {d}: why does the parser stop at line {d}?\"}}}}", .{
                i, i, i * 7,
            });
        } else {
            try w.print("{{\"id\":\"i_{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"The parser reads **{d} tokens** before it stops. " ++
                "The cause is the `skip` call in the loop:\\n\\n- it reads the next byte\\n" ++
                "- it does not check the end\\n\\n```zig\\nwhile (i < n) : (i += 1) {{\\n" ++
                "    if (text[i] == '\\\\n') break;\\n}}\\n```\\n\\nAfter the fix the " ++
                "parser reads the whole file and the test passes.\"}}}}", .{ i, i * 13 });
        }
    }
    try w.writeAll("]}");
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    return std.json.parseFromSliceLeaky(wire.Snapshot, arena, json.written(), options);
}

const Run = struct {
    mode: Mode,
    target: gui.window.Target,
    scenario: Scenario,
    frames: u32,
    snapshot: wire.Snapshot,
};

fn run(gpa: std.mem.Allocator, io: std.Io, options: Run) !Totals {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, .{
        .target = options.target,
        .paint_mode = options.mode,
        .width = WIDTH,
        .height = HEIGHT,
        .density = DENSITY,
        .display = .{ .reduce_motion = true },
    });
    defer renderer.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: ymir_app.App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_bench", .title = "Bench the paint", .status = .idle }});
    try app.set_current("s_bench");
    try app.timeline.load(arena.allocator(), options.snapshot);
    app.focus = .composer;
    const ctx = try ymui.Context.create(gpa, renderer.display.context_options());
    defer ctx.destroy(gpa);
    const image = switch (options.scenario) {
        .image_idle, .image_type => try sample_image(&renderer),
        .idle, .type, .wheel, .toast_type => null,
    };
    var commands: std.ArrayList(Command) = .empty;
    defer commands.deinit(gpa);

    var totals: Totals = .{};
    var hash: std.hash.Wyhash = .init(0);
    for (0..WARM_FRAMES + options.frames) |index| {
        const measured = index >= WARM_FRAMES;
        const step: u32 = @intCast(index -| WARM_FRAMES);
        switch (options.scenario) {
            .idle, .image_idle => {},
            .type, .image_type, .toast_type => if (measured) {
                const letter: u8 = 'a' + @as(u8, @intCast(step % 26));
                try renderer.event_list.append(gpa, .{ .key = .{
                    .code = .codepoint,
                    .codepoint = letter,
                    .text = try renderer.event_list.append_text(gpa, &.{letter}),
                } });
            },
            .wheel => if (measured) {
                const id = ctx.find_tag("timeline") orelse return error.MissingTimeline;
                const list = ctx.box_of(id) orelse return error.MissingTimeline;
                try renderer.event_list.append(gpa, .{ .wheel = .{
                    .position = .{ .x = list.x + 2, .y = list.y + 2 },
                    .delta = .{ .x = 0, .y = if (step < options.frames / 2) -1 else 1 },
                } });
            },
        }
        renderer.observing = true;
        renderer.sample = .{};
        const start = std.Io.Timestamp.now(io, .cpu_process);
        try renderer.begin_frame();
        var frame = try ymir_app.frame(&app, ctx, .{
            .metrics = renderer.metrics(),
            .measure = .of(&renderer),
            .events = renderer.events(),
            .now_ms = 1000,
        });
        if (image != null or options.scenario == .toast_type) {
            commands.clearRetainingCapacity();
            try commands.appendSlice(gpa, frame.commands);
            if (image) |source| try commands.append(gpa, .{
                .box = .{ .x = 420, .y = 140, .width = 360, .height = 180 },
                .z = ymui.layer.Layer.toast.z(),
                .kind = .{ .image = .{ .source = source } },
            });
            if (options.scenario == .toast_type) try toasts(gpa, &commands);
            frame.commands = commands.items;
        }
        try renderer.end_frame(&frame);
        const cpu = start.untilNow(io, .cpu_process);
        renderer.observing = false;
        if (!measured) continue;
        const work = renderer.last_paint;
        const calls = renderer.sample.calls;
        totals.frames += 1;
        totals.cpu_ns += @intCast(cpu.toNanoseconds());
        const zones = renderer.sample.ns;
        totals.paint_ns += zones.get(.paint) + zones.get(.composite) + zones.get(.present);
        totals.delivered += @intFromBool(work.output != .none);
        totals.composites += work.composites;
        totals.dirty_tiles += if (options.mode == .full) 0 else work.dirty_tiles;
        totals.total_tiles += if (options.mode == .full) 0 else work.total_tiles;
        totals.repaint_pixels += if (options.mode == .full) full_pixels() else work.repaint_pixels;
        totals.replay_regions += work.replay_regions;
        totals.replay_visits += work.replay_visits;
        totals.texture_calls += calls.texture;
        totals.geometry_calls += calls.geometry;
        totals.fill_calls += calls.fill;
        totals.flush_calls += calls.flush;
        totals.fallbacks += @intFromBool(work.fallback);
        if (options.target == .offscreen) {
            var capture = try renderer.capture(gpa);
            defer capture.deinit(gpa);
            hash.update(capture.pixels);
        }
    }
    totals.pixels = hash.final();
    return totals;
}

/// Toast cards with their shadows over the composer, so each typed character repaints them.
fn toasts(gpa: std.mem.Allocator, commands: *std.ArrayList(Command)) !void {
    const z = ymui.layer.Layer.toast.z();
    for (0..TOAST_COUNT) |index| {
        const y: f32 = @floatFromInt(HEIGHT - 150 + index * 44);
        const card: ymui.metrics.Rect = .{ .x = 40, .y = y, .width = WIDTH - 80, .height = 32 };
        try commands.appendSlice(gpa, &.{
            .{ .box = card, .z = z, .kind = .{ .custom = .{ .popup_shadow = .{
                .color = .{ .a = 64 },
                .blur = 4,
                .offset_y = 2,
                .radius = 8,
            } } } },
            .{ .box = card, .z = z, .kind = .{ .rectangle = .{
                .color = .{ .r = 210, .g = 220, .b = 230, .a = 255 },
            } } },
        });
    }
}

fn full_pixels() u64 {
    return @as(u64, WIDTH * DENSITY) * HEIGHT * DENSITY;
}

/// A 480x240 banded PNG, decoded by the image store like a pasted image.
fn sample_image(renderer: *Renderer) !ymui.command.ImageId {
    const gpa = renderer.gpa;
    const colors = [3][4]u8{
        .{ 36, 114, 174, 255 }, .{ 255, 177, 78, 255 }, .{ 67, 178, 143, 255 },
    };
    var sample: gui.png.Image = try .init(gpa, 480, 240);
    defer sample.deinit(gpa);
    for (0..240) |y| {
        for (0..480) |x| {
            const band = @mod(@divFloor(x + 2 * y, 40), colors.len);
            sample.pixel(@intCast(x), @intCast(y)).* = colors[band];
        }
    }
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try gui.png.encode(gpa, sample, &encoded.writer);
    return renderer.register_image(encoded.written());
}
