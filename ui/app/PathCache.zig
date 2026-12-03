//! Whether paths name files of the open session's project, as `x-ymir/fs/exists` answers. A
//! frame asks for a path; an unknown path answers false and goes into the next batch (at most
//! `BATCH_MAX` paths, one call per frame). Answers stay until the session changes; a "no" is
//! forgotten when a turn ends, because the turn can make the file.

const std = @import("std");
const ymir_client = @import("ymir_client");

const PathCache = @This();
const wire = ymir_client.wire;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Context = std.hash_map.StringIndexContext;
const Adapter = std.hash_map.StringIndexAdapter;

/// The paths kept; one more clears the cache (reference: app_markdown.odin:29 MD_CACHE_MAX).
pub const ENTRIES_MAX = 2000;
/// The paths of one request: the server's limit.
pub const BATCH_MAX = 256;
/// The bytes of the kept paths and absolute paths; more clears the cache.
pub const BYTES_MAX = 1 << 20;
const SESSION_BYTES_MAX = ymir_client.client.SESSION_ID_BYTES_MAX;
const NO_ABS = std.math.maxInt(u32);

pub const State = enum(u8) {
    /// Not asked yet: it goes into the next batch.
    wanted,
    /// In the batch of this frame's call.
    asked,
    exists,
    missing,
};

const Entry = struct {
    state: State,
    /// The offset of the absolute path in `bytes`; `NO_ABS` unless the path exists.
    abs: u32 = NO_ABS,
};

const Map = std.HashMapUnmanaged(u32, Entry, Context, std.hash_map.default_max_load_percentage);

/// The paths (the keys of `entries`) and the absolute paths, each ended by a 0 byte.
bytes: std.ArrayList(u8) = .empty,
entries: Map = .empty,
session_bytes: [SESSION_BYTES_MAX]u8 = undefined,
session_len: u32 = 0,
/// An answer came since the last `take_changed`: the frame draws again.
changed: bool = false,
/// One more each time a path starts or stops to be known as a file: the timeline lays out
/// its file chips again.
generation: u32 = 0,

pub fn deinit(cache: *PathCache, gpa: Allocator) void {
    cache.entries.deinit(gpa);
    cache.bytes.deinit(gpa);
    cache.* = undefined;
}

fn clear(cache: *PathCache) void {
    cache.entries.clearRetainingCapacity();
    cache.bytes.clearRetainingCapacity();
    cache.generation +%= 1;
}

/// Forgets every answer when `session` is not the session of the answers.
pub fn sync_session(cache: *PathCache, session: ?[]const u8) void {
    const id = session orelse "";
    assert(id.len <= SESSION_BYTES_MAX);
    if (std.mem.eql(u8, id, cache.session_bytes[0..cache.session_len])) return;
    cache.clear();
    @memcpy(cache.session_bytes[0..id.len], id);
    cache.session_len = @intCast(id.len);
}

/// A path the cache can hold: not empty, no 0 byte, not over the byte limit.
fn usable(path: []const u8) bool {
    if (path.len == 0 or path.len >= BYTES_MAX) return false;
    return std.mem.findScalar(u8, path, 0) == null;
}

/// True when the server said `path` is a file of `session`'s project. An unknown path answers
/// false and is asked in the next batch.
pub fn exists(
    cache: *PathCache,
    gpa: Allocator,
    session: ?[]const u8,
    path: []const u8,
) Allocator.Error!bool {
    cache.sync_session(session);
    if (session == null or !usable(path)) return false;
    if (cache.entries.getAdapted(path, Adapter{ .bytes = &cache.bytes })) |entry| {
        return entry.state == .exists;
    }
    const full = cache.bytes.items.len + path.len + 1 > BYTES_MAX;
    if (cache.entries.count() >= ENTRIES_MAX or full) cache.clear();
    const context: Context = .{ .bytes = &cache.bytes };
    try cache.bytes.ensureUnusedCapacity(gpa, path.len + 1);
    try cache.entries.ensureUnusedCapacityContext(gpa, 1, context);
    const offset: u32 = @intCast(cache.bytes.items.len);
    cache.bytes.appendSliceAssumeCapacity(path);
    cache.bytes.appendAssumeCapacity(0);
    cache.entries.putAssumeCapacityContext(offset, .{ .state = .wanted }, context);
    return false;
}

/// The absolute path the server gave for `path`; null unless it exists.
pub fn abs(cache: *const PathCache, path: []const u8) ?[]const u8 {
    if (!usable(path)) return null;
    const entry = cache.entries.getAdapted(path, Adapter{ .bytes = &cache.bytes }) orelse
        return null;
    if (entry.state != .exists) return null;
    return std.mem.sliceTo(cache.bytes.items[entry.abs..], 0);
}

/// The wanted paths, at most `BATCH_MAX`, copied into `arena` and now asked; empty: none.
pub fn take_batch(cache: *PathCache, arena: Allocator) Allocator.Error![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var states: std.ArrayList(*State) = .empty;
    try paths.ensureTotalCapacity(arena, BATCH_MAX);
    try states.ensureTotalCapacity(arena, BATCH_MAX);
    var iterator = cache.entries.iterator();
    while (iterator.next()) |item| {
        if (paths.items.len == BATCH_MAX) break;
        if (item.value_ptr.state != .wanted) continue;
        const path = std.mem.sliceTo(cache.bytes.items[item.key_ptr.*..], 0);
        paths.appendAssumeCapacity(try arena.dupe(u8, path));
        states.appendAssumeCapacity(&item.value_ptr.state);
    }
    // Marked only when every copy is made: a failed copy leaves them wanted.
    for (states.items) |state| state.* = .asked;
    return paths.items;
}

/// The answers of an `x-ymir/fs/exists` reply. An answer for a path that is not asked (the
/// session changed, the cache was cleared) is dropped; an asked path with no answer is missing.
pub fn receive(
    cache: *PathCache,
    gpa: Allocator,
    answers: []const wire.FsExistsAnswer,
) Allocator.Error!void {
    for (answers) |answer| {
        if (!usable(answer.path)) continue;
        const adapter: Adapter = .{ .bytes = &cache.bytes };
        const entry = cache.entries.getPtrAdapted(answer.path, adapter) orelse continue;
        if (entry.state != .asked) continue;
        cache.changed = true;
        entry.state = .missing;
        if (!answer.exists) continue;
        const full_path = answer.abs orelse continue;
        if (!usable(full_path)) continue;
        if (cache.bytes.items.len + full_path.len + 1 > BYTES_MAX) continue;
        try cache.bytes.ensureUnusedCapacity(gpa, full_path.len + 1);
        const offset: u32 = @intCast(cache.bytes.items.len);
        cache.bytes.appendSliceAssumeCapacity(full_path);
        cache.bytes.appendAssumeCapacity(0);
        entry.* = .{ .state = .exists, .abs = offset };
        cache.generation +%= 1;
    }
    cache.refuse_asked();
}

/// The asked paths got no answer (a refusal, a server without the method): they are missing.
pub fn refuse_asked(cache: *PathCache) void {
    var iterator = cache.entries.valueIterator();
    while (iterator.next()) |entry| {
        if (entry.state != .asked) continue;
        entry.state = .missing;
        cache.changed = true;
    }
}

/// A turn ended: files may exist now. Forget the "no" answers, keep the "yes" ones
/// (reference: app_markdown.odin:176 exists_forget_misses).
pub fn forget_misses(cache: *PathCache) void {
    var iterator = cache.entries.iterator();
    while (iterator.next()) |item| {
        if (item.value_ptr.state == .missing) cache.entries.removeByPtr(item.key_ptr);
    }
}

/// True once after an answer came: the frame draws again with it.
pub fn take_changed(cache: *PathCache) bool {
    defer cache.changed = false;
    return cache.changed;
}
