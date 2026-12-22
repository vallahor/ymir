//! The GUI perf baseline (WP1): measures the Levi/ymui/GUI frame path in one process on the
//! offscreen renderer and writes a markdown report (`--out PATH`, default `DEFAULT_OUT`).
//! Run it in ReleaseFast: `zig build perf_baseline -Dui=gui -Doptimize=ReleaseFast`.
//! Every later work package compares its numbers with this report.
const std = @import("std");
const c = @import("sdl");
const builtin = @import("builtin");
const gui = @import("gui");
const ymui = @import("ymui");
const titan = @import("titan");
const ymir_app = @import("ymir_app");
const wire = @import("ymir_client").wire;

const Renderer = gui.window.Renderer;
const CountingAllocator = gui.frame_stats.CountingAllocator;
const process_metrics = gui.process_metrics;

const DEFAULT_OUT = ".ymir/local/runs/titan-baseline/out/perf-baseline.md";
const WIDTH = 1440;
const HEIGHT = 900;
/// One turn is a user message and an agent answer.
const TURNS = 1000;
const WARMUP_FRAMES = 30;
const MEASURED_FRAMES = 300;
const STREAM_TOKENS = 2000;
const SCROLL_FRAMES = 400;
/// Wheel rows per frame (timeline wheel deltas are wrapped rows): less than one viewport.
const SCROLL_STEP_ROWS = 20;
const INPUT_STEP_ROWS = 10;
const ATLAS_STEP_ROWS = 20;
/// The frames the CJK + emoji scroll may take to reach the first turn.
const ATLAS_SCROLL_FRAMES_MAX = 20_000;
/// The turns of the startup session (first and warm startup load the same one).
const STARTUP_TURNS = 10;
const FLEX_ROWS = 100;
const FLEX_COLUMNS = 8;
/// The samples one scene keeps.
const FRAMES_MAX = 2048;
const SNAPSHOT_BYTES_MAX = 16 << 20;

/// The pause before each frame of a window run.
const WINDOW_PAUSE_MS = 16;

const Target = @FieldType(gui.window.Options, "target");

const Scene = union(enum) {
    app: *ymir_app.App,
    gallery: *titan.gallery.Gallery,
    flex,
};

/// The measurements of one frame.
const Sample = struct {
    layout_ns: u64,
    frame_ns: u64,
    /// Before the renderer takes the frame: app code, elements and layout.
    build_ns: u64,
    paint_ns: u64,
    nodes: u32,
    solved_nodes: u32,
    commands: u32,
    allocations: u64,
    l1_hits: u64,
    l1_misses: u64,
    l2_hits: u64,
    l2_misses: u64,
    l3_hits: u64,
    l3_misses: u64,
};

/// The per-frame samples of one scene (fixed arrays: the bench allocates nothing per frame).
const Samples = struct {
    layout_ns: [FRAMES_MAX]u64 = undefined,
    frame_ns: [FRAMES_MAX]u64 = undefined,
    build_ns: [FRAMES_MAX]u64 = undefined,
    paint_ns: [FRAMES_MAX]u64 = undefined,
    nodes: u64 = 0,
    solved_nodes: u64 = 0,
    commands: u64 = 0,
    allocations: u64 = 0,
    l1_hits: u64 = 0,
    l1_misses: u64 = 0,
    l2_hits: u64 = 0,
    l2_misses: u64 = 0,
    l3_hits: u64 = 0,
    l3_misses: u64 = 0,
    len: u32 = 0,

    fn add(s: *Samples, sample: Sample) void {
        if (s.len >= FRAMES_MAX) return;
        s.layout_ns[s.len] = sample.layout_ns;
        s.frame_ns[s.len] = sample.frame_ns;
        s.build_ns[s.len] = sample.build_ns;
        s.paint_ns[s.len] = sample.paint_ns;
        s.nodes += sample.nodes;
        s.solved_nodes += sample.solved_nodes;
        s.commands += sample.commands;
        s.allocations += sample.allocations;
        s.l1_hits += sample.l1_hits;
        s.l1_misses += sample.l1_misses;
        s.l2_hits += sample.l2_hits;
        s.l2_misses += sample.l2_misses;
        s.l3_hits += sample.l3_hits;
        s.l3_misses += sample.l3_misses;
        s.len += 1;
    }
};

const Summary = struct {
    frames: u32,
    layout_p50_us: f64,
    layout_p95_us: f64,
    frame_p50_us: f64,
    frame_p95_us: f64,
    build_p50_us: f64,
    build_p95_us: f64,
    paint_p50_us: f64,
    paint_p95_us: f64,
    nodes: f64,
    solved_nodes: f64,
    commands: f64,
    allocations: f64,
    l1_hit_pct: f64,
    l2_hit_pct: f64,
    l3_hit_pct: f64,
};

fn hit_rate_pct(hits: u64, misses: u64) f64 {
    const total = hits + misses;
    if (total == 0) return 0.0;
    return 100.0 * @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(total));
}

fn percentile_us(values: []u64, value_percentile: u32) f64 {
    std.debug.assert(values.len > 0);
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    const rank = @divFloor(values.len * value_percentile + 99, 100) - 1;
    return @as(f64, @floatFromInt(values[rank])) / 1000.0;
}

fn summarize(s: *Samples) Summary {
    std.debug.assert(s.len > 0);
    const n: f64 = @floatFromInt(s.len);
    return .{
        .frames = s.len,
        .layout_p50_us = percentile_us(s.layout_ns[0..s.len], 50),
        .layout_p95_us = percentile_us(s.layout_ns[0..s.len], 95),
        .frame_p50_us = percentile_us(s.frame_ns[0..s.len], 50),
        .frame_p95_us = percentile_us(s.frame_ns[0..s.len], 95),
        .build_p50_us = percentile_us(s.build_ns[0..s.len], 50),
        .build_p95_us = percentile_us(s.build_ns[0..s.len], 95),
        .paint_p50_us = percentile_us(s.paint_ns[0..s.len], 50),
        .paint_p95_us = percentile_us(s.paint_ns[0..s.len], 95),
        .nodes = @as(f64, @floatFromInt(s.nodes)) / n,
        .solved_nodes = @as(f64, @floatFromInt(s.solved_nodes)) / n,
        .commands = @as(f64, @floatFromInt(s.commands)) / n,
        .allocations = @as(f64, @floatFromInt(s.allocations)) / n,
        .l1_hit_pct = hit_rate_pct(s.l1_hits, s.l1_misses),
        .l2_hit_pct = hit_rate_pct(s.l2_hits, s.l2_misses),
        .l3_hit_pct = hit_rate_pct(s.l3_hits, s.l3_misses),
    };
}

const Bench = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    counter: *CountingAllocator,
    renderer: *Renderer,
    ctx: *ymui.Context,
    frame_arena: *std.heap.ArenaAllocator,
    now_ms: u64 = 1000,
    seq: i64 = 0,

    /// Builds, lays out, paints and composites one frame of `scene`.
    fn frame(bench: *Bench, scene: Scene) !Sample {
        const r = bench.renderer;
        const allocations_before = bench.counter.snapshot().allocations;
        const levi_before = bench.ctx.levi_stats();
        const sub_before = bench.ctx.subtree_cache_stats();
        // A frame that comes before the display took the last one waits for it inside a draw
        // call: with a pause between frames the times are work only.
        if (r.surface == null) try bench.io.sleep(.fromMilliseconds(WINDOW_PAUSE_MS), .awake);
        const start = std.Io.Timestamp.now(bench.io, .awake);
        r.observing = true;
        r.sample = .{};
        try r.begin_frame();
        bench.now_ms += 16;
        try ymui.begin(bench.ctx, .{
            .metrics = r.metrics(),
            .measure = .of(r),
            .events = r.events(),
            .now_ms = bench.now_ms,
        });
        const built = switch (scene) {
            .app => |app| app.run(bench.ctx),
            .gallery => |gallery| gallery.run(bench.ctx),
            .flex => build_flex(bench.ctx),
        };
        built catch |err| {
            ymui.context.cancel(bench.ctx);
            return err;
        };
        var built_frame = try ymui.context.end_observed(bench.ctx, r);
        const build_ns = start.untilNow(bench.io, .awake).toNanoseconds();
        try r.end_frame(&built_frame);
        const frame_ns = start.untilNow(bench.io, .awake).toNanoseconds();
        const allocations = bench.counter.snapshot().allocations - allocations_before;
        const levi_after = bench.ctx.levi_stats();
        const sub_after = bench.ctx.subtree_cache_stats();
        r.event_list.clear();
        const kept = gui.memory_limits.FRAME_ARENA_KEPT_BYTES;
        _ = bench.frame_arena.reset(.{ .retain_with_limit = kept });
        return .{
            .layout_ns = r.sample.ns.get(.layout),
            .frame_ns = @intCast(@max(frame_ns, 0)),
            .build_ns = @intCast(@max(build_ns, 0)),
            .paint_ns = r.sample.ns.get(.paint),
            .nodes = built_frame.layout_nodes,
            .solved_nodes = levi_after.solved_nodes_last_frame,
            .commands = @intCast(built_frame.commands.len),
            .allocations = allocations,
            .l1_hits = levi_after.l1_hits -| levi_before.l1_hits,
            .l1_misses = levi_after.l1_misses -| levi_before.l1_misses,
            .l2_hits = levi_after.l2_hits -| levi_before.l2_hits,
            .l2_misses = levi_after.l2_misses -| levi_before.l2_misses,
            .l3_hits = sub_after.hits -| sub_before.hits,
            .l3_misses = sub_after.misses -| sub_before.misses,
        };
    }
    fn frames(bench: *Bench, scene: Scene, count: u32, samples: ?*Samples) !void {
        for (0..count) |_| {
            const sample = try bench.frame(scene);
            if (samples) |s| s.add(sample);
        }
    }

    /// Queues one wheel step over the timeline (`delta_y` < 0 scrolls toward older turns).
    fn wheel(bench: *Bench, delta_y: f32) !void {
        const id = bench.ctx.find_tag("timeline") orelse return error.TimelineMissing;
        const list = bench.ctx.box_of(id) orelse return error.TimelineMissing;
        try bench.renderer.event_list.append(bench.gpa, .{ .wheel = .{
            .position = .{ .x = list.x + 2, .y = list.y + 2 },
            .delta = .{ .x = 0, .y = delta_y },
        } });
    }

    /// The first row of the timeline window (its scroll offset in wrapped rows).
    fn timeline_offset(bench: *Bench) !u32 {
        const id = bench.ctx.find_tag("timeline") orelse return error.TimelineMissing;
        const State = @FieldType(ymui.scroll.ScrollBookmark, "state");
        const state = bench.ctx.peek_state(State, id, 0) orelse return error.TimelineMissing;
        return state.offset;
    }

    /// Scrolls the timeline `step_rows` rows per frame until `count` frames moved it, first
    /// toward older turns. A frame that an end of the list clamps to no move turns the
    /// direction and keeps no sample, so every kept sample is a real scroll.
    fn scroll(
        bench: *Bench,
        app: *ymir_app.App,
        step_rows: f32,
        count: u32,
        samples: ?*Samples,
    ) !void {
        std.debug.assert(step_rows > 0);
        var direction: f32 = -1;
        var moved: u32 = 0;
        var still: u32 = 0;
        for (0..@as(usize, count) * 2 + 8) |_| {
            if (moved >= count) return;
            const before = try bench.timeline_offset();
            try bench.wheel(direction * step_rows);
            const sample = try bench.frame(.{ .app = app });
            if (try bench.timeline_offset() != before) {
                moved += 1;
                still = 0;
                if (samples) |s| s.add(sample);
                continue;
            }
            // Two clamped frames in a row: the list cannot scroll either way.
            still += 1;
            if (still >= 2) return error.ScrollStuck;
            direction = -direction;
        }
        return error.ScrollStuck;
    }

    /// Scrolls toward older turns `step_rows` rows per frame until the first row shows;
    /// returns the frames drawn. Each frame moves less than a viewport: every turn is drawn.
    fn scroll_to_start(bench: *Bench, app: *ymir_app.App, step_rows: f32) !u32 {
        std.debug.assert(step_rows > 0);
        for (0..ATLAS_SCROLL_FRAMES_MAX) |index| {
            if (try bench.timeline_offset() == 0) return @intCast(index);
            try bench.wheel(-step_rows);
            _ = try bench.frame(.{ .app = app });
        }
        return error.ScrollTooLong;
    }

    fn apply(
        bench: *Bench,
        app: *ymir_app.App,
        session: []const u8,
        kind: wire.EventType,
        json: []const u8,
    ) !void {
        const arena = bench.frame_arena.allocator();
        bench.seq += 1;
        const data = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
        const event: wire.Event = .{
            .session = session,
            .seq = bench.seq,
            .type = kind,
            .data = data,
        };
        switch (try app.timeline.apply(arena, event)) {
            .applied => {},
            else => return error.EventNotApplied,
        }
    }
};

fn build_flex(ctx: *ymui.Context) ymui.context.Error!void {
    _ = try ymui.column_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
    for (0..FLEX_ROWS) |row| {
        _ = try ymui.row_begin(ctx, @src(), .{ .key = .{ .number = row }, .width = .grow });
        for (0..FLEX_COLUMNS) |column| {
            _ = try ymui.box_begin(ctx, @src(), .{
                .key = .{ .number = column },
                .width = .grow,
                .height = .{ .fixed = 8 },
            });
            ymui.box_end(ctx);
        }
        ymui.row_end(ctx);
    }
    ymui.column_end(ctx);
}

const Text = enum { latin, cjk_emoji };

/// Writes a `TURNS`-turn snapshot of `session` as wire JSON.
fn write_snapshot(w: *std.Io.Writer, session: []const u8, turns: u32, text: Text) !void {
    const items = turns * 2;
    try w.print("{{\"snapshot_seq\":{d},\"session\":{{\"id\":\"{s}\",\"status\":\"idle\"," ++
        "\"last_seq\":{d}}},\"items\":[", .{ items, session, items });
    for (0..turns) |turn| {
        if (turn > 0) try w.writeByte(',');
        try w.print("{{\"id\":\"u_{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"", .{turn});
        try write_text(w, turn, text, .question);
        try w.print("\"}}}},{{\"id\":\"a_{d}\",\"kind\":\"agent_message\"," ++
            "\"status\":\"completed\",\"data\":{{\"text\":\"", .{turn});
        try write_text(w, turn, text, .answer);
        try w.writeAll("\"}}");
    }
    try w.writeAll("]}");
}

fn write_text(w: *std.Io.Writer, turn: usize, text: Text, role: enum { question, answer }) !void {
    switch (text) {
        .latin => switch (role) {
            .question => try w.print("Question {d}: how does the layout cache keep" ++
                " row {d} warm?", .{ turn, turn }),
            .answer => try w.print("Answer {d}. The row keeps its measured height and its" ++
                " text runs; a changed width measures it again. Lines wrap at the column" ++
                " width, so a long paragraph takes several lines in the timeline for turn {d}.", .{
                turn,
                turn,
            }),
        },
        .cjk_emoji => {
            // Each turn uses other codepoints, so the glyph atlas fills over the session.
            try w.print("{d} ", .{turn});
            for (0..12) |index| {
                const cjk: u21 = @intCast(0x4E00 + (turn * 12 + index) % 0x5000);
                var bytes: [4]u8 = undefined;
                const len = try std.unicode.utf8Encode(cjk, &bytes);
                try w.writeAll(bytes[0..len]);
            }
            const emoji: u21 = @intCast(0x1F600 + (turn + @backingInt(role)) % 0x50);
            var bytes: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(emoji, &bytes);
            try w.writeAll(bytes[0..len]);
            try w.writeAll(" 日本語と中文の混在テキスト 🚀✨");
        },
    }
}

fn open_session(bench: *Bench, app: *ymir_app.App, id: []const u8, turns: u32, text: Text) !void {
    const arena = bench.frame_arena.allocator();
    var bytes: std.Io.Writer.Allocating = .init(bench.gpa);
    defer bytes.deinit();
    try write_snapshot(&bytes.writer, id, turns, text);
    if (bytes.written().len > SNAPSHOT_BYTES_MAX) return error.SnapshotTooLarge;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, bytes.written(), .{
        .ignore_unknown_fields = true,
    });
    try app.load_current(arena, id, &snapshot, .existing);
}

fn rss_mib() f64 {
    const sample = process_metrics.sample_one(process_metrics.current_pid()) orelse return 0;
    return @as(f64, @floatFromInt(sample.rss_bytes)) / (1024.0 * 1024.0);
}

fn elapsed_ms(io: std.Io, start: std.Io.Timestamp) f64 {
    const ns = start.untilNow(io, .awake).toNanoseconds();
    return @as(f64, @floatFromInt(@max(ns, 0))) / 1_000_000.0;
}

/// Starts a renderer, an app and a context, opens a 10-turn session and draws one frame.
fn startup_ms(io: std.Io, gpa: std.mem.Allocator) !f64 {
    const start = std.Io.Timestamp.now(io, .awake);
    var counter = CountingAllocator.init(io, gpa);
    var renderer: Renderer = undefined;
    try renderer.init(counter.allocator(), io, .{
        .target = .offscreen,
        .paint_mode = .cached,
        .width = WIDTH,
        .height = HEIGHT,
        .display = .{ .reduce_motion = true },
    });
    defer renderer.deinit();
    var app: ymir_app.App = .init(counter.allocator());
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_start", .title = "Start", .status = .idle }});
    const ctx = try ymui.Context.create(counter.allocator(), renderer.display.context_options());
    defer ctx.destroy(counter.allocator());
    var frame_arena: std.heap.ArenaAllocator = .init(counter.allocator());
    defer frame_arena.deinit();
    var bench: Bench = .{
        .io = io,
        .gpa = counter.allocator(),
        .counter = &counter,
        .renderer = &renderer,
        .ctx = ctx,
        .frame_arena = &frame_arena,
    };
    try open_session(&bench, &app, "s_start", STARTUP_TURNS, .latin);
    _ = try bench.frame(.{ .app = &app });
    return elapsed_ms(io, start);
}

/// The bytes of one small git file (`.git`, `HEAD`, a loose ref, `packed-refs`).
const GIT_FILE_BYTES_MAX = 1 << 20;

/// Reads the HEAD commit from the git files (no subprocess): `.git` may be a worktree file
/// (`gitdir: PATH`); a symbolic HEAD resolves through the loose ref in the git dir or the
/// common dir, then through `packed-refs`. Returns "unknown" when a step fails.
fn git_commit(arena: std.mem.Allocator, io: std.Io) []const u8 {
    return git_head(arena, io) catch "unknown";
}

fn git_head(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(GIT_FILE_BYTES_MAX);
    var git_dir: []const u8 = ".git";
    if (cwd.readFileAlloc(io, ".git", arena, limit)) |dot_git| {
        const prefix = "gitdir: ";
        if (!std.mem.startsWith(u8, dot_git, prefix)) return error.UnknownGitFile;
        git_dir = std.mem.trim(u8, dot_git[prefix.len..], " \r\n");
    } else |err| switch (err) {
        error.IsDir => {},
        else => |rest| return rest,
    }
    const head_path = try std.fs.path.join(arena, &.{ git_dir, "HEAD" });
    const head = std.mem.trim(u8, try cwd.readFileAlloc(io, head_path, arena, limit), " \r\n");
    const ref_prefix = "ref: ";
    if (!std.mem.startsWith(u8, head, ref_prefix)) return head;
    const ref = head[ref_prefix.len..];
    var common_dir = git_dir;
    const common_path = try std.fs.path.join(arena, &.{ git_dir, "commondir" });
    if (cwd.readFileAlloc(io, common_path, arena, limit)) |common| {
        const relative = std.mem.trim(u8, common, " \r\n");
        common_dir = try std.fs.path.resolve(arena, &.{ git_dir, relative });
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |rest| return rest,
    }
    for ([_][]const u8{ git_dir, common_dir }) |dir| {
        const ref_path = try std.fs.path.join(arena, &.{ dir, ref });
        const loose = cwd.readFileAlloc(io, ref_path, arena, limit) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |rest| return rest,
        };
        return std.mem.trim(u8, loose, " \r\n");
    }
    const packed_path = try std.fs.path.join(arena, &.{ common_dir, "packed-refs" });
    const packed_refs = try cwd.readFileAlloc(io, packed_path, arena, limit);
    var lines = std.mem.tokenizeScalar(u8, packed_refs, '\n');
    while (lines.next()) |line| {
        const hash, const name = std.mem.cutScalar(u8, line, ' ') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, name, " \r"), ref)) return hash;
    }
    return error.RefMissing;
}

const Report = struct {
    commit: []const u8,
    refresh_hz: f32,
    unchanged_cold: Summary,
    unchanged: Summary,
    cache_bytes: u64,
    target: Target,
    l1_cache_bytes: usize,
    l2_cache_bytes: usize,
    l3_cache_bytes: usize,
    streaming: Summary,
    scroll: Summary,
    flex: Summary,
    settings: Summary,
    gallery: Summary,
    input: Summary,
    rss_start_mib: f64,
    rss_scroll_mib: f64,
    rss_second_scroll_mib: f64,
    startup_first_ms: f64,
    startup_warm_ms: f64,
    atlas_resets: u32,
    atlas_misses: u64,
    atlas_scroll_frames: u32,
};

fn write_row(w: *std.Io.Writer, name: []const u8, s: Summary) !void {
    try w.print(
        "| {s} | {d} | {d:.1} | {d:.1} | {d:.1} | {d:.1} | {d:.0} | {d:.0} |" ++
            " {d:.0} | {d:.2} | {d:.0}% / {d:.0}% / {d:.0}% |\n",
        .{
            name,
            s.frames,
            s.layout_p50_us,
            s.layout_p95_us,
            s.frame_p50_us,
            s.frame_p95_us,
            s.nodes,
            s.solved_nodes,
            s.commands,
            s.allocations,
            s.l1_hit_pct,
            s.l2_hit_pct,
            s.l3_hit_pct,
        },
    );
}
fn write_phase_row(w: *std.Io.Writer, name: []const u8, s: Summary) !void {
    try w.print("| {s} | {d:.1} / {d:.1} | {d:.1} / {d:.1} | {d:.1} / {d:.1} |\n", .{
        name,           s.build_p50_us, s.build_p95_us, s.paint_p50_us,
        s.paint_p95_us, s.frame_p50_us, s.frame_p95_us,
    });
}

fn write_report(w: *std.Io.Writer, report: *const Report) !void {
    const cold_ratio_p50_pct = if (report.unchanged_cold.layout_p50_us > 0)
        100.0 * report.unchanged.layout_p50_us / report.unchanged_cold.layout_p50_us
    else
        0.0;
    const cold_ratio_p95_pct = if (report.unchanged_cold.layout_p95_us > 0)
        100.0 * report.unchanged.layout_p95_us / report.unchanged_cold.layout_p95_us
    else
        0.0;
    const stream_ratio_p50 = if (report.unchanged.layout_p50_us > 0)
        report.streaming.layout_p50_us / report.unchanged.layout_p50_us
    else
        0.0;
    const stream_ratio_p95 = if (report.unchanged.layout_p95_us > 0)
        report.streaming.layout_p95_us / report.unchanged.layout_p95_us
    else
        0.0;
    const wp1_scroll_p50: f64 = 25.9;
    const wp1_scroll_p95: f64 = 32.2;
    const scroll_reduction_p50_pct =
        100.0 * (wp1_scroll_p50 - report.scroll.layout_p50_us) / wp1_scroll_p50;
    const scroll_reduction_p95_pct =
        100.0 * (wp1_scroll_p95 - report.scroll.layout_p95_us) / wp1_scroll_p95;

    try w.print(
        \\# Titan perf report (WP7 — Four-Layer Caches & Virtualization)
        \\
        \\Generated by `zig build perf_baseline -Dui=gui -Doptimize=ReleaseFast`
        \\(`tools/perf_baseline.zig`). Compare against WP1 Clay baseline
        \\(`docs/metrics/titan-perf-baseline.md`).
        \\
        \\- Commit: `{s}`
        \\- OS / arch: {t} / {t}
        \\- Build mode: {t}
        \\- Display refresh: {d:.0} Hz (primary display; 0 = no display reported)
        \\- Renderer: {s}, cached paint, {d}x{d} logical pixels
        \\- Session: {d} turns ({d} timeline items)
        \\
        \\## Frame scenes (section 3.5)
        \\
        \\Layout is the Levi layout zone (`LeviFrame.solve`); frame is build + layout + paint +
        \\composite + flush. Nodes are Levi layout nodes, solved are nodes solved by Levi (excluding
        \\L2/L3 cache hits), commands are render commands, allocations are heap allocs/frame
        \\through the counting allocator, and L1/L2/L3 are Measure/Layout/Subtree cache hit rates.
        \\
        \\
    ++ "| Scene | Frames | Layout p50 us | Layout p95 us | Frame p50 us | Frame p95 us |" ++
        " Nodes/frame | Solved/frame | Commands/frame | Allocs/frame | Hit L1 / L2 / L3 |\n" ++
        \\|---|---|---|---|---|---|---|---|---|---|---|
        \\
    , .{
        report.commit,
        builtin.os.tag,
        builtin.cpu.arch,
        builtin.mode,
        report.refresh_hz,
        switch (report.target) {
            .offscreen => "software (no GPU: paint is not the cost of the real window)",
            .window => "GPU window, no vsync",
        },
        WIDTH,
        HEIGHT,
        TURNS,
        TURNS * 2,
    });
    try write_row(w, "1000-turn timeline, unchanged (cold bypass)", report.unchanged_cold);
    try write_row(w, "1000-turn timeline, unchanged (cached)", report.unchanged);
    try write_row(w, "1000-turn timeline, streaming 2000 tokens", report.streaming);
    try write_row(w, "1000-turn timeline, scroll", report.scroll);
    try write_row(w, "Simple flex containers (100x8)", report.flex);
    try write_row(w, "Settings page", report.settings);
    try write_row(w, "Gallery", report.gallery);
    try w.writeAll("\n### Phases (p50 / p95 us)\n\n" ++
        "The rest of a frame is composite and submit.\n\n" ++
        "| Scene | Build and layout | Paint | Frame |\n|---|---|---|---|\n");
    try write_phase_row(w, "Unchanged", report.unchanged);
    try write_phase_row(w, "Streaming", report.streaming);
    try write_phase_row(w, "Scroll, 20 rows", report.scroll);
    try write_phase_row(w, "Scroll, input step", report.input);
    try write_phase_row(w, "Settings", report.settings);
    try w.print(
        \\
        \\## WP7 acceptance checks (section 3.5)
        \\
        \\| Check | Target | Measured |
        \\|---|---|---|
        \\
    ++ "| Unchanged frame layout vs cold recompute (p50 / p95) | <= 10% |" ++
        " {d:.1}% / {d:.1}% ({d:.1}/{d:.1} us vs {d:.1}/{d:.1} us cold) |\n" ++
        "| Streaming 2000 tokens layout vs idle (p50 / p95) | <= 1.2x |" ++
        " {d:.2}x / {d:.2}x ({d:.1}/{d:.1} us vs {d:.1}/{d:.1} us idle; {d:.0} solved/frame) |\n" ++
        "| Scrolling 1000-turn timeline vs WP1 Clay (25.9 / 32.2 us) | >= 30% lower |" ++
        " p50 {d:.1}% / p95 {d:.1}% lower ({d:.1} / {d:.1} us) |\n" ++
        "| Steady-state heap allocations/frame (unchanged / streaming / scroll / settings) |" ++
        " 0.00 | {d:.2} / {d:.2} / {d:.2} / {d:.2} |\n" ++
        "| Bounded cache memory (L1 Measure / L2 Levi / L3 Subtree) | Bounded |" ++
        " {d:.1} KiB / {d:.1} KiB / {d:.1} KiB (total {d:.2} MiB) |\n" ++
        \\
        \\Live heap after the unchanged scene (timeline store, view and layout caches, glyph atlas
        \\bookkeeping): {d:.1} MiB.
        \\
        \\## Process and latency (section 7)
        \\
        \\| Metric | Value |
        \\|---|---|
        \\| RSS at start (renderer, app, 10-turn session, first frame) | {d:.1} MiB |
        \\| RSS after the 1000-turn scroll | {d:.1} MiB |
        \\| RSS after the second scroll | {d:.1} MiB |
        \\| First startup to first frame (in process) | {d:.1} ms |
        \\| Warm startup to first frame | {d:.1} ms |
        \\| Atlas resets, 1000 turns of CJK + emoji scrolled | {d} |
        \\| Atlas misses in that scroll | {d} |
        \\| Frames of that scroll ({d} rows per frame) | {d} |
        \\| Input latency proxy p50 / p95 (wheel event to frame end) | {d:.1} / {d:.1} us |
        \\
        \\The input latency proxy excludes the OS input queue and the vsync wait. Idle wakeups
        \\and occluded frames need a real window: measure them with `zig build gui_idle`
        \\(`tools/gui_idle.zig`) and `zig build gui_pacing_probe`; this in-process run does not.
        \\
    , .{
        cold_ratio_p50_pct,
        cold_ratio_p95_pct,
        report.unchanged.layout_p50_us,
        report.unchanged.layout_p95_us,
        report.unchanged_cold.layout_p50_us,
        report.unchanged_cold.layout_p95_us,
        stream_ratio_p50,
        stream_ratio_p95,
        report.streaming.layout_p50_us,
        report.streaming.layout_p95_us,
        report.unchanged.layout_p50_us,
        report.unchanged.layout_p95_us,
        report.streaming.solved_nodes,
        scroll_reduction_p50_pct,
        scroll_reduction_p95_pct,
        report.scroll.layout_p50_us,
        report.scroll.layout_p95_us,
        report.unchanged.allocations,
        report.streaming.allocations,
        report.scroll.allocations,
        report.settings.allocations,
        @as(f64, @floatFromInt(report.l1_cache_bytes)) / 1024.0,
        @as(f64, @floatFromInt(report.l2_cache_bytes)) / 1024.0,
        @as(f64, @floatFromInt(report.l3_cache_bytes)) / 1024.0,
        @as(
            f64,
            @floatFromInt(report.l1_cache_bytes + report.l2_cache_bytes + report.l3_cache_bytes),
        ) / (1024.0 * 1024.0),
        @as(f64, @floatFromInt(report.cache_bytes)) / (1024.0 * 1024.0),
        report.rss_start_mib,
        report.rss_scroll_mib,
        report.rss_second_scroll_mib,
        report.startup_first_ms,
        report.startup_warm_ms,
        report.atlas_resets,
        report.atlas_misses,
        ATLAS_STEP_ROWS,
        report.atlas_scroll_frames,
        report.input.frame_p50_us,
        report.input.frame_p95_us,
    });
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_path: []const u8 = DEFAULT_OUT;
    var target: Target = .offscreen;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const Flag = enum { @"--out", @"--window" };
        const flag = std.meta.stringToEnum(Flag, args[index]) orelse return error.UnknownArgument;
        switch (flag) {
            .@"--out" => {
                index += 1;
                if (index >= args.len) return error.MissingOutPath;
                out_path = args[index];
            },
            .@"--window" => target = .window,
        }
    }

    const main_start = std.Io.Timestamp.now(io, .awake);
    var large = gui.LargePageAllocator.init(std.heap.c_allocator);
    var counter = CountingAllocator.init(io, large.allocator());
    const gpa = counter.allocator();
    var renderer: Renderer = undefined;
    if (target == .window) {
        // The window shows for a few seconds and must not take the focus of the user.
        if (!c.SDL_SetHint("SDL_MAC_BACKGROUND_APP", "1") or
            !c.SDL_SetHint("SDL_WINDOW_ACTIVATE_WHEN_SHOWN", "0")) return error.HintRefused;
    }
    try renderer.init(gpa, io, .{
        .target = target,
        .paint_mode = .cached,
        .width = WIDTH,
        .height = HEIGHT,
        .display = .{ .reduce_motion = true },
    });
    defer renderer.deinit();
    // The wait for the display would hide the cost of a frame.
    if (target == .window and !c.SDL_SetRenderVSync(renderer.sdl_renderer, 0))
        return error.VsyncKept;
    var app: ymir_app.App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_start", .title = "Start", .status = .idle },
        .{ .id = "s_large", .title = "Large session", .status = .idle },
        .{ .id = "s_cjk", .title = "CJK and emoji", .status = .idle },
    });
    app.focus = .composer;
    const ctx = try ymui.Context.create(gpa, renderer.display.context_options());
    defer ctx.destroy(gpa);
    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();
    var bench: Bench = .{
        .io = io,
        .gpa = gpa,
        .counter = &counter,
        .renderer = &renderer,
        .ctx = ctx,
        .frame_arena = &frame_arena,
    };
    // The same startup workload as `startup_ms`: a 10-turn session and its first frame.
    try open_session(&bench, &app, "s_start", STARTUP_TURNS, .latin);
    _ = try bench.frame(.{ .app = &app });
    var report: Report = undefined;
    report.target = target;
    report.startup_first_ms = elapsed_ms(io, main_start);
    report.rss_start_mib = rss_mib();
    report.refresh_hz = renderer.primary_display_refresh_hz();
    const commit = git_commit(init.arena.allocator(), io);
    report.commit = commit[0..@min(commit.len, 12)];

    const samples = try init.gpa.create(Samples);
    defer init.gpa.destroy(samples);

    // 1000-turn timeline, unchanged frames: cold bypass reference vs warm cached.
    try open_session(&bench, &app, "s_large", TURNS, .latin);
    bench.seq = TURNS * 2;
    ctx.set_cache_bypass(true);
    try bench.frames(.{ .app = &app }, WARMUP_FRAMES, null);
    samples.* = .{};
    try bench.frames(.{ .app = &app }, MEASURED_FRAMES, samples);
    report.unchanged_cold = summarize(samples);

    ctx.set_cache_bypass(false);
    try bench.frames(.{ .app = &app }, WARMUP_FRAMES, null);
    samples.* = .{};
    try bench.frames(.{ .app = &app }, MEASURED_FRAMES, samples);
    report.unchanged = summarize(samples);
    report.cache_bytes = counter.snapshot().live_bytes;
    const ls = ctx.levi_stats();
    const ss = ctx.subtree_cache_stats();
    report.l1_cache_bytes = ls.measure_cache_bytes;
    report.l2_cache_bytes = ls.total_bytes -| ls.measure_cache_bytes;
    report.l3_cache_bytes = ss.memory_bytes;
    // Streaming: one token per frame into a running agent message.
    try bench.apply(&app, "s_large", .@"item.started",
        \\{"id":"a_live","kind":"agent_message","status":"running","data":{"text":""}}
    );
    samples.* = .{};
    var offset: usize = 0;
    for (0..STREAM_TOKENS) |token| {
        var token_text: [32]u8 = undefined;
        const word = try std.mem.print(&token_text, "tok{d} ", .{token});
        var json: [128]u8 = undefined;
        const delta = try std.mem.print(&json, "{{\"item\":\"a_live\",\"field\":\"text\"," ++
            "\"offset\":{d},\"text\":\"{s}\"}}", .{ offset, word });
        offset += word.len;
        try bench.apply(&app, "s_large", .@"item.delta", delta);
        const sample = try bench.frame(.{ .app = &app });
        if (token < FRAMES_MAX) samples.add(sample);
    }
    report.streaming = summarize(samples);

    // Scroll toward older turns; each list end turns the direction.
    samples.* = .{};
    try bench.scroll(&app, SCROLL_STEP_ROWS, SCROLL_FRAMES, samples);
    report.scroll = summarize(samples);
    report.rss_scroll_mib = rss_mib();
    try bench.scroll(&app, SCROLL_STEP_ROWS, SCROLL_FRAMES, null);
    report.rss_second_scroll_mib = rss_mib();

    // Input latency proxy: one wheel event per frame, timed from the queue to the frame end.
    samples.* = .{};
    try bench.scroll(&app, INPUT_STEP_ROWS, MEASURED_FRAMES, samples);
    report.input = summarize(samples);

    // Settings page (a modal over the timeline).
    app.open_settings_window(ctx);
    try bench.frames(.{ .app = &app }, WARMUP_FRAMES, null);
    samples.* = .{};
    try bench.frames(.{ .app = &app }, MEASURED_FRAMES, samples);
    report.settings = summarize(samples);
    app.settings_window.shown = false;

    // Atlas resets: 1000 turns of CJK and emoji, scrolled from the end to the start.
    try open_session(&bench, &app, "s_cjk", TURNS, .cjk_emoji);
    try bench.frames(.{ .app = &app }, 4, null);
    const resets_before = renderer.atlas.resets;
    const misses_before = renderer.atlas.misses;
    report.atlas_scroll_frames = try bench.scroll_to_start(&app, ATLAS_STEP_ROWS);
    report.atlas_resets = renderer.atlas.resets - resets_before;
    report.atlas_misses = renderer.atlas.misses - misses_before;

    // Simple flex containers and the gallery in a fresh frame state.
    try bench.frames(.flex, WARMUP_FRAMES, null);
    samples.* = .{};
    try bench.frames(.flex, MEASURED_FRAMES, samples);
    report.flex = summarize(samples);
    var gallery: titan.gallery.Gallery = .{};
    try bench.frames(.{ .gallery = &gallery }, WARMUP_FRAMES, null);
    samples.* = .{};
    try bench.frames(.{ .gallery = &gallery }, MEASURED_FRAMES, samples);
    report.gallery = summarize(samples);

    // A second window in one process would share the event queue: only the offscreen run has it.
    report.startup_warm_ms = switch (target) {
        .offscreen => try startup_ms(io, large.allocator()),
        .window => std.math.nan(f64),
    };

    var text: std.Io.Writer.Allocating = .init(init.gpa);
    defer text.deinit();
    try write_report(&text.writer, &report);
    if (std.fs.path.dirname(out_path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = text.written() });

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    try stdout.interface.writeAll(text.written());
    try stdout.interface.print("\nwrote {s}\n", .{out_path});
    try stdout.interface.flush();
    return 0;
}
