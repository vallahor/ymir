//! The process thread of the harness: it starts every shell, background job and check command,
//! reads their output, enforces their time limits and ends them on a cancel. The loop and the
//! children belong to this one thread; callers hand it requests through slots and wait on each
//! slot's event.
//!
//! Every shell starts through the sandbox layer (`guard.prepare`) with a profile of the harness,
//! so the policy's deny paths and the network proxy apply. On POSIX a warm shell is a bash
//! already started under its profile and waiting on a socket for its one command; a call takes
//! the warm shell of its profile, and the thread starts a new one behind it. So the sandbox start
//! cost is paid ahead of the call. Each shell and job runs in its own process group, so a cancel
//! ends the whole group. Windows starts Git Bash per call, with captured pipes.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const loop_module = @import("../loop/loop.zig");
const Loop = loop_module.Loop;
const Event = loop_module.Event;
const Token = loop_module.Token;
const TimerId = loop_module.TimerId;
const Clock = @import("../clock.zig").Clock;
const process = @import("../process/root.zig");
const Child = process.Child;
const End = process.child.End;
const guard_module = @import("../sandbox/guard.zig");
const Guard = guard_module.Guard;
const Capabilities = guard_module.Capabilities;
const Profile = @import("../sandbox/profile.zig").Profile;
const proxy_module = @import("../sandbox/proxy.zig");
const Proxy = proxy_module.Proxy;
const fd_module = @import("../loop/fd.zig");
const outcome = @import("outcome.zig");
const cap = @import("cap.zig");
const secret_mask = @import("../agent/secret_mask.zig");

const IS_WINDOWS = builtin.os.tag == .windows;
const Fd = if (IS_WINDOWS) i32 else std.c.fd_t;

/// The most shells, jobs and warm shells at once.
pub const SLOTS_MAX: u32 = 16;
/// The most background jobs at once; the rest of the slots stay for calls.
pub const JOBS_MAX: u32 = 8;
/// The most profiles one harness keeps warm shells for.
pub const PROFILES_MAX: u32 = 4;
/// The longest command.
pub const COMMAND_MAX: u32 = 64 * 1024;
/// Output bytes kept in memory; past them the output goes to a spill file. A text up to the
/// tool cap stays whole in memory.
pub const HEAD_MAX: u32 = cap.CAP;
/// The last output bytes kept in memory, for the end of a cut output.
pub const TAIL_MAX: u32 = cap.CAP;
/// The most bytes one spill file gets; the rest is counted, not kept. A bound on the disk one
/// runaway command can fill.
pub const SPILL_MAX: u64 = 256 << 20;

comptime {
    // A cut keeps CAP_HEAD bytes of the head and the rest of CAP, plus one byte, of the tail.
    assert(HEAD_MAX >= cap.CAP_HEAD);
    assert(TAIL_MAX > cap.CAP - cap.CAP_HEAD);
}
/// The longest a wait with no limit of its own lasts: the longest command time limit (the bash
/// tool's 3,600 s) and a minute for the kill and the drain. A command still running then has a
/// stuck watcher; the wait asks a kill and gives up.
pub const WAIT_NS_MAX: u64 = (3600 + 60) * std.time.ns_per_s;
/// Windows: the bytes captured per stream.
const CAPTURE_MAX: u32 = 4 << 20;
/// A cancel asks the group to stop, then kills it after this.
const GRACE_NS: u64 = 500 * std.time.ns_per_ms;
/// After the shell's exit, its output is read for at most this long.
const DRAIN_NS: u64 = 200 * std.time.ns_per_ms;
/// A command write to a warm shell gives up after this.
const SEND_TIMEOUT_S = 5;
/// Consecutive failed warm starts after which no more warm shells start.
const WARM_FAILURES_MAX: u32 = 3;
/// A caller's wait checks its stop flag this often.
const POLL_MS = 20;
const READ_CHUNK = 64 * 1024;

const PARTS: Token = 8;
const PART_SOCKET: Token = 4;
const PART_TIMER: Token = 5;
const TOKEN_WAKE: Token = SLOTS_MAX * PARTS;

comptime {
    assert(process.child.TOKEN_SPAN <= PART_SOCKET);
    assert(HEAD_MAX <= TAIL_MAX);
}

/// The script of a warm shell: read one command up to a NUL from the socket, then run it with
/// no stdin. The shell's exit code is the command's.
const WARM_SCRIPT = "IFS= read -r -d '' __ymir_command || exit 125; exec </dev/null; eval \"$__ymir_command\"";

pub const SlotId = enum(u32) { _ };
pub const Stop = outcome.Stop;

pub const Request = struct {
    command: []const u8,
    /// Index into the harness profiles.
    profile: u8 = 0,
    /// 0: no limit.
    timeout_ns: u64 = 0,
    job: bool = false,
};

pub const RequestError = error{ Busy, TooManyJobs, CommandTooLong, BadCommand };

/// One change of the shells' environment: `value` null unsets `name`.
pub const EnvChange = struct { name: []const u8, value: ?[]const u8 };

const Phase = enum(u8) {
    free,
    /// The thread is starting a warm shell here.
    warming,
    /// A warm shell waits for a command.
    warm,
    /// A caller put a command here: start a shell for it.
    start_pending,
    /// A caller put a command in a warm shell: send it.
    command_pending,
    running,
    /// The program ended; a caller takes the result.
    ended,
    /// The caller took the result: the thread frees the slot.
    releasing,
};

/// One command's output: the first bytes in memory, then a spill file; always the last bytes.
const Output = struct {
    head: std.ArrayList(u8) = .empty,
    tail: std.ArrayList(u8) = .empty,
    total: u64 = 0,
    /// The '\n' bytes of the whole output.
    newlines: u64 = 0,
    spill_file: ?Io.File = null,
    spill_path: std.ArrayList(u8) = .empty,
    spill_written: u64 = 0,
    /// The spill file gets the output with its secrets masked, also one split between reads.
    mask: secret_mask.FileMask = .{},
    machine: outcome.Machine = .none,

    fn append(output: *Output, procs: *Procs, bytes: []const u8) void {
        output.total += bytes.len;
        output.newlines += std.mem.count(u8, bytes, "\n");
        keep_tail(&output.tail, procs.gpa, bytes);
        const opened = output.spill_file != null or output.spill_path.items.len > 0;
        // The head fills up to HEAD_MAX first; a command's spill file opens only then. A job's
        // file is open from its start and gets every byte.
        const room = HEAD_MAX -| output.head.items.len;
        const first = bytes[0..@min(room, bytes.len)];
        // With no memory the head keeps what it has; the tail and the spill still get the bytes.
        output.head.appendSlice(procs.gpa, first) catch |err| switch (err) {
            error.OutOfMemory => {},
        };
        if (opened) return output.spill(procs, bytes);
        if (first.len == bytes.len) return;
        output.open_spill(procs);
        output.spill(procs, bytes[first.len..]);
    }

    fn open_spill(output: *Output, procs: *Procs) void {
        procs.spill_number += 1;
        output.spill_path.print(procs.gpa, "{s}{c}bash-{d}-{d}.log", .{ procs.spill_dir, std.fs.path.sep, procs.spill_run, procs.spill_number }) catch return;
        // A missing folder makes the createFile below fail, which marks the spill as lost.
        Io.Dir.cwd().createDirPath(procs.io, procs.spill_dir) catch |err| std.log.debug("procs: spill folder: {t}", .{err});
        output.spill_file = Io.Dir.cwd().createFile(procs.io, output.spill_path.items, .{}) catch |err| {
            if (err == error.NoSpaceLeft) output.machine = .disk_full;
            output.spill_path.clearRetainingCapacity();
            output.spill_path.appendSlice(procs.gpa, "-") catch |append_err| switch (append_err) {
                error.OutOfMemory => {},
            };
            return;
        };
        output.spill(procs, output.head.items);
    }

    fn spill(output: *Output, procs: *Procs, bytes: []const u8) void {
        output.spill_masked(procs, bytes, false);
    }

    /// Writes `bytes` masked; `final`: the held tail too, at the end of the output.
    fn spill_masked(output: *Output, procs: *Procs, bytes: []const u8, final: bool) void {
        const file = output.spill_file orelse return;
        const room = SPILL_MAX -| output.spill_written;
        if (room == 0) return;
        var scratch: std.heap.ArenaAllocator = .init(procs.gpa);
        defer scratch.deinit();
        const masked = output.mask.feed(procs.gpa, scratch.allocator(), bytes, procs.secrets, final) catch |err| switch (err) {
            // Unmasked bytes must not reach the file: it ends here, like a failed write.
            error.OutOfMemory => {
                file.close(procs.io);
                output.spill_file = null;
                return;
            },
        };
        const keep = masked[0..@intCast(@min(room, masked.len))];
        if (keep.len == 0) return;
        file.writeStreamingAll(procs.io, keep) catch |err| {
            if (err == error.NoSpaceLeft) output.machine = .disk_full;
            file.close(procs.io);
            output.spill_file = null;
            return;
        };
        output.spill_written += keep.len;
    }

    /// The end of the output: the held tail goes to the spill file, then the file closes.
    fn finish(output: *Output, procs: *Procs) void {
        output.spill_masked(procs, "", true);
        output.close(procs.io);
    }

    fn close(output: *Output, io: Io) void {
        if (output.spill_file) |file| file.close(io);
        output.spill_file = null;
    }

    fn deinit(output: *Output, gpa: std.mem.Allocator, io: Io) void {
        output.close(io);
        output.mask.deinit(gpa);
        output.head.deinit(gpa);
        output.tail.deinit(gpa);
        output.spill_path.deinit(gpa);
        output.* = .{};
    }

    fn has_spill(output: *const Output) bool {
        return output.spill_path.items.len > 1;
    }
};

/// A timer that did not start is no timer: the caller then acts at once.
fn timer_or_null(timer: error{ WrongThread, OutOfMemory, TooManyTimers }!TimerId) ?TimerId {
    return timer catch |err| {
        std.log.debug("procs: timer: {t}", .{err});
        return null;
    };
}

/// Keeps the last TAIL_MAX bytes (at most twice that is stored before a shift).
fn keep_tail(tail: *std.ArrayList(u8), gpa: std.mem.Allocator, bytes: []const u8) void {
    const take = bytes[bytes.len -| TAIL_MAX..];
    if (tail.items.len + take.len > 2 * TAIL_MAX) {
        const drop = tail.items.len + take.len - TAIL_MAX;
        if (drop >= tail.items.len) {
            tail.clearRetainingCapacity();
        } else {
            const rest = tail.items.len - drop;
            std.mem.copyForwards(u8, tail.items[0..rest], tail.items[drop..]);
            tail.shrinkRetainingCapacity(rest);
        }
    }
    // With no memory the tail keeps the bytes it has.
    tail.appendSlice(gpa, take) catch |err| switch (err) {
        error.OutOfMemory => {},
    };
}

const Slot = struct {
    phase: Phase = .free,
    profile: u8 = 0,
    job: bool = false,
    job_number: u32 = 0,
    /// Set by a caller; the thread acts on it.
    cancel: outcome.Stop = .none,
    command: std.ArrayList(u8) = .empty,
    timeout_ns: u64 = 0,
    // The thread's side.
    child: Child = undefined,
    child_live: bool = false,
    socket: Fd = -1,
    timer: ?TimerId = null,
    draining: bool = false,
    output: Output = .{},
    stop: outcome.Stop = .none,
    missing: Capabilities = .empty,
    started_ns: u64 = 0,
    ended_ns: u64 = 0,
    proxy_shell: ?u32 = null,
    proxy_token: [proxy_module.TOKEN_LEN]u8 = undefined,
    /// The end of a start that failed before a child existed.
    failed: ?End = null,
    done: Io.Event = .unset,

    fn fail_start(slot: *Slot, reason: process.child.StartFailure.Reason) void {
        slot.failed = .{ .failed_start = .{ .reason = reason, .code = 0 } };
    }

    fn end_of(slot: *const Slot) End {
        if (slot.failed) |end| return end;
        return slot.child.end.?;
    }
};

/// What a finished command left. Texts are in the arena of `take`.
pub const Finished = struct {
    end: End,
    stop: outcome.Stop,
    machine: outcome.Machine,
    /// The capabilities the sandbox lacked when it refused the start; empty otherwise.
    missing: Capabilities,
    /// The whole output when it fit in memory; else its last bytes.
    output: []const u8,
    /// When `cut`: the first output bytes; else empty.
    head: []const u8,
    /// Every byte the command wrote.
    total: u64,
    /// The '\n' bytes of the whole output.
    newlines: u64,
    /// `output` is not the whole output.
    cut: bool,
    /// The file with the whole output; "" none.
    spill: []const u8,
    ms: u64,
};

/// A job's state while it may run.
pub const Peek = struct {
    running: bool,
    /// The last output bytes.
    tail: []const u8,
    /// The first output bytes.
    head: []const u8,
    total: u64,
    newlines: u64,
    spill: []const u8,
    ms: u64,
    /// How it ended; null while it runs. The job stays in its slot: `take` still reads it.
    end: ?End,
    stop: outcome.Stop,
    machine: outcome.Machine,
};

pub const Options = struct {
    gpa: std.mem.Allocator,
    io: Io,
    clock: Clock,
    guard: Guard,
    /// The sandbox profiles by index; null: the sandbox is off for that index. They must
    /// outlive the process thread.
    profiles: []const ?Profile,
    /// The network proxy whose tokens name each shell; null: none. Must outlive the thread.
    proxy: ?*Proxy = null,
    /// The working folder of every shell.
    root: []const u8,
    /// The environment every shell gets (the sandbox keeps the keys its profile allows).
    env: []const []const u8,
    /// Where cut outputs go.
    spill_dir: []const u8,
    /// A number in the spill file names that keeps runs apart.
    spill_run: u64 = 0,
    /// The secret values masked in each spill file besides the shapes; null: the shapes only.
    /// Must outlive the thread.
    secrets: ?*const secret_mask.Known = null,
    /// The bash program.
    bash: []const u8,
    /// The missing sandbox capabilities the user accepted.
    accepted: Capabilities = .empty,
    self_exe: []const u8 = "",
    /// Keep a warm shell per profile ready (POSIX).
    warm: bool = true,
};

pub const Procs = struct {
    gpa: std.mem.Allocator,
    io: Io,
    clock: Clock,
    guard: Guard,
    profiles: []const ?Profile,
    /// Points into the harness that owns both; the harness does not move (it is allocated
    /// once) and outlives this thread.
    proxy: ?*Proxy,
    root: []const u8,
    /// Read by the process thread only; `set_env` hands a new one through `env_next`.
    env: []const []const u8,
    /// The environment of the next shells, set under `mutex`; null: no change waits.
    env_next: ?[]const []const u8 = null,
    /// The environments `set_env` made; they live until `deinit` (changes are rare).
    env_memory: std.heap.ArenaAllocator,
    spill_dir: []const u8,
    spill_run: u64,
    spill_number: u64 = 0,
    secrets: ?*const secret_mask.Known,
    bash: []const u8,
    accepted: Capabilities,
    self_exe: []const u8,
    warm: bool,
    warm_failures: u32 = 0,
    job_counter: u32 = 0,

    loop: Loop = undefined,
    thread: ?std.Thread = null,
    ready: Io.Event = .unset,
    start_failed: bool = false,
    quit: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    slots: [SLOTS_MAX]Slot = @splat(.{}),

    /// Starts the process thread. `procs` must not move until `deinit`.
    pub fn start(procs: *Procs, options: Options) error{ SystemResources, OutOfMemory }!void {
        assert(options.profiles.len > 0 and options.profiles.len <= PROFILES_MAX);
        procs.* = .{
            .gpa = options.gpa,
            .io = options.io,
            .clock = options.clock,
            .guard = options.guard,
            .profiles = options.profiles,
            .proxy = options.proxy,
            .root = options.root,
            .env = options.env,
            .env_memory = .init(options.gpa),
            .spill_dir = options.spill_dir,
            .spill_run = options.spill_run,
            .secrets = options.secrets,
            .bash = options.bash,
            .accepted = options.accepted,
            .self_exe = options.self_exe,
            .warm = options.warm and !IS_WINDOWS,
        };
        procs.thread = std.Thread.spawn(.{}, thread_main, .{procs}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.SystemResources,
        };
        procs.ready.waitUncancelable(procs.io);
        if (procs.start_failed) {
            procs.thread.?.join();
            procs.thread = null;
            return error.SystemResources;
        }
    }

    /// Ends every shell and job and stops the thread. No call may be open.
    pub fn deinit(procs: *Procs) void {
        if (procs.thread) |thread| {
            procs.quit.store(true, .release);
            procs.wake();
            thread.join();
        }
        for (&procs.slots) |*slot| slot.command.deinit(procs.gpa);
        procs.env_memory.deinit();
        procs.* = undefined;
    }

    fn wake(procs: *Procs) void {
        // A full queue already holds a wake: the thread scans every slot on each wake.
        procs.loop.post(TOKEN_WAKE) catch |err| switch (err) {
            error.QueueFull => {},
        };
    }

    // Callers ---------------------------------------------------------------------------------

    /// The value of `name` that the next shells get; null: not set.
    pub fn env_get(procs: *Procs, name: []const u8) ?[]const u8 {
        procs.mutex.lockUncancelable(procs.io);
        defer procs.mutex.unlock(procs.io);
        return env_value(procs.env_next orelse procs.env, name);
    }

    /// Changes the environment of the shells that start next (a running command keeps its own).
    pub fn set_env(procs: *Procs, changes: []const EnvChange) error{OutOfMemory}!void {
        procs.mutex.lockUncancelable(procs.io);
        defer procs.mutex.unlock(procs.io);
        const memory = procs.env_memory.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        entries: for (procs.env_next orelse procs.env) |entry| {
            const name = entry[0 .. std.mem.findScalar(u8, entry, '=') orelse entry.len];
            for (changes) |change| {
                if (std.mem.eql(u8, change.name, name)) continue :entries;
            }
            try list.append(memory, entry);
        }
        for (changes) |change| {
            const value = change.value orelse continue;
            try list.append(memory, try std.fmt.allocPrint(memory, "{s}={s}", .{ change.name, value }));
        }
        procs.env_next = list.items;
        procs.wake();
    }

    /// Hands a command to the thread. A warm shell of the request's profile takes it when one
    /// waits.
    pub fn submit(procs: *Procs, request: Request) (RequestError || error{OutOfMemory})!SlotId {
        if (request.command.len > COMMAND_MAX) return error.CommandTooLong;
        if (std.mem.findScalar(u8, request.command, 0) != null) return error.BadCommand;
        assert(request.profile < procs.profiles.len);
        procs.mutex.lockUncancelable(procs.io);
        defer procs.mutex.unlock(procs.io);
        if (request.job) {
            var jobs: u32 = 0;
            for (procs.slots) |slot| {
                if (slot.job and slot.phase != .free) jobs += 1;
            }
            if (jobs >= JOBS_MAX) return error.TooManyJobs;
        }
        var chosen: ?usize = null;
        // A warm shell has the old environment while a new one waits.
        for (procs.slots, 0..) |slot, index| {
            if (procs.env_next == null and slot.phase == .warm and slot.profile == request.profile) {
                chosen = index;
                break;
            }
        }
        const warm = chosen != null;
        if (chosen == null) {
            for (procs.slots, 0..) |slot, index| {
                if (slot.phase == .free) {
                    chosen = index;
                    break;
                }
            }
        }
        const index = chosen orelse return error.Busy;
        const slot = &procs.slots[index];
        slot.command.clearRetainingCapacity();
        try slot.command.appendSlice(procs.gpa, request.command);
        slot.profile = request.profile;
        slot.timeout_ns = request.timeout_ns;
        slot.job = request.job;
        slot.cancel = .none;
        slot.done.reset();
        if (request.job) {
            procs.job_counter += 1;
            slot.job_number = procs.job_counter;
        } else slot.job_number = 0;
        slot.phase = if (warm) .command_pending else .start_pending;
        procs.wake();
        return @fromBackingInt(@intCast(index));
    }

    /// Waits until the command ended. A `stop` that turns true cancels it (interrupted) when
    /// `cancel_on_stop`, else ends the wait; `timeout_ns` ends the wait, not the command. With
    /// no `timeout_ns` the wait lasts at most WAIT_NS_MAX, then asks a kill and gives up.
    /// True: it ended.
    pub fn wait(procs: *Procs, id: SlotId, stop: *const std.atomic.Value(bool), timeout_ns: ?u64, cancel_on_stop: bool) bool {
        const slot = &procs.slots[@backingInt(id)];
        const deadline = procs.clock.monotonic_ns() +| @min(timeout_ns orelse WAIT_NS_MAX, WAIT_NS_MAX);
        var asked = false;
        while (true) {
            // Each poll ends with the checks below: the end, a stop, the deadline.
            slot.done.waitTimeout(procs.io, .{ .duration = .{ .raw = .fromMilliseconds(POLL_MS), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
            if (slot.done.isSet()) return true;
            if (!asked and stop.load(.acquire)) {
                if (!cancel_on_stop) return false;
                asked = true;
                procs.cancel(id, .interrupt);
            }
            if (procs.clock.monotonic_ns() >= deadline) {
                if (timeout_ns == null) procs.cancel(id, .kill);
                return false;
            }
        }
    }

    /// Asks the thread to end the command (`.interrupt` or `.kill`).
    pub fn cancel(procs: *Procs, id: SlotId, why: outcome.Stop) void {
        assert(why != .none);
        const slot = &procs.slots[@backingInt(id)];
        procs.mutex.lockUncancelable(procs.io);
        if (slot.cancel == .none) slot.cancel = why;
        procs.mutex.unlock(procs.io);
        procs.wake();
    }

    /// The result of an ended command; the slot goes back to the thread. Call once, after
    /// `wait` returned true.
    pub fn take(procs: *Procs, id: SlotId, arena: std.mem.Allocator) error{OutOfMemory}!Finished {
        const slot = &procs.slots[@backingInt(id)];
        assert(slot.done.isSet());
        procs.mutex.lockUncancelable(procs.io);
        defer {
            slot.phase = .releasing;
            procs.mutex.unlock(procs.io);
            procs.wake();
        }
        assert(slot.phase == .ended);
        const output = &slot.output;
        const spilled = output.has_spill();
        const cut = output.total > output.head.items.len;
        const bytes = if (cut) output.tail.items[output.tail.items.len -| TAIL_MAX..] else output.head.items;
        return .{
            .end = slot.end_of(),
            .stop = slot.stop,
            .machine = output.machine,
            .missing = slot.missing,
            .output = try arena.dupe(u8, bytes),
            .head = if (cut) try arena.dupe(u8, output.head.items) else "",
            .total = output.total,
            .newlines = output.newlines,
            .cut = cut,
            .spill = if (spilled) try arena.dupe(u8, output.spill_path.items) else "",
            .ms = (slot.ended_ns -| slot.started_ns) / std.time.ns_per_ms,
        };
    }

    /// The slot of a job by its number, or null.
    pub fn find_job(procs: *Procs, number: u32) ?SlotId {
        procs.mutex.lockUncancelable(procs.io);
        defer procs.mutex.unlock(procs.io);
        for (procs.slots, 0..) |slot, index| {
            if (slot.job and slot.job_number == number and slot.phase != .free and slot.phase != .releasing) return @fromBackingInt(@intCast(index));
        }
        return null;
    }

    pub fn job_number(procs: *Procs, id: SlotId) u32 {
        return procs.slots[@backingInt(id)].job_number;
    }

    /// A job's output so far.
    pub fn peek(procs: *Procs, id: SlotId, arena: std.mem.Allocator) error{OutOfMemory}!Peek {
        const slot = &procs.slots[@backingInt(id)];
        procs.mutex.lockUncancelable(procs.io);
        defer procs.mutex.unlock(procs.io);
        const output = &slot.output;
        const now = procs.clock.monotonic_ns();
        const until = if (slot.phase == .ended) slot.ended_ns else now;
        return .{
            .running = slot.phase != .ended,
            .tail = try arena.dupe(u8, output.tail.items[output.tail.items.len -| TAIL_MAX..]),
            .head = try arena.dupe(u8, output.head.items),
            .total = output.total,
            .newlines = output.newlines,
            .spill = if (output.has_spill()) try arena.dupe(u8, output.spill_path.items) else "",
            .ms = (until -| slot.started_ns) / std.time.ns_per_ms,
            .end = if (slot.phase == .ended) slot.end_of() else null,
            .stop = slot.stop,
            .machine = output.machine,
        };
    }

    /// The number of warm shells waiting, for tests and the status.
    pub fn warm_count(procs: *Procs) u32 {
        procs.mutex.lockUncancelable(procs.io);
        defer procs.mutex.unlock(procs.io);
        var count: u32 = 0;
        for (procs.slots) |slot| {
            if (slot.phase == .warm) count += 1;
        }
        return count;
    }

    // The thread -----------------------------------------------------------------------------

    fn thread_main(procs: *Procs) void {
        procs.loop = Loop.init(procs.gpa, procs.io, procs.clock, .{ .post_max = 64 }) catch {
            procs.start_failed = true;
            procs.ready.set(procs.io);
            return;
        };
        procs.ready.set(procs.io);
        var events: [32]Event = undefined;
        procs.service();
        while (!procs.quit.load(.acquire)) {
            const ready = procs.loop.wait(&events, null) catch |err| switch (err) {
                error.WrongThread => unreachable,
                error.SystemResources => {
                    procs.fail_all();
                    break;
                },
            };
            for (ready) |ev| procs.dispatch(ev);
            procs.service();
        }
        for (0..SLOTS_MAX) |index| procs.release(index);
        // A caller still waiting would never wake: release its wait (the contract says none).
        for (&procs.slots) |*slot| slot.done.set(procs.io);
        procs.loop.deinit();
    }

    /// The loop failed: every open command ends as not started or killed.
    fn fail_all(procs: *Procs) void {
        for (&procs.slots, 0..) |*slot, index| {
            if (slot.phase == .running or slot.phase == .start_pending or slot.phase == .command_pending) {
                if (slot.child_live) slot.child.kill();
                slot.stop = .kill;
                procs.finish(index);
            }
        }
    }

    fn token(index: usize, part: Token) Token {
        return @as(Token, @intCast(index)) * PARTS + part;
    }

    fn dispatch(procs: *Procs, ev: Event) void {
        if (ev.token == TOKEN_WAKE) return;
        const index: usize = @intCast(ev.token / PARTS);
        const part = ev.token % PARTS;
        if (index >= SLOTS_MAX) return;
        const slot = &procs.slots[index];
        if (part < process.child.TOKEN_SPAN) {
            if (slot.child_live and slot.child.owns(ev.token)) slot.child.handle(ev);
            if (slot.child_live and slot.child.end != null and slot.socket >= 0 and !slot.draining) {
                procs.cancel_timer(index);
                slot.draining = true;
                slot.timer = timer_or_null(procs.loop.timer_after(DRAIN_NS, token(index, PART_TIMER)));
                if (slot.timer == null) procs.close_socket(index);
            }
        } else if (part == PART_SOCKET) {
            procs.read_socket(index);
        } else if (part == PART_TIMER) {
            slot.timer = null;
            if (slot.draining) {
                procs.close_socket(index);
            } else if (slot.phase == .running and slot.child_live and slot.child.end == null) {
                slot.stop = .timeout;
                slot.child.cancel(GRACE_NS);
            }
        }
        procs.check_end(index);
    }

    /// Acts on what callers asked: starts, sends, cancels, releases, and keeps warm shells.
    fn service(procs: *Procs) void {
        var starts: [SLOTS_MAX]bool = @splat(false);
        var sends: [SLOTS_MAX]bool = @splat(false);
        var cancels: [SLOTS_MAX]outcome.Stop = @splat(.none);
        var releases: [SLOTS_MAX]bool = @splat(false);
        procs.mutex.lockUncancelable(procs.io);
        if (procs.env_next) |next| {
            procs.env = next;
            procs.env_next = null;
            // The warm shells have the old environment: they go, and refill starts new ones.
            for (&procs.slots) |*slot| {
                if (slot.phase == .warm) slot.phase = .releasing;
            }
        }
        for (&procs.slots, 0..) |*slot, index| {
            switch (slot.phase) {
                .start_pending => {
                    slot.phase = .running;
                    starts[index] = true;
                },
                .command_pending => {
                    slot.phase = .running;
                    sends[index] = true;
                },
                .running => {
                    if (slot.cancel != .none and slot.stop == .none) cancels[index] = slot.cancel;
                },
                .releasing => releases[index] = true,
                else => {},
            }
        }
        procs.mutex.unlock(procs.io);
        for (0..SLOTS_MAX) |index| {
            if (releases[index]) {
                procs.release(index);
                procs.set_phase(index, .free);
            }
            if (starts[index]) {
                procs.start_shell(index);
                procs.send_command(index);
            }
            if (sends[index]) procs.send_command(index);
            if (cancels[index] != .none) {
                const slot = &procs.slots[index];
                slot.stop = cancels[index];
                if (slot.child_live and slot.child.end == null) slot.child.cancel(GRACE_NS);
            }
            procs.check_end(index);
        }
        procs.refill();
    }

    fn set_phase(procs: *Procs, index: usize, phase: Phase) void {
        procs.mutex.lockUncancelable(procs.io);
        procs.slots[index].phase = phase;
        procs.mutex.unlock(procs.io);
    }

    /// Starts a warm shell for each profile that has none, while half the slots stay free.
    fn refill(procs: *Procs) void {
        if (!procs.warm or procs.warm_failures >= WARM_FAILURES_MAX or procs.quit.load(.acquire)) return;
        for (0..procs.profiles.len) |profile| {
            const chosen = blk: {
                procs.mutex.lockUncancelable(procs.io);
                defer procs.mutex.unlock(procs.io);
                var free: u32 = 0;
                var first_free: ?usize = null;
                for (procs.slots, 0..) |slot, index| {
                    if ((slot.phase == .warm or slot.phase == .warming) and slot.profile == profile) break :blk null;
                    if (slot.phase == .free) {
                        free += 1;
                        if (first_free == null) first_free = index;
                    }
                }
                if (free <= SLOTS_MAX / 2) break :blk null;
                const index = first_free.?;
                procs.slots[index].phase = .warming;
                procs.slots[index].profile = @intCast(profile);
                procs.slots[index].job = false;
                procs.slots[index].cancel = .none;
                break :blk index;
            };
            const index = chosen orelse continue;
            procs.start_shell(index);
            const slot = &procs.slots[index];
            if (slot.child_live and slot.child.end == null) {
                procs.warm_failures = 0;
                procs.set_phase(index, .warm);
            } else {
                procs.warm_failures += 1;
                procs.release(index);
                procs.set_phase(index, .free);
            }
        }
    }

    /// Starts the shell of a slot. On POSIX it waits on its socket for the command; on Windows
    /// the command is in its argv. A start that fails leaves `child.end` set (or `missing`).
    fn start_shell(procs: *Procs, index: usize) void {
        const slot = &procs.slots[index];
        assert(!slot.child_live);
        slot.output = .{};
        slot.stop = .none;
        slot.missing = .empty;
        slot.draining = false;
        slot.failed = null;
        slot.started_ns = procs.clock.monotonic_ns();
        var arena_state: std.heap.ArenaAllocator = .init(procs.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var profile_copy: Profile = undefined;
        var profile: ?*const Profile = null;
        if (procs.profiles[slot.profile]) |base| {
            profile_copy = base;
            if (procs.proxy) |proxy| {
                if (base.net.mode == .allowlist and base.net.http_port != 0) {
                    if (proxy.add_token(procs.io)) |added| {
                        slot.proxy_shell = added.shell;
                        slot.proxy_token = added.token;
                        profile_copy.net.token = &slot.proxy_token;
                    } else |_| {
                        // No token: the proxy refuses this shell, so its network stays closed.
                        profile_copy.net.token = "";
                    }
                }
            }
            profile = &profile_copy;
        }

        if (IS_WINDOWS) {
            procs.start_windows(index, arena, profile);
        } else {
            procs.start_posix(index, arena, profile);
        }
    }

    fn start_windows(procs: *Procs, index: usize, arena: std.mem.Allocator, profile: ?*const Profile) void {
        const slot = &procs.slots[index];
        const env = windows_env(arena, procs.env) catch {
            slot.fail_start(.system_resources);
            return;
        };
        const options: process.child.Options = .{
            .argv = &.{ procs.bash, "--noprofile", "--norc", "-c", slot.command.items },
            .env = env,
            .cwd = procs.root,
            .capture_max = CAPTURE_MAX,
        };
        procs.spawn(index, arena, profile, options);
    }

    fn start_posix(procs: *Procs, index: usize, arena: std.mem.Allocator, profile: ?*const Profile) void {
        const slot = &procs.slots[index];
        const pair = socket_pair() orelse {
            slot.fail_start(.system_resources);
            return;
        };
        const options: process.child.Options = .{
            .argv = &.{ procs.bash, "--noprofile", "--norc", "-c", WARM_SCRIPT },
            .env = procs.env,
            .cwd = procs.root,
            .stdio = .{ .in_out = pair[1], .err = pair[1] },
        };
        procs.spawn(index, arena, profile, options);
        fd_module.close(pair[1]);
        if (!slot.child_live or slot.child.end != null) {
            fd_module.close(pair[0]);
            return;
        }
        procs.loop.watch_fd(pair[0], .{ .read = true }, token(index, PART_SOCKET)) catch {
            fd_module.close(pair[0]);
            slot.child.kill();
            return;
        };
        slot.socket = pair[0];
    }

    fn spawn(procs: *Procs, index: usize, arena: std.mem.Allocator, profile: ?*const Profile, options: process.child.Options) void {
        const slot = &procs.slots[index];
        var missing: Capabilities = .empty;
        const prepared = guard_module.prepare(arena, &procs.guard, .{
            .profile = profile,
            .options = options,
            .accepted = procs.accepted,
            .self_exe = procs.self_exe,
        }, &missing) catch |err| switch (err) {
            error.CapabilityMissing => {
                slot.missing = missing;
                slot.fail_start(.access_denied);
                return;
            },
            error.OutOfMemory => {
                slot.fail_start(.system_resources);
                return;
            },
        };
        slot.child.start(procs.gpa, &procs.loop, prepared, token(index, 0));
        slot.child_live = true;
    }

    /// Sends the slot's command to its warm shell and arms the time limit. A warm shell that
    /// died while it waited is replaced by a fresh one first.
    fn send_command(procs: *Procs, index: usize) void {
        const slot = &procs.slots[index];
        if (!IS_WINDOWS) {
            var attempt: u32 = 0;
            while (true) : (attempt += 1) {
                if (slot.failed != null) return;
                if (slot.child_live and slot.child.end == null and slot.socket >= 0) {
                    slot.started_ns = procs.clock.monotonic_ns();
                    if (send_all(slot.socket, slot.command.items)) break;
                }
                if (attempt == 1) {
                    // A fresh shell refused the command too: it ends with its own end.
                    if (slot.child_live) slot.child.kill();
                    return;
                }
                // The warm shell is gone: start a fresh one for the command.
                procs.release(index);
                procs.start_shell(index);
            }
        }
        // A job's whole output goes to a file from its start: its status read names that file.
        // This thread reads the output only after this call, so the file gets every byte.
        if (slot.job and slot.failed == null) {
            procs.mutex.lockUncancelable(procs.io);
            if (!slot.output.has_spill()) slot.output.open_spill(procs);
            procs.mutex.unlock(procs.io);
        }
        if (slot.timeout_ns > 0 and slot.child_live and slot.child.end == null) {
            slot.timer = timer_or_null(procs.loop.timer_after(slot.timeout_ns, token(index, PART_TIMER)));
        }
    }

    fn read_socket(procs: *Procs, index: usize) void {
        if (IS_WINDOWS) return;
        const slot = &procs.slots[index];
        if (slot.socket < 0) return;
        var buffer: [READ_CHUNK]u8 = undefined;
        var reads: u32 = 0;
        while (reads < 64) : (reads += 1) {
            const n = std.c.read(slot.socket, &buffer, buffer.len);
            if (n > 0) {
                procs.mutex.lockUncancelable(procs.io);
                slot.output.append(procs, buffer[0..@intCast(n)]);
                procs.mutex.unlock(procs.io);
                continue;
            }
            if (n < 0) {
                switch (std.c.errno(n)) {
                    .AGAIN => return,
                    .INTR => continue,
                    else => {},
                }
            }
            procs.close_socket(index);
            return;
        }
    }

    fn close_socket(procs: *Procs, index: usize) void {
        if (IS_WINDOWS) return;
        const slot = &procs.slots[index];
        if (slot.socket < 0) return;
        procs.loop.unwatch_fd(slot.socket) catch unreachable;
        fd_module.close(slot.socket);
        slot.socket = -1;
    }

    fn cancel_timer(procs: *Procs, index: usize) void {
        const slot = &procs.slots[index];
        if (slot.timer) |timer| _ = procs.loop.timer_cancel(timer) catch unreachable;
        slot.timer = null;
    }

    /// Ends a running slot when its program and its output are both done; frees a warm shell
    /// that died.
    fn check_end(procs: *Procs, index: usize) void {
        const slot = &procs.slots[index];
        const phase = blk: {
            procs.mutex.lockUncancelable(procs.io);
            defer procs.mutex.unlock(procs.io);
            break :blk slot.phase;
        };
        switch (phase) {
            .warm => {
                if (slot.child_live and slot.child.end != null) {
                    procs.release(index);
                    procs.set_phase(index, .free);
                }
            },
            .running => {
                if (slot.failed == null) {
                    if (!slot.child_live) return;
                    if (slot.child.end == null) return;
                    if (IS_WINDOWS) {
                        if (!slot.child.done()) return;
                    } else if (slot.socket >= 0) return;
                }
                procs.finish(index);
            },
            else => {},
        }
    }

    fn finish(procs: *Procs, index: usize) void {
        const slot = &procs.slots[index];
        procs.cancel_timer(index);
        procs.close_socket(index);
        procs.mutex.lockUncancelable(procs.io);
        if (IS_WINDOWS and slot.child_live) {
            slot.output.append(procs, slot.child.stdout.data.items);
            slot.output.total += slot.child.stdout.total - slot.child.stdout.data.items.len;
            slot.output.append(procs, slot.child.stderr.data.items);
            slot.output.total += slot.child.stderr.total - slot.child.stderr.data.items.len;
        }
        slot.output.finish(procs);
        slot.ended_ns = procs.clock.monotonic_ns();
        slot.phase = .ended;
        procs.mutex.unlock(procs.io);
        slot.done.set(procs.io);
    }

    /// Frees what the slot holds; its phase is the caller's.
    fn release(procs: *Procs, index: usize) void {
        const slot = &procs.slots[index];
        procs.cancel_timer(index);
        procs.close_socket(index);
        if (slot.child_live) {
            slot.child.deinit();
            slot.child_live = false;
        }
        slot.output.deinit(procs.gpa, procs.io);
        if (slot.proxy_shell) |shell| {
            if (procs.proxy) |proxy| proxy.remove_token(procs.io, shell);
            slot.proxy_shell = null;
        }
        slot.failed = null;
        slot.draining = false;
    }
};

fn send_all(socket: Fd, command: []const u8) bool {
    if (IS_WINDOWS) return false;
    var parts = [_][]const u8{ command, "\x00" };
    for (&parts) |*part| {
        var rest = part.*;
        var attempts: u32 = 0;
        while (rest.len > 0) : (attempts += 1) {
            if (attempts > 1_000_000) return false;
            const flags: u32 = if (builtin.os.tag == .linux) std.c.MSG.NOSIGNAL else 0;
            const n = std.c.send(socket, rest.ptr, rest.len, flags);
            if (n > 0) {
                rest = rest[@intCast(n)..];
                continue;
            }
            if (n < 0) {
                switch (std.c.errno(n)) {
                    .INTR => continue,
                    .AGAIN => {
                        var poll_fd = [1]std.c.pollfd{.{ .fd = socket, .events = std.c.POLL.OUT, .revents = 0 }};
                        if (std.c.poll(&poll_fd, 1, SEND_TIMEOUT_S * 1000) <= 0) return false;
                        continue;
                    },
                    else => return false,
                }
            }
            return false;
        }
    }
    return true;
}

/// A Unix socket pair: [0] the harness's end (non-blocking), [1] the shell's. Both close on
/// exec; macOS: no SIGPIPE on the harness's end.
pub fn socket_pair() ?[2]Fd {
    if (IS_WINDOWS) return null;
    const c = std.c;
    var pair: [2]Fd = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return null;
    fd_module.set_cloexec(pair[0]) catch {
        fd_module.close_pair(pair);
        return null;
    };
    fd_module.set_cloexec(pair[1]) catch {
        fd_module.close_pair(pair);
        return null;
    };
    fd_module.set_nonblock(pair[0]) catch {
        fd_module.close_pair(pair);
        return null;
    };
    if (builtin.os.tag.isDarwin()) {
        const SO_NOSIGPIPE: c_int = 0x1022;
        const on: c_int = 1;
        _ = c.setsockopt(pair[0], c.SOL.SOCKET, SO_NOSIGPIPE, std.mem.asBytes(&on), @sizeOf(c_int));
    }
    return pair;
}

/// The most PATH folders `find_bash` looks in.
const PATH_DIRS_MAX = 256;

fn env_value(env: []const []const u8, name: []const u8) ?[]const u8 {
    for (env) |entry| {
        if (entry.len <= name.len or entry[name.len] != '=') continue;
        const same = if (IS_WINDOWS) std.ascii.eqlIgnoreCase(entry[0..name.len], name) else std.mem.eql(u8, entry[0..name.len], name);
        if (same) return entry[name.len + 1 ..];
    }
    return null;
}

/// System32\bash.exe starts WSL, not a bash of this machine: never use it.
fn is_wsl_launcher(path: []const u8) bool {
    return std.ascii.findIgnoreCase(path, "system32") != null;
}

/// The bash program: POSIX the usual places, then PATH; Windows Git Bash in its install
/// folders, then PATH. Null: no bash here, and the bash tool says so.
pub fn find_bash(arena: std.mem.Allocator, io: Io, env: []const []const u8) error{OutOfMemory}!?[]const u8 {
    var candidates: std.ArrayList([]const u8) = .empty;
    const name = if (IS_WINDOWS) "bash.exe" else "bash";
    if (IS_WINDOWS) {
        const roots = [_]struct { key: []const u8, sub: []const u8 }{
            .{ .key = "ProgramW6432", .sub = "Git\\bin\\bash.exe" },
            .{ .key = "ProgramFiles", .sub = "Git\\bin\\bash.exe" },
            .{ .key = "ProgramFiles(x86)", .sub = "Git\\bin\\bash.exe" },
            .{ .key = "LOCALAPPDATA", .sub = "Programs\\Git\\bin\\bash.exe" },
        };
        for (roots) |root| {
            const value = env_value(env, root.key) orelse continue;
            try candidates.append(arena, try std.fs.path.join(arena, &.{ value, root.sub }));
        }
    } else {
        try candidates.appendSlice(arena, &.{ "/bin/bash", "/usr/bin/bash", "/usr/local/bin/bash", "/opt/homebrew/bin/bash" });
    }
    if (env_value(env, "PATH")) |path| {
        var folders = std.mem.tokenizeScalar(u8, path, std.fs.path.delimiter);
        var count: u32 = 0;
        while (folders.next()) |folder| : (count += 1) {
            if (count >= PATH_DIRS_MAX) break;
            try candidates.append(arena, try std.fs.path.join(arena, &.{ folder, name }));
        }
    }
    for (candidates.items) |candidate| {
        if (IS_WINDOWS and is_wsl_launcher(candidate)) continue;
        const stat = Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
        if (stat.kind == .file) return candidate;
    }
    return null;
}

/// Git Bash on Windows: it starts in the working folder (CHERE_INVOKING) and its home is the
/// user's profile folder.
fn windows_env(arena: std.mem.Allocator, env: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var profile: []const u8 = "";
    for (env) |entry| {
        if (std.ascii.startsWithIgnoreCase(entry, "USERPROFILE=")) profile = entry["USERPROFILE=".len..];
        if (std.ascii.startsWithIgnoreCase(entry, "HOME=") or std.ascii.startsWithIgnoreCase(entry, "CHERE_INVOKING=")) continue;
        try out.append(arena, entry);
    }
    try out.append(arena, "CHERE_INVOKING=1");
    if (profile.len > 0) try out.append(arena, try std.fmt.allocPrint(arena, "HOME={s}", .{profile}));
    return out.items;
}

test {
    // The live tests skip on Windows; these references keep the Windows code analyzed by a
    // Windows test build.
    _ = &Procs.start;
    _ = &Procs.deinit;
    _ = &Procs.submit;
    _ = &Procs.wait;
    _ = &Procs.take;
    _ = &Procs.peek;
    _ = &Procs.cancel;
    _ = &Procs.find_job;
    _ = &Procs.warm_count;
    _ = &find_bash;
}

test "harness procs: find_bash finds a bash and never the WSL launcher" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expect(is_wsl_launcher("C:\\Windows\\System32\\bash.exe"));
    try std.testing.expect(!is_wsl_launcher("C:\\Program Files\\Git\\bin\\bash.exe"));
    try std.testing.expectEqualStrings("a=b", env_value(&.{ "PATHX=1", "PATH=a=b" }, "PATH").?);
    if (IS_WINDOWS) return error.SkipZigTest;
    const found = (try find_bash(arena_state.allocator(), std.testing.io, &.{"PATH=/usr/bin:/bin"})).?;
    try std.testing.expect(std.mem.endsWith(u8, found, "/bash"));
}
