//! Native memory pressure monitor. macOS pushes levels through libdispatch
//! (`DISPATCH_SOURCE_TYPE_MEMORYPRESSURE`). Linux (`/proc/pressure/memory`, else `/proc/meminfo`)
//! and Windows (`GlobalMemoryStatusEx`) poll from `Monitor.poll` at most every
//! `POLL_INTERVAL_MS`. Each poll reads fixed stack buffers and allocates nothing.
const std = @import("std");
const builtin = @import("builtin");
const process_metrics = @import("process_metrics.zig");
pub const Level = enum(u8) {
    normal = 0,
    warn = 1,
    critical = 2,
};

pub const Callback = *const fn (ctx: ?*anyopaque, level: Level) void;

pub const DISPATCH_MEMORYPRESSURE_NORMAL: usize = 0x01;
pub const DISPATCH_MEMORYPRESSURE_WARN: usize = 0x02;
pub const DISPATCH_MEMORYPRESSURE_CRITICAL: usize = 0x04;
const DISPATCH_MEMORYPRESSURE_MASK: usize =
    DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL;
const DISPATCH_QUEUE_PRIORITY_DEFAULT: isize = 0;

const Darwin = if (builtin.os.tag == .macos) struct {
    extern "c" var _dispatch_source_type_memorypressure: anyopaque;
    extern "c" fn dispatch_get_global_queue(identifier: isize, flags: usize) ?*anyopaque;
    extern "c" fn dispatch_source_create(
        source_type: *const anyopaque,
        handle: usize,
        mask: usize,
        queue: ?*anyopaque,
    ) ?*anyopaque;
    extern "c" fn dispatch_set_context(object: *anyopaque, context: ?*anyopaque) void;
    extern "c" fn dispatch_source_set_event_handler_f(
        source: *anyopaque,
        handler: *const fn (?*anyopaque) callconv(.c) void,
    ) void;
    extern "c" fn dispatch_source_get_data(source: *anyopaque) usize;
    extern "c" fn dispatch_resume(object: *anyopaque) void;
    extern "c" fn dispatch_source_cancel(source: *anyopaque) void;
    extern "c" fn dispatch_release(object: *anyopaque) void;
} else struct {};

pub const Monitor = struct {
    pending: std.atomic.Value(u8) = .init(@backingInt(Level.normal)),
    /// The next `poll` time on a polled target (Linux, Windows).
    poll_due_ms: u64 = 0,
    source: ?*anyopaque = null,
    on_pressure: ?Callback = null,
    callback_ctx: ?*anyopaque = null,

    pub fn start(monitor: *Monitor) void {
        if (builtin.os.tag != .macos) return;
        if (monitor.source != null) return;
        const queue = Darwin.dispatch_get_global_queue(
            DISPATCH_QUEUE_PRIORITY_DEFAULT,
            0,
        ) orelse return;
        const source = Darwin.dispatch_source_create(
            &Darwin._dispatch_source_type_memorypressure,
            0,
            DISPATCH_MEMORYPRESSURE_MASK,
            queue,
        ) orelse return;
        monitor.source = source;
        Darwin.dispatch_set_context(source, monitor);
        Darwin.dispatch_source_set_event_handler_f(source, &darwin_event_handler);
        Darwin.dispatch_resume(source);
    }

    pub fn stop(monitor: *Monitor) void {
        if (builtin.os.tag != .macos) return;
        const source = monitor.source orelse return;
        monitor.source = null;
        Darwin.dispatch_source_cancel(source);
        Darwin.dispatch_release(source);
    }

    /// Consumes and returns the highest pending memory pressure level since the last call.
    pub fn take_pressure(monitor: *Monitor) ?Level {
        const raw = monitor.pending.swap(@backingInt(Level.normal), .acq_rel);
        const level: Level = @fromBackingInt(@intCast(raw));
        return switch (level) {
            .normal => null,
            .warn, .critical => level,
        };
    }

    /// Polls the system memory state on Linux and Windows at most every `POLL_INTERVAL_MS`
    /// and records a `warn` or `critical` level. macOS uses the dispatch source instead.
    pub fn poll(monitor: *Monitor, now_ms: u64) void {
        switch (builtin.os.tag) {
            .linux, .windows => {},
            else => return,
        }
        if (now_ms < monitor.poll_due_ms) return;
        monitor.poll_due_ms = now_ms +| POLL_INTERVAL_MS;
        const memory = read_system() orelse return;
        const level = level_of_system(memory);
        switch (level) {
            .normal => return,
            .warn, .critical => monitor.record_level(level),
        }
    }

    /// Translates a libdispatch memory-pressure bitmask into a closed `Level` and records it.
    pub fn handle_mask(monitor: *Monitor, mask: usize) void {
        const level = level_of_mask(mask);
        switch (level) {
            .normal => return,
            .warn, .critical => {},
        }
        monitor.record_level(level);
    }

    fn record_level(monitor: *Monitor, level: Level) void {
        const incoming = @backingInt(level);
        var current = monitor.pending.load(.acquire);
        while (incoming > current) {
            if (monitor.pending.cmpxchgWeak(current, incoming, .acq_rel, .acquire)) |actual| {
                current = actual;
            } else {
                break;
            }
        }
        if (monitor.on_pressure) |callback| {
            callback(monitor.callback_ctx, level);
        }
    }

    fn darwin_event_handler(ctx: ?*anyopaque) callconv(.c) void {
        if (builtin.os.tag != .macos) return;
        const ptr = ctx orelse return;
        const monitor: *Monitor = @ptrCast(@alignCast(ptr));
        const source = monitor.source orelse return;
        const mask = Darwin.dispatch_source_get_data(source);
        monitor.handle_mask(mask);
    }
};

/// The interval of `Monitor.poll` on the polled targets.
pub const POLL_INTERVAL_MS: u64 = 2000;
/// Available memory under these percentages of the total is `warn` / `critical`.
pub const AVAILABLE_WARN_PERCENT: u64 = 10;
pub const AVAILABLE_CRITICAL_PERCENT: u64 = 5;
/// Linux PSI `some avg10` (percent of time stalled on memory) at or over these values.
pub const STALL_WARN_PERCENT: f32 = 10;
pub const STALL_CRITICAL_PERCENT: f32 = 40;

/// The system memory state of one poll.
pub const SystemMemory = struct {
    total_bytes: u64,
    available_bytes: u64,
    /// Linux PSI `some avg10`, when `/proc/pressure/memory` is readable.
    stall_percent: ?f32 = null,
};

/// The pressure level of a polled memory state: PSI stall time first, then available memory.
pub fn level_of_system(memory: SystemMemory) Level {
    if (memory.stall_percent) |stall| {
        if (stall >= STALL_CRITICAL_PERCENT) return .critical;
        if (stall >= STALL_WARN_PERCENT) return .warn;
    }
    if (memory.total_bytes == 0) return .normal;
    const available_percent = memory.available_bytes *| 100 / memory.total_bytes;
    if (available_percent < AVAILABLE_CRITICAL_PERCENT) return .critical;
    if (available_percent < AVAILABLE_WARN_PERCENT) return .warn;
    return .normal;
}

/// Parses `MemTotal` and `MemAvailable` (kB) of `/proc/meminfo`.
pub fn parse_meminfo(text: []const u8) ?SystemMemory {
    var total_kb: ?u64 = null;
    var available_kb: ?u64 = null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const key, const rest = std.mem.cutScalar(u8, line, ':') orelse continue;
        const Key = enum { MemTotal, MemAvailable };
        const known = std.meta.stringToEnum(Key, key) orelse continue;
        var fields = std.mem.tokenizeScalar(u8, rest, ' ');
        const value = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch
            return null;
        switch (known) {
            .MemTotal => total_kb = value,
            .MemAvailable => available_kb = value,
        }
    }
    return .{
        .total_bytes = (total_kb orelse return null) *| 1024,
        .available_bytes = (available_kb orelse return null) *| 1024,
    };
}

/// Parses `avg10` of the `some` line of `/proc/pressure/memory`.
pub fn parse_psi_some_avg10(text: []const u8) ?f32 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "some ")) continue;
        var fields = std.mem.tokenizeScalar(u8, line[5..], ' ');
        while (fields.next()) |field| {
            const name, const value = std.mem.cutScalar(u8, field, '=') orelse continue;
            if (std.meta.stringToEnum(enum { avg10 }, name) == null) continue;
            return std.fmt.parseFloat(f32, value) catch null;
        }
    }
    return null;
}

const WindowsMemory = if (builtin.os.tag == .windows) struct {
    const MemoryStatus = extern struct {
        length: u32,
        memory_load: u32,
        total_physical: u64,
        available_physical: u64,
        total_page_file: u64,
        available_page_file: u64,
        total_virtual: u64,
        available_virtual: u64,
        available_extended_virtual: u64,
    };
    extern "kernel32" fn GlobalMemoryStatusEx(status: *MemoryStatus) callconv(.winapi) c_int;
} else struct {};

/// Reads the system memory state on Linux and Windows; null elsewhere or on a read failure.
pub fn read_system() ?SystemMemory {
    switch (builtin.os.tag) {
        .linux => {
            var buffer: [4096]u8 = undefined;
            const text = process_metrics.read_proc_file("/proc/meminfo", &buffer) orelse
                return null;
            var memory = parse_meminfo(text) orelse return null;
            var psi_buffer: [512]u8 = undefined;
            if (process_metrics.read_proc_file("/proc/pressure/memory", &psi_buffer)) |psi| {
                memory.stall_percent = parse_psi_some_avg10(psi);
            }
            return memory;
        },
        .windows => {
            var status: WindowsMemory.MemoryStatus = undefined;
            status.length = @sizeOf(WindowsMemory.MemoryStatus);
            if (WindowsMemory.GlobalMemoryStatusEx(&status) == 0) return null;
            return .{
                .total_bytes = status.total_physical,
                .available_bytes = status.available_physical,
            };
        },
        else => return null,
    }
}

pub fn level_of_mask(mask: usize) Level {
    if (mask & DISPATCH_MEMORYPRESSURE_CRITICAL != 0) return .critical;
    if (mask & DISPATCH_MEMORYPRESSURE_WARN != 0) return .warn;
    return .normal;
}
/// Callback invoked by `trim_warm_pool` to trim a warm session pool under memory pressure.
pub const TrimFn = *const fn (ctx: *anyopaque, critical: bool) usize;

/// Trims a warm session cache pool for `level` via `trim_fn`, returning estimated bytes freed.
pub fn trim_warm_pool(ctx: *anyopaque, trim_fn: TrimFn, level: Level) usize {
    return switch (level) {
        .normal => 0,
        .warn => trim_fn(ctx, false),
        .critical => trim_fn(ctx, true),
    };
}
const testing = std.testing;
const measure_cache = @import("measure_cache.zig");
const ImageStore = @import("image_store.zig");
const paint = @import("paint.zig");
const font = @import("font.zig");

test "memory pressure: mask escalation, callback, and cache trim" {
    const gpa = testing.allocator;
    const State = struct {
        cache: measure_cache.Cache = .{},
        para_cache: measure_cache.ParaCache,
        placed_runs: paint.PlacedRunCache,
        images: ImageStore = .init(.{}),
        last_level: Level = .normal,
        calls: u32 = 0,
        freed_bytes: u64 = 0,

        fn on_pressure(raw: ?*anyopaque, level: Level) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.last_level = level;
            self.cache.clear();
            self.para_cache.clear();
            self.placed_runs.clear();
            self.freed_bytes += self.images.trim_textures(testing.allocator, level == .critical);
        }
    };

    var fonts: font.Fonts = try .init();
    defer fonts.deinit();
    const scale: paint.Scale = .{ .logical = .{ .width = 800, .height = 600 }, .density = 1 };
    const measure_state: paint.MeasureState = .of(&fonts, scale);

    var state: State = .{
        .para_cache = try .init(gpa),
        .placed_runs = try .init(gpa),
    };
    defer state.para_cache.deinit(gpa);
    defer state.placed_runs.deinit(gpa);
    defer state.images.deinit(gpa);

    // Populate measure_cache and verify a hit before memory pressure.
    const first = state.cache.measure(&measure_state, &fonts, .{}, "pressure-test", scale);
    try testing.expectEqual(.miss, first.outcome);
    const second = state.cache.measure(&measure_state, &fonts, .{}, "pressure-test", scale);
    try testing.expectEqual(.hit, second.outcome);

    // Populate image_store with a decoded RGBA texture.
    const id = try state.images.insert(gpa, "pressure", .{
        .ready = .{
            .dimensions = .{ .width = 8, .height = 8 },
            .texture = .{ .rgba = try gpa.alloc(u8, 8 * 8 * 4) },
        },
    });
    try testing.expect(state.images.info(id) != null);

    var monitor: Monitor = .{
        .on_pressure = &State.on_pressure,
        .callback_ctx = &state,
    };
    monitor.start();
    defer monitor.stop();

    // Normal mask does not trigger trim.
    monitor.handle_mask(DISPATCH_MEMORYPRESSURE_NORMAL);
    try testing.expectEqual(@as(?Level, null), monitor.take_pressure());
    try testing.expectEqual(@as(u32, 0), state.calls);

    // Warning escalates to critical and invokes trim callback.
    monitor.handle_mask(DISPATCH_MEMORYPRESSURE_WARN);
    monitor.handle_mask(DISPATCH_MEMORYPRESSURE_CRITICAL);
    try testing.expectEqual(@as(?Level, .critical), monitor.take_pressure());
    try testing.expectEqual(@as(?Level, null), monitor.take_pressure());
    try testing.expectEqual(@as(u32, 2), state.calls);
    try testing.expectEqual(Level.critical, state.last_level);
    try testing.expectEqual(@as(u64, 8 * 8 * 4), state.freed_bytes);
    try testing.expectEqual(@as(u64, 0), state.images.texture_bytes);

    // Cleared measure_cache misses on the previously cached entry.
    const after = state.cache.measure(&measure_state, &fonts, .{}, "pressure-test", scale);
    try testing.expectEqual(.miss, after.outcome);
}

test "memory pressure: parses /proc/meminfo and PSI and maps levels" {
    const meminfo = "MemTotal:       16000000 kB\nMemFree:  100 kB\nMemAvailable:    1200000 kB\n";
    const memory = parse_meminfo(meminfo) orelse return error.TestExpectedMeminfo;
    try testing.expectEqual(16000000 * 1024, memory.total_bytes);
    try testing.expectEqual(1200000 * 1024, memory.available_bytes);
    try testing.expectEqual(Level.warn, level_of_system(memory));
    try testing.expectEqual(null, parse_meminfo("MemTotal: 10 kB\n"));
    const psi = "some avg10=42.50 avg60=1.00 avg300=0.00 total=1\nfull avg10=0.00 total=0\n";
    try testing.expectEqual(42.5, parse_psi_some_avg10(psi));
    try testing.expectEqual(Level.critical, level_of_system(.{
        .total_bytes = 100,
        .available_bytes = 90,
        .stall_percent = 42.5,
    }));
    const low: SystemMemory = .{ .total_bytes = 100, .available_bytes = 4 };
    try testing.expectEqual(Level.critical, level_of_system(low));
    const half: SystemMemory = .{ .total_bytes = 100, .available_bytes = 50 };
    try testing.expectEqual(Level.normal, level_of_system(half));
}

test "memory pressure: trim_warm_pool halves warm sessions on warn and clears on critical" {
    const MockPool = struct {
        entries: usize = 4,
        bytes_per_entry: usize = 1024,

        fn trim(raw: *anyopaque, critical: bool) usize {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const before = self.entries * self.bytes_per_entry;
            self.entries = if (critical) 0 else self.entries / 2;
            return before - self.entries * self.bytes_per_entry;
        }
    };

    var pool: MockPool = .{};
    try testing.expectEqual(@as(usize, 0), trim_warm_pool(&pool, &MockPool.trim, .normal));
    try testing.expectEqual(@as(usize, 4), pool.entries);

    try testing.expectEqual(@as(usize, 2048), trim_warm_pool(&pool, &MockPool.trim, .warn));
    try testing.expectEqual(@as(usize, 2), pool.entries);

    try testing.expectEqual(@as(usize, 2048), trim_warm_pool(&pool, &MockPool.trim, .critical));
    try testing.expectEqual(@as(usize, 0), pool.entries);
}
