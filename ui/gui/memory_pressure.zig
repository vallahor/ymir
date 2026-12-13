//! Native macOS memory pressure monitor using libdispatch (`DISPATCH_SOURCE_TYPE_MEMORYPRESSURE`).
//! On non-macOS targets all lifecycle calls are safe no-ops.
const std = @import("std");
const builtin = @import("builtin");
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
