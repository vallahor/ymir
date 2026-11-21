//! The host side of the workers: one scheduler per project, run on the host's loop thread.
//! The host's bell (a UDP socket on 127.0.0.1) is a loop source: a ring makes the host read
//! the request rows and the mail of every open project at once. A slice timer reads them
//! too, so a lost ring costs at most `bell.SLICE_MS`. Worktree preparation runs on the
//! host's pool, off the request path; its end comes back through the pool's signal.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const host = @import("host.zig");
const Host = host.Host;
const store = @import("../store/store.zig");
const db_module = @import("../workers/db.zig");
const scheduler_module = @import("../workers/scheduler.zig");
const requests = @import("../workers/requests.zig");
const prep_module = @import("../workers/prep.zig");
const bell_module = @import("../workers/bell.zig");
const run_module = @import("../workers/run.zig");

const Scheduler = scheduler_module.Scheduler;
const Run = run_module.Run;

/// Rings one bell event drains at most.
const RINGS_PER_EVENT = 64;
/// Bell ports one ring reaches at most.
const BELL_PORTS_MAX = 16;
const SLICE_NS: u64 = @as(u64, @intCast(bell_module.SLICE_MS)) * std.time.ns_per_ms;

/// The workers of one project. It must not move while open: the scheduler's seams point at it.
pub const Project = struct {
    open: bool = false,
    h: *Host = undefined,
    index: u32 = 0,
    db: db_module.Db = undefined,
    scheduler: Scheduler = undefined,
    prep: prep_module.Prep = undefined,
};

const RUNNERS: scheduler_module.Runners.VTable = .{ .spawn = spawn, .kill = kill };

/// Opens the bell and arms the slice timer. Without a bell, the slice alone reads the rows.
pub fn start(h: *Host) void {
    h.bell = bell_module.Bell.open(h.io) catch null;
    if (h.bell) |*bell| {
        h.loop.watch_fd(bell.socket.handle, .{ .read = true }, host.token(.bell, 0, 0, 0)) catch {};
    }
    arm_slice(h);
}

/// Closes every open project and the bell. Call it after the pool has no preparation left.
pub fn stop(h: *Host) void {
    for (h.workers) |*project| close(h, project);
    if (h.bell) |*bell| {
        h.loop.unwatch_fd(bell.socket.handle) catch {};
        bell.close(h.io);
        h.bell = null;
    }
}

/// Opens the workers of project `index`: its project.db, its scheduler and the runs that
/// were live when the last host stopped. `create`: make project.db when it is missing.
/// False: the project has no workers now.
pub fn open(h: *Host, index: u32, create: bool) bool {
    if (index >= h.workers.len or index >= h.projects.items.len) return false;
    const project = &h.workers[index];
    if (project.open) return true;
    const root = h.projects.items[index].root;
    const path = host.paths.project_file(h.gpa, .native, root, .project_db) catch return false;
    defer h.gpa.free(path);
    const cwd = std.Io.Dir.cwd();
    if (!create) {
        _ = cwd.statFile(h.io, path, .{}) catch return false;
    }
    if (std.fs.path.dirname(path)) |folder| cwd.createDirPath(h.io, folder) catch return false;
    const path_z = h.gpa.dupeSentinel(u8, path, 0) catch return false;
    defer h.gpa.free(path_z);
    var refusal: store.Refusal = undefined;
    const db = store.open(.project, path_z, .read_write, &refusal) catch return false;
    const prep = prep_module.Prep.init(h.gpa, h.io, .of_pool(h.pool), root, host.token(.worker_prep, index, 0, 0)) catch {
        var unused = db;
        unused.close();
        return false;
    };
    project.* = .{ .open = true, .h = h, .index = index, .db = db, .prep = prep };
    project.scheduler = .init(h.gpa, db, h.config.clock, .{
        .runners = .{ .context = project, .vtable = &RUNNERS },
        .preparer = project.prep.preparer(),
        .ring = .{ .context = project, .ring_fn = ring },
    });
    if (h.bell) |*bell| db_module.bell_put(db, bell.port(), requests.HOST, own_pid()) catch {};
    _ = project.scheduler.recover() catch {};
    serve(project);
    return true;
}

fn close(h: *Host, project: *Project) void {
    if (!project.open) return;
    if (h.bell) |*bell| db_module.bell_drop(project.db, bell.port()) catch {};
    project.scheduler.deinit();
    project.prep.deinit();
    project.db.close();
    project.* = .{};
}

fn own_pid() i64 {
    if (builtin.os.tag == .windows) return 0;
    return c.getpid();
}

/// Answers the open requests and wakes the runs whose mail came.
fn serve(project: *Project) void {
    _ = requests.serve(&project.scheduler) catch {};
    project.scheduler.check_mail() catch {};
}

/// The bell rang: drain the rings, then read the rows of every open project.
pub fn on_bell(h: *Host) void {
    const bell = if (h.bell) |*b| b else return;
    var buffer: [16]u8 = undefined;
    var rings: u32 = 0;
    while (rings < RINGS_PER_EVENT) : (rings += 1) {
        const count = c.recv(bell.socket.handle, &buffer, buffer.len, c.MSG.DONTWAIT);
        if (count <= 0) break;
    }
    for (h.workers) |*project| {
        if (project.open) serve(project);
    }
}

/// The slice: timers and wait timeouts end, waiting preparations start, and the rows are
/// read again in case a ring was lost.
pub fn on_slice(h: *Host) void {
    for (h.workers) |*project| {
        if (!project.open) continue;
        project.scheduler.send(.tick) catch {};
        project.prep.retry(&project.scheduler);
        serve(project);
    }
    arm_slice(h);
}

fn arm_slice(h: *Host) void {
    if (h.stopping) return;
    _ = h.loop.timer_after(SLICE_NS, host.token(.workers_slice, 0, 0, 0)) catch {};
}

/// A preparation job of project `index` came back from the pool.
pub fn prepared(h: *Host, index: u32, token: host.Token) void {
    if (index >= h.workers.len) return;
    const project = &h.workers[index];
    if (!project.open or !project.prep.owns(token)) return;
    project.prep.finish(&project.scheduler, token) catch {};
}

/// Answers whether a preparation job still runs on the pool.
pub fn any_preparing(h: *const Host) bool {
    for (h.workers) |*project| {
        if (!project.open) continue;
        for (project.prep.jobs) |job| if (job.used) return true;
    }
    return false;
}

fn ring(context: *anyopaque, who: []const u8) void {
    const project: *Project = @ptrCast(@alignCast(context));
    const h = project.h;
    const bell = if (h.bell) |*b| b else return;
    var ports_buffer: [BELL_PORTS_MAX]u16 = undefined;
    const ports = db_module.bell_ports(project.db, who, &ports_buffer) catch return;
    for (ports) |port| {
        if (port != bell.port()) bell.ring(h.io, port);
    }
}

fn spawn(context: *anyopaque, run: *const Run) void {
    const project: *Project = @ptrCast(@alignCast(context));
    const index = project.scheduler.actor.find(run.id) orelse return;
    // The worker runner process comes with the runner's worker mode; until then a start fails.
    project.scheduler.send(.{ .turn_ended = .{ .run = index, .end = .{ .failed = .{ .cause = .start, .@"error" = "this host starts no worker runner yet" } } } }) catch {};
}

fn kill(context: *anyopaque, run: *const Run) void {
    _ = context;
    _ = run;
}
