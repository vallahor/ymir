//! Worktree preparation off the request path. `git worktree add` can take seconds on a
//! large tree, so it runs on a pool thread: the run stays queued (preparing) and holds no
//! slot, and the start reply does not wait for git. The outcome goes back to the scheduler
//! as `prepared` on the scheduler's own thread (`finish`).
//!
//! The tree of run `<id>` is `<root>/.ymir/local/worktrees/<id>` on the branch `ymir/<id>`.

const std = @import("std");
const Io = std.Io;
const run_module = @import("run.zig");
const scheduler_module = @import("scheduler.zig");
const pool_module = @import("../loop/pool.zig");
const Token = @import("../loop/loop.zig").Token;

const Run = run_module.Run;
const Scheduler = scheduler_module.Scheduler;

/// Preparations at once; more wait for a free job.
pub const PREP_MAX = 8;
pub const PATH_MAX = 1024;
pub const ID_MAX = 64;
/// The memory of one `git` child (argv, environment, captured output).
pub const JOB_MEMORY = 256 * 1024;
/// The captured stderr of git; the first line is the error.
pub const OUTPUT_MAX = 4096;
pub const ERROR_MAX = 300;
pub const TREES_DIR = ".ymir/local/worktrees";
/// The longest copy list of one run, and the files it names at most.
pub const COPY_MAX = 4096;
pub const COPY_FILES_MAX = 64;
pub const NOTICE_MAX = 1024;
pub const BRANCH_PREFIX = "ymir/";

/// Runs a job on another thread; its token comes back to the owner, who calls `finish`.
pub const Executor = struct {
    context: *anyopaque,
    submit_fn: *const fn (context: *anyopaque, job: pool_module.Job) error{ QueueFull, Stopping }!void,

    pub fn submit(executor: Executor, job: pool_module.Job) error{ QueueFull, Stopping }!void {
        return executor.submit_fn(executor.context, job);
    }

    /// The host's pool.
    pub fn of_pool(pool: *pool_module.Pool) Executor {
        return .{ .context = pool, .submit_fn = pool_submit };
    }

    fn pool_submit(context: *anyopaque, job: pool_module.Job) error{ QueueFull, Stopping }!void {
        const pool: *pool_module.Pool = @ptrCast(@alignCast(context));
        return pool.submit(job);
    }
};

const Job = struct {
    used: bool = false,
    io: Io = undefined,
    index: u32 = 0,
    memory: []u8 = &.{},
    root: []const u8 = "",
    id_buffer: [ID_MAX]u8 = undefined,
    id_len: usize = 0,
    path_buffer: [PATH_MAX]u8 = undefined,
    path: []const u8 = "",
    branch_buffer: [ID_MAX + BRANCH_PREFIX.len]u8 = undefined,
    branch: []const u8 = "",
    error_buffer: [ERROR_MAX]u8 = undefined,
    @"error": []const u8 = "",
    ok: bool = false,
    copy_buffer: [COPY_MAX]u8 = undefined,
    copy: []const u8 = "",
    notice_buffer: [NOTICE_MAX]u8 = undefined,
    notice: []const u8 = "",

    fn id(job: *const Job) []const u8 {
        return job.id_buffer[0..job.id_len];
    }
};

pub const Prep = struct {
    gpa: std.mem.Allocator,
    io: Io,
    executor: Executor,
    /// The project root: the repository the trees branch from.
    root: []const u8,
    /// Tokens `token_base + slot` come back from the executor.
    token_base: Token,
    jobs: [PREP_MAX]Job = @splat(.{}),
    memory: []u8,
    /// Run indices that wait for a free job, oldest first.
    waiting: std.ArrayList(u32) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io, executor: Executor, root: []const u8, token_base: Token) error{OutOfMemory}!Prep {
        const memory = try gpa.alloc(u8, PREP_MAX * JOB_MEMORY);
        return .{ .gpa = gpa, .io = io, .executor = executor, .root = root, .token_base = token_base, .memory = memory };
    }

    /// Call it after the executor has no job of this Prep left.
    pub fn deinit(prep: *Prep) void {
        prep.gpa.free(prep.memory);
        prep.waiting.deinit(prep.gpa);
        prep.* = undefined;
    }

    pub fn preparer(prep: *Prep) scheduler_module.Preparer {
        return .{ .context = prep, .begin_fn = begin_fn };
    }

    fn begin_fn(context: *anyopaque, index: u32, run: *const Run) void {
        const prep: *Prep = @ptrCast(@alignCast(context));
        prep.begin(index, run.id, run.copy);
    }

    /// Takes a job for run `index`, else puts the run in the wait list.
    fn begin(prep: *Prep, index: u32, id: []const u8, copy: []const u8) void {
        const slot = for (&prep.jobs, 0..) |*job, i| {
            if (!job.used) break i;
        } else {
            prep.waiting.append(prep.gpa, index) catch {};
            return;
        };
        const job = &prep.jobs[slot];
        job.* = .{ .used = true, .io = prep.io, .index = index, .root = prep.root, .memory = prep.memory[slot * JOB_MEMORY ..][0..JOB_MEMORY] };
        if (id.len > ID_MAX) {
            job.@"error" = "the run id is too long";
            job.used = true;
        } else {
            @memcpy(job.id_buffer[0..id.len], id);
            job.id_len = id.len;
        }
        if (copy.len > COPY_MAX) {
            job.notice = "the copy list is too long: nothing was copied";
        } else {
            @memcpy(job.copy_buffer[0..copy.len], copy);
            job.copy = job.copy_buffer[0..copy.len];
        }
        prep.executor.submit(.{ .run = run_job, .context = job, .token = prep.token_base + slot }) catch {
            job.* = .{};
            prep.waiting.append(prep.gpa, index) catch {};
        };
    }

    /// Answers whether `token` belongs to this Prep.
    pub fn owns(prep: *const Prep, token: Token) bool {
        return token >= prep.token_base and token < prep.token_base + PREP_MAX;
    }

    /// On the scheduler's thread, after the executor gave `token` back: sends `prepared`
    /// and starts the next waiting run on the freed job.
    pub fn finish(prep: *Prep, scheduler: *Scheduler, token: Token) Scheduler.Error!void {
        const job = &prep.jobs[@intCast(token - prep.token_base)];
        std.debug.assert(job.used);
        defer job.* = .{};
        try scheduler.send(.{ .prepared = .{ .run = job.index, .ok = job.ok, .path = job.path, .branch = job.branch, .@"error" = job.@"error", .notice = job.notice } });
        prep.retry(scheduler);
    }

    /// Starts the waiting runs that still need a tree, while jobs are free.
    pub fn retry(prep: *Prep, scheduler: *Scheduler) void {
        var rounds: usize = 0;
        while (prep.waiting.items.len > 0 and rounds < PREP_MAX) : (rounds += 1) {
            const free = for (prep.jobs) |job| {
                if (!job.used) break true;
            } else false;
            if (!free) return;
            const index = prep.waiting.orderedRemove(0);
            const run = scheduler.actor.get(index);
            if (run.state != .queued or run.wt_path.len != 0) continue;
            prep.begin(index, run.id, run.copy);
        }
    }
};

/// Runs on a pool thread: touches only the job, git and the files.
fn run_job(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    if (job.@"error".len != 0) return;
    const sep = std.fs.path.sep_str;
    job.path = std.fmt.bufPrint(&job.path_buffer, "{s}" ++ sep ++ TREES_DIR ++ sep ++ "{s}", .{ job.root, job.id() }) catch {
        job.@"error" = "the worktree path is too long";
        return;
    };
    job.branch = std.fmt.bufPrint(&job.branch_buffer, BRANCH_PREFIX ++ "{s}", .{job.id()}) catch unreachable;
    var fixed: std.heap.FixedBufferAllocator = .init(job.memory);
    const result = std.process.run(fixed.allocator(), job.io, .{
        .argv = &.{ "git", "-C", job.root, "worktree", "add", "-b", job.branch, job.path, "HEAD" },
        .stdout_limit = .limited(OUTPUT_MAX),
        .stderr_limit = .limited(OUTPUT_MAX),
    }) catch |err| {
        job.@"error" = std.fmt.bufPrint(&job.error_buffer, "git did not run: {t}", .{err}) catch "git did not run";
        return;
    };
    if (result.term.success()) {
        job.ok = true;
        copy_files(job);
        return;
    }
    const first = std.mem.sliceTo(std.mem.trim(u8, result.stderr, " \r\n"), '\n');
    job.@"error" = std.fmt.bufPrint(&job.error_buffer, "git worktree add failed: {s}", .{first[0..@min(first.len, ERROR_MAX - 40)]}) catch "git worktree add failed";
}

/// Copies the files of the run's copy list from the project into its new tree. A path that
/// leaves the project, a missing source, or a failed copy goes in the notice, not in an
/// error: the run starts anyway. A file the tree already has stays as it is.
fn copy_files(job: *Job) void {
    if (job.copy.len == 0) return;
    var notice: Io.Writer = .fixed(&job.notice_buffer);
    const cwd = Io.Dir.cwd();
    var lines = std.mem.splitScalar(u8, job.copy, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| {
        const relative = std.mem.trim(u8, line, " \t\r");
        if (relative.len == 0) continue;
        count += 1;
        if (count > COPY_FILES_MAX) {
            note(&notice, "more than {d} files: the rest was not copied", .{COPY_FILES_MAX});
            break;
        }
        if (!inside(relative)) {
            note(&notice, "{s}: not a path inside the project", .{relative});
            continue;
        }
        var source_buffer: [PATH_MAX]u8 = undefined;
        var target_buffer: [PATH_MAX]u8 = undefined;
        const sep = std.fs.path.sep_str;
        const source = std.fmt.bufPrint(&source_buffer, "{s}" ++ sep ++ "{s}", .{ job.root, relative }) catch {
            note(&notice, "{s}: the path is too long", .{relative});
            continue;
        };
        const target = std.fmt.bufPrint(&target_buffer, "{s}" ++ sep ++ "{s}", .{ job.path, relative }) catch {
            note(&notice, "{s}: the path is too long", .{relative});
            continue;
        };
        if (cwd.access(job.io, target, .{})) |_| continue else |_| {}
        if (std.fs.path.dirname(target)) |folder| cwd.createDirPath(job.io, folder) catch {};
        cwd.copyFile(source, cwd, target, job.io, .{}) catch |err| switch (err) {
            error.FileNotFound => note(&notice, "{s}: not in the project", .{relative}),
            else => note(&notice, "{s}: copy failed: {t}", .{ relative, err }),
        };
    }
    job.notice = notice.buffered();
}

/// A relative path with no `..` part: it stays inside the folder it is joined to.
fn inside(relative: []const u8) bool {
    if (std.fs.path.isAbsolute(relative) or std.fs.path.isAbsoluteWindows(relative)) return false;
    var parts = std.mem.tokenizeAny(u8, relative, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Adds one entry to the notice; a full notice drops the rest.
fn note(notice: *Io.Writer, comptime format: []const u8, args: anytype) void {
    if (notice.end != 0) notice.writeAll("; ") catch return;
    notice.print(format, args) catch {};
}

const testing = std.testing;
const clock_module = @import("../clock.zig");
const db_module = @import("db.zig");

/// Runs each job at once and keeps its token for the test to finish.
const InlineExecutor = struct {
    tokens: [PREP_MAX * 2]Token = undefined,
    count: usize = 0,
    full: bool = false,

    fn executor(inline_executor: *InlineExecutor) Executor {
        return .{ .context = inline_executor, .submit_fn = submit };
    }

    fn submit(context: *anyopaque, job: pool_module.Job) error{ QueueFull, Stopping }!void {
        const self: *InlineExecutor = @ptrCast(@alignCast(context));
        if (self.full) return error.QueueFull;
        job.run(job.context);
        self.tokens[self.count] = job.token;
        self.count += 1;
    }
};

const NoRunners = struct {
    fn spawn(_: *anyopaque, _: *const Run) void {}
    fn kill(_: *anyopaque, _: *const Run) void {}
};

fn git(io: Io, cwd: []const u8, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    argv[0] = "git";
    argv[1] = "-C";
    argv[2] = cwd;
    @memcpy(argv[3..][0..args.len], args);
    const result = try std.process.run(testing.allocator, io, .{ .argv = argv[0 .. 3 + args.len] });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!result.term.success()) return error.GitFailed;
}

/// A run that needs a tree, its strings owned by the testing allocator (admit takes them).
fn owned(id: []const u8) !Run {
    const run: Run = .{ .id = id, .parent = "sup:s1", .task = "t", .worktree = true };
    return run.clone(testing.allocator);
}

test "workers prep: git worktree add runs off the request path, then the run takes a slot" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try git(io, root, &.{ "init", "-q" });
    try git(io, root, &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init" });

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var inline_executor: InlineExecutor = .{};
    var prep: Prep = try .init(testing.allocator, io, inline_executor.executor(), root, 500);
    defer prep.deinit();
    var context: u8 = 0;
    var scheduler: Scheduler = .init(testing.allocator, t.db, fake_clock.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{ .spawn = NoRunners.spawn, .kill = NoRunners.kill } },
        .preparer = prep.preparer(),
    });
    defer scheduler.deinit();

    const a = try scheduler.start(try owned("yw_a"));
    // The start returned with the run queued; git ran on the executor.
    try testing.expectEqual(run_module.State.queued, scheduler.actor.get(a).state);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);
    try testing.expect(prep.owns(inline_executor.tokens[0]));
    try prep.finish(&scheduler, inline_executor.tokens[0]);
    const run = scheduler.actor.get(a);
    try testing.expectEqual(run_module.State.running, run.state);
    try testing.expectEqualStrings("ymir/yw_a", run.wt_branch);
    try testing.expect(std.mem.endsWith(u8, run.wt_path, ".ymir/local/worktrees/yw_a"));
    _ = try Io.Dir.cwd().statFile(io, run.wt_path, .{});

    // The same branch again: git refuses and the run fails with the cause `start`.
    const b = try scheduler.start(try owned("yw_a"));
    try prep.finish(&scheduler, inline_executor.tokens[1]);
    try testing.expectEqual(run_module.State.failed, scheduler.actor.get(b).state);
    try testing.expectEqual(run_module.EndCause.start, scheduler.actor.get(b).cause);
    try testing.expect(std.mem.startsWith(u8, scheduler.actor.get(b).@"error", "git worktree add failed"));

    // The copy list: files git does not track go into the new tree; a path outside the
    // project and a missing file go in the notice, and the run starts anyway.
    try tmp.dir.createDirPath(io, "conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "local.env", .data = "KEY=1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/dev.json", .data = "{}" });
    var with_copy = try owned("yw_d");
    try with_copy.set(testing.allocator, "copy", "local.env\nconf/dev.json\n\nmissing.txt\n../outside.txt");
    const d = try scheduler.start(with_copy);
    try prep.finish(&scheduler, inline_executor.tokens[2]);
    const copied = scheduler.actor.get(d);
    try testing.expectEqual(run_module.State.running, copied.state);
    var read_buffer: [64]u8 = undefined;
    var tree = try Io.Dir.cwd().openDir(io, copied.wt_path, .{});
    defer tree.close(io);
    try testing.expectEqualStrings("KEY=1", try tree.readFile(io, "local.env", &read_buffer));
    try testing.expectEqualStrings("{}", try tree.readFile(io, "conf/dev.json", &read_buffer));
    try testing.expectEqualStrings("missing.txt: not in the project; ../outside.txt: not a path inside the project", copied.wt_notice);

    // A full executor: the run waits and starts when a job is free again.
    inline_executor.full = true;
    const c = try scheduler.start(try owned("yw_c"));
    try testing.expectEqual(@as(usize, 1), prep.waiting.items.len);
    inline_executor.full = false;
    prep.retry(&scheduler);
    try prep.finish(&scheduler, inline_executor.tokens[3]);
    try testing.expectEqual(run_module.State.running, scheduler.actor.get(c).state);
}
