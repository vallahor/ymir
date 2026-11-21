//! The scout evidence store: each readable scout result gets a short id (`s3-ab`), and
//! `scout{recall="s3-ab"}` prints the stored text again without a rerun. The store belongs to one
//! session; its random tag makes the ids of another session unknown here. An id is not a grant:
//! recall checks the read access again.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The results a store keeps; a new one takes a free slot, else the oldest.
pub const RESULTS_MAX: u32 = 16;
/// How long a stored result can be recalled.
pub const TTL_MS: i64 = 2 * 60 * 60 * 1000;
/// The letters of a store's tag.
pub const TAG_BYTES: u32 = 2;
/// The cited files a result tracks for freshness.
pub const FILES_MAX: u32 = 64;
/// The longest session, scope or path a record keeps.
pub const LABEL_BYTES_MAX: u32 = 4096;

/// A cited file and the hash of its content as scout read it (0: not read).
pub const File = struct {
    path: []const u8,
    version: u64,
};

pub const Record = struct {
    short: []const u8 = "",
    session: []const u8 = "",
    scope: []const u8 = "",
    text: []const u8 = "",
    files: []const File = &.{},
    roots: []const []const u8 = &.{},
    files_cut: bool = false,
    at_ms: i64 = 0,
};

const Slot = struct {
    used: bool = false,
    serial: u32 = 0,
    memory: std.heap.ArenaAllocator,
    record: Record = .{},
};

pub const Why = enum {
    found,
    /// The id is stored for another session or worktree.
    foreign,
    /// The id is unknown or expired.
    unknown,

    /// The error text a scout call fails with.
    pub fn text(why: Why) []const u8 {
        return switch (why) {
            .found => "",
            .foreign => "scout id belongs to another session or worktree",
            .unknown => "unknown or expired scout id; rerun the query",
        };
    }
};

pub const Got = struct {
    record: Record = .{},
    age_ms: i64 = 0,
    /// Why there is no record.
    why: Why = .found,
};

pub const Store = struct {
    gpa: Allocator,
    tag: [TAG_BYTES]u8,
    serial: u32 = 0,
    slots: [RESULTS_MAX]Slot,

    /// `tag`: lower-case letters the caller drew at random.
    pub fn init(gpa: Allocator, tag: [TAG_BYTES]u8) Store {
        for (tag) |c| assert(c >= 'a' and c <= 'z');
        var store: Store = .{ .gpa = gpa, .tag = tag, .slots = undefined };
        for (&store.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
        return store;
    }

    pub fn deinit(store: *Store) void {
        for (&store.slots) |*slot| slot.memory.deinit();
        store.* = undefined;
    }

    /// Stores a copy of `record` (its short id is set here) and gives the short id, in `arena`.
    /// Null: the record is over a bound (nothing stored).
    pub fn put(store: *Store, arena: Allocator, record: Record, now_ms: i64) Allocator.Error!?[]const u8 {
        if (record.text.len == 0 or record.files.len > FILES_MAX) return null;
        if (record.session.len > LABEL_BYTES_MAX or record.scope.len > LABEL_BYTES_MAX) return null;
        for (record.files) |f| if (f.path.len > LABEL_BYTES_MAX) return null;
        store.expire(now_ms);
        const slot = store.victim();
        _ = slot.memory.reset(.retain_capacity);
        const memory = slot.memory.allocator();
        store.serial += 1;
        slot.used = true;
        slot.serial = store.serial;
        errdefer slot.used = false;
        const files = try memory.alloc(File, record.files.len);
        for (record.files, files) |from, *to| to.* = .{ .path = try memory.dupe(u8, from.path), .version = from.version };
        const roots = try memory.alloc([]const u8, record.roots.len);
        for (record.roots, roots) |from, *to| to.* = try memory.dupe(u8, from);
        slot.record = .{
            .short = try std.fmt.allocPrint(memory, "s{d}-{s}", .{ store.serial, &store.tag }),
            .session = try memory.dupe(u8, record.session),
            .scope = try memory.dupe(u8, record.scope),
            .text = try memory.dupe(u8, record.text),
            .files = files,
            .roots = roots,
            .files_cut = record.files_cut,
            .at_ms = now_ms,
        };
        return try arena.dupe(u8, slot.record.short);
    }

    /// The record with this short id, copied into `arena`, or why there is none.
    pub fn get(store: *Store, arena: Allocator, session: []const u8, short: []const u8, now_ms: i64) Allocator.Error!Got {
        store.expire(now_ms);
        for (&store.slots) |*slot| {
            if (!slot.used or !std.mem.eql(u8, slot.record.short, short)) continue;
            if (!std.mem.eql(u8, slot.record.session, session)) return .{ .why = .foreign };
            const r = slot.record;
            const files = try arena.alloc(File, r.files.len);
            for (r.files, files) |from, *to| to.* = .{ .path = try arena.dupe(u8, from.path), .version = from.version };
            const roots = try arena.alloc([]const u8, r.roots.len);
            for (r.roots, roots) |from, *to| to.* = try arena.dupe(u8, from);
            return .{
                .record = .{
                    .short = try arena.dupe(u8, r.short),
                    .session = try arena.dupe(u8, r.session),
                    .scope = try arena.dupe(u8, r.scope),
                    .text = try arena.dupe(u8, r.text),
                    .files = files,
                    .roots = roots,
                    .files_cut = r.files_cut,
                    .at_ms = r.at_ms,
                },
                .age_ms = now_ms - r.at_ms,
            };
        }
        return .{ .why = .unknown };
    }

    fn expire(store: *Store, now_ms: i64) void {
        for (&store.slots) |*slot| {
            if (slot.used and now_ms - slot.record.at_ms >= TTL_MS) slot.used = false;
        }
    }

    /// A free slot, else the oldest.
    fn victim(store: *Store) *Slot {
        var oldest: *Slot = &store.slots[0];
        for (&store.slots) |*slot| {
            if (!slot.used) return slot;
            if (slot.serial < oldest.serial) oldest = slot;
        }
        return oldest;
    }
};

test "scout store: ids carry the tag, the session is checked, the oldest goes first, ids expire" {
    var store: Store = .init(std.testing.allocator, "ab".*);
    defer store.deinit();
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const files = [_]File{.{ .path = "a.zig", .version = 7 }};
    const first = (try store.put(arena, .{ .session = "s1", .scope = ".", .text = "rows", .files = &files }, 1000)).?;
    try std.testing.expectEqualStrings("s1-ab", first);
    const got = try store.get(arena, "s1", first, 61_000);
    try std.testing.expectEqualStrings("rows", got.record.text);
    try std.testing.expectEqual(@as(u64, 7), got.record.files[0].version);
    try std.testing.expectEqual(@as(i64, 60_000), got.age_ms);
    try std.testing.expectEqual(Why.foreign, (try store.get(arena, "s2", first, 1000)).why);
    try std.testing.expectEqual(Why.unknown, (try store.get(arena, "s1", "s1-cd", 1000)).why);
    for (0..RESULTS_MAX) |_| _ = (try store.put(arena, .{ .session = "s1", .text = "more" }, 2000)).?;
    try std.testing.expectEqual(Why.unknown, (try store.get(arena, "s1", first, 2000)).why);
    try std.testing.expectEqualStrings("more", (try store.get(arena, "s1", "s2-ab", 2000)).record.text);
    try std.testing.expectEqual(Why.unknown, (try store.get(arena, "s1", "s2-ab", 2000 + TTL_MS)).why);
    try std.testing.expectEqual(@as(?[]const u8, null), try store.put(arena, .{ .session = "s1", .text = "" }, 0));
}
