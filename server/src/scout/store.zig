//! The scout evidence store: each readable scout result gets a short id (`s3-ab`), and
//! `scout{recall="s3-ab"}` prints the stored text again without a rerun. The store belongs to one
//! session; its random tag makes the ids of another session unknown here. An id is not a grant:
//! recall checks the read access again.

const Store = @This();

const std = @import("std");
const LibraryRoot = @import("../harness/library_roots.zig").Root;
const universal = @import("../syntax/universal.zig");
const tree_module = @import("tree.zig");
const code_ir = @import("../code_ir/root.zig");
const Highlighter = @import("../syntax/highlight.zig").Highlighter;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
gpa: Allocator,
tag: [TAG_BYTES]u8,
/// Resolved checkout root for records submitted by the session tool.
root: []const u8 = "",
serial: u32 = 0,
slots: [RESULTS_MAX]Slot,
ast_cache: AstCache,
/// The CodeIr disk cache of the checkout; the owner opens and closes it, and detaches it before
/// the close. Null: buffers live only in `ast_cache`.
disk_cache: ?*code_ir.disk_cache.DiskCache = null,
/// The postings of the checkout's CodeIr buffers (docs/architecture/code-ir-design.md §6.3);
/// its own `rwlock` guards it.
repo_index: code_ir.repo_index.RepoIrIndex = .empty,
/// Gives the `@type` nodes of a CodeIr lowering (its `into=` facts), with the built-in
/// highlight queries; made at the first `code_ir_highlighter` call, guarded by the mutex below.
code_ir_types: ?Highlighter = null,
code_ir_types_mutex: std.Io.Mutex = .init,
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

/// A file changed on disk (a watcher event or an edit): its stamp no longer names its rows or
/// its CodeIr record, in memory and on disk, and its postings in `repo_index` are stale. A
/// path that is not an indexed source (a manifest, a new file) clears the resolve memo. The
/// records stay for a content lookup. The lock is taken with `lockUncancelable`; on no memory
/// the index is cleared, so no stale posting can prune a file away.
pub fn invalidate_path(store: *Store, io: std.Io, path: []const u8) void {
    const path_hash = AstCache.make_path_hash(path);
    store.ast_cache.drop_path_stamps(io, path_hash);
    if (store.disk_cache) |cache| cache.invalidate_path(path_hash);
    const index = &store.repo_index;
    index.rwlock.lockUncancelable(io);
    defer index.rwlock.unlock(io);
    index.invalidate(store.gpa, path) catch |err| switch (err) {
        error.OutOfMemory => index.clear(store.gpa),
    };
}

/// The highlighter of the CodeIr lowerings, made at the first call. Workers share it (its own
/// mutex guards its compiled queries); it stays at one address until `deinit`.
pub fn code_ir_highlighter(store: *Store, io: std.Io) *Highlighter {
    store.code_ir_types_mutex.lockUncancelable(io);
    defer store.code_ir_types_mutex.unlock(io);
    if (store.code_ir_types == null) store.code_ir_types = .init(store.ast_cache.gpa, io, null);
    return &store.code_ir_types.?;
}

pub fn deinit(store: *Store) void {
    if (store.code_ir_types) |*highlighter| highlighter.deinit();
    for (&store.slots) |*slot| slot.memory.deinit();
    store.ast_cache.deinit();
    store.repo_index.deinit(store.gpa);
    store.* = undefined;
}
/// Bounded, content-addressed, thread-safe cache of extracted AST entity rows per file.
/// Owned by `Store` and freed on `Store.deinit()`; resets cleanly at its entry or byte cap.
/// Where `repo_query` reads the syntax rows of a file (docs/architecture/code-ir-design.md §8).
/// `.off`: the row extractors only. `.shadow`: the extractors answer, and a CodeIr lowering of
/// each scanned file is compared with them (`AstCache.Stats.shadow_*`). `.on`: the rows come
/// from the cached CodeIr buffer of the file.
pub const CodeIrMode = enum { off, shadow, on };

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
        code_ir: CodeIrEntry,
    };

    /// The CodeIr buffer of one file: it has no pointers, so a copy is one `memcpy`.
    pub const CodeIrEntry = struct {
        buffer: []align(8) const u8,
        grammar_hash: u64,
        schema_hash: u64,
    };

    /// The `Key.entity` of a CodeIr entry: no `RepoEntity` has this value.
    pub const CODE_IR_ENTITY: u8 = std.math.maxInt(u8);

    comptime {
        assert(@typeInfo(universal.RepoEntity).@"enum".field_names.len < CODE_IR_ENTITY);
    }

    pub const CachedEntry = struct {
        entry: Entry,
        complete: bool = true,
        /// Every non-empty string of `entry` points into this slab (see `compact_entry`).
        slab: []const u8 = &.{},
    };

    /// The interned strings of one entry; `compact_entry` keeps offsets in `u32`.
    const SLAB_BYTES_MAX: usize = GEN_BYTES_MAX / 2;

    const Gen = struct {
        arena: std.heap.ArenaAllocator,
        map: std.hash_map.Auto(Key, CachedEntry) = .empty,
        stamp_map: std.hash_map.Auto(StampKey, CachedEntry) = .empty,
        bytes_used: usize = 0,
        /// The live `PinnedCodeIr` values that read this arena; guarded by `pin_mutex`.
        /// `reset` waits for zero (see `put_with_stamp`).
        readers: u32 = 0,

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
    /// Times `put_with_stamp` swapped generations and dropped the older one (cache churn).
    rotations: u32 = 0,
    /// The entries of one generation before a rotation (tests make it small).
    gen_entries_max: u32 = GEN_ENTRIES_MAX,
    /// Guards `Gen.readers`. Lock order: `rwlock`, then `pin_mutex`; `unpin` takes only
    /// `pin_mutex`, so a reader always unpins while a writer waits.
    pin_mutex: std.Io.Mutex = .init,
    /// Broadcast when the readers of a generation reach zero.
    pin_released: std.Io.Condition = .init,
    code_ir_mode: CodeIrMode = .on,
    /// `.shadow`: the files whose CodeIr rows were compared with the extractor rows.
    shadow_files: std.atomic.Value(u32) = .init(0),
    /// `.shadow`: the rows that differ (a changed row, or a row that only one side has).
    shadow_diffs: std.atomic.Value(u32) = .init(0),
    /// `.shadow` and `.on`: the files that the v0 lowering could not encode exactly.
    shadow_fallbacks: std.atomic.Value(u32) = .init(0),
    /// `.shadow` and `.on`: the files that were parsed and lowered to CodeIr.
    code_ir_lowerings: std.atomic.Value(u32) = .init(0),
    /// `.shadow` and `.on`: the CodeIr buffers read from the disk cache.
    code_ir_disk_hits: std.atomic.Value(u32) = .init(0),
    /// `.on`: the rows that a `where` pushdown dropped on the CodeIr view, before any row.
    code_ir_pre_dropped: std.atomic.Value(u32) = .init(0),

    pub const Stats = struct {
        entries: u32,
        stamp_entries: u32,
        bytes: u64,
        rotations: u32,
        shadow_files: u32 = 0,
        shadow_diffs: u32 = 0,
        shadow_fallbacks: u32 = 0,
        code_ir_lowerings: u32 = 0,
        code_ir_disk_hits: u32 = 0,
        code_ir_pre_dropped: u32 = 0,
    };

    pub fn note_lowering(self: *AstCache) void {
        _ = self.code_ir_lowerings.fetchAdd(1, .monotonic);
    }

    pub fn note_pre_dropped(self: *AstCache, rows: u32) void {
        _ = self.code_ir_pre_dropped.fetchAdd(rows, .monotonic);
    }

    pub fn note_disk_hit(self: *AstCache) void {
        _ = self.code_ir_disk_hits.fetchAdd(1, .monotonic);
    }

    /// Counts one compared file and its differing rows (`.shadow`).
    pub fn note_shadow(self: *AstCache, diffs: u32) void {
        _ = self.shadow_files.fetchAdd(1, .monotonic);
        _ = self.shadow_diffs.fetchAdd(diffs, .monotonic);
    }

    /// Counts one file that the lowering refused, so the extractor rows answered.
    pub fn note_fallback(self: *AstCache) void {
        _ = self.shadow_fallbacks.fetchAdd(1, .monotonic);
    }

    /// `gpa` must be thread-safe: `put_with_stamp` runs `compact_entry` on worker threads
    /// outside the exclusive lock.
    pub fn init(gpa: Allocator) AstCache {
        return .{ .gpa = gpa, .gens = .{ .init(gpa), .init(gpa) } };
    }

    pub fn deinit(self: *AstCache) void {
        // A pin lives for one call of its owner, so no pin outlives the cache.
        assert(self.gens[0].readers == 0);
        assert(self.gens[1].readers == 0);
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

        /// The key of the CodeIr buffer of the file under one grammar and lowering schema:
        /// a new grammar, outline query or import rule gives a new key (no stale buffer).
        pub fn for_code_ir(self: FileHash, grammar_hash: u64, schema_hash: u64) Key {
            var hasher: std.hash.Wyhash = .init(self.data_hash);
            hasher.update(std.mem.asBytes(&grammar_hash));
            hasher.update(std.mem.asBytes(&schema_hash));
            return .{
                .entity = CODE_IR_ENTITY,
                .path_hash = self.path_hash,
                .data_len = self.data_len,
                .data_hash = hasher.final(),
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
    /// Returning zeros on lock cancellation is intentional; caller handles stop.
    pub fn stats(self: *AstCache, io: std.Io) Stats {
        self.rwlock.lockShared(io) catch return .{
            .entries = 0,
            .stamp_entries = 0,
            .bytes = 0,
            .rotations = 0,
        };
        defer self.rwlock.unlockShared(io);
        return .{
            .entries = self.gens[0].map.count() + self.gens[1].map.count(),
            .stamp_entries = self.gens[0].stamp_map.count() + self.gens[1].stamp_map.count(),
            .bytes = self.gens[0].bytes_used + self.gens[1].bytes_used,
            .rotations = self.rotations,
            .shadow_files = self.shadow_files.load(.monotonic),
            .shadow_diffs = self.shadow_diffs.load(.monotonic),
            .shadow_fallbacks = self.shadow_fallbacks.load(.monotonic),
            .code_ir_lowerings = self.code_ir_lowerings.load(.monotonic),
            .code_ir_disk_hits = self.code_ir_disk_hits.load(.monotonic),
            .code_ir_pre_dropped = self.code_ir_pre_dropped.load(.monotonic),
        };
    }

    pub fn count(self: *const AstCache) usize {
        return self.gens[0].map.count() + self.gens[1].map.count();
    }

    /// Drops the stamp entries of one path in both generations: an edit inside the stamp's
    /// time grain keeps the stamp, so it must not name the old rows. Content keys stay.
    pub fn drop_path_stamps(self: *AstCache, io: std.Io, path_hash: u64) void {
        self.rwlock.lockUncancelable(io);
        defer self.rwlock.unlock(io);
        for (&self.gens) |*gen| {
            var entries = gen.stamp_map.iterator();
            // Removal leaves a tombstone and does not rehash, so the iterator stays valid.
            while (entries.next()) |entry| {
                if (entry.key_ptr.path_hash == path_hash) gen.stamp_map.removeByPtr(entry.key_ptr);
            }
        }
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
        return try copy_cached(dst_arena, hit);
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
        return try copy_cached(dst_arena, hit);
    }

    /// A CodeIr buffer read in place, with no copy: its generation is not reset until
    /// `unpin`. The owner holds it for one call, makes no other `AstCache` call meanwhile,
    /// and copies out each byte that must stay after `unpin`.
    pub const PinnedCodeIr = struct {
        cache: *AstCache,
        gen: u1,
        buffer: []align(8) const u8,
        grammar_hash: u64,
        schema_hash: u64,
        complete: bool,

        pub fn unpin(pinned: PinnedCodeIr, io: std.Io) void {
            const cache = pinned.cache;
            cache.pin_mutex.lockUncancelable(io);
            defer cache.pin_mutex.unlock(io);
            const gen = &cache.gens[pinned.gen];
            assert(gen.readers > 0);
            gen.readers -= 1;
            if (gen.readers == 0) cache.pin_released.broadcast(io);
        }
    };

    /// Pins the CodeIr buffer of `key` when it has the grammar and schema hashes; no copy and
    /// no allocation. Null on a miss, a stale hash or a cancel.
    pub fn get_code_ir_pinned(
        self: *AstCache,
        io: std.Io,
        key: Key,
        grammar_hash: u64,
        schema_hash: u64,
    ) ?PinnedCodeIr {
        self.rwlock.lockShared(io) catch return null;
        defer self.rwlock.unlockShared(io);
        const cur = self.active;
        if (self.gens[cur].map.get(key)) |hit| {
            return self.pin_locked(io, cur, hit, grammar_hash, schema_hash);
        }
        const hit = self.gens[1 - cur].map.get(key) orelse return null;
        return self.pin_locked(io, 1 - cur, hit, grammar_hash, schema_hash);
    }

    /// `get_code_ir_pinned` by file stamp (no read of the file).
    pub fn get_code_ir_pinned_by_stamp(
        self: *AstCache,
        io: std.Io,
        stamp_key: StampKey,
        grammar_hash: u64,
        schema_hash: u64,
    ) ?PinnedCodeIr {
        self.rwlock.lockShared(io) catch return null;
        defer self.rwlock.unlockShared(io);
        const cur = self.active;
        if (self.gens[cur].stamp_map.get(stamp_key)) |hit| {
            return self.pin_locked(io, cur, hit, grammar_hash, schema_hash);
        }
        const hit = self.gens[1 - cur].stamp_map.get(stamp_key) orelse return null;
        return self.pin_locked(io, 1 - cur, hit, grammar_hash, schema_hash);
    }

    /// The caller holds `rwlock` shared, so no writer resets `gen` before the pin counts.
    fn pin_locked(
        self: *AstCache,
        io: std.Io,
        gen: u1,
        hit: CachedEntry,
        grammar_hash: u64,
        schema_hash: u64,
    ) ?PinnedCodeIr {
        const ir = switch (hit.entry) {
            .code_ir => |ir| ir,
            else => return null,
        };
        if (ir.grammar_hash != grammar_hash or ir.schema_hash != schema_hash) return null;
        self.pin_mutex.lockUncancelable(io);
        defer self.pin_mutex.unlock(io);
        self.gens[gen].readers += 1;
        return .{
            .cache = self,
            .gen = gen,
            .buffer = ir.buffer,
            .grammar_hash = ir.grammar_hash,
            .schema_hash = ir.schema_hash,
            .complete = hit.complete,
        };
    }

    fn readers_of(self: *AstCache, io: std.Io, gen: u1) u32 {
        self.pin_mutex.lockUncancelable(io);
        defer self.pin_mutex.unlock(io);
        return self.gens[gen].readers;
    }

    /// Blocks with no `rwlock` held until `gen` has no reader.
    fn wait_unpinned(self: *AstCache, io: std.Io, gen: u1) std.Io.Cancelable!void {
        try self.pin_mutex.lock(io);
        defer self.pin_mutex.unlock(io);
        while (self.gens[gen].readers > 0) try self.pin_released.wait(io, &self.pin_mutex);
    }

    /// The passes of `put_with_stamp` that find the older generation pinned; past it the
    /// entry is not cached.
    const ROTATION_WAITS_MAX: u32 = 8;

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
        // Fast path: avoid taking an exclusive lock when another worker already cached this key.
        {
            self.rwlock.lockShared(io) catch return;
            defer self.rwlock.unlockShared(io);
            const cur = self.active;
            if (self.gens[cur].map.contains(key)) {
                if (stamp_key == null or self.gens[cur].stamp_map.contains(stamp_key.?)) return;
            }
        }
        // Intern the strings before the exclusive lock: the hashing runs in parallel on the
        // workers, and the locked step is two copies and a pointer rebase.
        const compact = (try compact_entry(self.gpa, entry, complete)) orelse return;
        defer free_cached(self.gpa, compact);
        const needed = cached_bytes(compact);
        if (needed > GEN_BYTES_MAX / 2) return;
        // A pinned older generation is not reset: wait for its readers with no lock held,
        // then take the exclusive lock again and check all again.
        var waits: u32 = 0;
        while (waits < ROTATION_WAITS_MAX) : (waits += 1) {
            const pinned = (try self.insert_locked(io, key, stamp_key, compact, needed)) orelse
                return;
            // Skipping cache insert on cancellation is intentional; caller handles stop.
            self.wait_unpinned(io, pinned) catch return;
        }
    }

    /// Inserts `compact` under the exclusive lock. Returns the generation to drop when it is
    /// pinned: then nothing changed, and the caller waits for its readers.
    fn insert_locked(
        self: *AstCache,
        io: std.Io,
        key: Key,
        stamp_key: ?StampKey,
        compact: CachedEntry,
        needed: usize,
    ) Allocator.Error!?u1 {
        // Skipping cache insert on cancellation is intentional; caller handles stop.
        self.rwlock.lock(io) catch return null;
        defer self.rwlock.unlock(io);
        var cur = self.active;
        if (self.gens[cur].map.get(key)) |existing| {
            if (stamp_key) |sk| {
                if (!self.gens[cur].stamp_map.contains(sk)) {
                    try self.gens[cur].stamp_map.put(self.gpa, sk, existing);
                }
            }
            return null;
        }
        if (self.gens[cur].map.count() >= self.gen_entries_max or
            self.gens[cur].bytes_used + needed > GEN_BYTES_MAX)
        {
            // New pins need `rwlock` shared, so zero readers stays zero until the reset.
            if (self.readers_of(io, 1 - cur) > 0) return 1 - cur;
            cur = 1 - cur;
            self.active = cur;
            self.rotations +|= 1;
            self.gens[cur].reset();
        }
        const cached = try copy_cached(self.gens[cur].arena.allocator(), compact);
        try self.gens[cur].map.put(self.gpa, key, cached);
        self.gens[cur].bytes_used += needed;
        if (stamp_key) |sk| {
            try self.gens[cur].stamp_map.put(self.gpa, sk, cached);
        }
        return null;
    }

    /// The string fields of a row type: every `[]const u8` field, found at compile time, so a
    /// new text field of a row is interned and copied with no change here. Any other
    /// pointer-bearing field fails compilation via `assert_non_text_plain`.
    fn is_text(comptime T: type) bool {
        return T == []const u8;
    }

    fn is_plain_value(comptime T: type) bool {
        return switch (@typeInfo(T)) {
            .bool, .int, .float, .@"enum" => true,
            .optional => |opt| is_plain_value(opt.child),
            .array => |arr| is_plain_value(arr.child),
            .@"struct" => |st| blk: {
                for (st.field_types) |ft| {
                    if (!is_plain_value(ft)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
    }

    fn assert_non_text_plain(comptime T: type, comptime field_name: []const u8) void {
        if (!comptime is_plain_value(T)) {
            @compileError("AstCache row field '" ++ field_name ++
                "' has unsupported pointer-bearing type " ++ @typeName(T));
        }
    }
    fn Row(comptime Items: type) type {
        return std.meta.Child(Items);
    }

    /// Bytes that an entry holds in a generation: its rows and its interned strings.
    fn cached_bytes(cached: CachedEntry) usize {
        const rows_bytes = switch (cached.entry) {
            .code_ir => |ir| ir.buffer.len,
            inline else => |items| items.len * @sizeOf(Row(@TypeOf(items))),
        };
        return rows_bytes + cached.slab.len;
    }

    /// A gpa-owned copy of `entry` whose strings share one slab, each distinct string once.
    /// The rows of one file repeat the same line text, enclosing name and path many times.
    /// Null: the strings are over the slab bound (the entry is not cached).
    fn compact_entry(gpa: Allocator, entry: Entry, complete: bool) Allocator.Error!?CachedEntry {
        switch (entry) {
            .code_ir => |ir| {
                if (ir.buffer.len > GEN_BYTES_MAX / 2) return null;
                const buffer = try gpa.alignedAlloc(u8, .@"8", ir.buffer.len);
                @memcpy(buffer, ir.buffer);
                var out = ir;
                out.buffer = buffer;
                return .{ .entry = .{ .code_ir = out }, .complete = complete };
            },
            inline else => |items, tag| {
                const R = Row(@TypeOf(items));
                if (items.len * @sizeOf(R) > GEN_BYTES_MAX / 2) return null;
                const fields = @typeInfo(R).@"struct";
                var offsets: std.hash_map.String(u32) = .empty;
                defer offsets.deinit(gpa);
                var slab_len: usize = 0;
                for (items) |row| {
                    inline for (fields.field_names, fields.field_types) |name, T| {
                        if (comptime is_text(T)) {
                            const text = @field(row, name);
                            if (text.len > 0) {
                                const gop = try offsets.getOrPut(gpa, text);
                                if (!gop.found_existing) {
                                    if (text.len > SLAB_BYTES_MAX - slab_len) return null;
                                    gop.value_ptr.* = std.math.cast(u32, slab_len) orelse
                                        return null;
                                    slab_len += text.len;
                                }
                            }
                        } else {
                            comptime assert_non_text_plain(T, name);
                        }
                    }
                }
                const slab = try gpa.alloc(u8, slab_len);
                errdefer gpa.free(slab);
                const out = try gpa.alloc(R, items.len);
                var it = offsets.iterator();
                while (it.next()) |kv| {
                    @memcpy(slab[kv.value_ptr.*..][0..kv.key_ptr.len], kv.key_ptr.*);
                }
                for (items, out) |row, *dst| {
                    dst.* = row;
                    inline for (fields.field_names, fields.field_types) |name, T| {
                        if (comptime is_text(T)) {
                            const text = @field(row, name);
                            @field(dst.*, name) = if (text.len == 0)
                                ""
                            else
                                slab[offsets.get(text).?..][0..text.len];
                        }
                    }
                }
                return .{
                    .entry = @unionInit(Entry, @tagName(tag), out),
                    .complete = complete,
                    .slab = slab,
                };
            },
        }
    }

    fn free_cached(gpa: Allocator, cached: CachedEntry) void {
        switch (cached.entry) {
            .code_ir => |ir| gpa.free(ir.buffer),
            inline else => |items| gpa.free(items),
        }
        gpa.free(cached.slab);
    }

    /// A copy of a compacted entry in `dst`: one copy of the rows, one of the slab, and each
    /// string moved to the same offset in the new slab. Interned strings stay shared.
    fn copy_cached(dst: Allocator, cached: CachedEntry) Allocator.Error!CachedEntry {
        const slab = try dst.dupe(u8, cached.slab);
        errdefer dst.free(slab);
        const base = @intFromPtr(cached.slab.ptr);
        const entry: Entry = switch (cached.entry) {
            .code_ir => |ir| entry: {
                assert(cached.slab.len == 0);
                const buffer = try dst.alignedAlloc(u8, .@"8", ir.buffer.len);
                @memcpy(buffer, ir.buffer);
                var out = ir;
                out.buffer = buffer;
                break :entry .{ .code_ir = out };
            },
            inline else => |items, tag| entry: {
                const R = Row(@TypeOf(items));
                const fields = @typeInfo(R).@"struct";
                const out = try dst.dupe(R, items);
                for (out) |*row| {
                    inline for (fields.field_names, fields.field_types) |name, T| {
                        if (comptime is_text(T)) {
                            const text = @field(row.*, name);
                            if (text.len > 0) {
                                const offset = @intFromPtr(text.ptr) - base;
                                assert(offset + text.len <= slab.len);
                                @field(row.*, name) = slab[offset..][0..text.len];
                            }
                        }
                    }
                }
                break :entry @unionInit(Entry, @tagName(tag), out);
            },
        };
        return .{ .entry = entry, .complete = cached.complete, .slab = slab };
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
test "AstCache: a code_ir entry keeps its buffer and a new schema hash misses it" {
    var cache: AstCache = .init(std.testing.allocator);
    defer cache.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const file_hash = AstCache.make_file_hash("a.hs", "main = pure ()");
    const key = file_hash.for_code_ir(1, 2);
    try std.testing.expectEqual(AstCache.CODE_IR_ENTITY, key.entity);
    var buffer: [16]u8 align(8) = @splat(7);
    try cache.put(std.testing.io, key, .{ .code_ir = .{
        .buffer = &buffer,
        .grammar_hash = 1,
        .schema_hash = 2,
    } }, true);
    buffer[0] = 0;
    const io = std.testing.io;
    const hit = (try cache.get_copy(io, arena, key)) orelse return error.TestMissingEntry;
    const ir = hit.entry.code_ir;
    try std.testing.expectEqual(16, ir.buffer.len);
    try std.testing.expectEqual(7, ir.buffer[0]);
    try std.testing.expectEqual(2, ir.schema_hash);
    try std.testing.expectEqual(16, cache.stats(std.testing.io).bytes);
    try std.testing.expectEqual(null, try cache.get_copy(io, arena, file_hash.for_code_ir(1, 3)));
    try std.testing.expectEqual(null, try cache.get_copy(io, arena, file_hash.for_code_ir(4, 2)));
    cache.note_shadow(3);
    cache.note_fallback();
    const stats = cache.stats(std.testing.io);
    try std.testing.expectEqual(1, stats.shadow_files);
    try std.testing.expectEqual(3, stats.shadow_diffs);
    try std.testing.expectEqual(1, stats.shadow_fallbacks);
}

test "AstCache: two-generation rotation keeps previous generation warm" {
    var cache: AstCache = .init(std.testing.allocator);
    defer cache.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const k1 = AstCache.make_key(.calls, "a.zig", "fn a() void {}");
    const s1 = AstCache.make_stamp_key(.calls, AstCache.make_path_hash("a.zig"), .{
        .size = 14,
        .mtime = 1,
        .ctime = 1,
        .inode = 1,
    });
    const k2 = AstCache.make_key(.calls, "b.zig", "fn b() void {}");
    const s2 = AstCache.make_stamp_key(.calls, AstCache.make_path_hash("b.zig"), .{
        .size = 14,
        .mtime = 2,
        .ctime = 2,
        .inode = 2,
    });
    const k3 = AstCache.make_key(.calls, "c.zig", "fn c() void {}");
    const row_a = [_]universal.CallRow{.{
        .path = "a.zig",
        .line = 1,
        .callee = "bar",
        .enclosing = "a",
        .text = "bar()",
        .resolved_callee = "a.bar",
        .resolved_path = "a.zig",
        .test_block = false,
    }};
    const row_b = [_]universal.CallRow{.{
        .path = "b.zig",
        .line = 1,
        .callee = "foo",
        .enclosing = "b",
        .text = "foo()",
        .resolved_callee = "b.foo",
        .resolved_path = "b.zig",
        .test_block = false,
    }};
    try cache.put_with_stamp(std.testing.io, k1, s1, .{ .calls = &row_a }, true);
    // Simulate generation overflow in gen 0 so next put rotates to gen 1 without dropping gen 0.
    cache.gens[0].bytes_used = AstCache.BYTES_MAX / 2;
    try cache.put_with_stamp(std.testing.io, k2, s2, .{ .calls = &row_b }, true);
    const st1 = cache.stats(std.testing.io);
    try std.testing.expectEqual(@as(u32, 1), st1.rotations);
    try std.testing.expectEqual(@as(usize, 2), cache.count());
    const kept1 = (try cache.get_copy(std.testing.io, arena, k1)) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("a.zig", kept1.entry.calls[0].resolved_path);
    const kept1_stamp = (try cache.get_copy_by_stamp(std.testing.io, arena, s1)) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("bar", kept1_stamp.entry.calls[0].callee);
    const kept2 = (try cache.get_copy_by_stamp(std.testing.io, arena, s2)) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("b.zig", kept2.entry.calls[0].resolved_path);

    // Second rotation resets gen 0 (evicting k1) while keeping k2 warm in gen 1.
    cache.gens[1].bytes_used = AstCache.BYTES_MAX / 2;
    try cache.put_with_stamp(std.testing.io, k3, null, .{ .calls = &row_b }, true);
    const st2 = cache.stats(std.testing.io);
    try std.testing.expectEqual(@as(u32, 2), st2.rotations);
    try std.testing.expectEqual(@as(?AstCache.CachedEntry, null), try cache.get_copy(
        std.testing.io,
        arena,
        k1,
    ));
    try std.testing.expectEqual(@as(?AstCache.CachedEntry, null), try cache.get_copy_by_stamp(
        std.testing.io,
        arena,
        s1,
    ));
    try std.testing.expect((try cache.get_copy(std.testing.io, arena, k2)) != null);
    try std.testing.expect((try cache.get_copy(std.testing.io, arena, k3)) != null);
}
