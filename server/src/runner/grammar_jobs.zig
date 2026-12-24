//! The grammar census and the user's grammar installs, off the runner's thread. The census of
//! the project runs once (at the session's open or at the first `x-ymir/grammars/status`); the
//! status requests that come before its end wait for it. One install runs at a time: its thread
//! installs the asked grammars in order, and the runner's loop publishes each step and the end.
//! So a long download or compile holds only its own thread: the loop never waits on it.

const Jobs = @This();

const std = @import("std");
const assert = std.debug.assert;
const grammars = @import("../syntax/grammars.zig");
const Store = @import("../syntax/installer.zig");
const census_module = @import("../syntax/census.zig");
const Stop = @import("../search/stop.zig");
const Wake = @import("agent.zig").Wake;

pub const Census = census_module.Census;

gpa: std.mem.Allocator,
io: std.Io,
/// Null: every pinned grammar counts as missing and nothing installs.
store: ?*Store,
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
/// Held by the census thread's last classify, the loop's status writes, and a reader on
/// another thread.
census_mutex: std.Io.Mutex = .init,
/// Set when the census state is `ended`: a first system text waits on it a bounded time.
census_done: std.Io.Event = .unset,
/// Pinned grammar names installed while the census ran; applied under `census_mutex` at end.
pending_installed: [DOWNLOADS_MAX][]const u8 = @splat(""),
pending_installed_count: u8 = 0,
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

/// The pinned grammars: the most ids one install takes.
pub const DOWNLOADS_MAX = std.enums.values(grammars.Download).len;
/// The status requests that wait for one census; one more is refused as busy.
pub const WAITING_MAX = 8;

const State = enum(u8) { idle, running, ended };

/// Where one grammar of the running install is.
pub const Step = enum(u8) { queued, running, installed, failed };

pub const StartError = error{ OutOfMemory, Busy };

pub fn create(
    gpa: std.mem.Allocator,
    io: std.Io,
    store: ?*Store,
    root: []const u8,
    wake: Wake,
) error{OutOfMemory}!*Jobs {
    assert(root.len > 0);
    const jobs = try gpa.create(Jobs);
    errdefer gpa.destroy(jobs);
    jobs.* = .{
        .gpa = gpa,
        .io = io,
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
    const stop: Stop = .after_ms(jobs.io, &jobs.cancel, census_module.MS_MAX);
    const arena = jobs.census_arena.allocator();
    const taken = census_module.take(arena, jobs.io, stop, jobs.root, jobs.store);
    jobs.census = taken catch |err| failed: {
        // A census that did not end offers nothing: no language, and it says so.
        std.log.info("grammar census: {t}", .{err});
        break :failed .{ .languages = &.{}, .files = 0, .truncated = true };
    };
    const wake = jobs.wake;
    {
        // Apply any installs recorded while the census ran without calling into `store.mutex`,
        // so `mark_installed` on the runner loop never stalls behind a download or compile.
        jobs.census_mutex.lockUncancelable(jobs.io);
        defer jobs.census_mutex.unlock(jobs.io);
        for (jobs.pending_installed[0..jobs.pending_installed_count]) |name| {
            for (jobs.census.languages) |*language| {
                if (std.mem.eql(u8, language.name, name)) language.status = .installed;
            }
        }
        jobs.pending_installed_count = 0;
        jobs.census_state.store(.ended, .release);
    }
    jobs.census_done.set(jobs.io);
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
    const steps = jobs.steps[0..ids.len];
    const notes = jobs.notes[0..ids.len];
    for (steps, notes, jobs.published[0..ids.len]) |*step, *note, *published| {
        step.store(.queued, .release);
        note.* = "";
        published.* = .queued;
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
    jobs.census_mutex.lockUncancelable(jobs.io);
    defer jobs.census_mutex.unlock(jobs.io);
    if (jobs.census_state.load(.acquire) != .ended) {
        const current = jobs.pending_installed[0..jobs.pending_installed_count];
        for (current) |existing| {
            if (std.mem.eql(u8, existing, name)) return;
        }
        if (jobs.pending_installed_count < DOWNLOADS_MAX) {
            jobs.pending_installed[jobs.pending_installed_count] = name;
            jobs.pending_installed_count += 1;
        }
        return;
    }
    for (jobs.census.languages) |*language| {
        if (std.mem.eql(u8, language.name, name)) language.status = .installed;
    }
}

/// Whether the census thread runs now.
pub fn census_running(jobs: *Jobs) bool {
    return jobs.census_state.load(.acquire) == .running;
}

/// The syntax capability line of the ended census (`census.format_capabilities`) in `buffer`;
/// "": the census did not end. Any thread may call it: it copies the census under the lock,
/// then reads the store's facts again (an install, a user grammar, a failed load) into the
/// copy with the lock free. The census itself is changed only by the loop (`mark_installed`).
pub fn capabilities(
    jobs: *Jobs,
    buffer: *[census_module.CAPABILITIES_BYTES_MAX]u8,
) []const u8 {
    var languages: [census_module.LANGUAGES_MAX]census_module.Language = undefined;
    var snapshot: census_module.Census = undefined;
    {
        jobs.census_mutex.lockUncancelable(jobs.io);
        defer jobs.census_mutex.unlock(jobs.io);
        if (jobs.census_state.load(.acquire) != .ended) return "";
        snapshot = jobs.census;
        const count = snapshot.languages.len;
        assert(count <= census_module.LANGUAGES_MAX);
        @memcpy(languages[0..count], snapshot.languages);
        snapshot.languages = languages[0..count];
    }
    if (jobs.store) |store| {
        // An install holds the store for a download or a compile: `try_refresh` skips the store
        // if locked (holding the lock across the whole refresh when acquired, zero TOCTOU).
        snapshot.try_refresh(store);
    }
    return census_module.format_capabilities(buffer, snapshot);
}

/// Waits at most `timeout_ms` for a running census to end; a census that is idle (it did not
/// start) or ended is not waited for.
pub fn await_census(jobs: *Jobs, timeout_ms: u32) void {
    if (!jobs.census_running()) return;
    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake },
    };
    jobs.census_done.waitTimeout(jobs.io, timeout) catch |err| switch (err) {
        error.Timeout => {},
        error.Canceled => jobs.io.recancel(),
    };
}

pub fn step_of(jobs: *const Jobs, index: u32) Step {
    assert(index < jobs.install_count);
    const steps = jobs.steps[0..jobs.install_count];
    return steps[index].load(.acquire);
}

fn run_install(jobs: *Jobs) void {
    assert(jobs.install_state.load(.acquire) == .running);
    const store = jobs.store.?;
    const count = jobs.install_count;
    const steps = jobs.steps[0..count];
    for (jobs.install_ids[0..count], steps, jobs.notes[0..count]) |download, *step, *note| {
        // `destroy` waits: the grammars after the current one stay queued.
        if (jobs.cancel.load(.acquire)) break;
        step.store(.running, .release);
        jobs.wake.call();
        switch (store.install_now(download)) {
            .installed => step.store(.installed, .release),
            .failed => |failed| {
                note.* = failed;
                step.store(.failed, .release);
            },
        }
        jobs.wake.call();
    }
    const wake = jobs.wake;
    jobs.install_state.store(.ended, .release);
    wake.call();
}
