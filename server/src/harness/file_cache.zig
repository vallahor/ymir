//! File bytes kept for one script. A path index finds a row in O(1). Each hit copies
//! under the lock into memory made before the lock; the copy checks the row again. The
//! caller opens the admitted file before lookup, including on a hit.
const Cache = @This();
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
pub const BYTES_MAX = 32 << 20;
const FILES_MAX = 4096;
const Stamp = @import("defs_cache.zig").Stamp;

fn stamp_of(stat: Io.File.Stat) ?Stamp {
    if (stat.kind != .file or stat.size > BYTES_MAX) return null;
    if (stat.inode == 0 or stat.ctime.nanoseconds == 0) return null;
    return Stamp.from_stat(stat);
}
const File = struct { path: []u8, data: []u8, stamp: Stamp };
files: std.MultiArrayList(File) = .empty,
/// Path to its row in `files`. Each key is the `path` bytes of its own row.
index: std.hash_map.String(u32) = .empty,
rwlock: Io.RwLock = .init,
held: usize = 0,
fn drop_all(cache: *Cache, gpa: Allocator) void {
    cache.index.deinit(gpa);
    cache.index = .empty;
    for (cache.files.items(.path)) |p| gpa.free(p);
    for (cache.files.items(.data)) |data| gpa.free(data);
    cache.files.deinit(gpa);
    cache.files = .empty;
    cache.held = 0;
}

/// The caller removed the row's index entry. The last row moves into the hole.
fn remove_row(cache: *Cache, gpa: Allocator, row: u32) void {
    assert(row < cache.files.len);
    const old = cache.files.get(row);
    cache.held -= old.data.len;
    cache.files.swapRemove(row);
    if (row < cache.files.len) {
        const moved = cache.index.getPtr(cache.files.items(.path)[row]) orelse unreachable;
        moved.* = row;
    }
    gpa.free(old.path);
    gpa.free(old.data);
    assert(cache.index.count() == cache.files.len);
}

/// The row of `path` when its stamp is `stamp`. The caller holds the lock.
fn row_of(cache: *const Cache, path: []const u8, stamp: Stamp) ?u32 {
    const row = cache.index.get(path) orelse return null;
    if (!std.meta.eql(stamp, cache.files.items(.stamp)[row])) return null;
    return row;
}

fn holds(cache: *Cache, io: Io, path: []const u8, stamp: Stamp) bool {
    cache.rwlock.lockSharedUncancelable(io);
    defer cache.rwlock.unlockShared(io);
    return cache.row_of(path, stamp) != null;
}

/// Checks the row again: it may have changed since `holds`.
fn copy_into(cache: *Cache, io: Io, path: []const u8, stamp: Stamp, out: []u8) bool {
    cache.rwlock.lockSharedUncancelable(io);
    defer cache.rwlock.unlockShared(io);
    const row = cache.row_of(path, stamp) orelse return false;
    const data = cache.files.items(.data)[row];
    assert(data.len == out.len);
    @memcpy(out, data);
    return true;
}

pub fn clear(
    cache: *Cache,
    io: Io,
    gpa: Allocator,
) void {
    cache.rwlock.lockUncancelable(io);
    defer cache.rwlock.unlock(io);
    cache.drop_all(gpa);
}
/// A valid hit has the identity of the file the caller still holds open. A
/// caller with a smaller limit must use its normal overflow/error path.
pub fn get(
    cache: *Cache,
    io: Io,
    arena: Allocator,
    path: []const u8,
    stat: Io.File.Stat,
    max: usize,
) Allocator.Error!?[]u8 {
    if (stat.size > max) return null;
    const stamp = stamp_of(stat) orelse return null;
    if (!cache.holds(io, path, stamp)) return null;
    const out = try arena.alloc(u8, @intCast(stamp.size));
    if (cache.copy_into(io, path, stamp, out)) return out;
    arena.free(out);
    return null;
}

/// `before` and `after` describe the same open handle around the read. An edit
/// may seed from the handle that wrote the new bytes, not a later path stat.
pub fn keep(
    cache: *Cache,
    io: Io,
    gpa: Allocator,
    path: []const u8,
    before: Io.File.Stat,
    after: Io.File.Stat,
    data: []const u8,
) Allocator.Error!void {
    const stamp = stamp_of(before) orelse return;
    if (data.len != stamp.size or !std.meta.eql(stamp, stamp_of(after) orelse return)) return;
    const owned = try gpa.dupe(u8, data);
    errdefer gpa.free(owned);
    const key = try gpa.dupe(u8, path);
    errdefer gpa.free(key);
    cache.rwlock.lockUncancelable(io);
    defer cache.rwlock.unlock(io);
    if (cache.index.fetchRemove(path)) |old| cache.remove_row(gpa, old.value);
    if (cache.held + data.len > BYTES_MAX or cache.files.len >= FILES_MAX) cache.drop_all(gpa);
    try cache.files.ensureUnusedCapacity(gpa, 1);
    try cache.index.ensureUnusedCapacity(gpa, 1);
    errdefer comptime unreachable;
    const row: u32 = @intCast(cache.files.len);
    cache.files.appendAssumeCapacity(.{ .path = key, .data = owned, .stamp = stamp });
    cache.index.putAssumeCapacityNoClobber(key, row);
    cache.held += data.len;
    assert(cache.held <= BYTES_MAX);
    assert(cache.index.count() == cache.files.len);
}

/// Each generation owns one bounded set. A retired id never names a later script.
pub const Lease = enum(u32) {
    none = 0,
    _,

    const SLOTS_MAX = 32;
    const Slot = struct {
        lock: Io.RwLock = .init,
        cache: Cache = .{},
        generation: u32 = 0,
        active: bool = false,
    };
    var slots: [SLOTS_MAX]Slot = @splat(.{});
    const gpa = std.heap.smp_allocator;

    pub fn acquire(io: Io) Lease {
        for (&slots, 0..) |*slot, index| {
            slot.lock.lockUncancelable(io);
            defer slot.lock.unlock(io);
            if (slot.active or slot.generation == std.math.maxInt(u32) / SLOTS_MAX) continue;
            slot.generation += 1;
            slot.active = true;
            return @fromBackingInt(slot.generation * SLOTS_MAX + @as(u32, @intCast(index)));
        }
        return .none;
    }

    fn locked(id: Lease, io: Io) ?*Slot {
        if (id == .none) return null;
        const slot = &slots[@backingInt(id) % SLOTS_MAX];
        slot.lock.lockUncancelable(io);
        if (slot.active and slot.generation == @backingInt(id) / SLOTS_MAX) return slot;
        slot.lock.unlock(io);
        return null;
    }

    fn locked_shared(id: Lease, io: Io) ?*Slot {
        if (id == .none) return null;
        const slot = &slots[@backingInt(id) % SLOTS_MAX];
        slot.lock.lockSharedUncancelable(io);
        if (slot.active and slot.generation == @backingInt(id) / SLOTS_MAX) return slot;
        slot.lock.unlockShared(io);
        return null;
    }

    pub fn release(id: Lease, io: Io) void {
        const slot = id.locked(io) orelse return;
        defer slot.lock.unlock(io);
        slot.cache.drop_all(gpa);
        slot.active = false;
    }

    pub fn clear(id: Lease, io: Io) void {
        const slot = id.locked(io) orelse return;
        defer slot.lock.unlock(io);
        slot.cache.drop_all(gpa);
    }

    /// The copy target is made outside both locks; the copy checks the lease and the
    /// row again, so a release or a change in between gives a miss.
    pub fn bytes(
        id: Lease,
        io: Io,
        arena: Allocator,
        path: []const u8,
        stat: Io.File.Stat,
        max: usize,
    ) Allocator.Error!?[]u8 {
        if (stat.size > max) return null;
        const stamp = stamp_of(stat) orelse return null;
        {
            const slot = id.locked_shared(io) orelse return null;
            defer slot.lock.unlockShared(io);
            if (!slot.cache.holds(io, path, stamp)) return null;
        }
        const out = try arena.alloc(u8, @intCast(stamp.size));
        const copied = copied: {
            const slot = id.locked_shared(io) orelse break :copied false;
            defer slot.lock.unlockShared(io);
            break :copied slot.cache.copy_into(io, path, stamp, out);
        };
        if (copied) return out;
        arena.free(out);
        return null;
    }
    pub fn remember(
        id: Lease,
        io: Io,
        path: []const u8,
        before: Io.File.Stat,
        after: Io.File.Stat,
        data: []const u8,
    ) void {
        const slot = id.locked(io) orelse return;
        defer slot.lock.unlock(io);
        slot.cache.keep(io, gpa, path, before, after, data) catch return;
    }
};

test "script file cache: hits own bytes, changed files miss, and clear invalidates" {
    const t = std.testing;
    var cache: Cache = .{};
    defer cache.clear(t.io, t.allocator);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(t.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var stamp: Io.Timestamp = .{ .nanoseconds = 1000000000 };
    for ([_][]const u8{ "aaa", "bbb", "ccc", "longer" }, 0..) |value, i| {
        const path = if (i == 2) "other" else "item";
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = value });
        const file = try tmp.dir.openFile(t.io, path, .{ .mode = .read_write });
        defer file.close(t.io);
        try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = stamp } });
        if (i == 2) try tmp.dir.rename(path, tmp.dir, "item", t.io);
        const stat = try file.stat(t.io);
        stamp = stat.mtime;
        try t.expectEqual(null, try cache.get(t.io, arena, "item", stat, BYTES_MAX));
        var buffer: [8]u8 = undefined;
        const count = try file.readPositional(t.io, &.{&buffer}, 0);
        try cache.keep(t.io, t.allocator, "item", stat, try file.stat(t.io), buffer[0..count]);
        @memset(&buffer, 'x');
        const hit = try cache.get(t.io, arena, "item", stat, BYTES_MAX) orelse
            return error.MissingHit;
        try t.expectEqualStrings(value, hit);
        try t.expectEqual(null, try cache.get(t.io, arena, "item", stat, 1));
        if (i == 3) {
            cache.clear(t.io, t.allocator);
            try t.expectEqual(null, try cache.get(t.io, arena, "item", stat, BYTES_MAX));
        }
    }
}
// reference: src/harness/file_cache_test.odin:32
// Use the real range and edit routes with a lease, and count reads on the same file.
test "reference same-file cache" {
    const testing = std.testing;
    const Probe = struct {
        var reads: usize = 0;

        fn read_positional(
            userdata: ?*anyopaque,
            file: Io.File,
            data: []const []u8,
            offset: u64,
        ) Io.File.ReadPositionalError!usize {
            reads += 1;
            return testing.io.vtable.fileReadPositional(userdata, file, data, offset);
        }
    };
    const path = "a.odin";
    const source = "package a\n\none :: proc() {\n\tx := 1\n}\n\ntwo :: proc() {\n\ty := 2\n}\n";
    const first_args = "{\"path\":\"a.odin\",\"offset\":4,\"limit\":1}";
    const second_args = "{\"path\":\"a.odin\",\"offset\":8,\"limit\":1}";
    const tools = @import("files.zig");
    const Args = tools.Args;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const full = try std.fs.path.join(arena, &.{ root, path });
    var trees: @import("../syntax/tree_finder.zig") = .{ .io = testing.io };
    defer trees.deinit();
    var vtable = testing.io.vtable.*;
    vtable.fileReadPositional = Probe.read_positional;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    const lease = Lease.acquire(io);
    try testing.expect(lease != .none);
    defer lease.release(io);
    const plain: tools.Context = .{ .io = io, .root = root, .finder = trees.finder() };
    var cached = plain;
    cached.file_lease = lease;

    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = source });
    const cold = try tools.read(arena, &plain, Args.parse(arena, first_args), false);
    const first = try tools.read(arena, &cached, Args.parse(arena, first_args), false);
    try testing.expectEqualStrings(cold.nav, first.nav);
    try testing.expectEqualStrings("[in one 3-5]", first.nav);
    {
        const opened = try tmp.dir.openFile(io, path, .{});
        defer opened.close(io);
        const stat = try opened.stat(io);
        const kept = try lease.bytes(io, arena, full, stat, BYTES_MAX) orelse
            return error.MissingHit;
        try testing.expectEqualStrings(source, kept);
    }
    Probe.reads = 0;
    const second = try tools.read(arena, &cached, Args.parse(arena, second_args), false);
    try testing.expectEqualStrings("[in two 7-9]", second.nav);
    try testing.expectEqual(0, Probe.reads);

    const edits = [_][]const u8{
        "{\"path\":\"a.odin\",\"old\":\"x := 1\",\"new\":\"x := 10\"}",
        "{\"path\":\"a.odin\",\"old\":\"z := 3\",\"new\":\"z := 4\"}",
        "{\"path\":\"a.odin\",\"old\":\"x := 10\",\"new\":\"x := 11\\n\\tw := 0\"}",
        "{\"path\":\"a.odin\",\"old\":\"x := 10\",\"new\":\"x := 11\"}",
    };
    var want: [edits.len]@import("catalog.zig").Result = undefined;
    for (edits, &want) |args, *result|
        result.* = try tools.edit(arena, &plain, Args.parse(arena, args), false);
    const want_file = try tmp.dir.readFileAlloc(io, path, arena, .limited(128));
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = source });
    const failed = [_]bool{ false, true, false, true };
    for (edits, want, failed) |args, expected, is_error| {
        const result = try tools.edit(arena, &cached, Args.parse(arena, args), false);
        try testing.expectEqualStrings(expected.text, result.text);
        try testing.expectEqual(expected.failed, result.failed);
        try testing.expectEqual(is_error, result.failed);
    }
    const got_file = try tmp.dir.readFileAlloc(io, path, arena, .limited(128));
    try testing.expectEqualStrings(want_file, got_file);
    const moved_args = "{\"path\":\"a.odin\",\"offset\":9,\"limit\":1}";
    const moved = try tools.read(arena, &cached, Args.parse(arena, moved_args), false);
    try testing.expectEqualStrings("[in two 8-10]", moved.nav);

    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "package a\n\nthree :: proc() {}\n" });
    const change = "{\"path\":\"a.odin\",\"old\":\"three\",\"new\":\"four\"}";
    const edited = try tools.edit(arena, &cached, Args.parse(arena, change), false);
    try testing.expect(!edited.failed);
    const now = try tmp.dir.readFileAlloc(io, path, arena, .limited(128));
    try testing.expectEqualStrings("package a\n\nfour :: proc() {}\n", now);
    try expect_reload_after_external_edits(io, tmp.dir, arena, &cached, full);
}

const ReloadTestError = Io.File.OpenError || Io.File.SetTimestampsError || Io.File.StatError ||
    Io.Dir.WriteFileError || Io.Dir.RenameError || Io.File.WritePositionalError ||
    Allocator.Error || error{ MissingHit, TestExpectedEqual, TestUnexpectedResult };

// Preserve size and mtime. A replacement changes the inode; an in-place write does not.
fn expect_reload_after_external_edits(
    io: Io,
    dir: Io.Dir,
    arena: Allocator,
    context: *const @import("files.zig").Context,
    full: []const u8,
) ReloadTestError!void {
    const testing = std.testing;
    const tools = @import("files.zig");
    const path = "a.odin";
    const args = tools.Args.parse(arena, "{\"path\":\"a.odin\",\"raw\":true}");
    const stamp: Io.Timestamp = .{ .nanoseconds = 1_000_000_000 };
    const original = try dir.openFile(io, path, .{ .mode = .read_write });
    defer original.close(io);
    try original.setTimestamps(io, .{ .modify_timestamp = .{ .new = stamp } });
    const initial = try tools.read(arena, context, args, false);
    try testing.expect(!initial.failed);
    try testing.expectEqualStrings("package a\n\nfour :: proc() {}\n", initial.text);
    const before = try original.stat(io);
    const lease = context.file_lease;
    const cached_original = try lease.bytes(io, arena, full, before, BYTES_MAX) orelse
        return error.MissingHit;
    try testing.expectEqualStrings(initial.text, cached_original);
    const replacement_bytes = "package a\n\nfive :: proc() {}\n";
    try dir.writeFile(io, .{ .sub_path = "replacement", .data = replacement_bytes });
    const replacement = try dir.openFile(io, "replacement", .{ .mode = .read_write });
    defer replacement.close(io);
    try replacement.setTimestamps(io, .{ .modify_timestamp = .{ .new = before.mtime } });
    try dir.rename("replacement", dir, path, io);
    const replaced = try replacement.stat(io);
    try testing.expect(before.inode != replaced.inode);
    try testing.expectEqual(before.size, replaced.size);
    try testing.expectEqual(before.mtime.nanoseconds, replaced.mtime.nanoseconds);
    const after_replace = try tools.read(arena, context, args, false);
    try testing.expect(!after_replace.failed);
    try testing.expectEqualStrings(replacement_bytes, after_replace.text);
    const cached_replacement = try lease.bytes(io, arena, full, replaced, BYTES_MAX) orelse
        return error.MissingHit;
    try testing.expectEqualStrings(replacement_bytes, cached_replacement);

    const in_place_bytes = "package a\n\nnine :: proc() {}\n";
    try replacement.writePositionalAll(io, in_place_bytes, 0);
    try replacement.setTimestamps(io, .{ .modify_timestamp = .{ .new = replaced.mtime } });
    const after = try replacement.stat(io);
    try testing.expectEqual(replaced.inode, after.inode);
    try testing.expectEqual(replaced.size, after.size);
    try testing.expectEqual(replaced.mtime.nanoseconds, after.mtime.nanoseconds);
    const after_edit = try tools.read(arena, context, args, false);
    try testing.expect(!after_edit.failed);
    try testing.expectEqualStrings(in_place_bytes, after_edit.text);
    const kept = try lease.bytes(io, arena, full, after, BYTES_MAX) orelse return error.MissingHit;
    try testing.expectEqualStrings(in_place_bytes, kept);
    lease.clear(io);
    try testing.expectEqual(null, try lease.bytes(io, arena, full, after, BYTES_MAX));
}

test "script file cache: exceeding 32 MiB drops the old set" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a", .data = "a" });
    var stat = try tmp.dir.statFile(t.io, "a", .{});
    var cache: Cache = .{};
    defer cache.clear(t.io, t.allocator);
    const data = try t.allocator.alloc(u8, BYTES_MAX / 2 + 1);
    defer t.allocator.free(data);
    @memset(data, 'x');
    stat.size = data.len;
    try cache.keep(t.io, t.allocator, "first", stat, stat, data);
    try cache.keep(t.io, t.allocator, "second", stat, stat, data);
    try t.expectEqual(data.len, cache.held);
    try t.expectEqual(null, try cache.get(t.io, t.allocator, "first", stat, BYTES_MAX));
}

test "script file cache: index serves updates, moved rows, eviction, and stale stamps" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a", .data = "a" });
    var stat = try tmp.dir.statFile(t.io, "a", .{});
    stat.size = 1;
    var memory: std.heap.ArenaAllocator = .init(t.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var cache: Cache = .{};
    defer cache.clear(t.io, t.allocator);
    try cache.keep(t.io, t.allocator, "a", stat, stat, "1");
    try cache.keep(t.io, t.allocator, "b", stat, stat, "2");
    try cache.keep(t.io, t.allocator, "c", stat, stat, "3");
    // The update removes row 0 and moves "c" into it.
    var newer = stat;
    newer.mtime.nanoseconds += 1;
    try cache.keep(t.io, t.allocator, "a", newer, newer, "4");
    try t.expectEqual(3, cache.files.len);
    try t.expectEqual(3, cache.index.count());
    try t.expectEqual(3, cache.held);
    const c = try cache.get(t.io, arena, "c", stat, BYTES_MAX) orelse return error.MissingHit;
    try t.expectEqualStrings("3", c);
    const b = try cache.get(t.io, arena, "b", stat, BYTES_MAX) orelse return error.MissingHit;
    try t.expectEqualStrings("2", b);
    const a = try cache.get(t.io, arena, "a", newer, BYTES_MAX) orelse return error.MissingHit;
    try t.expectEqualStrings("4", a);
    try t.expectEqual(null, try cache.get(t.io, arena, "a", stat, BYTES_MAX));
    var moved = stat;
    moved.inode += 1;
    try t.expectEqual(null, try cache.get(t.io, arena, "b", moved, BYTES_MAX));
    var touched = stat;
    touched.ctime.nanoseconds += 1;
    try t.expectEqual(null, try cache.get(t.io, arena, "b", touched, BYTES_MAX));
    try t.expectEqual(null, try cache.get(t.io, arena, "missing", stat, BYTES_MAX));

    const names = try arena.alloc([]const u8, FILES_MAX);
    for (names, 0..) |*name, i| {
        name.* = switch (i) {
            0 => "a",
            1 => "b",
            2 => "c",
            else => try std.fmt.allocPrint(arena, "file_{d}", .{i}),
        };
        if (i > 2) try cache.keep(t.io, t.allocator, name.*, stat, stat, "x");
    }
    try t.expectEqual(FILES_MAX, cache.files.len);
    try t.expectEqual(FILES_MAX, cache.index.count());
    for (names[3..]) |name| {
        const hit = try cache.get(t.io, arena, name, stat, BYTES_MAX) orelse
            return error.MissingHit;
        try t.expectEqualStrings("x", hit);
    }
    // One more path drops the full set first.
    try cache.keep(t.io, t.allocator, "last", stat, stat, "y");
    try t.expectEqual(1, cache.files.len);
    try t.expectEqual(1, cache.index.count());
    try t.expectEqual(1, cache.held);
    try t.expectEqual(null, try cache.get(t.io, arena, "c", stat, BYTES_MAX));
    try t.expectEqual(null, try cache.get(t.io, arena, names[FILES_MAX - 1], stat, BYTES_MAX));
    const last = try cache.get(t.io, arena, "last", stat, BYTES_MAX) orelse return error.MissingHit;
    try t.expectEqualStrings("y", last);
}

test "script file cache: concurrent keep and get keep the index whole" {
    const t = std.testing;
    const Worker = struct {
        const ROUNDS = 300;
        const KEYS = 48;

        fn run(
            cache: *Cache,
            stat: Io.File.Stat,
            seed: usize,
            failures: *std.atomic.Value(u32),
        ) void {
            var buffer: [256]u8 = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
            for (0..ROUNDS) |round| {
                fixed.reset();
                var key_buffer: [16]u8 = undefined;
                const key = std.fmt.bufPrint(&key_buffer, "k{d}", .{(round + seed) % KEYS}) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                    continue;
                };
                cache.keep(t.io, t.allocator, key, stat, stat, "v") catch {
                    _ = failures.fetchAdd(1, .monotonic);
                    continue;
                };
                const hit = cache.get(t.io, fixed.allocator(), key, stat, BYTES_MAX) catch null;
                const ok = if (hit) |bytes| std.mem.eql(u8, "v", bytes) else false;
                if (!ok) _ = failures.fetchAdd(1, .monotonic);
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a", .data = "a" });
    var stat = try tmp.dir.statFile(t.io, "a", .{});
    stat.size = 1;
    var cache: Cache = .{};
    defer cache.clear(t.io, t.allocator);
    var failures: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    for (1..8) |seed| {
        group.concurrent(t.io, Worker.run, .{ &cache, stat, seed * 7, &failures }) catch |err|
            switch (err) {
                error.ConcurrencyUnavailable => Worker.run(&cache, stat, seed * 7, &failures),
            };
    }
    Worker.run(&cache, stat, 0, &failures);
    try group.await(t.io);
    try t.expectEqual(0, failures.load(.monotonic));
    try t.expectEqual(Worker.KEYS, cache.files.len);
    try t.expectEqual(Worker.KEYS, cache.index.count());
    try t.expectEqual(Worker.KEYS, cache.held);
}
