//! Bench of the redraw rate of the app's frame loop, on the offscreen target. It plays host
//! events from a local socket and pointer motion through SDL's queue, and runs the steps of
//! `main.zig` `app_loop`: draw when `frame_delay` says so, read the host, then wait. Each
//! scenario reports the frames built (app rebuilds), the frames that reached the output, the
//! process CPU ms and the wall ms. A scenario with a key press reports the time from the press
//! to the end of the frame that shows it. The last frame of each scenario is hashed: a run
//! before and after a change shows whether its pixels changed.
//!
//! zig build bench_redraw -Doptimize=ReleaseFast -- [EVENTS] [MOTIONS]
//! EVENTS is the host events of a host scenario (default 2000; `rows` plays a quarter of
//! them as new rows). MOTIONS is the pointer moves of a motion scenario (default 600).
const std = @import("std");
const c = @import("sdl");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const ymir_client = @import("ymir_client");

const Io = std.Io;
const Renderer = gui.window.Renderer;
const Schedule = ymui.renderer.Schedule;
const Client = ymir_client.Client;
const wire = ymir_client.wire;
const Point = ymui.event.Point;

const EVENTS_MAX = 100_000;
const MOTIONS_MAX = 100_000;
const ITEMS = 160;
const SESSIONS = 24;
const WIDTH = 1440;
const HEIGHT = 900;
const DENSITY = 2;
const WARM_FRAMES = 4;
/// One delta a millisecond: a fast model stream.
const STREAM_SPACING_US = 1000;
/// One move each 2 ms: a 500 Hz mouse.
const MOTION_SPACING_US = 2000;
/// A motion scenario polls this often for its end only: a timeout wake draws nothing.
const END_POLL_MS = 5;
/// A scenario that runs longer is an error.
const RUN_MS_MAX = 120_000;
const DELTA_TEXT = "token ";
const LIVE = "a_live";
const SESSION = "s_bench";
/// The key presses of a keyed scenario: enough for a median and a maximum.
const KEYS = 16;

const Scenario = enum {
    /// EVENTS deltas of the streamed reply, written at once.
    burst,
    /// The burst, with KEYS key presses spread over it.
    burst_key,
    /// EVENTS deltas, one each STREAM_SPACING_US.
    stream,
    /// The stream, with KEYS key presses spread over it.
    stream_key,
    /// EVENTS / 4 new tool rows, written at once.
    rows,
    /// MOTIONS moves along one line of timeline text: no hover target changes.
    motion_static,
    /// MOTIONS moves down the session list of the sidebar: each row is a hover target.
    motion_hover,

    fn source(scenario: Scenario) enum { host, pointer } {
        return switch (scenario) {
            .burst, .burst_key, .stream, .stream_key, .rows => .host,
            .motion_static, .motion_hover => .pointer,
        };
    }

    fn keyed(scenario: Scenario) bool {
        return scenario == .burst_key or scenario == .stream_key;
    }

    fn paced(scenario: Scenario) bool {
        return scenario == .stream or scenario == .stream_key;
    }
};

const Totals = struct {
    events: u32 = 0,
    builds: u32 = 0,
    drawn: u32 = 0,
    cpu_ns: u64 = 0,
    /// The wall time of the frame builds and their paint.
    draw_ns: u64 = 0,
    wall_ns: u64 = 0,
    /// Per key press: the time to the end of the frame that shows it.
    key_ns: [KEYS]u64 = @splat(0),
    /// Per key press: the part of `key_ns` before that frame began.
    key_wait_ns: [KEYS]u64 = @splat(0),
    keys_shown: u32 = 0,
    pixels: u64 = 0,
    /// The waits that ended, by their cause.
    wakes: std.enums.EnumArray(std.meta.Tag(ymui.renderer.Wake), u32) = .initFill(0),
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var events: u32 = 2000;
    var motions: u32 = 600;
    if (args.len > 3) return usage();
    if (args.len > 1) {
        events = std.fmt.parseInt(u32, args[1], 10) catch return usage();
        if (events < 2 * KEYS or events > EVENTS_MAX) return usage();
    }
    if (args.len > 2) {
        motions = std.fmt.parseInt(u32, args[2], 10) catch return usage();
        if (motions < 2 or motions > MOTIONS_MAX) return usage();
    }
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const snapshot = try make_snapshot(arena.allocator());
    try out.print("bench_redraw size={d}x{d} density={d} events={d} motions={d}\n", .{
        WIDTH, HEIGHT, DENSITY, events, motions,
    });
    for (std.enums.values(Scenario)) |scenario| {
        const count = switch (scenario) {
            .rows => events / 4,
            .burst, .burst_key, .stream, .stream_key => events,
            .motion_static, .motion_hover => motions,
        };
        const totals = try run(gpa, io, scenario, count, snapshot);
        try report(out, scenario, totals);
        try out.flush();
    }
    return 0;
}

fn usage() u8 {
    std.debug.print("usage: bench_redraw [EVENTS {d}..{d}] [MOTIONS 2..{d}]\n", .{
        2 * KEYS, EVENTS_MAX, MOTIONS_MAX,
    });
    return 2;
}

fn report(out: *Io.Writer, scenario: Scenario, t: Totals) !void {
    const ms = 1.0 / 1_000_000.0;
    try out.print("{t:<13} events={d} builds={d} drawn={d} draw_ms={d:.1} cpu_ms={d:.1} " ++
        "wall_ms={d:.1}", .{
        scenario,
        t.events,
        t.builds,
        t.drawn,
        @as(f64, @floatFromInt(t.draw_ns)) * ms,
        @as(f64, @floatFromInt(t.cpu_ns)) * ms,
        @as(f64, @floatFromInt(t.wall_ns)) * ms,
    });
    if (t.keys_shown > 0) {
        const key_p50, const key_max = spread_ms(t.key_ns);
        const wait_p50, const wait_max = spread_ms(t.key_wait_ns);
        try out.print(" key_ms(p50/max)={d:.2}/{d:.2} key_wait_ms(p50/max)={d:.2}/{d:.2}", .{
            key_p50, key_max, wait_p50, wait_max,
        });
    }
    try out.print(" wakes(input/handle/timeout)={d}/{d}/{d} pixels={x:0>16}\n", .{
        t.wakes.get(.input), t.wakes.get(.handle), t.wakes.get(.timeout), t.pixels,
    });
}

/// Alternating user prompts and agent answers, then the reply that streams.
fn make_snapshot(arena: std.mem.Allocator) !wire.Snapshot {
    var json: Io.Writer.Allocating = .init(arena);
    const w = &json.writer;
    try w.print("{{\"snapshot_seq\":{d},\"session\":{{\"id\":\"" ++ SESSION ++
        "\",\"status\":\"running\",\"last_seq\":{d}}},\"items\":[", .{ ITEMS, ITEMS });
    for (0..ITEMS) |i| {
        if (i % 2 == 0) {
            try w.print("{{\"id\":\"i_{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Question {d}: why does the parser stop at " ++
                "line {d}?\"}}}},", .{ i, i, i * 7 });
        } else {
            try w.print("{{\"id\":\"i_{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"The parser reads **{d} tokens** before it stops. " ++
                "The cause is the `skip` call in the loop:\\n\\n- it reads the next byte\\n" ++
                "- it does not check the end\\n\\nAfter the fix the parser reads the whole " ++
                "file.\"}}}},", .{ i, i * 13 });
        }
    }
    try w.writeAll("{\"id\":\"" ++ LIVE ++ "\",\"kind\":\"agent_message\"," ++
        "\"status\":\"running\",\"data\":{\"text\":\"\"}}]}");
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    return std.json.parseFromSliceLeaky(wire.Snapshot, arena, json.written(), options);
}

/// What the feed task plays, and what it tells the frame loop.
const Feed = struct {
    scenario: Scenario,
    count: u32,
    window_id: c.SDL_WindowID,
    from: Point = .{ .x = 0, .y = 0 },
    to: Point = .{ .x = 0, .y = 0 },
    /// The awake clock at each key press, in ns; 0 before it.
    key_at_ns: [KEYS]std.atomic.Value(u64) = @splat(.init(0)),
    done: std.atomic.Value(bool) = .init(false),
};

fn feed_run(io: Io, peer: Io.net.Stream, feed: *Feed) !void {
    defer feed.done.store(true, .release);
    switch (feed.scenario.source()) {
        .host => try write_host(io, peer, feed),
        .pointer => try push_motions(io, feed),
    }
}

fn write_host(io: Io, peer: Io.net.Stream, feed: *Feed) !void {
    var buffer: [4096]u8 = undefined;
    var writer = peer.writer(io, &buffer);
    const w = &writer.interface;
    var key: u32 = 0;
    for (0..feed.count) |index| {
        if (feed.scenario.keyed() and key < KEYS and
            index == (2 * key + 1) * feed.count / (2 * KEYS))
        {
            try w.flush();
            try push_key(io, feed, key);
            key += 1;
        }
        switch (feed.scenario) {
            .rows => try w.print("{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{" ++
                "\"session\":\"" ++ SESSION ++ "\",\"type\":\"item.started\",\"item\":\"c_{d}\"," ++
                "\"data\":{{\"id\":\"c_{d}\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
                "\"data\":{{\"tool\":\"bash\",\"args\":{{\"command\":\"ls\"}}," ++
                "\"output\":\"ok\"}}}}}}}}\n", .{ index, index }),
            else => try w.print("{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{" ++
                "\"session\":\"" ++ SESSION ++ "\",\"type\":\"item.delta\",\"data\":{{" ++
                "\"item\":\"" ++ LIVE ++ "\",\"field\":\"text\",\"offset\":{d}," ++
                "\"text\":\"" ++ DELTA_TEXT ++ "\"}}}}}}\n", .{index * DELTA_TEXT.len}),
        }
        if (feed.scenario.paced()) {
            try w.flush();
            try io.sleep(.fromMicroseconds(STREAM_SPACING_US), .awake);
        }
    }
    try w.flush();
}

fn push_key(io: Io, feed: *Feed, key: u32) !void {
    var sdl_event: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    sdl_event.text.type = c.SDL_EVENT_TEXT_INPUT;
    sdl_event.text.windowID = feed.window_id;
    sdl_event.text.text = "x";
    feed.key_at_ns[key].store(now_ns(io), .release);
    if (!c.SDL_PushEvent(&sdl_event)) return error.PushEvent;
}

fn push_motions(io: Io, feed: *Feed) !void {
    const last: f32 = @floatFromInt(feed.count - 1);
    for (0..feed.count) |index| {
        const t = @as(f32, @floatFromInt(index)) / last;
        var sdl_event: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
        sdl_event.motion.type = c.SDL_EVENT_MOUSE_MOTION;
        sdl_event.motion.windowID = feed.window_id;
        sdl_event.motion.x = feed.from.x + (feed.to.x - feed.from.x) * t;
        sdl_event.motion.y = feed.from.y + (feed.to.y - feed.from.y) * t;
        if (!c.SDL_PushEvent(&sdl_event)) return error.PushEvent;
        try io.sleep(.fromMicroseconds(MOTION_SPACING_US), .awake);
    }
}

fn now_ns(io: Io) u64 {
    return @intCast(@max(Io.Timestamp.now(io, .awake).toNanoseconds(), 1));
}

fn run(
    gpa: std.mem.Allocator,
    io: Io,
    scenario: Scenario,
    count: u32,
    snapshot: wire.Snapshot,
) !Totals {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, io, .{
        .target = .offscreen,
        .paint_mode = .cached,
        .width = WIDTH,
        .height = HEIGHT,
        .density = DENSITY,
        .display = .{ .reduce_motion = true },
    });
    defer renderer.deinit();
    var load_arena: std.heap.ArenaAllocator = .init(gpa);
    defer load_arena.deinit();
    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();
    var app: ymir_app.App = .init(gpa);
    defer app.deinit();
    var sessions: [SESSIONS]wire.SessionSummary = undefined;
    var titles: [SESSIONS][32]u8 = undefined;
    var ids: [SESSIONS][16]u8 = undefined;
    for (&sessions, &titles, &ids, 0..) |*session, *title, *id, index| {
        session.* = .{
            .id = if (index == 0) SESSION else try std.mem.print(id, "s_{d}", .{index}),
            .title = try std.mem.print(title, "Bench session {d}", .{index}),
            .status = if (index == 0) .running else .idle,
        };
    }
    try app.set_sessions(&sessions);
    try app.set_current(SESSION);
    try app.timeline.load(load_arena.allocator(), snapshot);
    app.focus = .composer;
    const ctx = try ymui.Context.create(gpa, renderer.display.context_options());
    defer ctx.destroy(gpa);

    var path_buffer: [64]u8 = undefined;
    var nonce: u32 = 0;
    io.random(std.mem.asBytes(&nonce));
    const path = try std.mem.print(&path_buffer, ".zig-cache/bench-redraw-{x}.sock", .{nonce});
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    defer Io.Dir.cwd().deleteFile(io, path) catch |err|
        std.log.warn("bench_redraw: remove {s}: {t}", .{ path, err });
    var client: Client = try .init(gpa, io, .{ .name = "bench-redraw", .timeout_ms = 5000 });
    defer client.deinit();
    try client.connect(path);
    var peer = try server.accept(io);
    defer peer.close(io);
    const handle = client.wait_handle() orelse return error.NoHandle;

    for (0..WARM_FRAMES) |_| {
        _ = frame_arena.reset(.retain_capacity);
        _ = try renderer.draw(ctx, &app, null, .initial);
    }
    var feed: Feed = .{ .scenario = scenario, .count = count, .window_id = renderer.window_id };
    switch (scenario) {
        .motion_static => {
            const id = ctx.find_tag("timeline") orelse return error.MissingTimeline;
            const box = ctx.box_of(id) orelse return error.MissingTimeline;
            const y = box.y + box.height / 2;
            feed.from = .{ .x = box.x + 40, .y = y };
            feed.to = .{ .x = box.x + box.width - 40, .y = y };
        },
        .motion_hover => {
            const id = ctx.find_tag("sessions") orelse return error.MissingSessions;
            const box = ctx.box_of(id) orelse return error.MissingSessions;
            const x = box.x + box.width / 2;
            feed.from = .{ .x = x, .y = box.y + 4 };
            feed.to = .{ .x = x, .y = box.y + box.height - 4 };
        },
        .burst, .burst_key, .stream, .stream_key, .rows => {},
    }

    var totals: Totals = .{ .events = count };
    const revision_start = app.timeline.revision;
    const cpu_start = Io.Timestamp.now(io, .cpu_process);
    const wall_start = Io.Timestamp.now(io, .awake);
    var task = try io.concurrent(feed_run, .{ io, peer, &feed });
    defer task.cancel(io) catch |err| std.log.warn("bench_redraw: feed: {t}", .{err});
    var schedule: Schedule = .{};
    var pending = false;
    // The steps of `app_loop`: a frame when it is due, the host's lines, then the wait.
    while (true) {
        if (renderer.frame_delay(schedule, if (pending) .host else .none) == 0) {
            _ = frame_arena.reset(.retain_capacity);
            const keys = count_keys(&renderer.event_list);
            const frame_start_ns = now_ns(io);
            const reason: gui.frame_stats.Reason = if (pending) .host else .input;
            const frame = try renderer.draw(ctx, &app, null, reason);
            schedule = .after_frame_interval(&frame, renderer.now_ms(), renderer.refresh_ms);
            pending = false;
            totals.builds += 1;
            totals.draw_ns += now_ns(io) - frame_start_ns;
            totals.drawn += @intFromBool(renderer.last_paint.output != .none);
            const end_ns = now_ns(io);
            for (0..keys) |_| {
                if (totals.keys_shown == KEYS) return error.ExtraKey;
                const at = feed.key_at_ns[totals.keys_shown].load(.acquire);
                totals.key_ns[totals.keys_shown] = end_ns - at;
                totals.key_wait_ns[totals.keys_shown] = frame_start_ns - at;
                totals.keys_shown += 1;
            }
        }
        const project: ymir_app.link.Project = .{ .root = "/bench" };
        if (try ymir_app.link.read_host(&app, &client, frame_arena.allocator(), project)) {
            pending = true;
        }
        const fed = switch (scenario.source()) {
            .host => app.timeline.revision -% revision_start >= count,
            .pointer => feed.done.load(.acquire) and
                !c.SDL_HasEvent(c.SDL_EVENT_MOUSE_MOTION) and
                renderer.event_list.events.items.len == 0,
        };
        const keyed_done = !scenario.keyed() or totals.keys_shown == KEYS;
        if (fed and keyed_done and !pending and !schedule.input) break;
        if (wall_start.untilNow(io, .awake).toMilliseconds() > RUN_MS_MAX) return error.Timeout;
        var timeout = renderer.frame_delay(schedule, if (pending) .host else .none);
        if (scenario.source() == .pointer) timeout = @min(timeout orelse END_POLL_MS, END_POLL_MS);
        const wake = try renderer.wait(timeout, &.{handle});
        totals.wakes.getPtr(wake).* += 1;
        if (wake == .input and renderer.input_due(ctx)) schedule.input = true;
    }
    totals.cpu_ns = @intCast(cpu_start.untilNow(io, .cpu_process).toNanoseconds());
    totals.wall_ns = @intCast(wall_start.untilNow(io, .awake).toNanoseconds());
    try task.await(io);
    var capture = try renderer.capture(gpa);
    defer capture.deinit(gpa);
    totals.pixels = std.hash.Wyhash.hash(0, capture.pixels);
    return totals;
}

fn count_keys(list: *const ymui.EventList) u32 {
    var count: u32 = 0;
    for (list.events.items) |item| count += @intFromBool(item.data == .key);
    return count;
}

/// The median and the maximum of `values`, in ms.
fn spread_ms(values: [KEYS]u64) struct { f64, f64 } {
    var sorted = values;
    std.mem.sort(u64, &sorted, {}, std.sort.asc(u64));
    const ms = 1.0 / 1_000_000.0;
    return .{
        @as(f64, @floatFromInt(sorted[KEYS / 2])) * ms,
        @as(f64, @floatFromInt(sorted[KEYS - 1])) * ms,
    };
}
