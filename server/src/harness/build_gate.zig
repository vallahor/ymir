//! The disk floor and the build slots of a heavy build command (`zig build`, `zig build-exe`,
//! `zig test`). Parallel subagents each kept a build cache of 2 to 12 GiB and built at the same
//! time, and free disk fell from 19 to 7 GiB. docs/resource-strategy.md (26151b2d), sections 2
//! and 3, gives the floor (no new build below 8 GiB free); default is 4 `build` slots.
//!
//! Before a heavy build starts: free disk under the floor refuses it, and no command runs. Then
//! the build takes one of the host's slots: an exclusive record lock on `slot-N.lock` in the
//! slots folder, which every runner process of the host shares. While all slots are held, the
//! call waits and its status says so. A waiter holds no slot (lesson 130), and a record lock
//! ends with its process, so a killed holder frees its slot (the dead-holder deadlock of the
//! gate-hold lesson). The caller releases the slot when the build ends, also when it fails.
//!
// no reference test: git -C /Users/vallahor/projects/odin/ymir grep -n -i -E
// "disk|statfs|free_bytes" a0301b53d -- src (no disk guard or build slot; resource-strategy.md
// section 6 says the same).

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const FileLock = @import("../platform/file_lock.zig");
const status = @import("status.zig");

pub const KIB: u64 = 1 << 10;
pub const MIB: u64 = 1 << 20;
pub const GIB: u64 = 1 << 30;
/// Bounded cache folder walk limits (shared by disk{} and remove{}).
pub const CACHE_WALK_ENTRIES_MAX: u32 = 200_000;
pub const CACHE_WALK_DEPTH_MAX: u8 = 64;

/// Closed set of build cache folder names that remove{} may delete.
pub const CacheDir = enum {
    zig_cache,
    zig_out,
    zig_pkg,

    pub fn dir_name(self: CacheDir) []const u8 {
        return switch (self) {
            .zig_cache => ".zig-cache",
            .zig_out => "zig-out",
            .zig_pkg => "zig-pkg",
        };
    }

    pub fn parse(name: []const u8) ?CacheDir {
        return CACHE_DIR_NAMES.get(name);
    }
};

const CACHE_DIR_NAMES = std.StaticStringMap(CacheDir).initComptime(.{
    .{ "zig-cache", .zig_cache },
    .{ ".zig-cache", .zig_cache },
    .{ "zig-out", .zig_out },
    .{ "zig-pkg", .zig_pkg },
});

/// resource-strategy.md section 3: the `hold` level, no new build below 8 GiB free.
pub const FLOOR_BYTES_DEFAULT: u64 = 8 * GIB;
/// Default concurrent heavy builds (raised from 2 to 4 by user request).
pub const SLOTS_DEFAULT: u32 = 4;
pub const SLOTS_MAX: u32 = 16;
/// The wait between two looks at the slots.
pub const POLL_MS: u32 = 200;

pub const Config = struct {
    /// The folder of the slot lock files, shared by the host's runners; "": no slots.
    slots_dir: []const u8 = "",
    slots: u32 = SLOTS_DEFAULT,
    /// 0: no floor.
    floor_bytes: u64 = FLOOR_BYTES_DEFAULT,
};

/// A held build slot; `release` frees it.
pub const Slot = struct {
    lock: FileLock,

    pub fn release(slot: *Slot, io: Io) void {
        slot.lock.release(io);
        slot.* = undefined;
    }
};

/// True when the command runs a Zig build or test: `zig` as a word, then `build`, `build-*`
/// or `test`. A match in a quoted text or a comment counts too: the safer side holds a slot.
pub fn is_heavy(command: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, command, from, "zig")) |at| {
        from = at + "zig".len;
        if (at > 0 and is_word(command[at - 1])) continue;
        const rest = command[from..];
        const verb = std.mem.trimStart(u8, rest, " \t");
        if (verb.len == rest.len) continue;
        if (starts_word(verb, "build", true) or starts_word(verb, "test", false)) return true;
    }
    return false;
}

fn is_word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn starts_word(text: []const u8, word: []const u8, dash: bool) bool {
    if (!std.mem.startsWith(u8, text, word)) return false;
    if (text.len == word.len) return true;
    const next = text[word.len];
    if (dash and next == '-') return true;
    return !is_word(next);
}

/// The refusal of a heavy build when the volume of `free` bytes is under `floor`; null: the
/// build may run.
pub fn floor_refusal(
    arena: std.mem.Allocator,
    free: u64,
    floor: u64,
) error{OutOfMemory}!?[]const u8 {
    if (free >= floor) return null;
    return try arena.print(
        "Refused: the disk has {d:.1} GiB free, below the build floor of {d:.1} GiB. " ++
            "No command ran. Free disk space first: delete the build folders of ended work " ++
            "(.zig-cache, zig-out), or report the block. Then run the build again.",
        .{ gib(free), gib(floor) },
    );
}

/// The refusal of a heavy build that waited `wait_ms` for a slot.
pub fn wait_refusal(
    arena: std.mem.Allocator,
    slots: u32,
    wait_ms: u64,
) error{OutOfMemory}![]const u8 {
    return arena.print(
        "Refused: no build slot became free in {d} s ({d}/{d} held). No command ran. " ++
            "Run the build again when another build ends.",
        .{ @divFloor(wait_ms, std.time.ms_per_s), slots, slots },
    );
}

/// resource-strategy.md section 3: the `warn` level, one notice below 16 GiB free.
pub const WARN_BYTES_DEFAULT: u64 = 16 * GIB;
/// resource-strategy.md section 3: the `resume` level; a critical disk stays critical until it.
pub const RESUME_BYTES_DEFAULT: u64 = 12 * GIB;

/// The disk level of a volume. `critical` is the `hold` level of resource-strategy.md: free
/// disk under the build floor, where `floor_refusal` refuses each heavy build.
pub const Level = enum { ok, warn, critical };

/// The level of `free` bytes after `current`, for the build floor `floor`. A critical disk
/// stays critical until RESUME_BYTES_DEFAULT (or the floor, when it is higher), so a disk
/// near the floor does not flap between two notices.
pub fn level_of(current: Level, free: u64, floor: u64) Level {
    if (free < floor) return .critical;
    if (current == .critical and free < @max(floor, RESUME_BYTES_DEFAULT)) return .critical;
    if (free < WARN_BYTES_DEFAULT) return .warn;
    return .ok;
}

/// True when `next` is a worse level than `current`: only a fall sends a notice.
pub fn worse(next: Level, current: Level) bool {
    return @backingInt(next) > @backingInt(current);
}

/// The notice of a disk that fell to `level`; null for `ok`.
pub fn level_notice(
    arena: std.mem.Allocator,
    level: Level,
    free: u64,
    floor: u64,
) error{OutOfMemory}!?[]const u8 {
    return switch (level) {
        .ok => null,
        .warn => try arena.print(
            "[ymir disk] The disk has {d:.1} GiB free, below the warn level of {d:.1} GiB. " ++
                "Builds are refused below {d:.1} GiB. Free disk space: delete the build " ++
                "folders of ended work (.zig-cache, zig-out, zig-pkg).",
            .{ gib(free), gib(WARN_BYTES_DEFAULT), gib(floor) },
        ),
        .critical => try arena.print(
            "[ymir disk] The disk has {d:.1} GiB free, below the build floor of {d:.1} GiB. " ++
                "New builds are refused; running builds go on. Free disk space now: delete " ++
                "the build folders of ended work (.zig-cache, zig-out, zig-pkg), or report " ++
                "the block.",
            .{ gib(free), gib(floor) },
        ),
    };
}

fn gib(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(GIB));
}

fn format_gib_value(
    arena: std.mem.Allocator,
    bytes: u64,
) error{OutOfMemory}![]const u8 {
    if (bytes % GIB == 0) return arena.print("{d}", .{bytes / GIB});
    return arena.print("{d:.1}", .{gib(bytes)});
}

/// Returns `"disk N GiB free"` only when free disk is below `WARN_BYTES_DEFAULT` (16 GiB).
pub fn warn_line(
    arena: std.mem.Allocator,
    free_bytes_opt: ?u64,
) error{OutOfMemory}!?[]const u8 {
    const free = free_bytes_opt orelse return null;
    if (free >= WARN_BYTES_DEFAULT) return null;
    return try arena.print("disk {d} GiB free", .{free / GIB});
}

/// Error text for `disk{floor=N}` when free bytes are below `floor`; null when at or above it.
pub fn disk_floor_error(
    arena: std.mem.Allocator,
    free: u64,
    floor: u64,
    build_floor: u64,
) error{OutOfMemory}!?[]const u8 {
    if (free >= floor) return null;
    const floor_str = try format_gib_value(arena, floor);
    const build_str = try format_gib_value(arena, build_floor);
    return try arena.print(
        "disk: {d} GiB free, under the floor of {s} GiB (a heavy build is refused under {s} GiB)",
        .{ free / GIB, floor_str, build_str },
    );
}

/// Human-readable size for cache folders (`2.9 GiB`, `412 MiB`, `4 KiB`, `512 B`).
pub fn format_bytes(
    arena: std.mem.Allocator,
    bytes: u64,
) error{OutOfMemory}![]const u8 {
    if (bytes >= GIB) return arena.print("{d:.1} GiB", .{gib(bytes)});
    if (bytes >= MIB) return arena.print("{d} MiB", .{bytes / MIB});
    if (bytes >= KIB) return arena.print("{d} KiB", .{bytes / KIB});
    return arena.print("{d} B", .{bytes});
}

pub const DirSize = struct {
    bytes: u64 = 0,
    truncated: bool = false,
};

/// Bounded size walk of a real directory; returns null when `path` is missing, a symlink, or
/// not a directory. Never follows symbolic links.
pub fn dir_size_bytes(
    io: Io,
    path: []const u8,
    stop: *const std.atomic.Value(bool),
) ?DirSize {
    const root_stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch
        return null;
    if (root_stat.kind != .directory) return null;
    var root_dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return null;
    defer root_dir.close(io);
    var total: DirSize = .{};
    var entries: u32 = 0;
    walk_dir_size(io, root_dir, 0, stop, &entries, &total);
    return total;
}

fn walk_dir_size(
    io: Io,
    dir: Io.Dir,
    depth: u8,
    stop: *const std.atomic.Value(bool),
    entries: *u32,
    total: *DirSize,
) void {
    if (depth >= CACHE_WALK_DEPTH_MAX) {
        total.truncated = true;
        return;
    }
    var it = dir.iterate();
    while (true) {
        if (entries.* >= CACHE_WALK_ENTRIES_MAX or stop.load(.acquire)) {
            total.truncated = true;
            return;
        }
        const maybe = it.next(io) catch return;
        const entry = maybe orelse return;
        entries.* += 1;
        switch (entry.kind) {
            .file => {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch
                    continue;
                if (st.kind == .file) total.bytes +|= st.size;
            },
            .directory => {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch
                    continue;
                if (st.kind != .directory) continue;
                var child = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer child.close(io);
                walk_dir_size(io, child, depth + 1, stop, entries, total);
            },
            else => {},
        }
    }
}

/// The bytes free for the user on the volume of `path`; null: not measured (no such path, an
/// unsupported system). Unmeasured disk does not refuse a build.
pub fn free_bytes(path: []const u8) ?u64 {
    if (Statvfs == void) return null;
    var buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len == 0 or path.len > std.fs.max_path_bytes) return null;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    var facts: Statvfs = undefined;
    if (statvfs(buffer[0..path.len :0], &facts) != 0) return null;
    return std.math.mul(u64, facts.bavail, facts.frsize) catch std.math.maxInt(u64);
}

/// The head of `struct statvfs` (the C library's); `rest` covers the fields after it.
const Statvfs = switch (builtin.os.tag) {
    .linux => if (@sizeOf(c_ulong) == 8) extern struct {
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: u64,
        bfree: u64,
        bavail: u64,
        rest: [16]u64,
    } else void,
    .macos => extern struct {
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: c_uint,
        bfree: c_uint,
        bavail: c_uint,
        rest: [16]u64,
    },
    else => void,
};

extern "c" fn statvfs(path: [*:0]const u8, facts: *Statvfs) c_int;

pub const Taken = union(enum) {
    slot: Slot,
    /// No slots folder, or it does not open: the build runs without a slot.
    unlimited,
    stopped,
    timed_out,
};

/// Takes a free slot. While all are held, publishes one wait line on `observer` and looks
/// again each POLL_MS, until `stop` or `wait_ms`.
pub fn take(
    io: Io,
    config: Config,
    stop: *const std.atomic.Value(bool),
    wait_ms: u64,
    observer: ?status.Observer,
) Taken {
    if (config.slots_dir.len == 0) return .unlimited;
    assert(config.slots > 0 and config.slots <= SLOTS_MAX);
    const start = Io.Timestamp.now(io, .awake);
    var shown = false;
    // Each pass is one look at every slot; `wait_ms` bounds the loop.
    while (true) {
        switch (try_take(io, config)) {
            .slot => |slot| return .{ .slot = slot },
            .unavailable => return .unlimited,
            .busy => {},
        }
        if (stop.load(.acquire)) return .stopped;
        if (!shown) if (observer) |seen| {
            var line_buffer: [64]u8 = undefined;
            const line = std.mem.print(&line_buffer, "waiting: build ({d}/{d} held)", .{
                config.slots, config.slots,
            }) catch unreachable;
            seen.publish(seen.context, line);
        };
        shown = true;
        const waited: u64 = @intCast(@max(0, start.untilNow(io, .awake).toMilliseconds()));
        if (waited >= wait_ms) return .timed_out;
        io.sleep(.fromMilliseconds(POLL_MS), .awake) catch return .stopped;
    }
}

const Try = union(enum) { slot: Slot, busy, unavailable };

fn try_take(io: Io, config: Config) Try {
    Io.Dir.cwd().createDirPath(io, config.slots_dir) catch return .unavailable;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    for (0..config.slots) |index| {
        const path = std.mem.print(&path_buffer, "{s}{c}slot-{d}.lock", .{
            config.slots_dir, std.fs.path.sep, index,
        }) catch return .unavailable;
        if (FileLock.acquire(io, path, 0)) |lock| {
            return .{ .slot = .{ .lock = lock } };
        } else |err| switch (err) {
            error.Timeout => {},
            error.Unavailable => return .unavailable,
        }
    }
    return .busy;
}

const testing = std.testing;

fn test_config(arena: std.mem.Allocator, tmp: *testing.TmpDir) !Config {
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    return .{ .slots_dir = try std.fs.path.join(arena, &.{ base, "slots" }), .slots = 2 };
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none)
test "build gate: heavy commands are Zig builds and tests" {
    try testing.expect(is_heavy("zig build -j2"));
    try testing.expect(is_heavy("cd server && zig build test -Dfilter=x"));
    try testing.expect(is_heavy("/opt/zig/zig  test a.zig"));
    try testing.expect(is_heavy("zig build-exe main.zig"));
    try testing.expect(is_heavy("make;zig build"));
    try testing.expect(!is_heavy("echo hi"));
    try testing.expect(!is_heavy("zig fmt --check ."));
    try testing.expect(!is_heavy("zig version"));
    try testing.expect(!is_heavy("ls zig-out/build"));
    try testing.expect(!is_heavy("cat notzig build"));
    try testing.expect(!is_heavy("zig testing"));
    try testing.expect(!is_heavy("zig"));
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none)
test "build gate: free disk under the floor refuses the build with both amounts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = (try floor_refusal(arena.allocator(), 7 * GIB, FLOOR_BYTES_DEFAULT)).?;
    try testing.expectEqualStrings(
        "Refused: the disk has 7.0 GiB free, below the build floor of 8.0 GiB. " ++
            "No command ran. Free disk space first: delete the build folders of ended work " ++
            "(.zig-cache, zig-out), or report the block. Then run the build again.",
        text,
    );
    try testing.expectEqual(null, try floor_refusal(arena.allocator(), 8 * GIB, 8 * GIB));
    try testing.expectEqual(null, try floor_refusal(arena.allocator(), 0, 0));
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none);
// the levels and the order are resource-strategy.md section 3 (26151b2d).
test "build gate: the disk warns below 16 GiB, is critical below the floor, resumes at 12 GiB" {
    const floor = FLOOR_BYTES_DEFAULT;
    try testing.expectEqual(Level.ok, level_of(.ok, 16 * GIB, floor));
    try testing.expectEqual(Level.warn, level_of(.ok, 16 * GIB - 1, floor));
    try testing.expectEqual(Level.warn, level_of(.ok, 8 * GIB, floor));
    try testing.expectEqual(Level.critical, level_of(.warn, 8 * GIB - 1, floor));
    // Hysteresis: a critical disk stays critical until 12 GiB, then it is a warn again.
    try testing.expectEqual(Level.critical, level_of(.critical, 12 * GIB - 1, floor));
    try testing.expectEqual(Level.warn, level_of(.critical, 12 * GIB, floor));
    try testing.expectEqual(Level.warn, level_of(.warn, 9 * GIB, floor));
    try testing.expectEqual(Level.ok, level_of(.critical, 20 * GIB, floor));
    try testing.expect(worse(.warn, .ok));
    try testing.expect(worse(.critical, .warn));
    try testing.expect(!worse(.warn, .critical));
    try testing.expect(!worse(.warn, .warn));
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none)
test "build gate: the disk notices name the free space, the level and the build folders" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const floor = FLOOR_BYTES_DEFAULT;
    try testing.expectEqualStrings(
        "[ymir disk] The disk has 14.0 GiB free, below the warn level of 16.0 GiB. Builds " ++
            "are refused below 8.0 GiB. Free disk space: delete the build folders of ended " ++
            "work (.zig-cache, zig-out, zig-pkg).",
        (try level_notice(arena.allocator(), .warn, 14 * GIB, floor)).?,
    );
    try testing.expectEqualStrings(
        "[ymir disk] The disk has 7.5 GiB free, below the build floor of 8.0 GiB. New builds " ++
            "are refused; running builds go on. Free disk space now: delete the build folders " ++
            "of ended work (.zig-cache, zig-out, zig-pkg), or report the block.",
        (try level_notice(arena.allocator(), .critical, 15 * GIB / 2, floor)).?,
    );
    try testing.expectEqual(null, try level_notice(arena.allocator(), .ok, 20 * GIB, floor));
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none)
test "build gate: free bytes of a real folder are measured" {
    // skip: statvfs is not available on this OS.
    if (Statvfs == void) return error.SkipZigTest;
    try testing.expect(free_bytes("/").? > 0);
    try testing.expectEqual(null, free_bytes("/nonexistent-ymir-folder/x"));
}

const Waiter = struct {
    config: Config,
    stop: std.atomic.Value(bool) = .init(false),
    taken: std.atomic.Value(bool) = .init(false),
    waiting: Io.Event = .unset,
    done: ?*Io.Event = null,
    result: Taken = .unlimited,
    lines: u32 = 0,

    fn publish(context: *anyopaque, line: []const u8) void {
        const waiter: *Waiter = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, line, "waiting: build (2/2 held)")) {
            waiter.lines += 1;
            waiter.waiting.set(testing.io);
        }
    }

    fn run(waiter: *Waiter) void {
        waiter.result = take(testing.io, waiter.config, &waiter.stop, 30_000, .{
            .context = waiter,
            .publish = publish,
        });
        waiter.taken.store(true, .release);
        if (waiter.done) |ev| ev.set(testing.io);
    }
};

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none)
test "build gate: a third build waits while two hold the slots, then takes the freed one" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const config = try test_config(arena.allocator(), &tmp);
    const never: std.atomic.Value(bool) = .init(false);
    var first = take(io, config, &never, 0, null).slot;
    var second = take(io, config, &never, 0, null).slot;
    // All slots held: a look with no wait time ends at once.
    try testing.expect(take(io, config, &never, 0, null) == .timed_out);
    var waiter: Waiter = .{ .config = config };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    try waiter.waiting.waitTimeout(io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });
    try testing.expect(!waiter.taken.load(.acquire));
    first.release(io);
    thread.join();
    try testing.expect(waiter.result == .slot);
    try testing.expectEqual(1, waiter.lines);
    // The waiter took the freed slot; none is left.
    try testing.expect(take(io, config, &never, 0, null) == .timed_out);
    waiter.result.slot.release(io);
    second.release(io);
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none)
test "build gate: waiters hold no slot, a stop ends a wait, no folder means no limit" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const config = try test_config(arena.allocator(), &tmp);
    const never: std.atomic.Value(bool) = .init(false);
    var first = take(io, config, &never, 0, null).slot;
    var second = take(io, config, &never, 0, null).slot;
    // Two waiters while all slots are held (lesson 130): one release lets one in, not none.
    var any_taken: Io.Event = .unset;
    var waiters: [2]Waiter = .{
        .{ .config = config, .done = &any_taken },
        .{ .config = config, .done = &any_taken },
    };
    var threads: [2]std.Thread = undefined;
    for (&threads, &waiters) |*thread, *waiter| {
        thread.* = try std.Thread.spawn(.{}, Waiter.run, .{waiter});
    }
    for (&waiters) |*waiter| {
        try waiter.waiting.waitTimeout(io, .{
            .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
        });
    }
    first.release(io);
    try any_taken.waitTimeout(io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(30) },
    });
    const taken_count: u32 = @intFromBool(waiters[0].taken.load(.acquire)) +
        @intFromBool(waiters[1].taken.load(.acquire));
    try testing.expectEqual(1, taken_count);
    const late: u32 = if (waiters[0].taken.load(.acquire)) 1 else 0;
    waiters[late].stop.store(true, .release);
    for (threads) |thread| thread.join();
    try testing.expect(waiters[late].result == .stopped);
    waiters[1 - late].result.slot.release(io);
    second.release(io);
    try testing.expect(take(io, .{}, &never, 0, null) == .unlimited);
}

test "disk: build_gate floor error, warn line, cache enum and bounded size walk" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(CacheDir.zig_cache, CacheDir.parse("zig-cache").?);
    try testing.expectEqual(CacheDir.zig_cache, CacheDir.parse(".zig-cache").?);
    try testing.expectEqual(CacheDir.zig_out, CacheDir.parse("zig-out").?);
    try testing.expectEqual(CacheDir.zig_pkg, CacheDir.parse("zig-pkg").?);
    try testing.expectEqual(@as(?CacheDir, null), CacheDir.parse("src"));
    try testing.expectEqualStrings(".zig-cache", CacheDir.zig_cache.dir_name());

    try testing.expect((try warn_line(arena, null)) == null);
    try testing.expect((try warn_line(arena, WARN_BYTES_DEFAULT)) == null);
    try testing.expectEqualStrings("disk 11 GiB free", (try warn_line(arena, 11 * GIB)).?);

    try testing.expect((try disk_floor_error(arena, 13 * GIB, 13 * GIB, FLOOR_BYTES_DEFAULT)) ==
        null);
    const err_text = (try disk_floor_error(arena, 7 * GIB, 13 * GIB, FLOOR_BYTES_DEFAULT)).?;
    try testing.expectEqualStrings(
        "disk: 7 GiB free, under the floor of 13 GiB (a heavy build is refused under 8 GiB)",
        err_text,
    );

    try testing.expectEqualStrings("2.9 GiB", try format_bytes(arena, 3_113_851_289));
    try testing.expectEqualStrings("412 MiB", try format_bytes(arena, 412 * MIB));
    try testing.expectEqualStrings("4 KiB", try format_bytes(arena, 4 * KIB));
    try testing.expectEqualStrings("512 B", try format_bytes(arena, 512));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, ".zig-cache/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zig-cache/a.bin", .data = "123456" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zig-cache/sub/b.bin", .data = "7890" });
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/big.bin", .data = "01234567890123456789" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const outside = try std.fs.path.join(arena, &.{ base, "outside" });
    try tmp.dir.symLink(io, outside, ".zig-cache/link_dir", .{ .is_directory = true });
    try tmp.dir.symLink(io, outside, "linked_cache", .{ .is_directory = true });

    const never: std.atomic.Value(bool) = .init(false);
    const cache_path = try std.fs.path.join(arena, &.{ base, ".zig-cache" });
    const sz = dir_size_bytes(io, cache_path, &never).?;
    try testing.expectEqual(@as(u64, 10), sz.bytes);
    try testing.expect(!sz.truncated);

    const linked_path = try std.fs.path.join(arena, &.{ base, "linked_cache" });
    try testing.expectEqual(@as(?DirSize, null), dir_size_bytes(io, linked_path, &never));
}
