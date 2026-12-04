//! One synchronous, private fixture: drive an app frame, dispatch its submit intent to
//! the runner, then feed the runner's actual notifications back through the app link.
const std = @import("std");
const common = @import("gate/common.zig");
const server = @import("ymir_server");
const client = @import("ymir_client");
const app_mod = @import("ymir_app");
const ymui = @import("ymui");
const Renderer = @import("gui").window.Renderer;
const Trace = server.telemetry.RouteTrace;
const Runner = server.runner.runner;
const seam = server.runner.agent;
const Io = std.Io;
const Action = Trace.Action;
const Target = @import("gui").window.Target;
const STEP_MAX = 32;
const WIRE_BYTES_MAX = 1024 * 1024;
const WARM_FRAMES = 30;
const BATCHES = 3;

// Only this executable owns a sink. There is no host connection, parallel producer,
// profile field in a protocol message, or per-event I/O.
var trace: Trace = .{};
var recording = false;
var frames: u64 = 0;
pub fn active_route_trace() ?*Trace {
    return if (recording) &trace else null;
}

fn now(io: Io) u64 {
    return @intCast(Io.Clock.awake.now(io).nanoseconds);
}

fn begin(io: Io, action: Action) void {
    trace.current = @fromBackingInt(trace.n + 1);
    trace.kind = action;
    trace.request = 0;
    trace.put(.{ .phase = .action, .action = trace.current, .start_ns = now(io) });
}

fn draw(r: *Renderer, app: *app_mod.App, ctx: *ymui.Context) !void {
    r.observing = recording;
    if (recording) r.sample = .{};
    const start = if (recording) now(r.io) else 0;
    const cpu = if (recording) Io.Clock.cpu_thread.now(r.io).nanoseconds else 0;
    _ = try r.draw(ctx, app, null, .input);
    const cpu_ns = if (recording) Io.Clock.cpu_thread.now(r.io).nanoseconds - cpu else 0;
    if (recording) frames += 1;
    if (recording) trace.put(.{
        .phase = .frame,
        .action = trace.current,
        .id = frames,
        .start_ns = start,
        .elapsed_ns = now(r.io) - start,
        .cpu_ns = @intCast(cpu_ns),
        .sdl_calls = r.sample.calls.total(),
        .upload_bytes = r.sample.calls.upload_rgba_bytes,
    });
}

// The fake provider emits one tool round before its normal text. The runner assigns
// the actual tool item and turn IDs and commits the events, as for a live provider.
const Provider = struct {
    fake: seam.FakeAgent,
    emitted: u8 = 0,

    // A fixed transcript taller than the viewport gives the wheel somewhere to move.
    const prose = comptime_prose: {
        var bytes: [36 * 18]u8 = undefined;
        for (0..36) |i| bytes[i * 18 ..][0..18].* = "Fixture paragraph\n".*;
        break :comptime_prose bytes;
    };
    const outputs = [_]seam.Output{
        .message_start,
        .{ .delta = &prose },
        .{ .message_end = &prose },
        .{ .tool_start = .{ .call_id = "c1", .name = "read", .args = "{}" } },
        .{ .tool_end = .{ .call_id = "c1", .output = "first line\nsecond line" } },
    };
    fn next(context: *anyopaque) ?seam.Output {
        const fake: *seam.FakeAgent = @ptrCast(@alignCast(context));
        const provider: *Provider = @fieldParentPtr("fake", fake);
        if (provider.emitted < outputs.len) {
            const i = provider.emitted;
            provider.emitted += 1;
            return outputs[i];
        }
        return fake.agent().next();
    }
};

fn request(runner: *Runner, id: u32, line: []const u8) !void {
    trace.request = id;
    const start = now(runner.io);
    try runner.handle_line(line);
    trace.put(.{
        .phase = .request,
        .id = id,
        .action = trace.current,
        .start_ns = start,
        .elapsed_ns = now(runner.io) - start,
    });
}

fn overhead(r: *Renderer, app: *app_mod.App, ctx: *ymui.Context, out: *Io.Writer) !void {
    // Same unchanged app and drawable in both arms. Keep the first frame out of warm batches.
    for (0..BATCHES) |batch| for (0..2) |arm| {
        recording = (batch + arm) % 2 != 0;
        trace.n = 0;
        try draw(r, app, ctx);
        var elapsed: [WARM_FRAMES]u64 = undefined;
        for (&elapsed) |*ns| {
            const start = now(r.io);
            try draw(r, app, ctx);
            ns.* = now(r.io) - start;
        }
        if (trace.n != (if (recording) @as(u32, WARM_FRAMES + 1) else 0))
            return error.WrongFrameCount;
        std.mem.sort(u64, &elapsed, {}, std.sort.asc(u64));
        try out.print("batch={d} on={} warm_n={d} wall_ns_p50={d} p95={d} max={d}\n", .{
            batch, recording, elapsed.len, elapsed[14], elapsed[28], elapsed[29],
        });
    };
    recording = false;
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len > 2) return error.BadArguments;
    const target_arg = if (args.len == 1) "offscreen" else args[1];
    const target = std.meta.stringToEnum(Target, target_arg) orelse return error.BadTarget;
    const scratch = init.environ_map.get("YMIR_SCRATCH") orelse return error.MissingScratch;
    if (!std.fs.path.isAbsolute(scratch)) return error.RelativeScratch;
    const root = try common.private_root(arena, io, scratch, "routes");
    defer Io.Dir.cwd().deleteTree(io, root) catch |err| std.log.warn("cleanup: {t}", .{err});
    const git = try std.process.run(arena, io, .{
        .argv = &.{ "git", "-c", "init.templateDir=", "init", "-q", root },
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } },
    });
    if (!git.term.success()) return error.GitInit;
    var project = try Io.Dir.cwd().openDir(io, root, .{});
    defer project.close(io);
    try project.createDirPath(io, ".git/info");
    try project.writeFile(io, .{ .sub_path = ".git/info/exclude", .data = "/.ymir/\n" });
    try project.writeFile(io, .{ .sub_path = "fixture.zig", .data = "const one = 1;\n" });
    var clock: server.clock.SystemClock = .init(io);
    var provider: Provider = .{ .fake = .init(gpa) };
    defer provider.fake.deinit();
    var agent = provider.fake.agent();
    var vtable = agent.vtable.*;
    vtable.next = Provider.next;
    agent.vtable = &vtable;
    const wire_buffer = try arena.alloc(u8, WIRE_BYTES_MAX);
    var wire: Io.Writer = .fixed(wire_buffer);
    var runner = try Runner.open(gpa, io, &wire, .{
        .root = root,
        .session = "s_profile",
        .launch_folder = root,
        .home = root,
        .settings_files = .{},
        .agent = agent,
        .clock = clock.clock(),
        .lock_wait_ms = 0,
    });
    defer runner.close();
    var r: Renderer = undefined;
    try r.init(gpa, io, .{ .width = 960, .height = 540, .target = target });
    defer r.deinit();
    var app: app_mod.App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{
        .{ .id = "s_warm", .status = .idle },
        .{ .id = "s_profile", .status = .idle },
    });
    try app.set_current("s_warm");
    const ctx = try ymui.Context.create(gpa, r.display.context_options());
    defer ctx.destroy(gpa);
    try draw(&r, &app, ctx);
    recording = true;
    defer recording = false;
    begin(io, .session_switch);
    wire.end = 0;
    try request(&runner, 1,
        \\{"jsonrpc":"2.0","id":1,"method":"session/read","params":{"session":"s_profile"}}
    );
    const Read = struct { result: client.wire.SessionReadResult };
    const read = try std.json.parseFromSliceLeaky(Read, arena, wire.buffered(), .{
        .ignore_unknown_fields = true,
    });
    try app.set_current(read.result.session.id);
    try draw(&r, &app, ctx);

    begin(io, .input);
    app.focus = .composer;
    app.composer.set_text("read fixture");
    try r.event_list.append(gpa, .{ .key = .{ .code = .enter } });
    try draw(&r, &app, ctx);
    const intent = app.take_intent();
    if (intent != .submit) return error.MissingSubmit;
    wire.end = 0;
    const line = try std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = 2,
        .method = "turn/start",
        .params = .{
            .session = app.current(),
            .input = .{ .text = app.composer.text() },
            .mode = @tagName(intent.submit),
        },
    }, .{});
    try request(&runner, 2, line);
    app.composer.sent();
    for (0..STEP_MAX) |_| {
        if (!runner.wants_step()) break;
        try runner.step();
    } else return error.TooManySteps;
    var lines = std.mem.tokenizeScalar(u8, wire.buffered(), '\n');
    while (lines.next()) |bytes| {
        if (try client.client.decode_message(arena, bytes)) |msg|
            _ = try app_mod.link.apply(&app, arena, msg);
    }
    try draw(&r, &app, ctx);
    begin(io, .tool_row_open);
    for (0..app.timeline.row_count()) |i| {
        const row: u32 = @intCast(i);
        const item = app.timeline.row(row);
        if (item.kind != .tool_call) continue;
        if (trace.drops == 0) {
            const action = &trace.records[@backingInt(trace.current) - 1];
            action.slot = std.hash.Wyhash.hash(0, item.id);
            action.turn = std.hash.Wyhash.hash(0, item.turn);
        }
        app.view.cursor = row;
        if (app.view.open.isSet(row)) return error.RowAlreadyOpen;
        app.view.key(&app.timeline, .enter);
        // Enter first expands a closed group; only the next Enter opens its tool row.
        if (!app.view.open.isSet(row)) app.view.key(&app.timeline, .enter);
        if (!app.view.open.isSet(row)) return error.RowNotOpen;
        break;
    } else return error.NoToolRow;
    try draw(&r, &app, ctx);
    begin(io, .scroll);
    const list = ctx.find_tag("timeline") orelse return error.NoTimeline;
    const box = ctx.box_of(list) orelse return error.NoTimeline;
    const before = ctx.scroll_viewport orelse return error.NoViewport;
    try r.event_list.append(gpa, .{ .wheel = .{
        .position = .{ .x = box.x + 2, .y = box.y + 2 },
        .delta = .{ .x = 0, .y = 1 },
    } });
    try draw(&r, &app, ctx);
    try draw(&r, &app, ctx);
    const after = ctx.scroll_viewport orelse return error.NoViewport;
    if (after.offset_y == before.offset_y) return error.NoScroll;
    begin(io, .changes);
    app.panel_show();
    wire.end = 0;
    try request(&runner, 3,
        \\{"jsonrpc":"2.0","id":3,"method":"vcs/diff","params":{"session":"s_profile"}}
    );
    const Diff = struct { result: client.wire.VcsDiffResult };
    const diff = try std.json.parseFromSliceLeaky(Diff, arena, wire.buffered(), .{
        .ignore_unknown_fields = true,
    });
    if (std.mem.find(u8, diff.result.diff, "fixture.zig") == null) return error.WrongDiff;
    const files = try client.diff.files_from_result(
        arena,
        diff.result,
        app_mod.diff_view.FILES_MAX,
    );
    try app.take_git_diff(files.files);
    if (app.diff.count == 0) return error.EmptyPatch;
    if (!std.mem.eql(u8, app.diff.path(0), "fixture.zig")) return error.WrongPatch;
    try draw(&r, &app, ctx);
    var buf: [8192]u8 = undefined;
    var file = Io.File.stdout().writer(io, &buf);
    const out = &file.interface;
    try out.print("target={t} mode={t} logical=960x540 gpu_ns=na hardware_draws=na " ++
        "reason=no_matched_Metal_command_buffer\n", .{ target, @import("builtin").mode });
    for (trace.records[0..trace.n]) |rec| {
        const action = rec.kind;
        try out.print("action={t} aid={d} phase={t} req={d} id={d} turn={d} slot={d} " ++
            "awake_ns={d} wall_ns={d} thread_cpu_ns={d} sdl_calls={d} upload_bytes={d}\n", .{
            action,
            @backingInt(rec.action),
            rec.phase,
            rec.request,
            rec.id,
            rec.turn,
            rec.slot,
            rec.start_ns,
            rec.elapsed_ns,
            rec.cpu_ns,
            rec.sdl_calls,
            rec.upload_bytes,
        });
    }
    var seen: std.EnumSet(Trace.Phase) = .empty;
    for (trace.records[0..trace.n]) |record| seen.insert(record.phase);
    const missing = trace.unmatched();
    try out.print("n={d} drops={d} unmatched={d}\n", .{ trace.n, trace.drops, missing });
    try out.flush();
    if (missing != 0) return error.UnmatchedTrace;
    if (trace.drops != 0) return error.TruncatedTrace;
    if (seen.count() != std.enums.values(Trace.Phase).len) return error.MissingPhase;
    try overhead(&r, &app, ctx, out);
    try out.flush();
}

pub fn main(init: std.process.Init) u8 {
    run(init) catch |err| {
        std.log.err("profile_routes: {t}", .{err});
        return 1;
    };
    return 0;
}
