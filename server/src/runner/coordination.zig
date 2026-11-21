//! The coordination tools of a runner process (start{}, worker_start{}, plan{}, msg, wait,
//! query). A request to the host's scheduler goes as a request row in project.db; the host
//! answers with a reply row and rings this runner's bell, so the call waits without a poll.
//! `Coordination.catalog` puts the tools on top of the session's own catalog for codemode.

const std = @import("std");
const Allocator = std.mem.Allocator;
const catalog_module = @import("../codemode/catalog.zig");
const helpers_module = @import("../codemode/helpers.zig");
const clock_module = @import("../clock.zig");
const store = @import("../store/store.zig");
const db_module = @import("../workers/db.zig");
const bell_module = @import("../workers/bell.zig");
const requests = @import("../workers/requests.zig");
const tools = @import("../workers/tools.zig");
const run_module = @import("../workers/run.zig");

/// The longest a request waits for the host's reply row.
pub const REPLY_TIMEOUT_MS: i64 = 30_000;
/// Host bells one request rings at most.
const HOST_PORTS_MAX = 8;

pub const Options = struct {
    project_db: [:0]const u8,
    planner_db: [:0]const u8,
    /// Who calls: a worker's run id, or `sup:<session>` for a session runner.
    caller: tools.Caller,
    reply_timeout_ms: i64 = REPLY_TIMEOUT_MS,
};

/// Must not move after `open`: the coordinator and the catalog point at it.
pub const Coordination = struct {
    gpa: Allocator,
    io: std.Io,
    clock: clock_module.Clock,
    db: db_module.Db,
    planner_db: db_module.Db,
    bell: bell_module.Bell,
    reply_timeout_ms: i64,
    coordinator: tools.Coordinator,
    coord: tools.CoordCatalog = undefined,
    coord_ready: bool = false,

    /// Opens project.db, planner.db and the caller's bell. The bell row names the caller, so
    /// the host's reply ring reaches this process.
    pub fn open(coordination: *Coordination, gpa: Allocator, io: std.Io, clock: clock_module.Clock, options: Options) !void {
        var refusal: store.Refusal = .{};
        var db = try store.open(.project, options.project_db, .read_write, &refusal);
        errdefer db.close();
        var planner_db = try store.open(.planner, options.planner_db, .read_write, &refusal);
        errdefer planner_db.close();
        var bell = try bell_module.Bell.open(io);
        errdefer bell.close(io);
        try db_module.bell_put(db, bell.port(), options.caller.id, own_pid());
        var seed: [8]u8 = undefined;
        io.random(&seed);
        coordination.* = .{
            .gpa = gpa,
            .io = io,
            .clock = clock,
            .db = db,
            .planner_db = planner_db,
            .bell = bell,
            .reply_timeout_ms = options.reply_timeout_ms,
            .coordinator = .{
                .db = db,
                .planner_db = planner_db,
                .control = .{ .context = coordination, .request_fn = request, .wait_fn = wait },
                .clock = clock,
                .caller = options.caller,
                .seed = std.mem.readInt(u64, &seed, .little),
            },
        };
    }

    pub fn deinit(coordination: *Coordination) void {
        if (coordination.coord_ready) coordination.coord.deinit();
        db_module.bell_drop(coordination.db, coordination.bell.port()) catch {};
        coordination.bell.close(coordination.io);
        coordination.planner_db.close();
        coordination.db.close();
        coordination.* = undefined;
    }

    /// The coordination tools on top of `inner`: the catalog that codemode gets. Call it once.
    pub fn catalog(coordination: *Coordination, inner: catalog_module.Catalog) Allocator.Error!catalog_module.Catalog {
        std.debug.assert(!coordination.coord_ready);
        coordination.coord = try .init(coordination.gpa, inner, &coordination.coordinator);
        coordination.coord_ready = true;
        return coordination.coord.catalog();
    }

    /// The codemode coordination helpers (claim{}, ...) of this caller.
    pub fn helpers(coordination: *Coordination) helpers_module.Coordination {
        return .{ .context = coordination, .call = helper_call };
    }

    fn helper_call(context: *anyopaque, arena: Allocator, helper: helpers_module.Helper, args_json: []const u8) Allocator.Error!catalog_module.Result {
        const coordination: *Coordination = @ptrCast(@alignCast(context));
        return switch (helper) {
            .claim => coordination.claim(arena, args_json),
            .msg => coordination.msg(arena, args_json),
            else => .{ .text = try std.fmt.allocPrint(arena, "{t}: not available in this server yet", .{helper}), .failed = true },
        };
    }

    const ClaimArgs = struct { paths: []const []const u8, priority: i64 = 0 };

    /// claim{paths, priority?}: claims each path for the caller (workers/bus.zig). A path that
    /// another run holds waits in line: its line is "busy: P held by X; a mail comes when
    /// granted" and the outcome is busy; the other paths are granted. A relative path is under
    /// the caller's cwd, so claims in another worktree do not block. details:
    /// {"outcome":"granted"|"busy","count":N}, N the busy paths.
    fn claim(coordination: *Coordination, arena: Allocator, args_json: []const u8) Allocator.Error!catalog_module.Result {
        const caller = coordination.coordinator.caller;
        switch (caller.role) {
            .consultant => return .{ .text = "claim refused: a consultant reads only", .failed = true },
            .oracle => return .{ .text = "claim refused: an oracle only answers the workers' calls", .failed = true },
            .main, .worker, .reviewer => {},
        }
        const args = std.json.parseFromSliceLeaky(ClaimArgs, arena, args_json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .text = try std.fmt.allocPrint(arena, "claim refused: bad arguments ({t}); {s}", .{ err, helpers_module.CLAIM_USAGE }), .failed = true },
        };
        if (args.paths.len == 0) return .{ .text = helpers_module.CLAIM_USAGE, .failed = true };
        const now = coordination.clock.wall_ms();
        var busy: u32 = 0;
        var text: std.Io.Writer.Allocating = .init(arena);
        for (args.paths, 0..) |path, index| {
            if (index > 0) text.writer.writeByte('\n') catch return error.OutOfMemory;
            const pattern = try pattern_of(arena, caller.cwd, path);
            const result = db_module.claim_take(coordination.db, arena, caller.id, pattern, args.priority, now) catch |err| return claim_failed(arena, err);
            if (result.granted) {
                text.writer.print("{s}: granted", .{path}) catch return error.OutOfMemory;
            } else {
                busy += 1;
                text.writer.print("busy: {s} held by {s}; a mail comes when granted", .{ path, result.holder }) catch return error.OutOfMemory;
            }
        }
        return .{
            .text = text.written(),
            .details_json = try std.fmt.allocPrint(arena, "{{\"outcome\":\"{s}\",\"count\":{d}}}", .{ if (busy > 0) "busy" else "granted", busy }),
        };
    }

    const MsgArgs = struct { to: []const u8 = "", text: []const u8 = "", call: bool = false, reply: i64 = 0, urgent: bool = false };

    /// msg{to?, text, call?, reply?, urgent?}: `to` defaults to the caller's parent run. A
    /// message (not a call) to an ended child of the caller resumes the child with the text.
    /// The recipient's bell and the host's ring, so a running recipient and a sleeping one
    /// both see the mail. details: {id, state, text}, or {resumed, text} after a resume.
    fn msg(coordination: *Coordination, arena: Allocator, args_json: []const u8) Allocator.Error!catalog_module.Result {
        var args = std.json.parseFromSliceLeaky(MsgArgs, arena, args_json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .text = try std.fmt.allocPrint(arena, "msg refused: bad arguments ({t}); msg{{to=\"yw_...\", text=\"...\"}}", .{err}), .failed = true },
        };
        if (std.mem.trim(u8, args.text, " \t\r\n").len == 0) return .{ .text = "msg: text is required: msg{to=\"yw_...\", text=\"...\"}", .failed = true };
        if (args.reply == 0) {
            if (args.to.len == 0) args.to = (coordination.parent_of(arena) catch |err| return failed(arena, "msg", err)) orelse "";
            if (!args.call and args.to.len != 0) {
                const ended = coordination.ended_child(args.to) catch |err| return failed(arena, "msg", err);
                if (ended) {
                    const reply = request(coordination, arena, .{ .kind = .@"resume", .id = args.to, .text = args.text }) catch |err| return failed(arena, "msg", err);
                    if (!reply.ok) return .{ .text = try std.fmt.allocPrint(arena, "msg: {s} had ended and did not resume: {s}", .{ args.to, reply.@"error" }), .failed = true };
                    const text = try std.fmt.allocPrint(arena, "{s} had ended: resumed with the message.", .{args.to});
                    return .{ .text = text, .details_json = try std.json.Stringify.valueAlloc(arena, .{ .resumed = args.to, .text = text }, .{}) };
                }
            }
        }
        const result = try coordination.coordinator.call(arena, .msg, try std.json.Stringify.valueAlloc(arena, args, .{}));
        if (result.failed) return result;
        // The reply's recipient is the caller of call `reply`: its text names it last.
        const to = if (args.reply != 0) result.text[(std.mem.findLast(u8, result.text, " ") orelse 0) + 1 ..] else args.to;
        coordination.ring_of(to);
        coordination.ring_of(requests.HOST);
        const Queued = struct { id: i64, state: []const u8 };
        const queued = std.json.parseFromSliceLeaky(Queued, arena, result.details_json, .{}) catch return result;
        return .{ .text = result.text, .details_json = try std.json.Stringify.valueAlloc(arena, .{ .id = queued.id, .state = queued.state, .text = result.text }, .{}) };
    }

    /// The parent of the caller's run; null: the caller is no run (a session) or has none.
    fn parent_of(coordination: *Coordination, arena: Allocator) !?[]const u8 {
        var statement = try coordination.db.prepare("SELECT parent FROM run WHERE id = ?1");
        defer statement.finalize();
        try statement.bind_text(1, coordination.coordinator.caller.id);
        if (!try statement.step()) return null;
        const parent = statement.column_text(0);
        if (parent.len == 0) return null;
        return try arena.dupe(u8, parent);
    }

    /// Run `id` is a child of the caller and has ended.
    fn ended_child(coordination: *Coordination, id: []const u8) !bool {
        var statement = try coordination.db.prepare("SELECT state FROM run WHERE id = ?1 AND parent = ?2");
        defer statement.finalize();
        try statement.bind_text(1, id);
        try statement.bind_text(2, coordination.coordinator.caller.id);
        if (!try statement.step()) return false;
        const state = std.meta.stringToEnum(run_module.State, statement.column_text(0)) orelse return false;
        return state.terminal();
    }

    /// Rings each bell of `who`.
    fn ring_of(coordination: *Coordination, who: []const u8) void {
        var ports_buffer: [HOST_PORTS_MAX]u16 = undefined;
        const ports = db_module.bell_ports(coordination.db, who, &ports_buffer) catch return;
        for (ports) |port| coordination.bell.ring(coordination.io, port);
    }

    fn failed(arena: Allocator, name: []const u8, err: anyerror) Allocator.Error!catalog_module.Result {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .text = try std.fmt.allocPrint(arena, "{s} failed: {t}", .{ name, err }), .failed = true };
    }

    /// The claim pattern of `path`: an absolute path as it is, else under `cwd`. A folder
    /// keeps its trailing `/`.
    fn pattern_of(arena: Allocator, cwd: []const u8, path: []const u8) Allocator.Error![]const u8 {
        if (std.fs.path.isAbsolute(path) or cwd.len == 0) return path;
        var rest = path;
        while (std.mem.startsWith(u8, rest, "./")) rest = rest[2..];
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, cwd, "/"), rest });
    }

    fn claim_failed(arena: Allocator, err: anyerror) Allocator.Error!catalog_module.Result {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .text = try std.fmt.allocPrint(arena, "claim failed: {t}", .{err}), .failed = true };
    }

    /// Waits for a ring of the caller's bell: the host rings it when a row for it changes.
    fn wait(context: *anyopaque, timeout_ms: i64) void {
        const coordination: *Coordination = @ptrCast(@alignCast(context));
        _ = coordination.bell.wait(coordination.io, timeout_ms);
    }

    /// Writes the request row, rings the host and waits for the reply row.
    fn request(context: *anyopaque, arena: Allocator, req: requests.Request) anyerror!requests.Reply {
        const coordination: *Coordination = @ptrCast(@alignCast(context));
        const call = try requests.send(coordination.db, arena, coordination.coordinator.caller.id, req, coordination.clock.wall_ms());
        var ports_buffer: [HOST_PORTS_MAX]u16 = undefined;
        const ports = db_module.bell_ports(coordination.db, requests.HOST, &ports_buffer) catch ports_buffer[0..0];
        for (ports) |port| coordination.bell.ring(coordination.io, port);
        var reply = (try requests.await_reply(coordination.db, arena, coordination.io, &coordination.bell, call, coordination.reply_timeout_ms)) orelse
            return error.NoReply;
        defer reply.deinit(arena);
        return std.json.parseFromSliceLeaky(requests.Reply, arena, try arena.dupe(u8, reply.text), .{});
    }
};

fn own_pid() i64 {
    return switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        else => std.c.getpid(),
    };
}

const testing = std.testing;
const codemode = @import("../codemode/codemode.zig");
const scheduler_module = @import("../workers/scheduler.zig");

const Empty = struct {
    fn list(_: *anyopaque) []const catalog_module.Tool {
        return &.{};
    }
    fn start(_: *anyopaque, _: []const u8, _: []const u8, _: bool, _: *const std.atomic.Value(bool)) catalog_module.StartError!catalog_module.CallId {
        return error.UnknownTool;
    }
    fn wait(_: *anyopaque, _: catalog_module.CallId, _: Allocator) error{OutOfMemory}!catalog_module.Result {
        unreachable;
    }
};

/// A stand-in host: a scheduler on its own thread and connection that serves the request
/// rows and rings the caller's bell, as the host's loop does.
const TestHost = struct {
    db: db_module.Db,
    bell: bell_module.Bell,
    scheduler: scheduler_module.Scheduler = undefined,
    context: u8 = 0,
    stop: std.atomic.Value(bool) = .init(false),

    fn spawn(_: *anyopaque, _: *const run_module.Run) void {}
    fn kill(_: *anyopaque, _: *const run_module.Run) void {}
    fn begin(_: *anyopaque, _: u32, _: *const run_module.Run) void {}

    fn ring(context: *anyopaque, who: []const u8) void {
        const host: *TestHost = @ptrCast(@alignCast(context));
        var ports_buffer: [4]u16 = undefined;
        const ports = db_module.bell_ports(host.db, who, &ports_buffer) catch return;
        for (ports) |port| host.bell.ring(testing.io, port);
    }

    fn serve(host: *TestHost) void {
        var round: u32 = 0;
        while (round < 20_000 and !host.stop.load(.acquire)) : (round += 1) {
            _ = requests.serve(&host.scheduler) catch {};
            _ = host.bell.wait(testing.io, 1);
        }
    }
};

test "runner coordination: start{} writes a request row and gets the host's reply row; no host times out" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var project_buffer: [256]u8 = undefined;
    const project_db = try std.fmt.bufPrintSentinel(&project_buffer, ".zig-cache/tmp/{s}/project.db", .{&tmp.sub_path}, 0);
    var planner_buffer: [256]u8 = undefined;
    const planner_db = try std.fmt.bufPrintSentinel(&planner_buffer, ".zig-cache/tmp/{s}/planner.db", .{&tmp.sub_path}, 0);
    var system_clock: clock_module.SystemClock = .init(io);

    var refusal: store.Refusal = .{};
    var host: TestHost = .{ .db = try store.open(.project, project_db, .read_write, &refusal), .bell = try bell_module.Bell.open(io) };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.HOST, own_pid());
    host.scheduler = .init(gpa, host.db, system_clock.clock(), .{
        .runners = .{ .context = &host.context, .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill } },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
    });
    defer host.scheduler.deinit();

    var coordination: Coordination = undefined;
    try coordination.open(gpa, io, system_clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = "/p", .policy = "{\"rules\":[{\"deny\":\"exec rm *\"}]}" },
        .reply_timeout_ms = 100,
    });
    defer coordination.deinit();
    var empty: u8 = 0;
    const catalog = try coordination.catalog(.{ .context = &empty, .vtable = &.{ .list = Empty.list, .start = Empty.start, .wait = Empty.wait } });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var stop: std.atomic.Value(bool) = .init(false);

    // No host serves the row yet: the call fails after the reply timeout.
    const lost = try codemode.run(gpa, arena.allocator(), catalog, "return tools.start({task=\"t\", name=\"late\"}, {expect=\"fail\"})", .{ .stop = &stop });
    try testing.expect(std.mem.find(u8, lost.text, "NoReply") != null);

    // With the host serving, the call gets its reply row.
    coordination.reply_timeout_ms = 10_000;
    const thread = try std.Thread.spawn(.{}, TestHost.serve, .{&host});
    var joined = false;
    defer if (!joined) {
        host.stop.store(true, .release);
        thread.join();
    };
    const started = try codemode.run(gpa, arena.allocator(), catalog, "return tools.start{task=\"build it\", name=\"builder\", policy={rules={{deny=\"exec git push *\"}}}}", .{ .stop = &stop });
    host.stop.store(true, .release);
    thread.join();
    joined = true;
    try testing.expect(!started.failed);
    try testing.expect(std.mem.find(u8, started.text, "as builder") != null);

    // The row that came too late still starts its run; the builder's policy is the caller's
    // chain narrowed by its own.
    try testing.expectEqual(@as(usize, 2), host.scheduler.actor.entries.items.len);
    const id = started.text["started ".len..][0..19];
    const run = host.scheduler.actor.get(host.scheduler.actor.find(id) orelse return error.NoRun);
    try testing.expectEqualStrings("builder", run.name);
    try testing.expectEqualStrings("sup:s_1", run.parent);
    try testing.expect(std.mem.find(u8, run.policy, "exec rm *") != null);
    try testing.expect(std.mem.find(u8, run.policy, "exec git push *") != null);
}
