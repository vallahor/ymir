//! Process-wide definitions. Evict the least recently used file first.
const Cache = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Finder = @import("../scout/finder.zig");

pub const FILES_MAX = 256;
pub const BYTES_MAX = 16 << 20;
const ENTRY_BYTES_MAX = BYTES_MAX / 4;
mutex: Io.Mutex = .init,
slots: [FILES_MAX]Slot = undefined,
count: usize = 0,
bytes: usize = 0,
tick: u64 = 0,

const Digest = if (@import("builtin").mode == .debug) [32]u8 else [0]u8;
pub const Key = struct {
    size: u64,
    mtime: i96,
    ctime: i96,
    inode: Io.File.INode,
    grammar: u64,
    digest: Digest,
};

/// Bytes and identity supplied by the caller's single, admitted open.
pub const Stamp = struct {
    size: u64,
    mtime: i96,
    inode: Io.File.INode,
    ctime: i96,

    pub fn from_stat(stat: Io.File.Stat) Stamp {
        return .{
            .size = stat.size,
            .mtime = stat.mtime.nanoseconds,
            .ctime = stat.ctime.nanoseconds,
            .inode = stat.inode,
        };
    }
};

pub fn key_of(stamp: Stamp, data: []const u8, grammar: u64) ?Key {
    if (stamp.size != data.len or stamp.inode == 0 or stamp.ctime == 0) return null;
    var digest: Digest = undefined;
    if (digest.len > 0) std.crypto.hash.Blake3.hash(data, &digest, .{});
    return .{
        .size = stamp.size,
        .mtime = stamp.mtime,
        .ctime = stamp.ctime,
        .inode = stamp.inode,
        .grammar = grammar,
        .digest = digest,
    };
}

const Row = struct {
    name: u32,
    signature: u32,
    label: u32,
    parent: u32,
    kind: Finder.DefKind,
    first: u32,
    last: u32,
    doc: u32,
    depth: u16,
};
comptime {
    // A new definition field must be packed and reconstructed before cache hits are safe.
    std.debug.assert(@typeInfo(Finder.Def).@"struct".field_names.len == 9);
}
const Slot = struct {
    key: Key,
    used: u64,
    path_len: u32,
    strings: []u8,
    rows: std.MultiArrayList(Row),
    fn size(slot: Slot) usize {
        return slot.strings.len + slot.rows.capacity * @sizeOf(Row);
    }
    fn path(slot: Slot) []const u8 {
        return slot.strings[0..slot.path_len];
    }
    fn copy(slot: Slot, arena: Allocator) Allocator.Error![]const Finder.Def {
        const defs = try arena.alloc(Finder.Def, slot.rows.len);
        const strings = try arena.dupe(u8, slot.strings[slot.path_len..]);
        var at: usize = 0;
        for (defs, 0..) |*def, i| {
            const row = slot.rows.get(i);
            def.* = .{
                .kind = row.kind,
                .first = row.first,
                .last = row.last,
                .doc = row.doc,
                .depth = row.depth,
                .name = strings[at..][0..row.name],
                .signature = strings[at + row.name ..][0..row.signature],
                .label = strings[at + row.name + row.signature ..][0..row.label],
                .parent = strings[at + row.name + row.signature + row.label ..][0..row.parent],
            };
            at += row.name + row.signature + row.label + row.parent;
        }
        std.debug.assert(at == strings.len);
        return defs;
    }
};

pub fn get(
    cache: *Cache,
    io: Io,
    arena: Allocator,
    path: []const u8,
    key: Key,
) Allocator.Error!?[]const Finder.Def {
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    for (cache.slots[0..cache.count]) |*slot| {
        if (!std.meta.eql(key, slot.key) or !std.mem.eql(u8, path, slot.path())) continue;
        cache.tick += 1;
        slot.used = cache.tick;
        return try slot.copy(arena);
    }
    return null;
}

fn drop(cache: *Cache, gpa: Allocator, i: usize) void {
    const slot = &cache.slots[i];
    cache.bytes -= slot.size();
    gpa.free(slot.strings);
    slot.rows.deinit(gpa);
    cache.count -= 1;
    slot.* = cache.slots[cache.count];
}

pub fn put(
    cache: *Cache,
    io: Io,
    gpa: Allocator,
    path: []const u8,
    key: Key,
    defs: []const Finder.Def,
) Allocator.Error!void {
    if (defs.len > ENTRY_BYTES_MAX / @sizeOf(Row)) return;
    var length = path.len;
    for (defs) |def| {
        length += def.name.len + def.signature.len + def.label.len + def.parent.len;
    }
    if (length + defs.len * @sizeOf(Row) > ENTRY_BYTES_MAX) return;
    var rows: std.MultiArrayList(Row) = .empty;
    try rows.setCapacity(gpa, defs.len);
    errdefer rows.deinit(gpa);
    const strings = try gpa.alloc(u8, length);
    @memcpy(strings[0..path.len], path);
    var at = path.len;
    for (defs) |def| {
        // The cache owns a copy of the parent name: the caller's slice lives in its arena.
        for ([_][]const u8{ def.name, def.signature, def.label, def.parent }) |s| {
            @memcpy(strings[at..][0..s.len], s);
            at += s.len;
        }
        rows.appendAssumeCapacity(.{
            .name = @intCast(def.name.len),
            .signature = @intCast(def.signature.len),
            .label = @intCast(def.label.len),
            .parent = @intCast(def.parent.len),
            .kind = def.kind,
            .first = def.first,
            .last = def.last,
            .doc = def.doc,
            .depth = def.depth,
        });
    }
    std.debug.assert(at == length);
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    for (cache.slots[0..cache.count], 0..) |slot, i| {
        if (std.mem.eql(u8, path, slot.path())) {
            cache.drop(gpa, i);
            break;
        }
    }
    cache.tick += 1;
    const slot: Slot = .{
        .key = key,
        .used = cache.tick,
        .path_len = @intCast(path.len),
        .strings = strings,
        .rows = rows,
    };
    while (cache.count == FILES_MAX or cache.bytes + slot.size() > BYTES_MAX) {
        var oldest: usize = 0;
        for (cache.slots[0..cache.count], 0..) |held, i| {
            if (held.used < cache.slots[oldest].used) oldest = i;
        }
        cache.drop(gpa, oldest);
    }
    cache.slots[cache.count] = slot;
    cache.count += 1;
    cache.bytes += slot.size();
}

test "definitions cache: file count and byte bounds evict least recently used" {
    const t = std.testing;
    var cache: Cache = .{};
    defer while (cache.count > 0) cache.drop(t.allocator, cache.count - 1);
    const key: Key = .{ .size = 0, .inode = 0, .ctime = 0, .mtime = 0, .grammar = 1, .digest = @splat(0) };
    var buffer: [32]u8 = undefined;
    for (0..FILES_MAX) |i| {
        const path = try std.mem.print(&buffer, "{d}", .{i});
        try cache.put(t.io, t.allocator, path, key, &.{});
    }
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expect((try cache.get(t.io, arena.allocator(), "0", key)) != null);
    try cache.put(t.io, t.allocator, "new", key, &.{});
    try t.expectEqual(FILES_MAX, cache.count);
    try t.expectEqual(null, try cache.get(t.io, arena.allocator(), "1", key));
    try t.expect((try cache.get(t.io, arena.allocator(), "0", key)) != null);
    const name = try t.allocator.alloc(u8, ENTRY_BYTES_MAX - 256);
    defer t.allocator.free(name);
    @memset(name, 'x');
    const large = [_]Finder.Def{.{ .name = name, .kind = .type, .first = 1, .last = 1 }};
    for (0..5) |i| {
        const path = try std.mem.print(&buffer, "big{d}", .{i});
        try cache.put(t.io, t.allocator, path, key, &large);
    }
    try t.expect(cache.bytes <= BYTES_MAX);
    try t.expectEqual(4, cache.count);
    try t.expectEqual(null, try cache.get(t.io, arena.allocator(), "big0", key));
    try t.expect((try cache.get(t.io, arena.allocator(), "big1", key)) != null);
}

test "definitions cache: a warm ranged read and grep keep the uncached output; edits reparse" {
    const t = std.testing;
    const files = @import("files.zig");
    const Trees = @import("../syntax/tree_finder.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(t.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", arena);
    const initial = "fn one() void {\n    return;\n}\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.zig", .data = initial });
    const stamp = (try tmp.dir.statFile(t.io, "a.zig", .{})).mtime;
    var trees: Trees = .{ .io = t.io };
    defer trees.deinit();
    var ctx: files.Context = .{ .io = t.io, .root = root, .finder = trees.finder() };
    // A distinct vtable delegates to the same syntax parser, without the cache.
    var direct = ctx.finder.?.vtable.*;
    direct.calls = null;
    ctx.finder.?.vtable = &direct;
    const range = files.Args.parse(arena, "{\"path\":\"a.zig\",\"offset\":2,\"limit\":1}");
    const grep = files.Args.parse(arena, "{\"path\":\"a.zig\",\"pattern\":\"return\",\"expand\":\"definition\"}");
    const plain = try files.read(arena, &ctx, range, false);
    try t.expectEqualStrings("[in one 1-3]", plain.nav);
    const expected = try files.grep(arena, &ctx, grep, false, .{
        .stop = .{ .io = t.io },
    });
    try t.expect(std.mem.find(u8, expected.text, "[in one ") != null);
    ctx.finder = trees.finder();
    _ = try files.read(arena, &ctx, range, false);
    var second: Trees = .{ .io = t.io };
    defer second.deinit();
    ctx.finder = second.finder();
    const hit = try files.read(arena, &ctx, range, false);
    try t.expectEqualStrings(plain.text, hit.text);
    try t.expectEqualStrings(plain.nav, hit.nav);
    // A production read seeded the definitions: a second finder needs no parser.
    try t.expectEqual(0, second.idle_count);
    const expanded = try files.grep(arena, &ctx, grep, false, .{
        .stop = .{ .io = t.io },
    });
    try t.expectEqualStrings(expected.text, expanded.text);
    try t.expectEqualStrings(expected.details_json, expanded.details_json);
    // Grep separately tests whether this file can supply references.
    for ([_][]const u8{ "two", "six", "longer" }, 0..) |name, i| {
        const path = if (i == 1) "replacement" else "a.zig";
        const modified = try arena.print("fn {s}() void {{\n    return;\n}}\n", .{name});
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = modified });
        const file = try tmp.dir.openFile(t.io, path, .{ .mode = .read_write });
        try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = stamp } });
        file.close(t.io);
        if (i == 1) try tmp.dir.rename(path, tmp.dir, "a.zig", t.io);
        const changed = try files.read(arena, &ctx, range, false);
        try t.expectEqualStrings(try arena.print("[in {s} 1-3]", .{name}), changed.nav);
        const changed_grep = try files.grep(arena, &ctx, grep, false, .{
            .stop = .{ .io = t.io },
        });
        const owner = try arena.print("[in {s} ", .{name});
        try t.expect(std.mem.find(u8, changed_grep.text, owner) != null);
    }
}
test "definitions cache: a hit restores every definition field" {
    const t = std.testing;
    var cache: Cache = .{};
    defer while (cache.count > 0) cache.drop(t.allocator, cache.count - 1);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const key = key_of(.{ .size = 3, .mtime = 1, .inode = 2, .ctime = 1 }, "abc", 3) orelse
        return error.MissingKey;
    const cold = [_]Finder.Def{.{
        .name = "inner",
        .first = 3,
        .last = 7,
        .doc = 1,
        .kind = .method,
        .signature = "fn inner()",
        .label = "nested method",
    }};
    try cache.put(t.io, t.allocator, "a", key, &cold);
    const hit = try cache.get(t.io, arena.allocator(), "a", key) orelse return error.MissingHit;
    try t.expectEqualDeep(@as([]const Finder.Def, &cold), hit);
}

test "definitions cache: a hit restores the nesting depth and the parent name" {
    const t = std.testing;
    var cache: Cache = .{};
    defer while (cache.count > 0) cache.drop(t.allocator, cache.count - 1);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const key = key_of(.{ .size = 3, .mtime = 1, .inode = 2, .ctime = 1 }, "abc", 3) orelse
        return error.MissingKey;
    // The parent name lives in a scratch buffer that changes after the put.
    var owner = "Outer".*;
    const cold = [_]Finder.Def{
        .{ .name = "Outer", .first = 1, .last = 9, .kind = .type },
        .{ .name = "inner", .first = 3, .last = 7, .kind = .method, .depth = 1, .parent = &owner },
    };
    try cache.put(t.io, t.allocator, "a", key, &cold);
    owner = "XXXXX".*;
    const hit = try cache.get(t.io, arena.allocator(), "a", key) orelse return error.MissingHit;
    try t.expectEqual(2, hit.len);
    try t.expectEqual(0, hit[0].depth);
    try t.expectEqualStrings("", hit[0].parent);
    try t.expectEqual(1, hit[1].depth);
    try t.expectEqualStrings("Outer", hit[1].parent);
    try t.expectEqualStrings("inner", hit[1].name);
}
