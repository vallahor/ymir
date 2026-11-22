//! The grammar census and the user's grammar installs, off the runner's thread. The census of
//! the project runs once (at the session's open or at the first `x-ymir/grammars/status`); the
//! status requests that come before its end wait for it. One install runs at a time: its thread
//! installs the asked grammars in order, and the runner's loop publishes each step and the end.
//! So a long download or compile holds only its own thread: the loop never waits on it.

const std = @import("std");
const assert = std.debug.assert;
const grammars = @import("../syntax/grammars.zig");
const installer = @import("../syntax/installer.zig");
const census_module = @import("../syntax/census.zig");
const harness_files = @import("../harness/files.zig");
const backends = @import("../search/backends.zig");
const Stop = @import("../search/stop.zig").Stop;
const Wake = @import("agent.zig").Wake;

pub const Census = census_module.Census;

/// The pinned grammars: the most ids one install takes.
pub const DOWNLOADS_MAX = std.enums.values(grammars.Download).len;
/// The status requests that wait for one census; one more is refused as busy.
pub const WAITING_MAX = 8;

const State = enum(u8) { idle, running, ended };

/// Where one grammar of the running install is.
pub const Step = enum(u8) { queued, running, installed, failed };

pub const StartError = error{ OutOfMemory, Busy };

pub const Jobs = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    searcher: ?*backends.Searcher,
    /// Null: every pinned grammar counts as missing and nothing installs.
    store: ?*installer.Store,
    /// The project folder; owned.
    root: []const u8,
    wake: Wake,
    /// Set at `destroy`: the census ends at its next stop check.
    cancel: std.atomic.Value(bool) = .init(false),

    census_state: std.atomic.Value(State) = .init(.idle),
    census_thread: ?std.Thread = null,
    /// The census and its texts; it lives as long as the jobs.
    census_arena: std.heap.ArenaAllocator,
    /// Written by the census thread before `ended`.
    census: census_module.Census = .{ .languages = &.{}, .files = 0, .truncated = false },
    /// The JSON-RPC ids of the status requests that wait for the census; owned by `gpa`.
    waiting: std.ArrayList([]u8) = .empty,

    install_state: std.atomic.Value(State) = .init(.idle),
    install_thread: ?std.Thread = null,
    install_ids: [DOWNLOADS_MAX]grammars.Download = undefined,
    install_count: u8 = 0,
    steps: [DOWNLOADS_MAX]std.atomic.Value(Step) = @splat(.init(.queued)),
    /// A failed step's line, written before its step; it lives as long as the store.
    notes: [DOWNLOADS_MAX][]const u8 = @splat(""),
    /// The step of each grammar the loop published last.
    published: [DOWNLOADS_MAX]Step = @splat(.queued),

    pub fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
        searcher: ?*backends.Searcher,
        store: ?*installer.Store,
        root: []const u8,
        wake: Wake,
    ) error{OutOfMemory}!*Jobs {
        assert(root.len > 0);
        const jobs = try gpa.create(Jobs);
        errdefer gpa.destroy(jobs);
        jobs.* = .{
            .gpa = gpa,
            .io = io,
            .searcher = searcher,
            .store = store,
            .root = try gpa.dupe(u8, root),
            .wake = wake,
            .census_arena = .init(gpa),
        };
        return jobs;
    }

    /// Ends the census, waits for the threads (a running install ends its current step first)
    /// and frees everything.
    pub fn destroy(jobs: *Jobs) void {
        jobs.cancel.store(true, .release);
        if (jobs.census_thread) |thread| thread.join();
        if (jobs.install_thread) |thread| thread.join();
        for (jobs.waiting.items) |id| jobs.gpa.free(id);
        jobs.waiting.deinit(jobs.gpa);
        jobs.census_arena.deinit();
        jobs.gpa.free(jobs.root);
        jobs.gpa.destroy(jobs);
    }

    /// Starts the census when it has not run; error.Busy: no thread starts.
    pub fn start_census(jobs: *Jobs) error{Busy}!void {
        if (jobs.census_state.load(.acquire) != .idle) return;
        jobs.census_state.store(.running, .release);
        jobs.census_thread = std.Thread.spawn(.{}, run_census, .{jobs}) catch {
            jobs.census_state.store(.idle, .release);
            return error.Busy;
        };
    }

    /// The census, when it ended; null: it runs (or has not started).
    pub fn census_of(jobs: *Jobs) ?*census_module.Census {
        if (jobs.census_state.load(.acquire) != .ended) return null;
        if (jobs.census_thread) |thread| {
            thread.join();
            jobs.census_thread = null;
        }
        return &jobs.census;
    }

    /// A status request waits for the census, which starts if it has not.
    pub fn wait_census(jobs: *Jobs, id: []const u8) StartError!void {
        if (jobs.waiting.items.len >= WAITING_MAX) return error.Busy;
        try jobs.start_census();
        try jobs.waiting.ensureUnusedCapacity(jobs.gpa, 1);
        jobs.waiting.appendAssumeCapacity(try jobs.gpa.dupe(u8, id));
    }

    /// The ids of the waiting status requests, once the census ended; the caller replies to
    /// each, then calls `release_waiting`.
    pub fn waiting_ready(jobs: *Jobs) []const []u8 {
        if (jobs.waiting.items.len == 0) return &.{};
        if (jobs.census_of() == null) return &.{};
        return jobs.waiting.items;
    }

    pub fn release_waiting(jobs: *Jobs) void {
        for (jobs.waiting.items) |id| jobs.gpa.free(id);
        jobs.waiting.clearRetainingCapacity();
    }

    fn run_census(jobs: *Jobs) void {
        assert(jobs.census_state.load(.acquire) == .running);
        const search: harness_files.Search = .{
            .searcher = jobs.searcher,
            .stop = .after_ms(jobs.io, &jobs.cancel, census_module.MS_MAX),
        };
        const arena = jobs.census_arena.allocator();
        const taken = census_module.take(arena, jobs.io, search, jobs.root, jobs.store);
        jobs.census = taken catch |err| failed: {
            // A census that did not end offers nothing: no language, and it says so.
            std.log.info("grammar census: {t}", .{err});
            break :failed .{ .languages = &.{}, .files = 0, .truncated = true };
        };
        const wake = jobs.wake;
        jobs.census_state.store(.ended, .release);
        wake.call();
    }

    /// Starts the install of `ids` (pinned grammars, each once). error.Busy: an install runs or
    /// no thread starts.
    pub fn start_install(jobs: *Jobs, ids: []const grammars.Download) error{Busy}!void {
        assert(ids.len >= 1);
        assert(ids.len <= DOWNLOADS_MAX);
        assert(jobs.store != null);
        if (jobs.install_state.load(.acquire) != .idle) return error.Busy;
        @memcpy(jobs.install_ids[0..ids.len], ids);
        jobs.install_count = @intCast(ids.len);
        for (0..ids.len) |index| {
            jobs.steps[index].store(.queued, .release);
            jobs.notes[index] = "";
            jobs.published[index] = .queued;
        }
        jobs.install_state.store(.running, .release);
        jobs.install_thread = std.Thread.spawn(.{}, run_install, .{jobs}) catch {
            jobs.install_state.store(.idle, .release);
            return error.Busy;
        };
    }

    /// An install ran to its end: its thread is joined. The caller reads the steps, then calls
    /// `release_install`.
    pub fn install_ended(jobs: *Jobs) bool {
        if (jobs.install_state.load(.acquire) != .ended) return false;
        if (jobs.install_thread) |thread| {
            thread.join();
            jobs.install_thread = null;
        }
        return true;
    }

    pub fn release_install(jobs: *Jobs) void {
        assert(jobs.install_state.load(.acquire) == .ended);
        assert(jobs.install_thread == null);
        jobs.install_state.store(.idle, .release);
    }

    /// A grammar the install put in the store: the census shows it installed from now on.
    pub fn mark_installed(jobs: *Jobs, name: []const u8) void {
        if (jobs.census_state.load(.acquire) != .ended) return;
        for (jobs.census.languages) |*language| {
            if (std.mem.eql(u8, language.name, name)) language.status = .installed;
        }
    }

    pub fn step_of(jobs: *const Jobs, index: u32) Step {
        assert(index < jobs.install_count);
        return jobs.steps[index].load(.acquire);
    }

    fn run_install(jobs: *Jobs) void {
        assert(jobs.install_state.load(.acquire) == .running);
        const store = jobs.store.?;
        for (jobs.install_ids[0..jobs.install_count], 0..) |download, index| {
            // `destroy` waits: the grammars after the current one stay queued.
            if (jobs.cancel.load(.acquire)) break;
            jobs.steps[index].store(.running, .release);
            jobs.wake.call();
            switch (store.install_now(download)) {
                .installed => jobs.steps[index].store(.installed, .release),
                .failed => |note| {
                    jobs.notes[index] = note;
                    jobs.steps[index].store(.failed, .release);
                },
            }
            jobs.wake.call();
        }
        const wake = jobs.wake;
        jobs.install_state.store(.ended, .release);
        wake.call();
    }
};
