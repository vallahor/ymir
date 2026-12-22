//! Worktree preparation off the request path. `git worktree add` can take seconds on a
//! large tree, so it runs on a pool thread: the run stays queued (preparing) and holds no
//! slot, and the start reply does not wait for git. The outcome goes back to the scheduler
//! as `prepared` on the scheduler's own thread (`finish`).
//!
//! The tree of run `<id>` is `<root>/.ymir/local/worktrees/<id>` on the branch `ymir/<id>`.
//! A stop can end an add part way. When git then refuses the next add of the run, the run's
//! branch or its whole tree is used as it is (`leftover_adopt`); anything else fails the
//! start, and nothing is removed.
//!
//! Files git does not track come into a new tree from two lists, no start field: the
//! repository list `<root>/.ymir/worktree-include`, then the private list
//! `<state root>/projects/<project folder>/worktree-include`.

const Prep = @This();

const std = @import("std");
const Io = std.Io;
const run_module = @import("run.zig");
const scheduler_module = @import("scheduler.zig");
const actor_module = @import("actor.zig");
const Pool = @import("../loop/pool.zig");
const restore = @import("restore.zig");
const retained = @import("retained_tree.zig");
const created_paths = @import("created_paths.zig");
const Token = @import("../loop/loop.zig").Token;

const Run = run_module.Run;
const Scheduler = scheduler_module;

gpa: std.mem.Allocator,
io: Io,
executor: Executor,
/// The project root: the repository the trees branch from.
root: []const u8,
/// `<state root>/projects/<project folder>/worktree-include`, owned; empty: no state root.
private_list: []const u8,
/// Tokens `token_base + slot` come back from the executor.
token_base: Token,
jobs: [PREP_MAX]Job = @splat(.{}),
memory: []u8,
/// Run indices that wait for a free job, oldest first.
waiting: std.ArrayList(u32) = .empty,

/// Preparations at once; more wait for a free job.
pub const PREP_MAX = 8;
pub const PATH_MAX = 1024;
pub const ID_MAX = 64;
/// The memory of one `git` child (argv, environment, captured output).
pub const JOB_MEMORY = 256 * 1024;
/// The captured stderr of git; the first line is the error.
pub const OUTPUT_MAX = 4096;
/// The captured `git worktree list --porcelain` and the lines read of it.
pub const LIST_OUTPUT_MAX = 64 * 1024;
pub const LIST_LINES_MAX = 4096;
/// The arguments of one git command after `git -C <dir>`.
const GIT_ARGS_MAX = 8;
pub const ERROR_MAX = 300;
/// The time one `git` child may take, for the whole run; a hung git then frees its pool thread.
pub const GIT_TIMEOUT_MS = 10 * std.time.ms_per_min;
pub const TREES_DIR = ".ymir/local/worktrees";
/// The repository's copy list, relative to the project root.
pub const INCLUDE_FILE = ".ymir/worktree-include";
/// The bytes of one list read at most, the lines of both lists, the paths one glob gives,
/// and the entries of one copied folder.
pub const LIST_BYTES_MAX = 16 * 1024;
pub const LINES_MAX = 64;
pub const MATCHES_MAX = 256;
pub const TREE_ENTRIES_MAX = 10_000;
pub const NOTICE_MAX = 1024;
pub const BRANCH_PREFIX = "ymir/";

/// Runs a job on another thread; its token comes back to the owner, who calls `finish`.
pub const Executor = struct {
    context: *anyopaque,
    submit_fn: *const fn (context: *anyopaque, job: Pool.Job) error{ QueueFull, Stopping }!void,

    pub fn submit(executor: Executor, job: Pool.Job) error{ QueueFull, Stopping }!void {
        return executor.submit_fn(executor.context, job);
    }

    /// The host's pool.
    pub fn of_pool(pool: *Pool) Executor {
        return .{ .context = pool, .submit_fn = pool_submit };
    }

    fn pool_submit(context: *anyopaque, job: Pool.Job) error{ QueueFull, Stopping }!void {
        const pool: *Pool = @ptrCast(@alignCast(context));
        var background = job;
        background.class = .background;
        return pool.submit(background);
    }
};

const Job = struct {
    used: bool = false,
    io: Io = undefined,
    index: u32 = 0,
    memory: []u8 = &.{},
    root: []const u8 = "",
    /// The private copy list; empty: none.
    private_list: []const u8 = "",
    base_buffer: [64]u8 = undefined,
    base_len: u8 = 0,
    id_buffer: [ID_MAX]u8 = undefined,
    id_len: u8 = 0,
    path_buffer: [PATH_MAX]u8 = undefined,
    path: []const u8 = "",
    branch_buffer: [ID_MAX + BRANCH_PREFIX.len]u8 = undefined,
    branch: []const u8 = "",
    error_buffer: [ERROR_MAX]u8 = undefined,
    notice_buffer: [NOTICE_MAX]u8 = undefined,
    notice: []const u8 = "",
    /// The branch name of the root's HEAD; empty: git did not tell it.
    head_buffer: [ID_MAX]u8 = undefined,
    head: []const u8 = "",
    /// Null until the job ends; its texts live in the job's buffers.
    outcome: ?actor_module.Prepared = null,
    /// Restore uses its own snapshot, not pointers into the scheduler's run table.
    recovery: ?Recovery = null,
    /// True when this prep run created the worktree folder / branch (not adopted pre-existing).
    created_worktree: bool = false,
    created_branch: bool = false,
    /// The host's stop cancelled git: the job has no outcome.
    canceled: bool = false,

    fn id(job: *const Job) []const u8 {
        return job.id_buffer[0..job.id_len];
    }
};

const Recovery = struct {
    source: Run = .{},
    step: restore.Step = .inspect,
    result: restore.Result = undefined,
    identities: retained.Identities = undefined,
    buffer: [4 * PATH_MAX + restore.REF_BYTES_MAX + 3 * restore.IDENTITY_BYTES_MAX]u8 = undefined,

    fn read(recovery: *Recovery, run: *const Run) error{OutOfMemory}!void {
        var fixed: std.heap.FixedBufferAllocator = .init(&recovery.buffer);
        const scratch = fixed.allocator();
        const fields = .{
            .{ "wt_path", PATH_MAX },
            .{ "wt_saved_path", PATH_MAX },
            .{ "wt_repo", PATH_MAX },
            .{ "wt_branch", PATH_MAX },
            .{ "wt_ref", restore.REF_BYTES_MAX },
            .{ "wt_tip", restore.IDENTITY_BYTES_MAX },
            .{ "wt_identity", restore.IDENTITY_BYTES_MAX },
            .{ "wt_admin_identity", restore.IDENTITY_BYTES_MAX },
        };
        inline for (fields) |field| {
            const value = @field(run, field[0]);
            if (value.len > field[1]) return error.OutOfMemory;
            @field(recovery.source, field[0]) = try scratch.dupe(u8, value);
        }
        recovery.source.wt_restoring = run.wt_restoring;
    }
};

/// `state_root`: the global state folder (`~/.ymir`); empty: no private list.
pub fn init(
    gpa: std.mem.Allocator,
    io: Io,
    executor: Executor,
    root: []const u8,
    state_root: []const u8,
    token_base: Token,
) error{OutOfMemory}!Prep {
    const private_list = try private_list_path(gpa, state_root, root);
    errdefer gpa.free(private_list);
    const memory = try gpa.alloc(u8, PREP_MAX * JOB_MEMORY);
    return .{
        .gpa = gpa,
        .io = io,
        .executor = executor,
        .root = root,
        .private_list = private_list,
        .token_base = token_base,
        .memory = memory,
    };
}

/// Call it after the executor has no job of this Prep left.
pub fn deinit(prep: *Prep) void {
    prep.gpa.free(prep.private_list);
    prep.gpa.free(prep.memory);
    prep.waiting.deinit(prep.gpa);
    prep.* = undefined;
}

pub fn preparer(prep: *Prep) scheduler_module.Preparer {
    return .{ .context = prep, .begin_fn = begin_fn };
}

fn begin_fn(context: *anyopaque, index: u32, run: *const Run) void {
    const prep: *Prep = @ptrCast(@alignCast(context));
    prep.begin(index, run);
}

/// Takes a job for run `index`, else puts the run in the wait list.
fn begin(prep: *Prep, index: u32, run: *const Run) void {
    const id = run.id;
    const slot = for (&prep.jobs, 0..) |*job, i| {
        if (!job.used) break i;
    } else {
        prep.wait(index);
        return;
    };
    const job = &prep.jobs[slot];
    job.* = .{
        .used = true,
        .io = prep.io,
        .index = index,
        .root = prep.root,
        .private_list = prep.private_list,
        .memory = prep.memory[slot * JOB_MEMORY ..][0..JOB_MEMORY],
    };
    if (id.len > ID_MAX) {
        job.outcome = .{ .failed = "the run id is too long" };
        job.used = true;
    } else {
        comptime std.debug.assert(ID_MAX <= std.math.maxInt(u8));
        job.id_len = @intCast(id.len);
        @memcpy(job.id_buffer[0..job.id_len], id);
    }
    if (run.worktree_base.len <= job.base_buffer.len) {
        job.base_len = @intCast(run.worktree_base.len);
        @memcpy(job.base_buffer[0..job.base_len], run.worktree_base);
    }
    if (has_recovery(run)) {
        job.recovery = .{};
        const recovery = &job.recovery.?;
        recovery.read(run) catch |err| switch (err) {
            error.OutOfMemory => job.outcome = .{ .failed = "retained source identity is incomplete" },
        };
        job.path = recovery.source.wt_saved_path;
        job.branch = recovery.source.wt_branch;
    }
    if (!prep.submit_job(job, prep.token_base + slot)) prep.wait(index);
}

fn submit_job(prep: *Prep, job: *Job, token: Token) bool {
    prep.executor.submit(.{ .run = run_job, .context = job, .token = token }) catch |err| switch (err) {
        error.QueueFull, error.Stopping => {
            job.* = .{};
            return false;
        },
    };
    return true;
}

fn has_recovery(run: *const Run) bool {
    return run.wt_ref.len != 0 or run.wt_saved_path.len != 0 or run.wt_restoring;
}

/// Puts run `index` in the wait list. Without memory for it the run stays queued with no
/// tree, and the log says so.
fn wait(prep: *Prep, index: u32) void {
    prep.waiting.append(prep.gpa, index) catch |err|
        std.log.warn(
            "subagents: run {d} lost its place in the worktree queue: {t}",
            .{ index, err },
        );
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
    const index = job.index;
    if (job.canceled) {
        job.* = .{};
        // The next host can continue from the last saved restore step.
        prep.wait(index);
        return;
    }
    if (job.outcome == null) {
        const run = scheduler.actor.get(index);
        if (!may_finish(run)) {
            scheduler.actor.entries.items[index].preparing = false;
            job.* = .{};
            prep.retry(scheduler);
            return;
        }
        const recovery = &job.recovery.?;
        switch (recovery.result) {
            .save => |step| {
                if (save_recovery(scheduler, index, recovery, step)) |_| {
                    if (!prep.submit_job(job, token)) prep.wait(index);
                    return;
                } else |_| {
                    job.outcome = .{ .failed = restore.save_failure(step) };
                }
            },
            .failed => |why| job.outcome = .{ .failed = why },
            .ready => unreachable,
        }
    }
    switch (job.outcome.?) {
        .ready => |tree| {
            const run_id = job.id();
            const now = scheduler.clock.wall_ms();
            if (job.created_worktree) {
                created_paths.record(scheduler.db, run_id, .worktree, tree.path, now) catch |err| {
                    std.log.warn("subagents: created_paths worktree for {s} failed: {t}", .{
                        run_id,
                        err,
                    });
                };
            }
            if (job.created_branch) {
                created_paths.record(scheduler.db, run_id, .branch, tree.branch, now) catch |err| {
                    std.log.warn("subagents: created_paths branch for {s} failed: {t}", .{
                        run_id,
                        err,
                    });
                };
            }
        },
        .failed => {},
    }
    const sent = scheduler.send(.{ .prepared = .{ .run = index, .outcome = job.outcome.? } });
    job.* = .{};
    try sent;
    prep.retry(scheduler);
}

fn may_finish(run: *const Run) bool {
    return run.state == .queued or (run.state == .sleeping and run.wait_kind == .paused);
}

/// Keep the old intent in memory if this write fails. No later job may act on an unsaved owner.
fn save_recovery(scheduler: *Scheduler, index: u32, recovery: *Recovery, save: restore.Save) Scheduler.Error!void {
    const run = scheduler.actor.get(index);
    const before = run.*;
    var proposed = before;
    const source = &recovery.source;
    switch (save) {
        .intent => {
            proposed.wt_restoring = true;
            proposed.wt_path = "";
        },
        .owner => {
            proposed.wt_path = source.wt_saved_path;
            proposed.wt_identity = recovery.identities.tree();
            proposed.wt_admin_identity = recovery.identities.admin();
        },
        .completion => proposed.wt_restoring = false,
    }
    run.* = try proposed.clone(scheduler.gpa);
    errdefer {
        run.deinit(scheduler.gpa);
        run.* = before;
    }
    try scheduler.persist(index);
    if (save == .owner and source.wt_saved_path.len > 0) {
        created_paths.record(
            scheduler.db,
            run.id,
            .worktree,
            source.wt_saved_path,
            scheduler.clock.wall_ms(),
        ) catch |err| {
            std.log.warn("subagents: created_paths restored worktree for {s} failed: {t}", .{
                run.id,
                err,
            });
        };
    }
    var old = before;
    old.deinit(scheduler.gpa);

    source.wt_restoring = proposed.wt_restoring;
    recovery.step = switch (save) {
        .intent => step: {
            source.wt_path = "";
            break :step .add;
        },
        .owner => step: {
            source.wt_path = source.wt_saved_path;
            source.wt_identity = recovery.identities.tree();
            source.wt_admin_identity = recovery.identities.admin();
            break :step .unlock;
        },
        .completion => .include,
    };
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
        if (!may_finish(run)) {
            scheduler.actor.entries.items[index].preparing = false;
            continue;
        }
        if (run.wt_path.len != 0 and !has_recovery(run)) continue;
        prep.begin(index, run);
    }
}

/// One deadline for a whole `git` run: std's run then bounds every read by the same time.
pub fn git_deadline(io: Io) Io.Timeout {
    const timeout: Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(GIT_TIMEOUT_MS),
        .clock = .awake,
    } };
    return timeout.toDeadline(io);
}

/// `<state_root>/projects/<project folder>/worktree-include`; empty when `state_root` is.
/// The project folder is `--<root>--` with the leading separators dropped and each `/`, `\`
/// and `:` made `-`, the folder name of the project in the state root.
pub fn private_list_path(
    gpa: std.mem.Allocator,
    state_root: []const u8,
    root: []const u8,
) error{OutOfMemory}![]u8 {
    if (state_root.len == 0) return gpa.dupe(u8, "");
    const trimmed = std.mem.trimStart(u8, root, "/\\");
    const folder = try gpa.print("--{s}--", .{trimmed});
    defer gpa.free(folder);
    for (folder[2 .. folder.len - 2]) |*c| {
        if (c.* == '/' or c.* == '\\' or c.* == ':') c.* = '-';
    }
    return std.fs.path.join(gpa, &.{ state_root, "projects", folder, "worktree-include" });
}

/// Runs on a pool thread: touches only the job, git and the files.
fn run_job(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    if (job.outcome != null) return;
    if (job.recovery) |*recovery| {
        run_recovery(job, recovery) catch |err| switch (err) {
            error.Canceled => job.canceled = true,
        };
        return;
    }
    const sep = std.fs.path.sep_str;
    job.path = std.mem.print(&job.path_buffer, "{s}" ++ sep ++ TREES_DIR ++ sep ++
        "{s}", .{ job.root, job.id() }) catch |err| switch (err) {
        error.NoSpaceLeft => {
            job.outcome = .{ .failed = "the worktree path is too long" };
            return;
        },
    };
    job.branch = std.mem.print(&job.branch_buffer, BRANCH_PREFIX ++
        "{s}", .{job.id()}) catch unreachable;
    head_name(job) catch |err| return job_stopped(job, err);
    const added = worktree_add(job) catch |err| return job_stopped(job, err);
    if (added) return job_ready(job);
    // git refused: an add of this run that a stop ended can have left its branch or tree.
    const adopted = leftover_adopt(job) catch |err| return job_stopped(job, err);
    if (adopted) job_ready(job);
}

fn run_recovery(job: *Job, recovery: *Recovery) Io.Cancelable!void {
    const source = &recovery.source;
    recovery.result = switch (recovery.step) {
        .inspect => try restore.inspect(job.io, job.memory, source, &recovery.identities),
        .add => try restore.add(job.io, job.memory, source, &recovery.identities),
        .unlock => try restore.unlock(job.io, job.memory, source),
        .include => try restore.confirm_owner(job.io, job.memory, source),
    };
    if (recovery.result == .ready) {
        try job.io.checkCancel();
        job_ready(job);
    }
}

/// `git worktree add` of the run's tree on its new branch. False: git refused, and the
/// outcome has its first line.
fn worktree_add(job: *Job) std.process.RunError!bool {
    var fixed: std.heap.FixedBufferAllocator = .init(job.memory);
    const base = if (job.base_len == 0) "HEAD" else job.base_buffer[0..job.base_len];
    const args = [_][]const u8{ "worktree", "add", "-b", job.branch, job.path, base };
    switch (try git_run(job.io, fixed.allocator(), job.root, &args, OUTPUT_MAX)) {
        .succeeded => {
            job.created_worktree = true;
            job.created_branch = true;
            return true;
        },
        .failed => |stderr| {
            const first = first_line(stderr);
            job.outcome = .{ .failed = std.mem.print(
                &job.error_buffer,
                "git worktree add failed: {s}",
                .{first[0..@min(first.len, ERROR_MAX - 40)]},
            ) catch "git worktree add failed" };
            return false;
        },
    }
}

fn job_ready(job: *Job) void {
    local_ignore(job);
    include_copy(job);
    job.outcome = .{ .ready = .{
        .path = job.path,
        .branch = job.branch,
        .base = job.head,
        .notice = job.notice,
    } };
}

/// Writes the tree's `.ymir/local/.gitignore`. The run's logs, spill files and scratch go
/// in that folder, and the project's own ignore file for it is untracked, so the tree does
/// not have it: without this file the tree's diff and status list them as changes. A
/// failure is logged and the run starts anyway.
fn local_ignore(job: *Job) void {
    var fixed: std.heap.FixedBufferAllocator = .init(job.memory);
    const folder = std.fs.path.join(fixed.allocator(), &.{ job.path, ".ymir", "local" }) catch
        return;
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(job.io, folder) catch |err| {
        std.log.info("subagents prep: {s}: {t}", .{ folder, err });
        return;
    };
    var dir = cwd.openDir(job.io, folder, .{}) catch |err| {
        std.log.info("subagents prep: {s}: {t}", .{ folder, err });
        return;
    };
    defer dir.close(job.io);
    dir.writeFile(job.io, .{ .sub_path = ".gitignore", .data = "*\n" }) catch |err| {
        std.log.info("subagents prep: {s}/.gitignore: {t}", .{ folder, err });
    };
}

/// The branch name of the root's HEAD ("HEAD" when it is detached): the base that status
/// measures the run's branch against. A name that git does not give or that does not fit
/// stays unknown.
fn head_name(job: *Job) std.process.RunError!void {
    var fixed: std.heap.FixedBufferAllocator = .init(job.memory);
    if (try read_head_name(job, fixed.allocator())) return;
    fixed.reset();
    const args = [_][]const u8{ "rev-parse", "--abbrev-ref", "HEAD" };
    switch (try git_run(job.io, fixed.allocator(), job.root, &args, OUTPUT_MAX)) {
        .succeeded => |output| {
            const name = std.mem.trim(u8, output, " \t\r\n");
            if (name.len > job.head_buffer.len) return;
            @memcpy(job.head_buffer[0..name.len], name);
            job.head = job.head_buffer[0..name.len];
        },
        .failed => {},
    }
}

const HeadError = std.mem.Allocator.Error || Io.Cancelable;

/// Resolve a plain checkout or a gitfile. HEAD is private to a linked worktree;
/// tags and packed refs belong to the directory named by its commondir file.
fn read_head_name(job: *Job, scratch: std.mem.Allocator) HeadError!bool {
    const dot_git = try std.fs.path.join(scratch, &.{ job.root, ".git" });
    var dir = Io.Dir.cwd().openDir(job.io, dot_git, .{}) catch |err| linked: {
        switch (err) {
            error.NotDir => {},
            error.Canceled => return error.Canceled,
            else => return false,
        }
        var buffer: [PATH_MAX]u8 = undefined;
        const raw = Io.Dir.cwd().readFile(job.io, dot_git, &buffer) catch |read_err|
            return if (read_err == error.Canceled) error.Canceled else false;
        if (raw.len == buffer.len) return false;
        const path = std.mem.cutPrefix(u8, std.mem.trimEnd(u8, raw, "\r\n"), "gitdir: ") orelse
            return false;
        if (path.len == 0) return false;
        const absolute = try std.fs.path.resolveAlloc(scratch, &.{ job.root, path });
        break :linked Io.Dir.cwd().openDir(job.io, absolute, .{}) catch |open_err|
            return if (open_err == error.Canceled) error.Canceled else false;
    };
    defer dir.close(job.io);
    const prefix = "ref: refs/heads/";
    var bytes: [prefix.len + ID_MAX + 3]u8 = undefined;
    const raw = dir.readFile(job.io, "HEAD", &bytes) catch |err|
        return if (err == error.Canceled) error.Canceled else false;
    if (raw.len == bytes.len) return false;
    const name = std.mem.cutPrefix(u8, std.mem.trimEnd(u8, raw, "\r\n"), prefix) orelse
        return false;
    if (name.len == 0 or name.len > ID_MAX or !inside(name)) return false;
    var path_buffer: [PATH_MAX]u8 = undefined;
    const common_path = dir.readFile(job.io, "commondir", &path_buffer) catch |err| switch (err) {
        error.FileNotFound => null,
        error.Canceled => return error.Canceled,
        else => return false,
    };
    if (common_path) |path| {
        if (path.len == path_buffer.len) return false;
        var common = dir.openDir(job.io, std.mem.trimEnd(u8, path, "\r\n"), .{}) catch |err|
            return if (err == error.Canceled) error.Canceled else false;
        defer common.close(job.io);
        if (!try unshadowed(job, scratch, common, name)) return false;
    } else if (!try unshadowed(job, scratch, dir, name)) return false;
    @memcpy(job.head_buffer[0..name.len], name);
    job.head = job.head_buffer[0..name.len];
    return true;
}

/// A short branch name can also name another ref. Let Git disambiguate in that case.
fn unshadowed(
    job: *const Job,
    scratch: std.mem.Allocator,
    dir: Io.Dir,
    name: []const u8,
) HeadError!bool {
    // A packed ref need not have a file of its own.
    const refs_text = dir.readFileAlloc(
        job.io,
        "packed-refs",
        scratch,
        .limited(LIST_OUTPUT_MAX),
    ) catch |err| switch (err) {
        error.FileNotFound => "",
        error.Canceled => return error.Canceled,
        else => return false,
    };
    for ([_][]const u8{ "", "refs/", "refs/tags/", "refs/remotes/" }) |prefix| {
        const ref = try std.mem.concat(scratch, u8, &.{ prefix, name });
        if (dir.access(job.io, ref, .{})) |_| return false else |err| switch (err) {
            error.FileNotFound => {},
            error.Canceled => return error.Canceled,
            else => return false,
        }
        var lines = std.mem.tokenizeScalar(u8, refs_text, '\n');
        while (lines.next()) |line| {
            const entry = std.mem.cutScalar(u8, line, ' ') orelse continue;
            if (std.mem.eql(u8, entry[1], ref)) return false;
        }
    }
    return true;
}

/// git did not run to its end. A stop's cancelation is not the run's failure.
fn job_stopped(job: *Job, err: std.process.RunError) void {
    switch (err) {
        error.Canceled => job.canceled = true,
        else => job.outcome = .{ .failed = std.mem.print(
            &job.error_buffer,
            "git did not run: {t}",
            .{err},
        ) catch "git did not run" },
    }
}

/// What one git command did: its stdout on exit 0, else its stderr.
const Git = union(enum) {
    succeeded: []const u8,
    failed: []const u8,
};

/// Runs `git -C <cwd> <args>`; the output lives in `scratch`.
fn git_run(
    io: Io,
    scratch: std.mem.Allocator,
    cwd: []const u8,
    args: []const []const u8,
    stdout_max: usize,
) std.process.RunError!Git {
    std.debug.assert(args.len <= GIT_ARGS_MAX);
    var argv: [GIT_ARGS_MAX + 3][]const u8 = undefined;
    argv[0..3].* = .{ "git", "-C", cwd };
    @memcpy(argv[3..][0..args.len], args);
    const result = try std.process.run(scratch, io, .{
        .argv = argv[0 .. 3 + args.len],
        .stdout_limit = .limited(stdout_max),
        .stderr_limit = .limited(OUTPUT_MAX),
        .timeout = git_deadline(io),
    });
    if (result.term.eql(.success)) return .{ .succeeded = result.stdout };
    return .{ .failed = result.stderr };
}

fn first_line(text: []const u8) []const u8 {
    const line = std.mem.sliceTo(std.mem.trim(u8, text, " \r\n"), '\n');
    return line[0..@min(line.len, ERROR_MAX / 2)];
}

/// After a refused add of the run. A stop that ended an earlier add of the run can leave its
/// branch, or its tree. Nothing is removed, and a branch is never reset:
/// - no folder at the path, the run's branch there: a tree checks the branch out as it is;
/// - a folder at the path: only the run's whole worktree is adopted. It is the root of a
///   worktree of this repository (the same git common dir), with the run's branch checked
///   out, and git does not lock it (a lock that stays marks an add that did not end).
/// Anything else (a plain folder, a worktree of another branch or repository, a partial add,
/// a refused add) fails the start and stays as it is. False: the outcome says why.
fn leftover_adopt(job: *Job) std.process.RunError!bool {
    var fixed: std.heap.FixedBufferAllocator = .init(job.memory);
    const scratch = fixed.allocator();
    var ref_buffer: ["refs/heads/".len + BRANCH_PREFIX.len + ID_MAX]u8 = undefined;
    const ref = std.mem.print(&ref_buffer, "refs/heads/{s}", .{job.branch}) catch unreachable;
    if (!try folder_used(job.io, job.path)) {
        switch (try git_run(
            job.io,
            scratch,
            job.root,
            &.{ "rev-parse", "--verify", "-q", ref },
            OUTPUT_MAX,
        )) {
            .succeeded => {},
            // No branch of the run: the add's failure stands.
            .failed => return false,
        }
        fixed.reset();
        return switch (try git_run(
            job.io,
            scratch,
            job.root,
            &.{ "worktree", "add", job.path, job.branch },
            OUTPUT_MAX,
        )) {
            .succeeded => blk: {
                job.created_worktree = true;
                break :blk true;
            },
            .failed => |stderr| refuse(
                job,
                "git worktree add of the branch {s} failed: {s}",
                .{ job.branch, first_line(stderr) },
            ),
        };
    }
    const listed = switch (try git_run(
        job.io,
        scratch,
        job.root,
        &.{ "worktree", "list", "--porcelain" },
        LIST_OUTPUT_MAX,
    )) {
        .succeeded => |stdout| worktree_find(stdout, job.path, ref),
        .failed => |stderr| return refuse(
            job,
            "git worktree list failed: {s}",
            .{first_line(stderr)},
        ),
    };
    if (!listed.found) return refuse(
        job,
        "the worktree path {s} exists and is not a worktree of this run",
        .{job.path},
    );
    if (listed.locked) return refuse(
        job,
        "the worktree {s} is from an add that did not end",
        .{job.path},
    );
    if (listed.branch != .run) return refuse(
        job,
        "the worktree {s} is not on the branch {s}",
        .{ job.path, job.branch },
    );
    fixed.reset();
    // Both outputs stay in `scratch`: no reset between the two reads.
    const tree = switch (try git_run(
        job.io,
        scratch,
        job.path,
        &.{ "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir" },
        OUTPUT_MAX,
    )) {
        .succeeded => |stdout| stdout,
        .failed => |stderr| return refuse(
            job,
            "git rev-parse failed in the worktree {s}: {s}",
            .{ job.path, first_line(stderr) },
        ),
    };
    const own = switch (try git_run(
        job.io,
        scratch,
        job.root,
        &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" },
        OUTPUT_MAX,
    )) {
        .succeeded => |stdout| std.mem.trim(u8, stdout, " \r\n"),
        .failed => |stderr| return refuse(
            job,
            "git rev-parse failed in {s}: {s}",
            .{ job.root, first_line(stderr) },
        ),
    };
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, tree, " \r\n"), '\n');
    const top = std.mem.trimEnd(u8, lines.next() orelse "", "\r");
    const common = std.mem.trimEnd(u8, lines.next() orelse "", "\r");
    if (!same_path(top, job.path) or !same_path(common, own)) return refuse(
        job,
        "the worktree path {s} exists and is not a worktree of this run",
        .{job.path},
    );
    return true;
}

fn refuse(job: *Job, comptime format: []const u8, args: anytype) bool {
    job.outcome = .{ .failed = std.mem.print(
        &job.error_buffer,
        format,
        args,
    ) catch "the worktree path or branch is not the run's own" };
    return false;
}

/// The entry at the run's path in `git worktree list --porcelain`.
const Listed = struct {
    found: bool = false,
    branch: enum { none, run, other } = .none,
    /// git locks a tree while its add runs: a lock that stays means the add did not end.
    locked: bool = false,
};

fn worktree_find(list: []const u8, path: []const u8, ref: []const u8) Listed {
    var listed: Listed = .{};
    var at_path = false;
    var lines = std.mem.splitScalar(u8, list, '\n');
    var count: u32 = 0;
    while (lines.next()) |raw| : (count += 1) {
        if (count >= LIST_LINES_MAX) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "worktree ")) {
            at_path = same_path(line["worktree ".len..], path);
            if (at_path) listed.found = true;
        } else if (!at_path) {
            continue;
        } else if (std.mem.startsWith(u8, line, "branch ")) {
            listed.branch = if (std.mem.eql(u8, line["branch ".len..], ref)) .run else .other;
        } else if (std.mem.eql(u8, line, "locked") or std.mem.startsWith(u8, line, "locked ")) {
            listed.locked = true;
        }
    }
    return listed;
}

/// Paths equal byte for byte, where `/` and `\` are one separator: git lists Windows paths
/// with `/`.
fn same_path(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x == y) continue;
        const both_separators = (x == '/' or x == '\\') and (y == '/' or y == '\\');
        if (!both_separators) return false;
    }
    return true;
}

/// The path holds a file, or a folder with an entry. An empty folder does not stop git. The
/// host's stop is not an answer: it goes back to the caller.
fn folder_used(io: Io, path: []const u8) Io.Cancelable!bool {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        error.Canceled => |canceled| return canceled,
        // A file, or a folder that cannot be read: not the run's to touch.
        else => return true,
    };
    defer dir.close(io);
    var entries = dir.iterate();
    const first = entries.next(io) catch |err| switch (err) {
        error.Canceled => |canceled| return canceled,
        else => return true,
    };
    return first != null;
}

/// Copies the paths of both lists from the project into the new tree. The repository list is
/// read first; a line in both is copied once. Each line is a glob relative to the project
/// root (`*`, `?`, `[...]` inside one segment); blank lines and `#` lines are skipped. Only
/// paths that exist in the project and are absent in the tree are copied; a folder is copied
/// whole. A miss or a failed copy goes in the notice, never in an error: the run starts anyway.
fn include_copy(job: *Job) void {
    var fixed: std.heap.FixedBufferAllocator = .init(job.memory);
    const scratch = fixed.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    var dropped = false;
    const repo_list = std.fs.path.join(scratch, &.{ job.root, INCLUDE_FILE }) catch return;
    collect(job.io, scratch, repo_list, &lines, &dropped);
    collect(job.io, scratch, job.private_list, &lines, &dropped);
    if (lines.items.len == 0) return;
    var skipped: std.ArrayList([]const u8) = .empty;
    var failed: std.ArrayList([]const u8) = .empty;
    const cwd = Io.Dir.cwd();
    for (lines.items) |line| {
        var matches: std.ArrayList([]const u8) = .empty;
        if (!inside(line)) {
            // A path that leaves the project would also leave the tree: it is not copied.
            list_add(scratch, &skipped, line);
            continue;
        }
        expand(job.io, scratch, job.root, line, &matches);
        if (matches.items.len == 0) {
            list_add(scratch, &skipped, line);
            continue;
        }
        for (matches.items) |relative| {
            const target = std.fs.path.join(scratch, &.{ job.path, relative }) catch continue;
            if (cwd.access(job.io, target, .{})) |_| continue else |_| {}
            const source = std.fs.path.join(scratch, &.{ job.root, relative }) catch continue;
            if (cwd.access(job.io, source, .{})) |_| {} else |_| {
                list_add(scratch, &skipped, relative);
                continue;
            }
            copy_path(job.io, scratch, source, target) catch |err| {
                const entry = scratch.print("{s}: {t}", .{ relative, err }) catch relative;
                list_add(scratch, &failed, entry);
            };
        }
    }
    var notice: Io.Writer = .fixed(&job.notice_buffer);
    if (skipped.items.len > 0) list_write(&notice, "skipped missing inputs: ", skipped.items);
    if (failed.items.len > 0) {
        if (skipped.items.len > 0) notice_write(&notice, "; ");
        list_write(&notice, "copy failed: ", failed.items);
    }
    if (dropped) {
        if (notice.end != 0) notice_write(&notice, "; ");
        notice_write(&notice, std.fmt.comptimePrint(
            "more than {d} lines: the rest was not read",
            .{LINES_MAX},
        ));
    }
    job.notice = notice.buffered();
}

/// Adds `item` to a notice list in the job memory. Past that memory the notice lists what fit.
fn list_add(scratch: std.mem.Allocator, list: *std.ArrayList([]const u8), item: []const u8) void {
    list.append(scratch, item) catch |err| switch (err) {
        error.OutOfMemory => {},
    };
}

/// Writes `text` to the notice. Past `NOTICE_MAX` the notice is cut.
fn notice_write(notice: *Io.Writer, text: []const u8) void {
    notice.writeAll(text) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

/// Adds the lines of the list at `path` that `lines` does not have yet. A missing file adds
/// nothing; past LINES_MAX `dropped` is set.
fn collect(
    io: Io,
    scratch: std.mem.Allocator,
    path: []const u8,
    lines: *std.ArrayList([]const u8),
    dropped: *bool,
) void {
    if (path.len == 0) return;
    const data = Io.Dir.cwd().readFileAlloc(
        io,
        path,
        scratch,
        .limited(LIST_BYTES_MAX),
    ) catch return;
    var it = std.mem.splitScalar(u8, data, '\n');
    next: while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        for (lines.items) |seen| {
            if (std.mem.eql(u8, seen, line)) continue :next;
        }
        if (lines.items.len >= LINES_MAX) {
            dropped.* = true;
            return;
        }
        lines.append(scratch, line) catch return;
    }
}

fn list_write(notice: *Io.Writer, head: []const u8, items: []const []const u8) void {
    notice.writeAll(head) catch return;
    for (items, 0..) |item, i| {
        if (i > 0) notice.writeAll(", ") catch return;
        notice.writeAll(item) catch return;
    }
}

fn has_meta(text: []const u8) bool {
    return std.mem.findAny(u8, text, "*?[") != null;
}

/// The paths under `root` that `pattern` names, relative to `root`. A pattern with no
/// wildcard names itself, present or not; a glob names only what exists.
fn expand(
    io: Io,
    scratch: std.mem.Allocator,
    root: []const u8,
    pattern: []const u8,
    matches: *std.ArrayList([]const u8),
) void {
    if (!has_meta(pattern)) {
        list_add(scratch, matches, pattern);
        return;
    }
    const cwd = Io.Dir.cwd();
    var current: std.ArrayList([]const u8) = .empty;
    current.append(scratch, "") catch return;
    var segments = std.mem.tokenizeAny(u8, pattern, "/\\");
    while (segments.next()) |segment| {
        var next: std.ArrayList([]const u8) = .empty;
        for (current.items) |prefix| {
            if (!has_meta(segment)) {
                const candidate = std.fs.path.join(scratch, &.{ prefix, segment }) catch return;
                const full = std.fs.path.join(scratch, &.{ root, candidate }) catch return;
                if (cwd.access(io, full, .{})) |_| {
                    if (next.items.len < MATCHES_MAX) next.append(scratch, candidate) catch return;
                } else |_| {}
                continue;
            }
            const folder = std.fs.path.join(scratch, &.{ root, prefix }) catch return;
            var dir = cwd.openDir(io, folder, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            // A folder that fails part way gives the matches read before the failure.
            while (it.next(io) catch null) |entry| {
                if (!segment_match(segment, entry.name)) continue;
                if (next.items.len >= MATCHES_MAX) break;
                const candidate = std.fs.path.join(scratch, &.{ prefix, entry.name }) catch return;
                next.append(scratch, candidate) catch return;
            }
        }
        current = next;
        if (current.items.len == 0) return;
    }
    matches.* = current;
}

/// One path segment against a glob segment: `*` any run of bytes, `?` one byte, `[...]` one
/// byte of a set (`a-z` ranges, `^` or `!` negates). One backtrack point for `*`.
fn segment_match(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star_p: ?usize = null;
    var star_n: usize = 0;
    while (n < name.len) {
        if (p < pattern.len) {
            switch (pattern[p]) {
                '*' => {
                    star_p = p;
                    star_n = n;
                    p += 1;
                    continue;
                },
                '?' => {
                    p += 1;
                    n += 1;
                    continue;
                },
                '[' => if (class_match(pattern[p..], name[n])) |len| {
                    p += len;
                    n += 1;
                    continue;
                },
                else => if (pattern[p] == name[n]) {
                    p += 1;
                    n += 1;
                    continue;
                },
            }
        }
        if (star_p) |at| {
            star_n += 1;
            n = star_n;
            p = at + 1;
            continue;
        }
        return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// The length of the set at the start of `pattern` when `c` is in it; null when it is not,
/// or when the set has no `]`.
fn class_match(pattern: []const u8, c: u8) ?usize {
    var i: usize = 1;
    const negate = i < pattern.len and (pattern[i] == '^' or pattern[i] == '!');
    if (negate) i += 1;
    var hit = false;
    var first = true;
    while (i < pattern.len) {
        if (pattern[i] == ']' and !first) return if (hit != negate) i + 1 else null;
        first = false;
        if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
            if (pattern[i] <= c and c <= pattern[i + 2]) hit = true;
            i += 3;
        } else {
            if (pattern[i] == c) hit = true;
            i += 1;
        }
    }
    return null;
}

const CopyError = Io.Dir.CreateDirPathError || Io.Dir.StatFileError || Io.Dir.CopyFileError ||
    Io.Dir.OpenError || std.mem.Allocator.Error || error{TooManyEntries};

/// Copies a file, or a folder with all it holds, to `target`, which does not exist yet.
fn copy_path(
    io: Io,
    scratch: std.mem.Allocator,
    source: []const u8,
    target: []const u8,
) CopyError!void {
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(target)) |folder| try cwd.createDirPath(io, folder);
    const stat = try cwd.statFile(io, source, .{});
    if (stat.kind != .directory) return cwd.copyFile(source, cwd, target, io, .{});
    var from = try cwd.openDir(io, source, .{ .iterate = true });
    defer from.close(io);
    try cwd.createDirPath(io, target);
    var to = try cwd.openDir(io, target, .{});
    defer to.close(io);
    var walker = try from.walk(scratch);
    defer walker.deinit(io);
    var count: u32 = 0;
    while (try walker.next(io)) |entry| {
        count += 1;
        if (count > TREE_ENTRIES_MAX) return error.TooManyEntries;
        switch (entry.kind) {
            .directory => try to.createDirPath(io, entry.path),
            .file => try entry.dir.copyFile(entry.basename, to, entry.path, io, .{}),
            else => {},
        }
    }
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

    fn submit(context: *anyopaque, job: Pool.Job) error{ QueueFull, Stopping }!void {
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

/// Runs each job in a task whose cancelation came before the job started, as the host's stop
/// cancels a running pool job, and keeps its token for the test to finish.
const CancelExecutor = struct {
    tokens: [PREP_MAX]Token = undefined,
    count: usize = 0,

    fn executor(cancel_executor: *CancelExecutor) Executor {
        return .{ .context = cancel_executor, .submit_fn = submit };
    }

    fn submit(context: *anyopaque, job: Pool.Job) error{ QueueFull, Stopping }!void {
        const self: *CancelExecutor = @ptrCast(@alignCast(context));
        if (self.count >= self.tokens.len) return error.QueueFull;
        var task = testing.io.concurrent(run_canceled, .{job}) catch return error.QueueFull;
        task.cancel(testing.io);
        self.tokens[self.count] = job.token;
        self.count += 1;
    }

    fn run_canceled(job: Pool.Job) void {
        // Never set: only the cancelation ends the wait.
        var never: Io.Event = .unset;
        never.wait(testing.io) catch |err| switch (err) {
            // Armed again: the job's next cancelation point sees the stop.
            error.Canceled => testing.io.recancel(),
        };
        job.run(job.context);
    }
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
    if (!result.term.eql(.success)) return error.GitFailed;
}

/// A run that needs a tree, its strings owned by the testing allocator (admit takes them).
fn owned(id: []const u8) !Run {
    const run: Run = .{ .id = id, .parent = "sup:s1", .task = "t", .worktree = true };
    return run.clone(testing.allocator);
}

const Launches = struct {
    threadlocal var count: usize = 0;

    fn spawn(
        context: ?*anyopaque,
        options: std.process.SpawnOptions,
    ) std.process.SpawnError!std.process.Child {
        count += 1;
        return testing.io.vtable.processSpawn(context, options);
    }
};
const Checkout = enum { linked, packed_tag };

const LayoutReceiver = struct {
    const Coordination = @import("../runner/coordination.zig");
    const requests = @import("requests.zig");
    const catalog_module = @import("../codemode/catalog.zig");
    const Allocator = std.mem.Allocator;

    coordination: Coordination,
    harness: Harness,

    // Replace the transport, not the receiver or the scheduler that launches preparation.
    fn request(
        context: *anyopaque,
        _: Allocator,
        req: requests.Request,
    ) @import("tools.zig").RequestError!requests.Reply {
        const coordination: *Coordination = @ptrCast(@alignCast(context));
        const receiver: *LayoutReceiver = @fieldParentPtr("coordination", coordination);
        const run = req.run orelse return error.NoReply;
        _ = try receiver.harness.scheduler.start(try run.clone(testing.allocator));
        return .{ .ok = true, .id = run.id };
    }

    const Empty = struct {
        fn list(_: *anyopaque) []const catalog_module.Tool {
            return &.{};
        }
        fn start(
            _: *anyopaque,
            _: []const u8,
            _: []const u8,
            _: catalog_module.StartOptions,
            _: *const std.atomic.Value(bool),
        ) catalog_module.StartError!catalog_module.CallId {
            return error.UnknownTool;
        }
        fn wait(
            _: *anyopaque,
            _: catalog_module.CallId,
            _: Allocator,
        ) error{OutOfMemory}!catalog_module.Result {
            unreachable;
        }
    };
};

fn expect_single_add(layout: Checkout) !void {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try test_repository(io, root, tmp.dir);
    const linked = try std.fs.path.join(testing.allocator, &.{ root, "linked" });
    defer testing.allocator.free(linked);
    switch (layout) {
        .linked => try git(io, root, &.{ "worktree", "add", "-b", "topic", linked }),
        .packed_tag => {
            try git(io, root, &.{ "branch", "-M", "topic" });
            try git(io, root, &.{ "tag", "topic-old" });
            try git(io, root, &.{ "pack-refs", "--all" });
        },
    }
    var counted = io.vtable.*;
    counted.processSpawn = Launches.spawn;
    const cwd = if (layout == .linked) linked else root;
    var receiver: LayoutReceiver = undefined;
    const h = &receiver.harness;
    try h.init(cwd);
    defer h.deinit();
    h.prep.io = .{ .userdata = io.userdata, .vtable = &counted };
    const coordination = &receiver.coordination;
    try coordination.open(testing.allocator, io, h.fake_clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{ .id = "sup:test", .session = "test", .cwd = cwd },
    });
    defer coordination.deinit();
    coordination.coordinator.control.request_fn = LayoutReceiver.request;
    const Empty = LayoutReceiver.Empty;
    const catalog = try coordination.catalog(.{
        .context = &receiver,
        .vtable = &.{ .list = Empty.list, .start = Empty.start, .wait = Empty.wait },
    });
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const stop: std.atomic.Value(bool) = .init(false);
    Launches.count = 0;
    const result = try @import("../codemode/codemode.zig").run(
        testing.allocator,
        memory.allocator(),
        catalog,
        @import("start_verbs.zig").PRELUDE ++
            "return subagent.code{task='t', accept={'ok'}, query_skip='known'}",
        .{ .stop = &stop, .coordination = coordination.helpers() },
    );
    try testing.expect(!result.failed);
    try testing.expectEqual(1, h.scheduler.actor.entries.items.len);
    try testing.expectEqual(1, Launches.count);
    try h.prep.finish(&h.scheduler, h.inline_executor.tokens[0]);
    try testing.expectEqualStrings("topic", h.scheduler.actor.get(0).wt_base);
}

test "subagents prep: linked checkout launches one Git command" {
    try expect_single_add(.linked);
}

test "subagents prep: unrelated packed tag launches one Git command" {
    try expect_single_add(.packed_tag);
}

test "subagents prep: git worktree add runs off the request path, then the run takes a slot" {
    var counted = testing.io.vtable.*;
    counted.processSpawn = Launches.spawn;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &counted };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try git(io, root, &.{ "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = "old" });
    try git(io, root, &.{ "add", "tracked.txt" });
    try git(
        io,
        root,
        &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "init" },
    );
    try git(io, root, &.{ "branch", "-M", "topic" });
    const state_root = try std.fs.path.join(testing.allocator, &.{ root, "state" });
    defer testing.allocator.free(state_root);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var inline_executor: InlineExecutor = .{};
    var prep: Prep = try .init(
        testing.allocator,
        io,
        inline_executor.executor(),
        root,
        state_root,
        500,
    );
    defer prep.deinit();
    var context: u8 = 0;
    var scheduler: Scheduler = .init(testing.allocator, t.db, fake_clock.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = prep.preparer(),
    });
    defer scheduler.deinit();

    Launches.count = 0;
    const a = try scheduler.start(try owned("yw_a"));
    try testing.expectEqual(1, Launches.count);
    // The start returned with the run queued; git ran on the executor.
    try testing.expectEqual(run_module.State.queued, scheduler.actor.get(a).state);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);
    try testing.expect(prep.owns(inline_executor.tokens[0]));
    try prep.finish(&scheduler, inline_executor.tokens[0]);
    const run = scheduler.actor.get(a);
    try testing.expectEqual(run_module.State.running, run.state);
    try testing.expectEqualStrings("topic", run.wt_base);
    try testing.expectEqualStrings("ymir/yw_a", run.wt_branch);
    try testing.expect(std.mem.endsWith(u8, run.wt_path, ".ymir/local/worktrees/yw_a"));
    _ = try Io.Dir.cwd().statFile(io, run.wt_path, .{});
    // The tree's own state folder is ignored: its logs and spill files are no change.
    var ignore_buffer: [16]u8 = undefined;
    const ignore_path = try std.fs.path.join(
        testing.allocator,
        &.{ run.wt_path, ".ymir", "local", ".gitignore" },
    );
    defer testing.allocator.free(ignore_path);
    const ignore = try Io.Dir.cwd().readFile(io, ignore_path, &ignore_buffer);
    try testing.expectEqualStrings("*\n", ignore);

    // A branch name that git does not take: git refuses, no leftover explains it, and the
    // run fails with the cause `start`.
    const b = try scheduler.start(try owned("yw..b"));
    try prep.finish(&scheduler, inline_executor.tokens[1]);
    try testing.expectEqual(run_module.State.failed, scheduler.actor.get(b).state);
    try testing.expectEqual(run_module.EndCause.start, scheduler.actor.get(b).cause);
    try testing.expect(std.mem.startsWith(
        u8,
        scheduler.actor.get(b).@"error",
        "git worktree add failed",
    ));

    // The two worktree-include lists: the repository one, then the private one under the
    // state root. Files git does not track go into the new tree; misses go in the notice,
    // and the run starts anyway.
    try tmp.dir.createDirPath(io, "conf");
    try tmp.dir.createDirPath(io, "cache/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "local.env", .data = "KEY=1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/dev.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/prod.json", .data = "[]" });
    try tmp.dir.writeFile(io, .{ .sub_path = "conf/notes.txt", .data = "n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/deep/blob", .data = "b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "private.env", .data = "P=1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = "new" });
    try tmp.dir.writeFile(io, .{ .sub_path = INCLUDE_FILE, .data = "local.env\nconf/*.json\n" ++
        "missing.txt\n# a comment\n\nnomatch/*.x\ntracked.txt\ncache\n../outside.txt\n" });
    const named = try private_list_path(testing.allocator, "/state", "/Users/a/proj");
    defer testing.allocator.free(named);
    try testing.expectEqualStrings("/state/projects/--Users-a-proj--/worktree-include", named);
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(prep.private_list).?);
    try Io.Dir.cwd().writeFile(
        io,
        .{ .sub_path = prep.private_list, .data = "private.env\nmissing.txt\n" },
    );
    try git(io, root, &.{ "tag", "topic" });
    Launches.count = 0;
    const d = try scheduler.start(try owned("yw_d"));
    try testing.expectEqual(2, Launches.count);
    try prep.finish(&scheduler, inline_executor.tokens[2]);
    const copied = scheduler.actor.get(d);
    try testing.expectEqualStrings("heads/topic", copied.wt_base);
    try testing.expectEqual(run_module.State.running, copied.state);
    var read_buffer: [64]u8 = undefined;
    var tree = try Io.Dir.cwd().openDir(io, copied.wt_path, .{});
    defer tree.close(io);
    // A literal line of the repository list.
    try testing.expectEqualStrings("KEY=1", try tree.readFile(io, "local.env", &read_buffer));
    // A glob line: each match, and nothing it does not match.
    try testing.expectEqualStrings("{}", try tree.readFile(io, "conf/dev.json", &read_buffer));
    try testing.expectEqualStrings("[]", try tree.readFile(io, "conf/prod.json", &read_buffer));
    try testing.expectError(error.FileNotFound, tree.readFile(io, "conf/notes.txt", &read_buffer));
    // A line of the private list.
    try testing.expectEqualStrings("P=1", try tree.readFile(io, "private.env", &read_buffer));
    // A folder is copied whole.
    try testing.expectEqualStrings("b", try tree.readFile(io, "cache/deep/blob", &read_buffer));
    // A path the tree has already stays as it is.
    try testing.expectEqualStrings("old", try tree.readFile(io, "tracked.txt", &read_buffer));
    // The notice: missing.txt is in both lists and shows once; a glob with no match and a
    // path outside the project are skipped too.
    try testing.expectEqualStrings(
        "skipped missing inputs: missing.txt, nomatch/*.x, ../outside.txt",
        copied.wt_notice,
    );

    // A full executor: the run waits and starts when a job is free again.
    inline_executor.full = true;
    const c = try scheduler.start(try owned("yw_c"));
    try testing.expectEqual(@as(usize, 1), prep.waiting.items.len);
    inline_executor.full = false;
    prep.retry(&scheduler);
    try prep.finish(&scheduler, inline_executor.tokens[3]);
    try testing.expectEqual(run_module.State.running, scheduler.actor.get(c).state);
}

test "subagents prep: a stop that cancels git worktree add keeps the run queued with no failure" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try git(io, root, &.{ "init", "-q" });
    try git(io, root, &.{
        "-c",
        "user.email=t@t",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "--allow-empty",
        "-m",
        "init",
    });

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var cancel_executor: CancelExecutor = .{};
    var prep: Prep = try .init(testing.allocator, io, cancel_executor.executor(), root, "", 500);
    defer prep.deinit();
    var context: u8 = 0;
    var scheduler: Scheduler = .init(testing.allocator, t.db, fake_clock.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = prep.preparer(),
    });
    defer scheduler.deinit();

    const a = try scheduler.start(try owned("yw_a"));
    try testing.expectEqual(@as(usize, 1), cancel_executor.count);
    try prep.finish(&scheduler, cancel_executor.tokens[0]);
    // Not a failure of the run: it stays queued with no tree, and the next host prepares it.
    const run = scheduler.actor.get(a);
    try testing.expectEqual(run_module.State.queued, run.state);
    try testing.expectEqualStrings("", run.@"error");
    try testing.expectEqualStrings("", run.wt_path);
    try testing.expectEqual(@as(usize, 1), prep.waiting.items.len);
}
/// A repository with one commit of `tracked.txt` ("old") at `root`.
fn test_repository(io: Io, root: []const u8, dir: Io.Dir) !void {
    try git(io, root, &.{ "init", "-q" });
    try dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = "old" });
    try git(io, root, &.{ "add", "tracked.txt" });
    try git(io, root, &.{
        "-c",
        "user.email=t@t",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        "init",
    });
}

/// A scheduler with a `Prep` on an inline executor, for the project at `root`.
const Harness = struct {
    t: db_module.TestDb,
    fake_clock: clock_module.FakeClock,
    inline_executor: InlineExecutor,
    prep: Prep,
    context: u8,
    scheduler: Scheduler,

    /// In place: the scheduler keeps pointers into the harness.
    fn init(h: *Harness, root: []const u8) !void {
        h.t = try db_module.TestDb.init();
        errdefer h.t.deinit();
        h.fake_clock = .{ .wall = 1_000 };
        h.inline_executor = .{};
        h.prep = try .init(
            testing.allocator,
            testing.io,
            h.inline_executor.executor(),
            root,
            "",
            500,
        );
        h.context = 0;
        h.scheduler = .init(testing.allocator, h.t.db, h.fake_clock.clock(), .{
            .runners = .{ .context = &h.context, .vtable = &.{
                .spawn = NoRunners.spawn,
                .kill = NoRunners.kill,
            } },
            .preparer = h.prep.preparer(),
        });
    }

    fn deinit(h: *Harness) void {
        h.scheduler.deinit();
        h.prep.deinit();
        h.t.deinit();
    }

    /// Starts run `id` and finishes its prepare.
    fn prepare(h: *Harness, id: []const u8) !Run {
        const index = try h.scheduler.start(try owned(id));
        try h.prep.finish(&h.scheduler, h.inline_executor.tokens[h.inline_executor.count - 1]);
        return h.scheduler.actor.get(index).*;
    }
};

test "subagents retained restore: the saved intent and owner bracket Git add and unlock" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try retained_restore_fixture(.restore);
}

test "subagents retained restore K08: an unowned replacement is preserved and refused" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try retained_restore_fixture(.replacement);
}

test "subagents retained restore K12: a failed intent save prevents Git add" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try retained_restore_fixture(.refuse_intent);
}

test "subagents retained restore K19: a failed owner save leaves the restore locked" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try retained_restore_fixture(.refuse_owner);
}

test "subagents retained restore K22: a refused Git unlock keeps the restore pending" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    // skip: root ignores chmod 0o000 permissions.
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    try retained_restore_fixture(.blocked_unlock);
}

test "subagents retained restore K23: an unreadable lock keeps the restore pending" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    // skip: root ignores chmod 0o000 permissions.
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    try retained_restore_fixture(.unreadable_lock);
}

test "subagents retained restore K24: a failed completion save prevents spawn" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try retained_restore_fixture(.refuse_completion);
}

test "subagents retained restore: exact early refusals preserve source" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    for ([_]RestoreCase{
        .incomplete,       .changed_ref,     .interrupted_branch, .relative_path, .aliased_parent,
        .unknown_checkout, .unknown_absence, .absent_branch,      .listed_path,   .busy_branch,
        .dirty_restore,    .lock_link,       .foreign_lock,       .replaced_lock, .changed_lock,
    }) |scenario| try retained_restore_fixture(scenario);
}

const RestoreCase = enum {
    restore,
    incomplete,
    changed_ref,
    interrupted_branch,
    relative_path,
    aliased_parent,
    unknown_checkout,
    replacement,
    unknown_absence,
    absent_branch,
    listed_path,
    refuse_intent,
    busy_branch,
    dirty_restore,
    lock_link,
    foreign_lock,
    refuse_owner,
    replaced_lock,
    changed_lock,
    blocked_unlock,
    unreadable_lock,
    refuse_completion,

    fn expected(scenario: RestoreCase) ?[]const u8 {
        const prefix = "could not recreate requested worktree: ";
        return switch (scenario) {
            .restore, .replacement, .refuse_intent, .refuse_owner, .refuse_completion => null,
            .incomplete => "retained source identity is incomplete",
            .changed_ref => "retained source ref is missing or changed",
            .interrupted_branch => "retained source branch is missing or changed; no replacement was adopted",
            .relative_path => prefix ++ "source path is not absolute",
            .aliased_parent => prefix ++ "parent identity changed",
            .unknown_checkout => prefix ++ "existing path has uncertain repository identity",
            .unknown_absence => prefix ++ "path absence is uncertain",
            .absent_branch => prefix ++ "retained source branch is missing or changed; no replacement was adopted",
            .listed_path => prefix ++ "registry absence is uncertain",
            .busy_branch => prefix ++ "Git refused restoration; partial artifacts remain held",
            .dirty_restore => prefix ++ "interrupted restore source changed or checkout is incomplete; preserved it",
            .lock_link => prefix ++ "restore lock identity is uncertain",
            .foreign_lock => prefix ++ "interrupted restore identity is not proven",
            .replaced_lock => prefix ++ "restore lock is not regular owned metadata",
            .changed_lock => prefix ++ "foreign worktree lock remains held",
            .blocked_unlock => prefix ++ "restore lock could not be released",
            .unreadable_lock => prefix ++ "restore lock state is uncertain",
        };
    }
};

fn retained_restore_fixture(scenario: RestoreCase) !void {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try test_repository(io, root, tmp.dir);
    const branch = "ymir/yw_restore";
    const relative = TREES_DIR ++ "/yw_restore";
    const path = try std.fs.path.join(arena, &.{ root, relative });
    const repo = try std.fs.path.join(arena, &.{ root, ".git" });
    const ref = "refs/ymir/retained/yw_restore/1";
    try git(io, root, &.{ "worktree", "add", "-b", branch, path });
    const result = try git_run(io, arena, path, &.{ "rev-parse", "HEAD" }, OUTPUT_MAX);
    const tip = std.mem.trimEnd(u8, result.succeeded, "\r\n");
    try git(io, root, &.{ "update-ref", ref, tip });
    try git(io, root, &.{ "worktree", "remove", path });
    const interrupted = switch (scenario) {
        .interrupted_branch, .dirty_restore, .lock_link, .foreign_lock => true,
        else => false,
    };
    if (interrupted) try git(io, root, &.{ "worktree", "add", "--lock", "--reason", "other owner", path, branch });
    if (scenario == .replacement) try git(io, root, &.{ "worktree", "add", path, branch });
    if (scenario == .unknown_checkout) try tmp.dir.createDirPath(io, relative);
    if (scenario == .replacement or scenario == .unknown_checkout or scenario == .dirty_restore)
        try tmp.dir.writeFile(io, .{ .sub_path = relative ++ "/leave.txt", .data = "keep" });
    if (scenario == .lock_link) try replace_restore_lock(tmp.dir, arena, path, true);
    var saved_path: []const u8 = path;
    switch (scenario) {
        .relative_path => saved_path = relative,
        .aliased_parent => {
            try tmp.dir.symLink(io, TREES_DIR, "alias", .{ .is_directory = true });
            saved_path = try std.fs.path.join(arena, &.{ root, "alias", "yw_restore" });
        },
        .unknown_absence => {
            try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = "keep" });
            saved_path = try std.fs.path.join(arena, &.{ root, "plain", "yw_restore" });
        },
        .changed_ref => try git(io, root, &.{ "update-ref", "-d", ref }),
        .listed_path => {
            try git(io, root, &.{ "worktree", "add", path, branch });
            try tmp.dir.rename(relative, tmp.dir, "held", io);
        },
        .busy_branch => try git(io, root, &.{ "worktree", "add", "elsewhere", branch }),
        else => {},
    }
    const project_db = try arena.printSentinel("{s}/project.db", .{root}, 0);
    const planner_db = try arena.printSentinel("{s}/planner.db", .{root}, 0);
    const Coordination = @import("../runner/coordination.zig");
    var clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var receiver: Coordination = undefined;
    try receiver.open(testing.allocator, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .caller = .{ .id = "sup:s1", .session = "s1", .cwd = root, .policy = "" },
    });
    defer receiver.deinit();
    var h: Harness = undefined;
    try h.init(root);
    defer h.deinit();
    h.scheduler.db = receiver.db;
    const source: Run = .{
        .id = "yw_restore",
        .parent = "sup:s1",
        .state = .done,
        .cleanup = .done,
        .worktree = true,
        .wt_branch = if (scenario == .absent_branch or scenario == .interrupted_branch) "ymir/missing" else branch,
        .wt_ref = ref,
        .wt_tip = if (scenario == .incomplete) "" else tip,
        .wt_repo = repo,
        .wt_saved_path = saved_path,
        .wt_restoring = interrupted,
        .attempts = 1,
        .told = true,
    };
    try db_module.run_put(receiver.db, testing.allocator, &source, "s1", "last answer");
    _ = try h.scheduler.recover();
    try testing.expectEqual(@as(usize, 0), h.inline_executor.count);
    const index = (try h.scheduler.find_for_resume(source.id)).?;
    const owner_saved = "json_extract(NEW.data, '$.wt_path') <> ''";
    const restoring = "json_extract(NEW.data, '$.wt_restoring') = 1";
    const fail_write = switch (scenario) {
        .refuse_intent => restoring ++ " AND NOT (" ++ owner_saved ++ ")",
        .refuse_owner => restoring ++ " AND " ++ owner_saved,
        .refuse_completion => "NOT (" ++ restoring ++ ") AND " ++ owner_saved,
        else => null,
    };
    if (fail_write) |condition| try receiver.db.exec(try arena.printSentinel(
        "CREATE TRIGGER refuse_restore BEFORE UPDATE ON run WHEN NEW.state = 'queued' AND " ++
            "({s}) BEGIN SELECT RAISE(ABORT,'restore write refused'); END",
        .{condition},
        0,
    ));
    try h.scheduler.send(.{ .@"resume" = .{ .run = index, .text = "work again" } });
    try testing.expectEqual(run_module.State.queued, h.scheduler.actor.get(index).state);
    try testing.expectEqual(@as(usize, 1), h.inline_executor.count);
    try finish_refused(&h, h.inline_executor.tokens[0], scenario == .refuse_intent);
    switch (scenario) {
        .incomplete,
        .changed_ref,
        .interrupted_branch,
        .relative_path,
        .aliased_parent,
        .unknown_checkout,
        .unknown_absence,
        .absent_branch,
        .listed_path,
        .dirty_restore,
        .lock_link,
        .foreign_lock,
        => {
            try expect_restore_refusal(&receiver, arena, h.scheduler.actor.get(index), scenario.expected().?);
            try testing.expectEqual(@as(usize, 1), h.inline_executor.count);
            if (interrupted or scenario == .unknown_checkout) {
                const kept = try tmp.dir.statFile(io, relative, .{ .follow_symlinks = false });
                try testing.expectEqual(.directory, kept.kind);
            }
            return;
        },
        .replacement => {
            try expect_restore_refusal(&receiver, arena, h.scheduler.actor.get(index), "could not recreate requested worktree: path exists without matching owner identity; preserved it");
            var buffer: [12]u8 = undefined;
            const bytes = try tmp.dir.readFile(io, relative ++ "/leave.txt", &buffer);
            try testing.expectEqualStrings("keep", bytes);
            return;
        },
        .refuse_intent => {
            try expect_restore_refusal(&receiver, arena, h.scheduler.actor.get(index), "could not recreate requested worktree: restoration intent could not be saved");
            const failed = try restore_row(receiver.db, arena, source.id);
            try testing.expect(!failed.wt_restoring);
            try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, relative, .{}));
            try testing.expectEqual(@as(usize, 1), h.inline_executor.count);
            return;
        },
        else => {},
    }
    const intent = try restore_row(receiver.db, arena, source.id);
    try testing.expect(intent.wt_restoring);
    try testing.expectEqualStrings("", intent.wt_path);
    try testing.expectEqual(run_module.State.queued, intent.state);
    try testing.expectEqual(@as(usize, 2), h.inline_executor.count);

    if (scenario == .busy_branch) {
        try h.prep.finish(&h.scheduler, h.inline_executor.tokens[1]);
        try expect_restore_refusal(&receiver, arena, h.scheduler.actor.get(index), scenario.expected().?);
        try testing.expect((try restore_row(receiver.db, arena, source.id)).wt_restoring);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, relative, .{}));
        return;
    }
    const locked = try git_run(io, arena, repo, &.{ "worktree", "list", "--porcelain" }, OUTPUT_MAX);
    try testing.expect(std.mem.find(u8, locked.succeeded, "locked ymir restore ") != null);
    if (scenario == .replaced_lock or scenario == .changed_lock)
        try replace_restore_lock(tmp.dir, arena, path, scenario == .replaced_lock);
    const denied = switch (scenario) {
        .blocked_unlock, .unreadable_lock => try deny_lock_operation(tmp.dir, arena, path, scenario),
        else => null,
    };
    defer if (denied) |guard| guard.reset(io);
    try finish_refused(&h, h.inline_executor.tokens[1], scenario == .refuse_owner);
    const owner = try restore_row(receiver.db, arena, source.id);
    if (scenario == .refuse_owner) {
        try expect_restore_refusal(&receiver, arena, h.scheduler.actor.get(index), "could not recreate requested worktree: restored owner identity could not be saved");
        try testing.expect(owner.wt_restoring);
        try testing.expectEqualStrings("", owner.wt_path);
        try testing.expectEqual(@as(usize, 2), h.inline_executor.count);
        const after = try git_run(io, arena, repo, &.{ "worktree", "list", "--porcelain" }, OUTPUT_MAX);
        try testing.expect(std.mem.find(u8, after.succeeded, "locked ymir restore ") != null);
        return;
    }
    try testing.expectEqualStrings(path, owner.wt_path);
    try testing.expect(owner.wt_identity.len != 0);
    try testing.expect(owner.wt_admin_identity.len != 0);
    try testing.expect(owner.wt_restoring);
    try testing.expectEqual(run_module.State.queued, owner.state);
    try testing.expectEqual(@as(usize, 3), h.inline_executor.count);

    if (scenario == .replaced_lock or scenario == .changed_lock or denied != null) {
        try h.prep.finish(&h.scheduler, h.inline_executor.tokens[2]);
        try expect_restore_refusal(&receiver, arena, h.scheduler.actor.get(index), scenario.expected().?);
        try testing.expect((try restore_row(receiver.db, arena, source.id)).wt_restoring);
        try testing.expectEqual(@as(usize, 3), h.inline_executor.count);
        return;
    }
    const unlocked = try git_run(io, arena, repo, &.{ "worktree", "list", "--porcelain" }, OUTPUT_MAX);
    try testing.expect(std.mem.find(u8, unlocked.succeeded, "locked ymir restore ") == null);
    try finish_refused(&h, h.inline_executor.tokens[2], scenario == .refuse_completion);
    const completed = try restore_row(receiver.db, arena, source.id);
    if (scenario == .refuse_completion) {
        try expect_restore_refusal(&receiver, arena, h.scheduler.actor.get(index), "could not recreate requested worktree: restoration completion could not be saved");
        try testing.expect(completed.wt_restoring);
        try testing.expectEqualStrings(path, completed.wt_path);
        try testing.expectEqual(@as(usize, 3), h.inline_executor.count);
        return;
    }
    try testing.expect(!completed.wt_restoring);
    try testing.expectEqual(run_module.State.queued, completed.state);
    try testing.expectEqual(@as(usize, 4), h.inline_executor.count);
    try h.prep.finish(&h.scheduler, h.inline_executor.tokens[3]);
    try testing.expectEqual(run_module.State.running, h.scheduler.actor.get(index).state);
    try testing.expectEqualStrings(tip, h.scheduler.actor.get(index).wt_tip);
}

/// Finishes a prep step. When `refused`, the fixture's trigger refuses the step's row write,
/// which logs one warning (Constraint); the caller asserts the refusal. Errors still reach the
/// test output.
fn finish_refused(h: *Harness, token: Token, refused: bool) Scheduler.Error!void {
    const level = testing.log_level;
    if (refused) testing.log_level = .err;
    defer testing.log_level = level;
    try h.prep.finish(&h.scheduler, token);
}

const PermissionGuard = struct {
    file: Io.File,
    original: Io.File.Permissions,

    fn reset(guard: PermissionGuard, io: Io) void {
        defer guard.file.close(io);
        guard.file.setPermissions(io, guard.original) catch |err|
            std.debug.panic("could not restore fixture permissions: {t}", .{err});
    }
};

fn deny_lock_operation(dir: Io.Dir, arena: std.mem.Allocator, tree: []const u8, scenario: RestoreCase) !PermissionGuard {
    const io = testing.io;
    const admin = try restore_admin(arena, tree);
    const filename = if (scenario == .blocked_unlock) admin else try std.fs.path.join(arena, &.{ admin, "locked" });
    const file = try dir.openFile(io, filename, .{ .follow_symlinks = false });
    errdefer file.close(io);
    const original = (try file.stat(io)).permissions;
    try file.setPermissions(io, .fromMode(if (scenario == .blocked_unlock) 0o555 else 0));
    return .{ .file = file, .original = original };
}

fn restore_admin(arena: std.mem.Allocator, tree: []const u8) ![]const u8 {
    const result = try git_run(testing.io, arena, tree, &.{ "rev-parse", "--absolute-git-dir" }, OUTPUT_MAX);
    return std.mem.trimEnd(u8, result.succeeded, "\r\n");
}

fn replace_restore_lock(dir: Io.Dir, arena: std.mem.Allocator, tree: []const u8, link: bool) !void {
    const io = testing.io;
    const admin = try restore_admin(arena, tree);
    const lock = try std.fs.path.join(arena, &.{ admin, "locked" });
    if (link) {
        const foreign = try std.fs.path.join(arena, &.{ admin, "foreign-lock" });
        try dir.writeFile(io, .{ .sub_path = foreign, .data = "other owner" });
        try dir.deleteFile(io, lock);
        try dir.symLink(io, foreign, lock, .{});
    } else {
        try dir.writeFile(io, .{ .sub_path = lock, .data = "other owner" });
    }
}

fn expect_restore_refusal(receiver: *@import("../runner/coordination.zig"), arena: std.mem.Allocator, run: *const Run, why: []const u8) !void {
    try testing.expectEqualStrings(why, run.@"error");
    try testing.expectEqual(run_module.State.failed, run.state);
    const helper = receiver.helpers();
    const stop: std.atomic.Value(bool) = .init(false);
    const notice = try helper.call(
        helper.context,
        arena,
        .wait,
        "{\"mail\":true,\"seconds\":0}",
        &stop,
        null,
    );
    try testing.expect(!notice.failed);
    const line = try arena.print(
        "[ymir_subagent FAILED] **subagent** (runId `yw_restore`, exit 1) " ++
            "(failed: {s}) · cause start",
        .{why},
    );
    // A host notice has no mail head: its first line is the notice.
    var lines = std.mem.splitScalar(u8, notice.text, '\n');
    try testing.expectEqualStrings(line, lines.next().?);
}

fn restore_row(db: db_module.Db, arena: std.mem.Allocator, id: []const u8) !Run {
    var statement = try db.prepare("SELECT data FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    try testing.expect(try statement.step());
    return Run.decode(arena, statement.column_text(0));
}

test "subagents prep: no folder at path with branch present checks out branch as is" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try test_repository(io, root, tmp.dir);
    // yw_b: an ended add left only its branch.
    try git(io, root, &.{ "branch", "ymir/yw_b" });
    // yw_d: the branch has a commit that HEAD does not have.
    try git(io, root, &.{ "checkout", "-q", "-b", "ymir/yw_d" });
    try tmp.dir.writeFile(io, .{ .sub_path = "work.txt", .data = "work" });
    try git(io, root, &.{ "add", "work.txt" });
    try git(io, root, &.{
        "-c",
        "user.email=t@t",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        "work",
    });
    try git(io, root, &.{ "checkout", "-q", "-" });

    var h: Harness = undefined;
    try h.init(root);
    defer h.deinit();
    var buffer: [16]u8 = undefined;
    for ([_][]const u8{ "yw_b", "yw_d" }) |id| {
        const run = try h.prepare(id);
        try testing.expectEqualStrings("", run.@"error");
        try testing.expectEqual(run_module.State.running, run.state);
        var branch_buffer: [16]u8 = undefined;
        try testing.expectEqualStrings(
            try std.mem.print(&branch_buffer, "ymir/{s}", .{id}),
            run.wt_branch,
        );
        var tree = try Io.Dir.cwd().openDir(io, run.wt_path, .{});
        defer tree.close(io);
        try testing.expectEqualStrings("old", try tree.readFile(io, "tracked.txt", &buffer));
        // The branch is not reset: its own commit is in the tree.
        if (std.mem.eql(u8, id, "yw_d")) try testing.expectEqualStrings(
            "work",
            try tree.readFile(io, "work.txt", &buffer),
        );
    }
}

test "subagents prep: folder at path that is run worktree on its branch is adopted" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try test_repository(io, root, tmp.dir);
    // yw_e: the add ended, but the stop came before the run recorded the tree.
    const tree_e = try std.fs.path.join(gpa, &.{ root, TREES_DIR, "yw_e" });
    defer gpa.free(tree_e);
    try git(io, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_e", tree_e, "HEAD" });
    try tmp.dir.writeFile(io, .{ .sub_path = TREES_DIR ++ "/yw_e/note.txt", .data = "note" });

    var h: Harness = undefined;
    try h.init(root);
    defer h.deinit();
    const run = try h.prepare("yw_e");
    try testing.expectEqualStrings("", run.@"error");
    try testing.expectEqual(run_module.State.running, run.state);
    try testing.expectEqualStrings("ymir/yw_e", run.wt_branch);
    try testing.expectEqualStrings(tree_e, run.wt_path);
    // The tree is used as it is, not made again.
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings(
        "note",
        try tmp.dir.readFile(io, TREES_DIR ++ "/yw_e/note.txt", &buffer),
    );
}

test "subagents prep: plain folder, wrong tree, or failed add fails start and keeps state" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try test_repository(io, root, tmp.dir);
    // yw_c: a folder at the run's path that no git worktree made.
    try tmp.dir.createDirPath(io, TREES_DIR ++ "/yw_c");
    try tmp.dir.writeFile(io, .{ .sub_path = TREES_DIR ++ "/yw_c/mine.txt", .data = "mine" });
    // yw_a: an add that did not end: git still locks the tree, half checked out.
    const tree_a = try std.fs.path.join(gpa, &.{ root, TREES_DIR, "yw_a" });
    defer gpa.free(tree_a);
    try git(io, root, &.{ "worktree", "add", "-q", "--lock", "-b", "ymir/yw_a", tree_a, "HEAD" });
    try tmp.dir.deleteFile(io, TREES_DIR ++ "/yw_a/tracked.txt");
    // yw_g: a worktree of another branch at the run's path.
    const tree_g = try std.fs.path.join(gpa, &.{ root, TREES_DIR, "yw_g" });
    defer gpa.free(tree_g);
    try git(io, root, &.{ "worktree", "add", "-q", "-b", "other_g", tree_g, "HEAD" });
    // yw_h: a worktree of another repository at the run's path, on the run's branch name.
    var second = testing.tmpDir(.{});
    defer second.cleanup();
    const second_root = try second.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(second_root);
    try test_repository(io, second_root, second.dir);
    const tree_h = try std.fs.path.join(gpa, &.{ root, TREES_DIR, "yw_h" });
    defer gpa.free(tree_h);
    try git(io, second_root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_h", tree_h, "HEAD" });
    // yw_f: the tree's folder is gone, git's entry and the branch stay: git refuses the add.
    const tree_f = try std.fs.path.join(gpa, &.{ root, TREES_DIR, "yw_f" });
    defer gpa.free(tree_f);
    try git(io, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_f", tree_f, "HEAD" });
    try tmp.dir.deleteTree(io, TREES_DIR ++ "/yw_f");

    var h: Harness = undefined;
    try h.init(root);
    defer h.deinit();
    const Case = struct { id: []const u8, part: []const u8 };
    const cases = [_]Case{
        .{ .id = "yw_c", .part = "exists and is not a worktree of this run" },
        .{ .id = "yw_a", .part = "is from an add that did not end" },
        .{ .id = "yw_g", .part = "is not on the branch ymir/yw_g" },
        .{ .id = "yw_h", .part = "exists and is not a worktree of this run" },
        .{ .id = "yw_f", .part = "git worktree add of the branch ymir/yw_f failed" },
    };
    for (cases) |case| {
        const run = try h.prepare(case.id);
        // No tree: the agent never starts, also not in the project's own checkout.
        try testing.expectEqual(run_module.State.failed, run.state);
        try testing.expectEqual(run_module.EndCause.start, run.cause);
        try testing.expectEqualStrings("", run.wt_path);
        if (std.mem.find(u8, run.@"error", case.part) == null) {
            std.debug.print("{s}: {s}\n", .{ case.id, run.@"error" });
            return error.TestUnexpectedResult;
        }
    }
    // Everything stays as it was.
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings(
        "mine",
        try tmp.dir.readFile(io, TREES_DIR ++ "/yw_c/mine.txt", &buffer),
    );
    _ = try tmp.dir.statFile(io, TREES_DIR ++ "/yw_a/.git", .{});
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io, TREES_DIR ++ "/yw_a/tracked.txt", .{}),
    );
    try git(io, tree_g, &.{ "status", "--porcelain" });
    try git(io, tree_h, &.{ "status", "--porcelain" });
    for ([_][]const u8{ "ymir/yw_a", "other_g", "ymir/yw_f" }) |branch| {
        try git(io, root, &.{ "rev-parse", "--verify", "-q", branch });
    }
    try git(io, second_root, &.{ "rev-parse", "--verify", "-q", "ymir/yw_h" });
}

/// `testing.io`, except that each folder open ends as the host's stop ends it.
const CanceledOpen = struct {
    vtable: Io.VTable,

    fn init() CanceledOpen {
        var vtable = testing.io.vtable.*;
        vtable.dirOpenDir = open_dir;
        return .{ .vtable = vtable };
    }

    fn io(canceled_open: *const CanceledOpen) Io {
        return .{ .userdata = testing.io.userdata, .vtable = &canceled_open.vtable };
    }

    fn open_dir(
        _: ?*anyopaque,
        _: Io.Dir,
        _: []const u8,
        _: Io.Dir.OpenOptions,
    ) Io.Dir.OpenError!Io.Dir {
        return error.Canceled;
    }
};

test "subagents prep: stop while repair reads run folder keeps run queued without failure" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try test_repository(io, root, tmp.dir);
    // A folder at the run's path: git refuses the add, and the repair reads the folder.
    try tmp.dir.createDirPath(io, TREES_DIR ++ "/yw_c");
    try tmp.dir.writeFile(io, .{ .sub_path = TREES_DIR ++ "/yw_c/mine.txt", .data = "mine" });

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var inline_executor: InlineExecutor = .{};
    const canceled_open: CanceledOpen = .init();
    var prep: Prep = try .init(gpa, canceled_open.io(), inline_executor.executor(), root, "", 500);
    defer prep.deinit();
    var context: u8 = 0;
    var scheduler: Scheduler = .init(gpa, t.db, fake_clock.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = prep.preparer(),
    });
    defer scheduler.deinit();

    const c = try scheduler.start(try owned("yw_c"));
    try prep.finish(&scheduler, inline_executor.tokens[0]);
    // Not a failure of the run: it stays queued with no tree, and the next host prepares it.
    const run = scheduler.actor.get(c);
    try testing.expectEqualStrings("", run.@"error");
    try testing.expectEqual(run_module.State.queued, run.state);
    try testing.expectEqual(@as(usize, 1), prep.waiting.items.len);
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings(
        "mine",
        try tmp.dir.readFile(io, TREES_DIR ++ "/yw_c/mine.txt", &buffer),
    );
}

test "subagents prep: a prepare keeps git's link to another worktree whose folder is missing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try test_repository(io, root, tmp.dir);
    // A worktree of the user on a drive that is not mounted now: its folder is missing.
    const other = try std.fs.path.join(gpa, &.{ root, "other" });
    defer gpa.free(other);
    try git(io, root, &.{ "worktree", "add", "-q", "-b", "other", other, "HEAD" });
    try tmp.dir.rename("other", tmp.dir, "away", io);
    // The ended add of yw_b left its branch: the next prepare checks it out.
    try git(io, root, &.{ "branch", "ymir/yw_b" });

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000 };
    var inline_executor: InlineExecutor = .{};
    var prep: Prep = try .init(gpa, io, inline_executor.executor(), root, "", 500);
    defer prep.deinit();
    var context: u8 = 0;
    var scheduler: Scheduler = .init(gpa, t.db, fake_clock.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = prep.preparer(),
    });
    defer scheduler.deinit();

    const b = try scheduler.start(try owned("yw_b"));
    try prep.finish(&scheduler, inline_executor.tokens[0]);
    try testing.expectEqualStrings("", scheduler.actor.get(b).@"error");
    try testing.expectEqual(run_module.State.running, scheduler.actor.get(b).state);
    // The drive is back: git still knows the worktree.
    try tmp.dir.rename("away", tmp.dir, "other", io);
    try git(io, other, &.{ "status", "--porcelain" });
}
