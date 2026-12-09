//! The subagent list bench: times the read behind `subagents/list` and the session snapshot's
//! subagents on a project.db with RUNS runs of one session, LIVE of them live (the oldest ones,
//! which a creation-order cut drops first) and the rest ended, some with a cleanup that waits.
//!
//!   zig build bench_subagent_list -Doptimize=ReleaseFast -- [RUNS] [LIVE] [REPS]
//!
//! The file goes to .zig-cache/tmp/subagent_list_bench/project.db and is made again each run.
//! A timing needs ReleaseFast on a quiet machine; a Debug run only shows that the bench works.
const std = @import("std");
const server = @import("ymir_server");

const store = server.store;
const subagents = server.subagents;
const Run = subagents.run.Run;

const RUNS_DEFAULT: u32 = 1600;
const LIVE_DEFAULT: u32 = 8;
const REPS_DEFAULT: u32 = 5;
const RUNS_MAX: u32 = 100_000;
const REPS_MAX: u32 = 1000;
const SESSION = "s_bench";
const FOLDER = ".zig-cache/tmp/subagent_list_bench";
const PATH = FOLDER ++ "/project.db";
/// One ended run in this many keeps a cleanup that waits, as in a long-lived project.
const WAITING_EVERY: u32 = 6;
const PLAN_ROWS_MAX = 16;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;

    const runs = if (args.len > 1) try std.fmt.parseInt(u32, args[1], 10) else RUNS_DEFAULT;
    const live = if (args.len > 2) try std.fmt.parseInt(u32, args[2], 10) else LIVE_DEFAULT;
    const reps = if (args.len > 3) try std.fmt.parseInt(u32, args[3], 10) else REPS_DEFAULT;
    if (runs > RUNS_MAX or live > runs or reps == 0 or reps > REPS_MAX) {
        try out.print("usage: [RUNS<={d}] [LIVE<=RUNS] [REPS 1..{d}]\n", .{ RUNS_MAX, REPS_MAX });
        try out.flush();
        return 2;
    }

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, FOLDER);
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        const file = try arena.print("{s}{s}", .{ PATH, suffix });
        cwd.deleteFile(io, file) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |other| return other,
        };
    }
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, PATH, .read_write, &refusal);
    // The host makes the live run index when it opens project.db.
    try store.ensure(db, store.schema.in_place.run_live, &refusal);
    try fill(db, gpa, arena, runs, live);
    try out.print("plan of the session list:\n", .{});
    var plan = try db.prepare("EXPLAIN QUERY PLAN " ++ subagents.info.LIVE_SQL);
    try plan.bind_text(1, SESSION);
    try plan.bind_int(2, subagents.info.LIVE_RUNS_MAX + 1);
    for (0..PLAN_ROWS_MAX) |_| {
        if (!try plan.step()) break;
        try out.print("  {s}\n", .{plan.column_text(3)});
    }
    plan.finalize();
    db.close();

    const times_ns = try arena.alloc(u64, reps);
    var listed: usize = 0;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    for (times_ns) |*time_ns| {
        _ = memory.reset(.retain_capacity);
        const start = std.Io.Timestamp.now(io, .awake);
        const list = try subagents.info.read_subagents_db(memory.allocator(), PATH, null, SESSION);
        time_ns.* = @intCast(start.untilNow(io, .awake).nanoseconds);
        listed = list.len;
    }
    std.mem.sort(u64, times_ns, {}, std.sort.asc(u64));
    try out.print("runs {d}, live {d}, listed {d}\n", .{ runs, live, listed });
    for (times_ns) |time_ns| try out.print("  {d:.3} ms\n", .{ms(time_ns)});
    try out.print("median {d:.3} ms of {d}\n", .{ ms(times_ns[times_ns.len / 2]), reps });
    try out.flush();
    return 0;
}

fn ms(time_ns: u64) f64 {
    return @as(f64, @floatFromInt(time_ns)) / std.time.ns_per_ms;
}

/// Writes `runs` rows of session SESSION in one transaction: the first `live` run, the rest
/// ended. A task of about 1 KiB keeps each row near the size of a real one.
fn fill(
    db: store.Db,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    runs: u32,
    live: u32,
) !void {
    const phrase = "Fix the parser so the list reads the live runs only. ";
    const task = try arena.alloc(u8, 20 * phrase.len);
    for (0..20) |index| @memcpy(task[index * phrase.len ..][0..phrase.len], phrase);
    try db.exec("BEGIN");
    for (0..runs) |index| {
        var id_buffer: [32]u8 = undefined;
        const id = try std.mem.print(&id_buffer, "yw_{x:0>16}", .{index});
        const is_live = index < live;
        const waiting = !is_live and index % WAITING_EVERY == 0;
        const created: i64 = 1_700_000_000_000 + @as(i64, @intCast(index)) * 1000;
        const run: Run = .{
            .id = id,
            .parent = "sup:" ++ SESSION,
            .name = "bench",
            .task = task,
            .state = if (is_live) .running else .done,
            .created_ms = created,
            .started_ms = created,
            .ended_ms = if (is_live) 0 else created + 500,
            .cleanup = if (is_live) .none else if (waiting) .waiting else .done,
            .cleanup_why = if (waiting) subagents.run.CleanupWhy.PHYSICAL else "",
        };
        try subagents.db.run_put(db, gpa, &run, SESSION, if (is_live) null else "done");
    }
    try db.exec("COMMIT");
}
