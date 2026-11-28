//! File bytes kept for one script. Each hit copies under the lock. The caller
//! opens the admitted file before lookup, including on a hit.
const Cache = @This();
const std = @import("std");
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
mutex: Io.Mutex = .init,
held: usize = 0,

fn drop_all(cache: *Cache, gpa: Allocator) void {
    for (cache.files.items(.path)) |p| gpa.free(p);
    for (cache.files.items(.data)) |data| gpa.free(data);
    cache.files.deinit(gpa);
    cache.files = .empty;
    cache.held = 0;
}
pub fn clear(
    cache: *Cache,
    io: Io,
    gpa: Allocator,
) void {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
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
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    for (cache.files.items(.path), 0..) |p, i| {
        if (!std.mem.eql(u8, path, p)) continue;
        if (!std.meta.eql(stamp, cache.files.items(.stamp)[i])) return null;
        return try arena.dupe(u8, cache.files.items(.data)[i]);
    }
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
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    for (cache.files.items(.path), 0..) |p, i| {
        if (!std.mem.eql(u8, p, path)) continue;
        const old = cache.files.get(i);
        cache.held -= old.data.len;
        gpa.free(old.path);
        gpa.free(old.data);
        cache.files.swapRemove(i);
        break;
    }
    if (cache.held + data.len > BYTES_MAX or cache.files.len >= FILES_MAX) cache.drop_all(gpa);
    try cache.files.append(gpa, .{ .path = key, .data = owned, .stamp = stamp });
    cache.held += data.len;
    std.debug.assert(cache.held <= BYTES_MAX);
}

/// Each generation owns one bounded set. A retired id never names a later script.
pub const Lease = enum(u32) {
    none = 0,
    _,

    const SLOTS_MAX = 32;
    const Slot = struct {
        lock: Io.Mutex = .init,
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

    pub fn bytes(
        id: Lease,
        io: Io,
        arena: Allocator,
        path: []const u8,
        stat: Io.File.Stat,
        max: usize,
    ) Allocator.Error!?[]u8 {
        const slot = id.locked(io) orelse return null;
        defer slot.lock.unlock(io);
        return slot.cache.get(io, arena, path, stat, max);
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
        "{\"path\":\"a.odin\",\"oldText\":\"x := 1\",\"newText\":\"x := 10\"}",
        "{\"path\":\"a.odin\",\"oldText\":\"z := 3\",\"newText\":\"z := 4\"}",
        "{\"path\":\"a.odin\",\"oldText\":\"x := 10\",\"newText\":\"x := 11\\n\\tw := 0\"}",
        "{\"path\":\"a.odin\",\"oldText\":\"x := 10\",\"newText\":\"x := 11\"}",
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
    const change = "{\"path\":\"a.odin\",\"oldText\":\"three\",\"newText\":\"four\"}";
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
