//! The scout evidence store: each readable scout result gets a short id (`s3-ab`), and
//! `scout{recall="s3-ab"}` prints the stored text again without a rerun. The store belongs to one
//! session; its random tag makes the ids of another session unknown here. An id is not a grant:
//! recall checks the read access again.

const Store = @This();

const std = @import("std");
const LibraryRoot = @import("../harness/library_roots.zig").Root;
const universal = @import("../syntax/universal.zig");
const tree_module = @import("tree.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
gpa: Allocator,
tag: [TAG_BYTES]u8,
/// Resolved checkout root for records submitted by the session tool.
root: []const u8 = "",
serial: u32 = 0,
slots: [RESULTS_MAX]Slot,
ast_cache: AstCache,
/// The results a store keeps; a new one takes a free slot, else the oldest.
pub const RESULTS_MAX: u32 = 64;
/// Minimum slots kept available for plain recallable evidence so retained target records cannot
/// starve newly printed `Evidence sN-xx` ids down to a single slot.
pub const EVIDENCE_RESERVE: u32 = 16;
/// How long a stored result can be recalled.
pub const TTL_MS: i64 = 2 * 60 * 60 * 1000;
pub const REGISTRY_TTL_MS: i64 = 15 * 60 * 1000;
pub const RECIPE_BYTES_MAX: u32 = 8192;
pub const TARGETS_MAX: u32 = 64;
pub const SESSION_BYTES_MAX: u32 = 256;
pub const METADATA_BYTES_MAX: u32 = 64 * 1024;
pub const ID_OVERHEAD_BYTES: u32 = 64;
/// The letters of a store's tag.
pub const TAG_BYTES: u32 = 2;
/// The cited files a result tracks for freshness.
pub const FILES_MAX: u32 = 64;
/// Extra cited paths with no content hash. Recall and clone still check their access.
pub const ACCESS_PATHS_MAX: u32 = 1024;
/// The longest session, scope or path a record keeps.
pub const LABEL_BYTES_MAX: u32 = 4096;

/// A cited path. Null means access only; 0 means the file had no readable baseline.
pub const File = struct {
    path: []const u8,
    version: ?u64,
    /// The logical library citation, separate from the path checked and reopened.
    display_path: []const u8 = "",
};

pub const Investigation = struct {
    id: []const u8,
    recipe_json: []const u8,
};

pub const Target = struct {
    id: []const u8,
    path: []const u8,
    recipe_json: []const u8,
    version: u64,
};

pub const Record = struct {
    root: []const u8 = "",
    investigation: ?Investigation = null,
    result_id: []const u8 = "",
    targets: []const Target = &.{},
    handle: []const u8 = "",
    request_json: []const u8 = "",
    short: []const u8 = "",
    session: []const u8 = "",
    scope: []const u8 = "",
    clone_parent: []const u8 = "",
    text: []const u8 = "",
    files: []const File = &.{},
    roots: []const []const u8 = &.{},
    library_rooted: bool = false,
    library_roots: []const LibraryRoot = &.{},
    files_cut: bool = false,
    at_ms: i64 = 0,
};

const Slot = struct {
    used: bool = false,
    serial: u32 = 0,
    memory: std.heap.ArenaAllocator,
    record: Record = .{},
    recipe_buffer: []u8 = &.{},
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
            .foreign => "qid belongs to another session or worktree",
            .unknown => "unknown or expired qid; rerun the query",
        };
    }
};

pub const Got = struct {
    record: Record = .{},
    age_ms: i64 = 0,
    /// Why there is no record.
    why: Why = .found,
};

/// `tag`: lower-case letters the caller drew at random.
pub fn init(gpa: Allocator, tag: [TAG_BYTES]u8) Store {
    for (tag) |c| assert(c >= 'a' and c <= 'z');
    var store: Store = .{
        .gpa = gpa,
        .tag = tag,
        .slots = undefined,
        .ast_cache = .init(gpa),
    };
    for (&store.slots) |*slot| slot.* = .{ .memory = .init(gpa) };
    return store;
}

pub fn deinit(store: *Store) void {
    for (&store.slots) |*slot| slot.memory.deinit();
    store.ast_cache.deinit();
    store.* = undefined;
}
/// Bounded, content-addressed, thread-safe cache of extracted AST entity rows per file.
/// Owned by `Store` and freed on `Store.deinit()`; resets cleanly at its entry or byte cap.
pub const AstCache = struct {
    pub const ENTRIES_MAX: u32 = 16384;
    pub const BYTES_MAX: usize = 256 * 1024 * 1024;
    const GEN_ENTRIES_MAX: u32 = ENTRIES_MAX / 2;
    const GEN_BYTES_MAX: usize = BYTES_MAX / 2;

    pub const Key = struct {
        entity: u8,
        path_hash: u64,
        data_len: u32,
        data_hash: u64,
    };

    pub const StampKey = struct {
        entity: u8,
        path_hash: u64,
        stamp: tree_module.FileStamp,
    };

    pub const Entry = union(enum) {
        symbols: []const universal.SymbolRow,
        calls: []const universal.CallRow,
        imports: []const universal.ImportRow,
        refs: []const universal.RefRow,
        strings: []const universal.StringRow,
        comments: []const universal.CommentRow,
    };

    pub const CachedEntry = struct {
        entry: Entry,
        complete: bool = true,
    };

    const Gen = struct {
        arena: std.heap.ArenaAllocator,
        map: std.hash_map.Auto(Key, CachedEntry) = .empty,
        stamp_map: std.hash_map.Auto(StampKey, CachedEntry) = .empty,
        bytes_used: usize = 0,

        fn init(gpa: Allocator) Gen {
            return .{ .arena = .init(gpa) };
        }

        fn deinit(self: *Gen, gpa: Allocator) void {
            self.map.deinit(gpa);
            self.stamp_map.deinit(gpa);
            self.arena.deinit();
        }

        fn reset(self: *Gen) void {
            self.map.clearRetainingCapacity();
            self.stamp_map.clearRetainingCapacity();
            _ = self.arena.reset(.retain_capacity);
            self.bytes_used = 0;
        }
    };

    gpa: Allocator,
    rwlock: std.Io.RwLock = .init,
    active: u1 = 0,
    gens: [2]Gen,

    pub fn init(gpa: Allocator) AstCache {
        return .{ .gpa = gpa, .gens = .{ .init(gpa), .init(gpa) } };
    }

    pub fn deinit(self: *AstCache) void {
        self.gens[0].deinit(self.gpa);
        self.gens[1].deinit(self.gpa);
        self.* = undefined;
    }

    pub const FileHash = struct {
        path_hash: u64,
        data_len: u32,
        data_hash: u64,

        pub fn for_entity(self: FileHash, entity: universal.RepoEntity) Key {
            return .{
                .entity = @backingInt(entity),
                .path_hash = self.path_hash,
                .data_len = self.data_len,
                .data_hash = self.data_hash,
            };
        }
    };

    pub fn make_path_hash(path: []const u8) u64 {
        return std.hash.Wyhash.hash(0, path);
    }

    pub fn make_file_hash(path: []const u8, data: []const u8) FileHash {
        return .{
            .path_hash = make_path_hash(path),
            .data_len = @intCast(@min(data.len, std.math.maxInt(u32))),
            .data_hash = std.hash.XxHash3.hash(0x9e37_79b9_7f4a_7c15, data),
        };
    }

    pub fn make_key(entity: universal.RepoEntity, path: []const u8, data: []const u8) Key {
        return make_file_hash(path, data).for_entity(entity);
    }

    pub fn make_stamp_key(
        entity: universal.RepoEntity,
        path_hash: u64,
        stamp: tree_module.FileStamp,
    ) StampKey {
        return .{
            .entity = @backingInt(entity),
            .path_hash = path_hash,
            .stamp = stamp,
        };
    }
    pub fn count(self: *const AstCache) usize {
        return self.gens[0].map.count() + self.gens[1].map.count();
    }

    pub fn has_stamps(self: *AstCache, io: std.Io) bool {
        self.rwlock.lockShared(io) catch return false;
        defer self.rwlock.unlockShared(io);
        return self.gens[0].stamp_map.count() > 0 or self.gens[1].stamp_map.count() > 0;
    }

    /// `complete` of the entry that `get_copy_by_stamp` gives for `stamp_key`; null: no entry.
    pub fn stamp_complete(self: *AstCache, io: std.Io, stamp_key: StampKey) ?bool {
        self.rwlock.lockShared(io) catch return null;
        defer self.rwlock.unlockShared(io);
        const hit = self.gens[self.active].stamp_map.get(stamp_key) orelse
            self.gens[1 - self.active].stamp_map.get(stamp_key) orelse return null;
        return hit.complete;
    }

    pub fn get_copy(
        self: *AstCache,
        io: std.Io,
        dst_arena: Allocator,
        key: Key,
    ) Allocator.Error!?CachedEntry {
        // Skipping cache lookup on cancellation is intentional; caller handles stop.
        self.rwlock.lockShared(io) catch return null;
        defer self.rwlock.unlockShared(io);
        const cur = self.active;
        const hit = self.gens[cur].map.get(key) orelse
            self.gens[1 - cur].map.get(key) orelse return null;
        return .{
            .entry = try clone_entry(dst_arena, hit.entry, null),
            .complete = hit.complete,
        };
    }

    pub fn get_copy_by_stamp(
        self: *AstCache,
        io: std.Io,
        dst_arena: Allocator,
        stamp_key: StampKey,
    ) Allocator.Error!?CachedEntry {
        self.rwlock.lockShared(io) catch return null;
        defer self.rwlock.unlockShared(io);
        const cur = self.active;
        const hit = self.gens[cur].stamp_map.get(stamp_key) orelse
            self.gens[1 - cur].stamp_map.get(stamp_key) orelse return null;
        return .{
            .entry = try clone_entry(dst_arena, hit.entry, null),
            .complete = hit.complete,
        };
    }

    pub fn clone_entry_for_batch(dst: Allocator, entry: Entry) Allocator.Error!Entry {
        return clone_entry(dst, entry, null);
    }

    pub fn put(
        self: *AstCache,
        io: std.Io,
        key: Key,
        entry: Entry,
        complete: bool,
    ) Allocator.Error!void {
        return self.put_with_stamp(io, key, null, entry, complete);
    }

    pub fn put_with_stamp(
        self: *AstCache,
        io: std.Io,
        key: Key,
        stamp_key: ?StampKey,
        entry: Entry,
        complete: bool,
    ) Allocator.Error!void {
        const needed = entry_bytes(entry);
        if (needed > GEN_BYTES_MAX / 2) return;
        // Fast path: avoid taking an exclusive lock when another worker already cached this key.
        {
            self.rwlock.lockShared(io) catch return;
            defer self.rwlock.unlockShared(io);
            const cur = self.active;
            if (self.gens[cur].map.contains(key)) {
                if (stamp_key == null or self.gens[cur].stamp_map.contains(stamp_key.?)) return;
            }
        }
        // Skipping cache insert on cancellation is intentional; caller handles stop.
        self.rwlock.lock(io) catch return;
        defer self.rwlock.unlock(io);
        var cur = self.active;
        if (self.gens[cur].map.get(key)) |existing| {
            if (stamp_key) |sk| {
                if (!self.gens[cur].stamp_map.contains(sk)) {
                    try self.gens[cur].stamp_map.put(self.gpa, sk, existing);
                }
            }
            return;
        }
        if (self.gens[cur].map.count() >= GEN_ENTRIES_MAX or
            self.gens[cur].bytes_used + needed > GEN_BYTES_MAX)
        {
            cur = 1 - cur;
            self.active = cur;
            self.gens[cur].reset();
        }
        var added_bytes: usize = 0;
        const stored = try clone_entry(self.gens[cur].arena.allocator(), entry, &added_bytes);
        const cached: CachedEntry = .{ .entry = stored, .complete = complete };
        try self.gens[cur].map.put(self.gpa, key, cached);
        if (stamp_key) |sk| {
            try self.gens[cur].stamp_map.put(self.gpa, sk, cached);
        }
        self.gens[cur].bytes_used += added_bytes;
    }
    fn path_bytes(first_path: []const u8, path: []const u8) usize {
        return if (std.mem.eql(u8, path, first_path)) 0 else path.len;
    }

    fn entry_bytes(entry: Entry) usize {
        var n: usize = 0;
        switch (entry) {
            .symbols => |items| {
                const shared = if (items.len > 0) items[0].path else "";
                n += shared.len;
                for (items) |s| {
                    n += path_bytes(shared, s.path) + s.name.len + s.enclosing.len +
                        s.signature.len + s.text.len;
                }
                return n + items.len * @sizeOf(universal.SymbolRow);
            },
            .calls => |items| {
                const call_info = @typeInfo(universal.CallRow).@"struct";
                comptime std.debug.assert(call_info.field_names.len == 10);
                const shared = if (items.len > 0) items[0].path else "";
                n += shared.len;
                for (items) |c| {
                    n += path_bytes(shared, c.path) + c.callee.len + c.enclosing.len +
                        c.enclosing_type.len + c.text.len + c.resolved_callee.len +
                        c.resolved_path.len;
                }
                return n + items.len * @sizeOf(universal.CallRow);
            },
            .imports => |items| {
                const shared = if (items.len > 0) items[0].path else "";
                n += shared.len;
                for (items) |imp| {
                    n += path_bytes(shared, imp.path) + imp.target.len + imp.alias.len + imp.text.len;
                }
                return n + items.len * @sizeOf(universal.ImportRow);
            },
            .refs => |items| {
                const shared = if (items.len > 0) items[0].path else "";
                n += shared.len;
                for (items) |r| {
                    n += path_bytes(shared, r.path) + r.name.len + r.enclosing.len +
                        r.enclosing_type.len + r.text.len;
                }
                return n + items.len * @sizeOf(universal.RefRow);
            },
            .strings => |items| {
                const shared = if (items.len > 0) items[0].path else "";
                n += shared.len;
                for (items) |s| {
                    n += path_bytes(shared, s.path) + s.value.len + s.enclosing.len + s.text.len;
                }
                return n + items.len * @sizeOf(universal.StringRow);
            },
            .comments => |items| {
                const shared = if (items.len > 0) items[0].path else "";
                n += shared.len;
                for (items) |c| {
                    n += path_bytes(shared, c.path) + c.text.len + c.enclosing.len;
                }
                return n + items.len * @sizeOf(universal.CommentRow);
            },
        }
    }

    fn copy_slab(dst: Allocator, total: usize) Allocator.Error![]u8 {
        if (total == 0) return &.{};
        return dst.alloc(u8, total);
    }

    fn take_str(slab: []u8, at: *usize, src: []const u8) []const u8 {
        if (src.len == 0) return "";
        const slice = slab[at.* .. at.* + src.len];
        @memcpy(slice, src);
        at.* += src.len;
        return slice;
    }

    fn take_shared_path(
        slab: []u8,
        at: *usize,
        shared_src: []const u8,
        shared_dst: []const u8,
        path: []const u8,
    ) []const u8 {
        if (std.mem.eql(u8, path, shared_src)) return shared_dst;
        return take_str(slab, at, path);
    }

    fn clone_entry(dst: Allocator, entry: Entry, bytes_out: ?*usize) Allocator.Error!Entry {
        switch (entry) {
            .symbols => |items| {
                const out = try dst.alloc(universal.SymbolRow, items.len);
                const shared_src = if (items.len > 0) items[0].path else "";
                var n: usize = shared_src.len;
                for (items) |s| {
                    n += path_bytes(shared_src, s.path) + s.name.len + s.enclosing.len +
                        s.signature.len + s.text.len;
                }
                const slab = try copy_slab(dst, n);
                var at: usize = 0;
                const shared_dst = take_str(slab, &at, shared_src);
                for (items, out) |s, *d| {
                    d.* = s;
                    d.path = take_shared_path(slab, &at, shared_src, shared_dst, s.path);
                    d.name = take_str(slab, &at, s.name);
                    d.enclosing = take_str(slab, &at, s.enclosing);
                    d.signature = take_str(slab, &at, s.signature);
                    d.text = take_str(slab, &at, s.text);
                }
                if (bytes_out) |b| b.* = n + items.len * @sizeOf(universal.SymbolRow);
                return .{ .symbols = out };
            },
            .calls => |items| {
                const call_info = @typeInfo(universal.CallRow).@"struct";
                comptime std.debug.assert(call_info.field_names.len == 10);
                const out = try dst.alloc(universal.CallRow, items.len);
                const shared_src = if (items.len > 0) items[0].path else "";
                var n: usize = shared_src.len;
                for (items) |c| {
                    n += path_bytes(shared_src, c.path) + c.callee.len + c.enclosing.len +
                        c.enclosing_type.len + c.text.len + c.resolved_callee.len +
                        c.resolved_path.len;
                }
                const slab = try copy_slab(dst, n);
                var at: usize = 0;
                const shared_dst = take_str(slab, &at, shared_src);
                for (items, out) |c, *d| {
                    d.* = c;
                    d.path = take_shared_path(slab, &at, shared_src, shared_dst, c.path);
                    d.callee = take_str(slab, &at, c.callee);
                    d.enclosing = take_str(slab, &at, c.enclosing);
                    d.enclosing_type = take_str(slab, &at, c.enclosing_type);
                    d.text = take_str(slab, &at, c.text);
                    d.resolved_callee = take_str(slab, &at, c.resolved_callee);
                    d.resolved_path = take_str(slab, &at, c.resolved_path);
                }
                if (bytes_out) |b| b.* = n + items.len * @sizeOf(universal.CallRow);
                return .{ .calls = out };
            },
            .imports => |items| {
                const out = try dst.alloc(universal.ImportRow, items.len);
                const shared_src = if (items.len > 0) items[0].path else "";
                var n: usize = shared_src.len;
                for (items) |imp| {
                    n += path_bytes(shared_src, imp.path) + imp.target.len + imp.alias.len + imp.text.len;
                }
                const slab = try copy_slab(dst, n);
                var at: usize = 0;
                const shared_dst = take_str(slab, &at, shared_src);
                for (items, out) |imp, *d| {
                    d.* = imp;
                    d.path = take_shared_path(slab, &at, shared_src, shared_dst, imp.path);
                    d.target = take_str(slab, &at, imp.target);
                    d.alias = take_str(slab, &at, imp.alias);
                    d.text = take_str(slab, &at, imp.text);
                }
                if (bytes_out) |b| b.* = n + items.len * @sizeOf(universal.ImportRow);
                return .{ .imports = out };
            },
            .refs => |items| {
                const out = try dst.alloc(universal.RefRow, items.len);
                const shared_src = if (items.len > 0) items[0].path else "";
                var n: usize = shared_src.len;
                for (items) |r| {
                    n += path_bytes(shared_src, r.path) + r.name.len + r.enclosing.len +
                        r.enclosing_type.len + r.text.len;
                }
                const slab = try copy_slab(dst, n);
                var at: usize = 0;
                const shared_dst = take_str(slab, &at, shared_src);
                for (items, out) |r, *d| {
                    d.* = r;
                    d.path = take_shared_path(slab, &at, shared_src, shared_dst, r.path);
                    d.name = take_str(slab, &at, r.name);
                    d.enclosing = take_str(slab, &at, r.enclosing);
                    d.enclosing_type = take_str(slab, &at, r.enclosing_type);
                    d.text = take_str(slab, &at, r.text);
                }
                if (bytes_out) |b| b.* = n + items.len * @sizeOf(universal.RefRow);
                return .{ .refs = out };
            },
            .strings => |items| {
                const out = try dst.alloc(universal.StringRow, items.len);
                const shared_src = if (items.len > 0) items[0].path else "";
                var n: usize = shared_src.len;
                for (items) |s| {
                    n += path_bytes(shared_src, s.path) + s.value.len + s.enclosing.len + s.text.len;
                }
                const slab = try copy_slab(dst, n);
                var at: usize = 0;
                const shared_dst = take_str(slab, &at, shared_src);
                for (items, out) |s, *d| {
                    d.* = s;
                    d.path = take_shared_path(slab, &at, shared_src, shared_dst, s.path);
                    d.value = take_str(slab, &at, s.value);
                    d.enclosing = take_str(slab, &at, s.enclosing);
                    d.text = take_str(slab, &at, s.text);
                }
                if (bytes_out) |b| b.* = n + items.len * @sizeOf(universal.StringRow);
                return .{ .strings = out };
            },
            .comments => |items| {
                const out = try dst.alloc(universal.CommentRow, items.len);
                const shared_src = if (items.len > 0) items[0].path else "";
                var n: usize = shared_src.len;
                for (items) |c| {
                    n += path_bytes(shared_src, c.path) + c.text.len + c.enclosing.len;
                }
                const slab = try copy_slab(dst, n);
                var at: usize = 0;
                const shared_dst = take_str(slab, &at, shared_src);
                for (items, out) |c, *d| {
                    d.* = c;
                    d.path = take_shared_path(slab, &at, shared_src, shared_dst, c.path);
                    d.text = take_str(slab, &at, c.text);
                    d.enclosing = take_str(slab, &at, c.enclosing);
                }
                if (bytes_out) |b| b.* = n + items.len * @sizeOf(universal.CommentRow);
                return .{ .comments = out };
            },
        }
    }
};

/// Stores a copy of `record` (its short id is set here) and gives the short id, in `arena`.
/// Null: the record is over a bound (nothing stored).
pub fn put(
    store: *Store,
    arena: Allocator,
    record: Record,
    now_ms: i64,
) Allocator.Error!?[]const u8 {
    if (record.investigation) |entry| {
        if (entry.id.len == 0 or entry.id.len > LABEL_BYTES_MAX) return null;
        if (entry.recipe_json.len == 0 or entry.recipe_json.len > RECIPE_BYTES_MAX) return null;
    } else if (record.text.len == 0 and record.targets.len == 0) return null;
    if (record.targets.len > TARGETS_MAX) return null;
    if (!valid_citations(record.files)) return null;
    const root = if (record.root.len == 0) store.root else record.root;
    if (root.len > LABEL_BYTES_MAX) return null;
    if (record.session.len > LABEL_BYTES_MAX or record.scope.len > LABEL_BYTES_MAX) return null;
    if (record.clone_parent.len > ID_OVERHEAD_BYTES) return null;
    if (record.targets.len != 0) {
        var bytes = 2 * record.session.len + root.len + ID_OVERHEAD_BYTES;
        for (record.targets) |target| {
            bytes +|= target.path.len +| target.recipe_json.len +| record.session.len +|
                ID_OVERHEAD_BYTES;
            if (bytes > METADATA_BYTES_MAX) return null;
        }
    }
    store.expire(now_ms);
    const slot = store.victim(now_ms);
    _ = slot.memory.reset(.retain_capacity);
    const memory = slot.memory.allocator();
    store.serial += 1;
    slot.used = true;
    slot.serial = store.serial;
    errdefer slot.used = false;
    const files, const roots = try copy_evidence(memory, &record);
    const targets = try memory.alloc(Target, record.targets.len);
    for (record.targets, targets) |from, *to| to.* = try copy_target(memory, from);
    slot.recipe_buffer = if (record.investigation != null)
        try memory.alloc(u8, RECIPE_BYTES_MAX)
    else
        &.{};
    slot.record = .{
        .root = try memory.dupe(u8, root),
        .investigation = if (record.investigation) |entry| .{
            .id = try memory.dupe(u8, entry.id),
            .recipe_json = slot.recipe_buffer[0..entry.recipe_json.len],
        } else null,
        .result_id = try memory.dupe(u8, record.result_id),
        .targets = targets,
        .handle = try memory.dupe(u8, record.handle),
        .request_json = try memory.dupe(u8, record.request_json),
        .short = try memory.print("s{d}-{s}", .{ store.serial, &store.tag }),
        .session = try memory.dupe(u8, record.session),
        .scope = try memory.dupe(u8, record.scope),
        .clone_parent = try memory.dupe(u8, record.clone_parent),
        .text = try memory.dupe(u8, record.text),
        .files = files,
        .roots = roots,
        .library_rooted = record.library_rooted,
        .library_roots = try copy_library_roots(memory, record.library_roots),
        .files_cut = record.files_cut,
        .at_ms = now_ms,
    };
    if (record.investigation) |entry| {
        @memcpy(slot.recipe_buffer[0..entry.recipe_json.len], entry.recipe_json);
    }
    return try arena.dupe(u8, slot.record.short);
}

fn valid_citations(files: []const File) bool {
    if (files.len > FILES_MAX + ACCESS_PATHS_MAX) return false;
    var tracked: u32 = 0;
    var access_only: u32 = 0;
    for (files) |file| {
        if (file.path.len == 0 or file.path.len > LABEL_BYTES_MAX) return false;
        if (file.display_path.len > LABEL_BYTES_MAX) return false;
        if (file.version != null) tracked += 1 else access_only += 1;
    }
    return tracked <= FILES_MAX and access_only <= ACCESS_PATHS_MAX;
}

fn copy_evidence(
    arena: Allocator,
    record: *const Record,
) Allocator.Error!struct { []const File, []const []const u8 } {
    const files = try arena.alloc(File, record.files.len);
    for (record.files, files) |from, *to| to.* = .{
        .path = try arena.dupe(u8, from.path),
        .version = from.version,
        .display_path = try arena.dupe(u8, from.display_path),
    };
    const roots = try arena.alloc([]const u8, record.roots.len);
    for (record.roots, roots) |from, *to| to.* = try arena.dupe(u8, from);
    return .{ files, roots };
}

fn copy_library_roots(
    arena: Allocator,
    roots: []const LibraryRoot,
) Allocator.Error![]const LibraryRoot {
    const copy = try arena.alloc(LibraryRoot, roots.len);
    for (roots, copy) |root, *item| item.* = .{
        .name = try arena.dupe(u8, root.name),
        .path = try arena.dupe(u8, root.path),
        .source = root.source,
    };
    return copy;
}

/// Copy the provenance only for a live handle owned by this receiver.
pub fn handle_roots(
    store: *Store,
    arena: Allocator,
    session: []const u8,
    id: []const u8,
    now_ms: i64,
) Allocator.Error![]const LibraryRoot {
    const slot = store.by_handle(id, now_ms) orelse return &.{};
    if (!store.owned(&slot.record, session)) return &.{};
    return copy_library_roots(arena, slot.record.library_roots);
}

fn copy_target(arena: Allocator, target: Target) Allocator.Error!Target {
    return .{
        .id = try arena.dupe(u8, target.id),
        .path = try arena.dupe(u8, target.path),
        .recipe_json = try arena.dupe(u8, target.recipe_json),
        .version = target.version,
    };
}

/// A handle from a destroyed store must not name a result in a new store.
pub fn new_handle(store: *const Store, arena: Allocator, io: std.Io) Allocator.Error![]const u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return arena.print("scout:{s}-{s}-{s}-{s}-{s}:{d}", .{
        hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..], store.serial + 1,
    });
}

fn by_handle(store: *Store, id: []const u8, now_ms: i64) ?*Slot {
    store.expire(now_ms);
    const slot = store.find_handle(id) orelse return null;
    if (now_ms - slot.record.at_ms >= REGISTRY_TTL_MS) return null;
    return slot;
}

fn find_handle(store: *Store, id: []const u8) ?*Slot {
    if (id.len == 0) return null;
    for (&store.slots) |*slot| {
        if (!slot.used) continue;
        const handle = if (slot.record.investigation) |entry| entry.id else slot.record.result_id;
        if (std.mem.eql(u8, handle, id)) return slot;
    }
    return null;
}

fn owned(store: *const Store, record: *const Record, session: []const u8) bool {
    return std.mem.eql(u8, record.session, session) and
        std.mem.eql(u8, record.root, store.root);
}

pub const Recipe = union(enum) { json: []const u8, expired, foreign };

pub fn recipe(
    store: *Store,
    arena: Allocator,
    session: []const u8,
    id: []const u8,
    now_ms: i64,
) Allocator.Error!Recipe {
    const slot = store.by_handle(id, now_ms) orelse return .expired;
    const entry = slot.record.investigation orelse return .foreign;
    if (!store.owned(&slot.record, session)) return .foreign;
    return .{ .json = try arena.dupe(u8, entry.recipe_json) };
}

pub fn update_recipe(
    store: *Store,
    session: []const u8,
    id: []const u8,
    encoded: []const u8,
    library_roots: []const LibraryRoot,
    now_ms: i64,
) Allocator.Error!bool {
    std.debug.assert(encoded.len > 0);
    std.debug.assert(encoded.len <= RECIPE_BYTES_MAX);
    const slot = store.by_handle(id, now_ms) orelse return false;
    if (slot.record.investigation == null) return false;
    if (!store.owned(&slot.record, session)) return false;
    if (slot.record.library_roots.len == 0 and library_roots.len > 0) {
        slot.record.library_roots = try copy_library_roots(slot.memory.allocator(), library_roots);
        slot.record.library_rooted = true;
    }
    @memcpy(slot.recipe_buffer[0..encoded.len], encoded);
    slot.record.investigation.?.recipe_json = slot.recipe_buffer[0..encoded.len];
    slot.record.at_ms = now_ms;
    return true;
}

pub const Selected = union(enum) {
    targets: []const Target,
    unavailable,
    explicit_ids,
    expired,
    investigation,
    foreign,
    duplicate,
    unknown,

    pub fn refusal_text(selection: Selected) []const u8 {
        return switch (selection) {
            .targets => "",
            .unavailable => "retention unavailable",
            .explicit_ids => "explicit target IDs required",
            .expired => "retained result unavailable or expired",
            .investigation => "investigation ID requires named query execution, " ++
                "not target expansion",
            .foreign => "retained result belongs to another session or worktree",
            .duplicate => "duplicate target ID",
            .unknown => "unknown target ID",
        };
    }
};

pub fn select_targets(
    retention: ?*Store,
    arena: Allocator,
    session: []const u8,
    id: []const u8,
    targets: []const []const u8,
    now_ms: i64,
) Allocator.Error!Selected {
    const store = retention orelse return .unavailable;
    if (session.len == 0) return .unavailable;
    if (targets.len == 0 or targets.len > TARGETS_MAX) return .explicit_ids;
    store.expire(now_ms);
    const slot = store.find_handle(id) orelse return .expired;
    if (slot.record.investigation != null) return .investigation;
    if (now_ms - slot.record.at_ms >= REGISTRY_TTL_MS) return .expired;
    if (!store.owned(&slot.record, session)) return .foreign;
    const selected = try arena.alloc(Target, targets.len);
    for (targets, 0..) |requested, index| {
        for (targets[0..index]) |previous| {
            if (std.mem.eql(u8, requested, previous)) return .duplicate;
        }
        for (slot.record.targets) |target| {
            if (!std.mem.eql(u8, requested, target.id)) continue;
            selected[index] = try copy_target(arena, target);
            break;
        } else return .unknown;
    }
    return .{ .targets = selected };
}

pub fn live_handle(store: *Store, session: []const u8, id: []const u8, now_ms: i64) bool {
    const slot = store.by_handle(id, now_ms) orelse return false;
    return store.owned(&slot.record, session);
}

pub fn has_short(store: *Store, session: []const u8, short: []const u8, now_ms: i64) bool {
    store.expire(now_ms);
    for (&store.slots) |*slot| {
        if (!slot.used or slot.record.text.len == 0) continue;
        if (!std.mem.eql(u8, slot.record.short, short)) continue;
        return store.owned(&slot.record, session);
    }
    return false;
}

/// Attach the rendered evidence to its target record rather than taking another slot.
pub fn put_evidence(
    store: *Store,
    arena: Allocator,
    record: Record,
    now_ms: i64,
) Allocator.Error!?[]const u8 {
    // Never emit a recall id when there is no recallable text (Store.get skips text.len == 0).
    if (record.text.len == 0) return null;
    if (!valid_citations(record.files)) return null;
    if (record.result_id.len > 0) {
        if (store.by_handle(record.result_id, now_ms)) |slot| {
            if (slot.record.text.len == 0 and store.owned(&slot.record, record.session) and
                slot.record.library_rooted == record.library_rooted)
            {
                const memory = slot.memory.allocator();
                const files, const roots = try copy_evidence(memory, &record);
                const handle = try memory.dupe(u8, record.handle);
                const request_json = try memory.dupe(u8, record.request_json);
                const scope = try memory.dupe(u8, record.scope);
                const text = try memory.dupe(u8, record.text);
                const short = try arena.dupe(u8, slot.record.short);
                errdefer comptime unreachable;
                slot.record.files = files;
                slot.record.roots = roots;
                slot.record.files_cut = record.files_cut;
                slot.record.handle = handle;
                slot.record.request_json = request_json;
                slot.record.scope = scope;
                slot.record.text = text;
                slot.record.at_ms = now_ms;
                return short;
            }
        }
    }
    var evidence = record;
    evidence.result_id = "";
    return store.put(arena, evidence, now_ms);
}

/// The record with this short id, copied into `arena`, or why there is none.
pub fn get(
    store: *Store,
    arena: Allocator,
    session: []const u8,
    short: []const u8,
    now_ms: i64,
) Allocator.Error!Got {
    store.expire(now_ms);
    for (&store.slots) |*slot| {
        if (!slot.used or slot.record.text.len == 0) continue;
        if (!std.mem.eql(u8, slot.record.short, short)) continue;
        if (!store.owned(&slot.record, session)) return .{ .why = .foreign };
        const r = slot.record;
        const files, const roots = try copy_evidence(arena, &r);
        return .{
            .record = .{
                .root = try arena.dupe(u8, r.root),
                .short = try arena.dupe(u8, r.short),
                .session = try arena.dupe(u8, r.session),
                .scope = try arena.dupe(u8, r.scope),
                .clone_parent = try arena.dupe(u8, r.clone_parent),
                .text = try arena.dupe(u8, r.text),
                .handle = try arena.dupe(u8, r.handle),
                .request_json = try arena.dupe(u8, r.request_json),
                .files = files,
                .roots = roots,
                .library_rooted = r.library_rooted,
                .library_roots = try copy_library_roots(arena, r.library_roots),
                .files_cut = r.files_cut,
                .at_ms = r.at_ms,
            },
            .age_ms = now_ms - r.at_ms,
        };
    }
    return .{ .why = .unknown };
}

pub const Recovery = struct {
    serial: u32,
    short: []const u8,
    scope: []const u8,
    investigation: ?Investigation,
};

pub const RecoveryIterator = struct {
    index: u32 = 0,

    /// Borrow metadata in slot order. The caller must not mutate the store during iteration.
    pub fn next(
        it: *RecoveryIterator,
        store: *const Store,
        session: []const u8,
        root: []const u8,
        now_ms: i64,
    ) ?Recovery {
        while (it.index < RESULTS_MAX) {
            const slot = &store.slots[it.index];
            it.index += 1;
            if (!slot.used) continue;
            const record = &slot.record;
            if (!std.mem.eql(u8, session, record.session)) continue;
            if (!std.mem.eql(u8, root, record.root)) continue;
            const age_ms = now_ms - record.at_ms;
            const investigation = if (age_ms < REGISTRY_TTL_MS) record.investigation else null;
            const live = age_ms < TTL_MS and record.text.len > 0;
            if (!live and investigation == null) continue;
            return .{
                .serial = slot.serial,
                .short = if (live) record.short else "",
                .scope = record.scope,
                .investigation = investigation,
            };
        }
        return null;
    }
};

fn expire(store: *Store, now_ms: i64) void {
    for (&store.slots) |*slot| {
        if (!slot.used) continue;
        const ttl_ms = if (slot.record.text.len == 0) REGISTRY_TTL_MS else TTL_MS;
        if (now_ms - slot.record.at_ms >= ttl_ms) slot.used = false;
    }
}

/// A free slot, else the oldest of the lowest evictable rank.
/// Once retained targets/investigations pass `REGISTRY_TTL_MS`, their priority drops to plain
/// evidence (rank 1). Live target records (rank 2) also yield to oldest rank 2 when plain
/// evidence slots are at or below `EVIDENCE_RESERVE`, preventing freshly printed `Evidence`
/// ids from being evicted on the very next call.
fn victim(store: *Store, now_ms: i64) *Slot {
    var rank1_count: u32 = 0;
    var oldest_by_rank: [3]?*Slot = .{ null, null, null };
    for (&store.slots) |*slot| {
        if (!slot.used) return slot;
        const rank = victim_rank(&slot.record, now_ms);
        if (rank == 1) rank1_count += 1;
        const idx: usize = rank - 1;
        if (oldest_by_rank[idx] == null or slot.serial < oldest_by_rank[idx].?.serial) {
            oldest_by_rank[idx] = slot;
        }
    }
    if (rank1_count <= EVIDENCE_RESERVE) {
        if (oldest_by_rank[1]) |slot| return slot;
    }
    for (oldest_by_rank) |maybe| {
        if (maybe) |slot| return slot;
    }
    return &store.slots[0];
}

fn victim_rank(record: *const Record, now_ms: i64) u8 {
    const registry_live = now_ms - record.at_ms < REGISTRY_TTL_MS;
    if (registry_live and record.investigation != null) return 3;
    if (registry_live and record.targets.len > 0) return 2;
    return 1;
}

test "scout store: ids carry the tag, the session is checked, the oldest goes first, ids expire" {
    var store: Store = .init(std.testing.allocator, "ab".*);
    defer store.deinit();
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const files = [_]File{.{ .path = "a.zig", .version = 7 }};
    const first = (try store.put(
        arena,
        .{ .session = "s1", .scope = ".", .text = "rows", .files = &files },
        1000,
    )).?;
    try std.testing.expectEqualStrings("s1-ab", first);
    const got = try store.get(arena, "s1", first, 61_000);
    try std.testing.expectEqualStrings("rows", got.record.text);
    try std.testing.expectEqual(@as(u64, 7), got.record.files[0].version);
    try std.testing.expectEqual(@as(i64, 60_000), got.age_ms);
    try std.testing.expectEqual(Why.foreign, (try store.get(arena, "s2", first, 1000)).why);
    try std.testing.expectEqual(Why.unknown, (try store.get(arena, "s1", "s1-cd", 1000)).why);
    for (
        0..RESULTS_MAX,
    ) |_| _ = (try store.put(arena, .{ .session = "s1", .text = "more" }, 2000)).?;
    try std.testing.expectEqual(Why.unknown, (try store.get(arena, "s1", first, 2000)).why);
    try std.testing.expectEqualStrings(
        "more",
        (try store.get(arena, "s1", "s2-ab", 2000)).record.text,
    );
    try std.testing.expectEqual(
        Why.unknown,
        (try store.get(arena, "s1", "s2-ab", 2000 + TTL_MS)).why,
    );
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        try store.put(arena, .{ .session = "s1", .text = "" }, 0),
    );
}

fn test_target(id: []const u8, recipe_json: []const u8) Target {
    return .{ .id = id, .path = "/tree/a", .recipe_json = recipe_json, .version = 1 };
}

fn test_retain(
    store: *Store,
    arena: Allocator,
    id: []const u8,
    targets: []const Target,
    at: i64,
) Allocator.Error!void {
    const record: Record = .{ .session = "s", .result_id = id, .targets = targets };
    _ = (try store.put(arena, record, at)).?;
}

fn test_select(
    store: *Store,
    arena: Allocator,
    session: []const u8,
    id: []const u8,
    target: []const u8,
    at: i64,
) Allocator.Error!Selected {
    return store.select_targets(arena, session, id, &.{target}, at);
}

test "scout store: evidence-only records never evict a retained result with targets" {
    var store: Store = .init(std.testing.allocator, "ab".*);
    defer store.deinit();
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try test_retain(&store, arena, "scout:r:1", &.{test_target("scout:r:1:t1", "q")}, 1000);
    for (0..3 * RESULTS_MAX) |_| {
        const evidence: Record = .{ .session = "s", .scope = "src", .text = "text" };
        _ = (try store.put_evidence(arena, evidence, 2000)).?;
    }
    const selected = try test_select(&store, arena, "s", "scout:r:1", "scout:r:1:t1", 3000);
    try std.testing.expect(selected == .targets);
    try std.testing.expectEqual(1, selected.targets.len);
    try std.testing.expectEqualStrings("/tree/a", selected.targets[0].path);
}

// reference: src/harness/scout_store_test.odin:8
test "scout store: target selection checks the store, session, root, ids and expiry" {
    var store: Store = .init(std.testing.allocator, "ab".*);
    defer store.deinit();
    var other: Store = .init(std.testing.allocator, "cd".*);
    defer other.deinit();
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    store.root = "/tree";
    other.root = "/tree";
    var targets = [_]Target{
        test_target("scout:x:1:t1", "selected a"),
        test_target("scout:x:1:t2", "unrelated b"),
    };
    targets[1].path = "/tree/b";
    targets[1].version = 2;
    const id = try store.new_handle(arena, std.testing.io);
    const other_id = try other.new_handle(arena, std.testing.io);
    try std.testing.expect(!std.mem.eql(u8, id, other_id));
    try test_retain(&store, arena, id, &targets, 0);
    try test_retain(&other, arena, other_id, &targets, 0);
    try std.testing.expectEqual(2, store.slots[0].record.targets.len);
    // A handle of another store is unknown here.
    try std.testing.expect(try test_select(&store, arena, "s", other_id, "scout:x:1:t1", 0) ==
        .expired);
    const got = try test_select(&store, arena, "s", id, "scout:x:1:t1", 0);
    try std.testing.expect(got == .targets);
    try std.testing.expectEqual(1, got.targets.len);
    try std.testing.expectEqualStrings("selected a", got.targets[0].recipe_json);
    try std.testing.expectEqual(1, got.targets[0].version);
    try std.testing.expect(try test_select(&store, arena, "o", id, "scout:x:1:t1", 0) ==
        .foreign);
    store.root = "/other";
    try std.testing.expect(try test_select(&store, arena, "s", id, "scout:x:1:t1", 0) ==
        .foreign);
    store.root = "/tree";
    try std.testing.expect(try test_select(&store, arena, "s", id, "unknown", 0) ==
        .unknown);
    const twice: []const []const u8 = &.{ "scout:x:1:t1", "scout:x:1:t1" };
    try std.testing.expect(try store.select_targets(arena, "s", id, twice, 0) ==
        .duplicate);
    try std.testing.expect(try test_select(&store, arena, "s", "", "scout:x:1:t1", 0) == .expired);
    const empty = try store.select_targets(arena, "s", id, &.{}, 0);
    try std.testing.expect(empty != .targets);
    try std.testing.expectEqualStrings("explicit target IDs required", empty.refusal_text());
    const many: [TARGETS_MAX + 1][]const u8 = @splat(targets[0].id);
    const excess = try store.select_targets(arena, "s", id, &many, 0);
    try std.testing.expectEqualStrings("explicit target IDs required", excess.refusal_text());
    const no_session = try store.select_targets(arena, "", id, &.{}, 0);
    try std.testing.expectEqualStrings("retention unavailable", no_session.refusal_text());
    const no_store = try Store.select_targets(null, arena, "s", id, &.{}, 0);
    try std.testing.expectEqualStrings("retention unavailable", no_store.refusal_text());
    // Bounds come before lookup, ownership and expiry.
    const ttl = REGISTRY_TTL_MS;
    const missing = try store.select_targets(arena, "o", "missing", &.{}, ttl);
    try std.testing.expectEqualStrings("explicit target IDs required", missing.refusal_text());
    const foreign = try store.select_targets(arena, "o", id, &.{}, 0);
    try std.testing.expectEqualStrings("explicit target IDs required", foreign.refusal_text());
    try std.testing.expect(store.slots[0].used);
    // The last moment before the TTL still selects; the TTL itself expires.
    const last = try test_select(&store, arena, "s", id, "scout:x:1:t1", ttl - 1);
    try std.testing.expect(last == .targets);
    const expired = try test_select(&store, arena, "s", id, "scout:x:1:t1", ttl);
    try std.testing.expect(expired == .expired);
    try std.testing.expect(!store.slots[0].used);
    // The returned copy stays valid after the record expires.
    try std.testing.expectEqualStrings("selected a", got.targets[0].recipe_json);
}

test "scout store: a full store evicts the oldest retained result and refuses too many targets" {
    var store: Store = .init(std.testing.allocator, "ab".*);
    defer store.deinit();
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try test_retain(&store, arena, "scout:f:1", &.{test_target("scout:f:1:t1", "a")}, 0);
    for (0..RESULTS_MAX) |index| {
        const id = try arena.print("scout:n:{d}", .{index});
        const target = try arena.print("{s}:t1", .{id});
        const at: i64 = @intCast((index + 1) * 1000);
        try test_retain(&store, arena, id, &.{test_target(target, "a")}, at);
    }
    const old = try test_select(&store, arena, "s", "scout:f:1", "scout:f:1:t1", 60_000);
    try std.testing.expect(old == .expired);
    const newest_id = try arena.print("scout:n:{d}", .{RESULTS_MAX - 1});
    const newest_target = try arena.print("{s}:t1", .{newest_id});
    const newest = try test_select(&store, arena, "s", newest_id, newest_target, 60_000);
    try std.testing.expect(newest == .targets);
    var many: [TARGETS_MAX + 1]Target = undefined;
    for (&many) |*target| target.* = test_target("t", "a");
    const record: Record = .{ .session = "s", .result_id = "scout:m:1", .targets = &many };
    try std.testing.expectEqual(@as(?[]const u8, null), try store.put(arena, record, 0));
}
// reference: src/harness/scout_store_test.odin:44
test "reference scout store: target bounds, eviction and unavailable retention" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var store: Store = .init(std.testing.allocator, "ab".*);
    defer store.deinit();
    store.root = "/tree";
    const session = "session";
    const io = std.testing.io;
    const first = try store.new_handle(arena, io);
    const first_target = try arena.print("{s}:t1", .{first});
    const input = test_target(first_target, "a");
    const initial: Record = .{ .session = session, .result_id = first, .targets = &.{input} };
    try std.testing.expect((try store.put(arena, initial, 0)) != null);
    for (1..RESULTS_MAX + 1) |second| {
        const id = try store.new_handle(arena, io);
        var next = initial;
        next.result_id = id;
        try std.testing.expect((try store.put(arena, next, @as(i64, @intCast(second)) * 1000)) !=
            null);
        try std.testing.expect(!std.mem.eql(u8, first, id));
    }
    const old = try store.select_targets(arena, session, first, &.{first_target}, 60_000);
    try std.testing.expect(old == .expired);
    try std.testing.expect(old.refusal_text().len != 0);

    const huge = try arena.alloc(u8, METADATA_BYTES_MAX);
    @memset(huge, 'x');
    var oversized = initial;
    oversized.targets = &.{.{ .path = "a", .recipe_json = huge, .version = 0, .id = "" }};
    try std.testing.expectEqual(null, try store.put(arena, oversized, 0));
    const absent = try select_targets(null, arena, session, first, &.{first_target}, 0);
    try std.testing.expect(absent == .unavailable);
    try std.testing.expectEqualStrings("retention unavailable", absent.refusal_text());
}
test "AstCache: two-generation rotation keeps previous generation warm" {
    var cache: AstCache = .init(std.testing.allocator);
    defer cache.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const k1 = AstCache.make_key(.calls, "a.zig", "fn a() void {}");
    const k2 = AstCache.make_key(.calls, "b.zig", "fn b() void {}");
    const row = [_]universal.CallRow{.{
        .path = "b.zig",
        .line = 1,
        .callee = "foo",
        .enclosing = "b",
        .text = "foo()",
        .resolved_callee = "b.foo",
        .resolved_path = "b.zig",
        .test_block = false,
    }};
    try cache.put(std.testing.io, k1, .{ .calls = &row }, true);
    // Simulate generation overflow in gen 0 so next put rotates to gen 1 without dropping gen 0.
    cache.gens[0].bytes_used = AstCache.BYTES_MAX / 2;
    try cache.put(std.testing.io, k2, .{ .calls = &row }, true);
    const kept = (try cache.get_copy(std.testing.io, arena, k2)) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("b.zig", kept.entry.calls[0].resolved_path);
    try std.testing.expectEqual(@as(usize, 2), cache.count());
}
