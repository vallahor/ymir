//! The I/O completion port backend (Windows): completions of overlapped operations on
//! associated handles, process exit through a thread pool wait that posts to the port, and a
//! posted packet that wakes the wait from another thread.

const std = @import("std");
const win32 = @import("win32.zig");
const event = @import("event.zig");
const Event = event.Event;
const Token = event.Token;

const BATCH_MAX = 64;
const KIND_SHIFT = 62;
const KIND_PROCESS: u64 = 1;
const KEY_WAKE: usize = std.math.maxInt(usize);
const TOKEN_MASK: u64 = (1 << KIND_SHIFT) - 1;
/// Live process watches per loop; each holds one thread pool wait.
pub const PROCESS_WATCH_MAX = 256;

pub const ProcessWatch = struct { slot: u32 };

/// The thread pool callback reads this slot; the table never moves while the loop lives.
const WaitSlot = struct {
    port: win32.HANDLE,
    key: usize,
    wait: ?win32.HANDLE,
    used: bool,
};

pub const Backend = struct {
    port: win32.HANDLE,
    waits: []WaitSlot,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator) error{ SystemResources, OutOfMemory }!Backend {
        const port = win32.CreateIoCompletionPort(win32.INVALID_HANDLE_VALUE, null, 0, 1) orelse
            return error.SystemResources;
        errdefer _ = win32.CloseHandle(port);
        const waits = try gpa.alloc(WaitSlot, PROCESS_WATCH_MAX);
        for (waits) |*slot| slot.* = .{ .port = port, .key = 0, .wait = null, .used = false };
        return .{ .port = port, .waits = waits, .gpa = gpa };
    }

    pub fn deinit(self: *Backend) void {
        for (self.waits, 0..) |slot, index| {
            if (slot.used) self.unwatch_process(.{ .slot = @intCast(index) });
        }
        self.gpa.free(self.waits);
        _ = win32.CloseHandle(self.port);
        self.* = undefined;
    }

    /// Thread-safe.
    pub fn wake(self: *const Backend) void {
        _ = win32.PostQueuedCompletionStatus(self.port, 0, KEY_WAKE, null);
    }

    /// Completions of overlapped operations on `handle` come back with `token`.
    /// The handle must be opened with FILE_FLAG_OVERLAPPED.
    pub fn associate(self: *Backend, handle: win32.HANDLE, token: Token) error{SystemResources}!void {
        const key: usize = @intCast(token & TOKEN_MASK);
        if (win32.CreateIoCompletionPort(handle, self.port, key, 0) == null) {
            return error.SystemResources;
        }
    }

    /// error.ProcessGone is never returned here: a process handle stays waitable after the
    /// exit. It is in the set because the loop handles the same set on every backend.
    pub fn watch_process(
        self: *Backend,
        process: win32.HANDLE,
        token: Token,
    ) error{ SystemResources, TooManyProcessWatches, ProcessGone }!ProcessWatch {
        const index = for (self.waits, 0..) |slot, index| {
            if (!slot.used) break index;
        } else return error.TooManyProcessWatches;
        const slot = &self.waits[index];
        slot.key = @intCast((KIND_PROCESS << KIND_SHIFT) | (token & TOKEN_MASK));
        slot.wait = null;
        if (win32.RegisterWaitForSingleObject(
            &slot.wait,
            process,
            on_process_exit,
            slot,
            win32.INFINITE,
            win32.WT_EXECUTEONLYONCE,
        ) == 0) return error.SystemResources;
        slot.used = true;
        return .{ .slot = @intCast(index) };
    }

    pub fn unwatch_process(self: *Backend, watch: ProcessWatch) void {
        const slot = &self.waits[watch.slot];
        if (!slot.used) return;
        // INVALID_HANDLE_VALUE: wait until a running callback has returned, so the slot can
        // be reused at once.
        if (slot.wait) |wait| _ = win32.UnregisterWaitEx(wait, win32.INVALID_HANDLE_VALUE);
        slot.wait = null;
        slot.used = false;
    }

    pub fn poll(
        self: *Backend,
        out: []Event,
        timeout_ns: ?u64,
        woken: *bool,
    ) error{SystemResources}!usize {
        var raw: [BATCH_MAX]win32.OVERLAPPED_ENTRY = undefined;
        const want: u32 = @intCast(@min(out.len, BATCH_MAX));
        const timeout_ms: win32.DWORD = if (timeout_ns) |ns| timeout_round_up_ms(ns) else win32.INFINITE;
        var removed: win32.ULONG = 0;
        if (win32.GetQueuedCompletionStatusEx(self.port, &raw, want, &removed, timeout_ms, 0) == 0) {
            return switch (win32.GetLastError()) {
                win32.WAIT_TIMEOUT => 0,
                else => error.SystemResources,
            };
        }
        var count: usize = 0;
        for (raw[0..removed]) |entry| {
            if (entry.lpOverlapped) |overlapped| {
                out[count] = .{
                    .token = @as(u64, entry.lpCompletionKey) & TOKEN_MASK,
                    .kind = .completion,
                    .bytes = entry.dwNumberOfBytesTransferred,
                    .overlapped = overlapped,
                    .status = @truncate(entry.Internal),
                };
                count += 1;
            } else if (entry.lpCompletionKey == KEY_WAKE) {
                woken.* = true;
            } else {
                out[count] = .{
                    .token = @as(u64, entry.lpCompletionKey) & TOKEN_MASK,
                    .kind = .process_exit,
                };
                count += 1;
            }
        }
        return count;
    }
};

fn on_process_exit(context: ?*anyopaque, timer_or_wait_fired: u8) callconv(.winapi) void {
    _ = timer_or_wait_fired;
    const slot: *WaitSlot = @ptrCast(@alignCast(context.?));
    _ = win32.PostQueuedCompletionStatus(slot.port, 0, slot.key, null);
}

/// Rounds up, so a wait never ends before the deadline and the loop does not spin.
fn timeout_round_up_ms(ns: u64) win32.DWORD {
    const ms = std.math.divCeil(u64, ns, std.time.ns_per_ms) catch unreachable;
    // INFINITE is reserved: cap one below it.
    return @intCast(@min(ms, win32.INFINITE - 1));
}
