//! The repository index over the CodeIr buffers of a checkout (docs/architecture/code-ir-design.md
//! §6.3): a dense `FileId` per path, the zone of each file, Roaring postings of each name by
//! role, the re-export edges, and a memo of import resolutions. A file update is a delta
//! (DBSP style): the postings of the old buffer that the new one does not repeat are removed,
//! and the new ones are added. The owner takes `rwlock` around reads and writes.
pub const RepoIrIndex = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const CodeIr = @import("CodeIr.zig");
const Roaring = @import("roaring.zig");
const binary_fuse = @import("binary_fuse.zig");
const universal = @import("../syntax/universal.zig");

const FileId = CodeIr.FileId;

/// Rounds of the re-export worklist: a barrel of barrels deeper than this is cut (and told).
pub const REEXPORT_DEPTH_MAX: u32 = 8;
/// Files one index holds at most.
pub const FILES_MAX: u32 = 1 << 24;

pub const Role = enum(u8) { defs, calls, refs, imports };

/// The files that hold a name, by role.
pub const NamePostings = struct {
    defs: Roaring = .empty,
    calls: Roaring = .empty,
    refs: Roaring = .empty,
    imports: Roaring = .empty,

    pub fn of(postings: *NamePostings, role: Role) *Roaring {
        return switch (role) {
            .defs => &postings.defs,
            .calls => &postings.calls,
            .refs => &postings.refs,
            .imports => &postings.imports,
        };
    }

    pub fn get(postings: *const NamePostings, role: Role) *const Roaring {
        return switch (role) {
            .defs => &postings.defs,
            .calls => &postings.calls,
            .refs => &postings.refs,
            .imports => &postings.imports,
        };
    }

    fn is_empty(postings: *const NamePostings) bool {
        return postings.defs.is_empty() and postings.calls.is_empty() and
            postings.refs.is_empty() and postings.imports.is_empty();
    }

    fn deinit(postings: *NamePostings, gpa: Allocator) void {
        postings.defs.deinit(gpa);
        postings.calls.deinit(gpa);
        postings.refs.deinit(gpa);
        postings.imports.deinit(gpa);
        postings.* = undefined;
    }
};

/// One posting that a file added: the name hash (`binary_fuse.hash_key`) and its role.
pub const PostingKey = struct {
    name_hash: u64,
    role: Role,
    /// A def with no enclosing def: an equal `item_hash` keeps it.
    top_level: bool = false,

    fn less_than(_: void, a: PostingKey, b: PostingKey) bool {
        return order(a, b) == .lt;
    }

    fn order(a: PostingKey, b: PostingKey) std.math.Order {
        if (a.name_hash != b.name_hash) return std.math.order(a.name_hash, b.name_hash);
        if (a.role != b.role) return std.math.order(@backingInt(a.role), @backingInt(b.role));
        return std.math.order(@intFromBool(a.top_level), @intFromBool(b.top_level));
    }

    /// Kept by an update whose `item_hash` is equal: the imports and the top-level defs.
    fn is_item(key: PostingKey) bool {
        return key.role == .imports or (key.role == .defs and key.top_level);
    }
};

pub const FileEntry = struct {
    /// Owned; also the key of `file_ids`.
    path: []const u8,
    dir_id: u32,
    zone: CodeIr.Zone,
    content_hash: u64,
    item_hash: u64,
    grammar_hash: u64,
    schema_hash: u64,
    lang_id: u32,
    /// False: no buffer is indexed for the file (new, removed, or changed on disk).
    ir_present: bool,
    /// Sorted and unique: the postings that this file added.
    keys: std.ArrayList(PostingKey),
};

/// An import node with `flags.exported`: `from` makes the names of the target its own.
pub const ReexportEdge = struct {
    from: FileId,
    target_hash: u64,
    /// The hash of the alias; 0: no alias (all names).
    name_hash: u64,
};

/// An import target as the folder of the importer reads it.
pub const ResolveKey = struct { dir_id: u32, target_hash: u64 };
pub const ResolveStatus = enum(u8) { file, external, unresolved };
pub const ResolvedImport = struct { file: FileId = .none, status: ResolveStatus };

pub const UpdateOutcome = enum {
    /// A new path: the file set changed.
    added,
    /// Every posting was recomputed.
    changed,
    /// Equal `item_hash`: only the call, ref and nested def postings were recomputed.
    cut_off,
    /// The same content and hashes: nothing changed.
    unchanged,
};

pub const UpdateOptions = struct { lang_id: u32 = 0 };

pub const ChainResult = struct {
    rounds: u32 = 0,
    /// The worklist stopped at `REEXPORT_DEPTH_MAX` with files still to visit.
    truncated: bool = false,
    /// Re-export edges outside the seeds with no memo in `resolved`: the caller resolves
    /// them (`put_resolved`) and asks again.
    unresolved: u32 = 0,
};

pub const Error = Allocator.Error || error{TooManyFiles};

generation: u64 = 0,
rwlock: std.Io.RwLock = .init,
file_ids: std.StringHashMapUnmanaged(FileId) = .empty,
files: std.MultiArrayList(FileEntry) = .empty,
/// Owned folder paths, by id.
dir_ids: std.StringHashMapUnmanaged(u32) = .empty,
dir_count: u32 = 0,
names: std.AutoHashMapUnmanaged(u64, NamePostings) = .empty,
reexports: std.ArrayList(ReexportEdge) = .empty,
resolved: std.AutoHashMapUnmanaged(ResolveKey, ResolvedImport) = .empty,
/// Files whose postings may be stale (changed on disk, not indexed again): a query that
/// prunes by postings keeps them as candidates.
stale: Roaring = .empty,

pub const empty: RepoIrIndex = .{};

pub fn deinit(index: *RepoIrIndex, gpa: Allocator) void {
    index.free_tables(gpa);
    index.* = undefined;
}

/// Frees every table and leaves the index empty, with no change to `rwlock`: a caller that holds
/// the lock may call it. `generation` goes up, so no reader keeps a result of the old tables.
pub fn clear(index: *RepoIrIndex, gpa: Allocator) void {
    index.free_tables(gpa);
    index.file_ids = .empty;
    index.files = .empty;
    index.dir_ids = .empty;
    index.dir_count = 0;
    index.names = .empty;
    index.reexports = .empty;
    index.resolved = .empty;
    index.stale = .empty;
    index.generation += 1;
}

fn free_tables(index: *RepoIrIndex, gpa: Allocator) void {
    const slice = index.files.slice();
    for (slice.items(.path), slice.items(.keys)) |path, *keys| {
        gpa.free(path);
        keys.deinit(gpa);
    }
    index.files.deinit(gpa);
    index.file_ids.deinit(gpa);
    var dirs = index.dir_ids.keyIterator();
    while (dirs.next()) |dir| gpa.free(dir.*);
    index.dir_ids.deinit(gpa);
    var postings = index.names.valueIterator();
    while (postings.next()) |value| value.deinit(gpa);
    index.names.deinit(gpa);
    index.reexports.deinit(gpa);
    index.resolved.deinit(gpa);
    index.stale.deinit(gpa);
}

pub fn file_count(index: *const RepoIrIndex) u32 {
    return @intCast(index.files.len);
}

pub fn file_id(index: *const RepoIrIndex, path: []const u8) ?FileId {
    return index.file_ids.get(path);
}

pub fn path_of(index: *const RepoIrIndex, id: FileId) []const u8 {
    return index.files.items(.path)[slot(index, id)];
}

pub fn zone_of(index: *const RepoIrIndex, id: FileId) CodeIr.Zone {
    return index.files.items(.zone)[slot(index, id)];
}

pub fn dir_of(index: *const RepoIrIndex, id: FileId) u32 {
    return index.files.items(.dir_id)[slot(index, id)];
}

pub fn ir_present(index: *const RepoIrIndex, id: FileId) bool {
    return index.files.items(.ir_present)[slot(index, id)];
}

/// The postings of a name (`binary_fuse.hash_key` of its bytes); null: no file holds it.
pub fn name_postings(index: *const RepoIrIndex, name: []const u8) ?*const NamePostings {
    return index.name_postings_by_hash(binary_fuse.hash_key(name));
}

pub fn name_postings_by_hash(index: *const RepoIrIndex, name_hash: u64) ?*const NamePostings {
    return index.names.getPtr(name_hash);
}

pub fn get_resolved(index: *const RepoIrIndex, key: ResolveKey) ?ResolvedImport {
    return index.resolved.get(key);
}

pub fn put_resolved(
    index: *RepoIrIndex,
    gpa: Allocator,
    key: ResolveKey,
    value: ResolvedImport,
) Allocator.Error!void {
    if (value.status == .file) assert(value.file != .none);
    try index.resolved.put(gpa, key, value);
}

/// A manifest or the file set of the tree changed: every memoized resolution may be wrong.
pub fn clear_resolved(index: *RepoIrIndex) void {
    index.resolved.clearRetainingCapacity();
    index.generation += 1;
}

/// A path changed on disk. A lowered source keeps its postings, marked stale, until it is
/// indexed again. Any other path (a manifest, a config file, a new or deleted file) may
/// change how imports resolve, so it clears the memo. A memo that resolves to the changed
/// source goes too: the change may be a delete or a move.
pub fn invalidate(index: *RepoIrIndex, gpa: Allocator, path: []const u8) Allocator.Error!void {
    const id = index.file_id(path) orelse {
        index.clear_resolved();
        return;
    };
    const at = slot(index, id);
    const present = index.files.items(.ir_present);
    if (!present[at]) {
        index.clear_resolved();
        return;
    }
    _ = try index.stale.add(gpa, id);
    present[at] = false;
    index.generation += 1;
    var memos = index.resolved.valueIterator();
    while (memos.next()) |memo| {
        if (memo.file == id) {
            index.clear_resolved();
            break;
        }
    }
}

/// Indexes the buffer of `path` (a delta against its last buffer).
pub fn update_file(
    index: *RepoIrIndex,
    gpa: Allocator,
    path: []const u8,
    view: CodeIr.View,
    options: UpdateOptions,
) Error!UpdateOutcome {
    const header = view.header;
    var added = false;
    const id = index.file_id(path) orelse id: {
        added = true;
        break :id try index.add_path(gpa, path);
    };
    const at = slot(index, id);
    var slice = index.files.slice();
    const was_present = slice.items(.ir_present)[at];
    const same_identity = was_present and
        slice.items(.grammar_hash)[at] == header.grammar_hash and
        slice.items(.schema_hash)[at] == header.schema_hash;
    if (same_identity and slice.items(.content_hash)[at] == header.content_hash) {
        return .unchanged;
    }
    const cut_off = same_identity and slice.items(.item_hash)[at] == header.item_hash;

    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const old_keys = slice.items(.keys)[at].items;
    const new_keys = try keys_of(scratch, view, old_keys, cut_off);
    const edges = if (cut_off) &.{} else try edges_of(scratch, view, id);
    try index.apply_keys(gpa, scratch, id, new_keys);
    if (!cut_off) {
        try index.reexports.ensureUnusedCapacity(gpa, edges.len);
        index.drop_edges(id);
        index.reexports.appendSliceAssumeCapacity(edges);
    }
    _ = try index.stale.remove(gpa, id);
    slice = index.files.slice();
    slice.items(.zone)[at] = header.zone;
    slice.items(.content_hash)[at] = header.content_hash;
    slice.items(.item_hash)[at] = header.item_hash;
    slice.items(.grammar_hash)[at] = header.grammar_hash;
    slice.items(.schema_hash)[at] = header.schema_hash;
    slice.items(.lang_id)[at] = options.lang_id;
    slice.items(.ir_present)[at] = true;
    index.generation += 1;
    if (added) return .added;
    return if (cut_off) .cut_off else .changed;
}

/// True when `path` holds the buffer of `view` already, so `update_file` would give
/// `.unchanged`. Reads only: a caller under the shared lock may call it.
pub fn is_current(index: *const RepoIrIndex, path: []const u8, view: CodeIr.View) bool {
    const id = index.file_id(path) orelse return false;
    const at = slot(index, id);
    const slice = index.files.slice();
    const header = view.header;
    if (!slice.items(.ir_present)[at]) return false;
    if (slice.items(.grammar_hash)[at] != header.grammar_hash) return false;
    if (slice.items(.schema_hash)[at] != header.schema_hash) return false;
    return slice.items(.content_hash)[at] == header.content_hash;
}

/// The file is gone: its postings and edges leave, and the memo is cleared. The id stays
/// reserved for the path.
pub fn remove_file(index: *RepoIrIndex, gpa: Allocator, path: []const u8) Allocator.Error!bool {
    const id = index.file_id(path) orelse return false;
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    try index.apply_keys(gpa, scratch_state.allocator(), id, &.{});
    _ = try index.stale.remove(gpa, id);
    index.drop_edges(id);
    index.files.items(.ir_present)[slot(index, id)] = false;
    index.clear_resolved();
    return true;
}

/// The files that make the names of `seeds` their own through re-export edges, up to
/// `REEXPORT_DEPTH_MAX` hops, added to `out` with the seeds. A barrel with no needle of its
/// own stays in the chain.
pub fn reexport_chain(
    index: *const RepoIrIndex,
    gpa: Allocator,
    seeds: *const Roaring,
    out: *Roaring,
) Allocator.Error!ChainResult {
    var result: ChainResult = .{};
    try out.union_with(gpa, seeds);
    var frontier = try seeds.clone(gpa);
    defer frontier.deinit(gpa);
    const dir_ids = index.files.items(.dir_id);
    while (!frontier.is_empty()) {
        if (result.rounds == REEXPORT_DEPTH_MAX) {
            result.truncated = true;
            break;
        }
        var next: Roaring = .empty;
        defer next.deinit(gpa);
        for (index.reexports.items) |edge| {
            if (out.contains(edge.from)) continue;
            const key: ResolveKey = .{
                .dir_id = dir_ids[slot(index, edge.from)],
                .target_hash = edge.target_hash,
            };
            const hit = index.resolved.get(key) orelse {
                if (result.rounds == 0) result.unresolved += 1;
                continue;
            };
            if (hit.status != .file) continue;
            if (frontier.contains(hit.file)) _ = try next.add(gpa, edge.from);
        }
        try out.union_with(gpa, &next);
        std.mem.swap(Roaring, &frontier, &next);
        result.rounds += 1;
    }
    return result;
}

fn slot(index: *const RepoIrIndex, id: FileId) usize {
    assert(id != .none);
    const at: usize = @backingInt(id);
    assert(at < index.files.len);
    return at;
}

fn add_path(index: *RepoIrIndex, gpa: Allocator, path: []const u8) Error!FileId {
    if (index.files.len >= FILES_MAX) return error.TooManyFiles;
    const dir_id = try index.intern_dir(gpa, std.fs.path.dirnamePosix(path) orelse "");
    const owned = try gpa.dupe(u8, path);
    errdefer gpa.free(owned);
    try index.file_ids.ensureUnusedCapacity(gpa, 1);
    try index.files.ensureUnusedCapacity(gpa, 1);
    errdefer comptime unreachable;
    const id: FileId = @fromBackingInt(@as(u32, @intCast(index.files.len)));
    index.files.appendAssumeCapacity(.{
        .path = owned,
        .dir_id = dir_id,
        .zone = .{},
        .content_hash = 0,
        .item_hash = 0,
        .grammar_hash = 0,
        .schema_hash = 0,
        .lang_id = 0,
        .ir_present = false,
        .keys = .empty,
    });
    index.file_ids.putAssumeCapacityNoClobber(owned, id);
    // A new file can be the target of an import that did not resolve before.
    index.clear_resolved();
    return id;
}

fn intern_dir(index: *RepoIrIndex, gpa: Allocator, dir: []const u8) Allocator.Error!u32 {
    if (index.dir_ids.get(dir)) |known| return known;
    const owned = try gpa.dupe(u8, dir);
    errdefer gpa.free(owned);
    try index.dir_ids.putNoClobber(gpa, owned, index.dir_count);
    index.dir_count += 1;
    return index.dir_count - 1;
}

/// Moves the postings of `id` to `new_keys` (sorted, unique). The new postings are added
/// before the old ones leave, and the file's key list covers both meanwhile: a failed step
/// leaves a superset of postings, which pruning reads as more candidates, never fewer.
fn apply_keys(
    index: *RepoIrIndex,
    gpa: Allocator,
    scratch: Allocator,
    id: FileId,
    new_keys: []const PostingKey,
) Allocator.Error!void {
    const at = slot(index, id);
    const keys = &index.files.items(.keys)[at];
    const old_keys = try scratch.dupe(PostingKey, keys.items);
    const merged = try merge_keys(scratch, old_keys, new_keys);
    try keys.ensureTotalCapacity(gpa, merged.len);
    keys.clearRetainingCapacity();
    keys.appendSliceAssumeCapacity(merged);
    var old_at: usize = 0;
    for (new_keys) |key| {
        while (old_at < old_keys.len and old_keys[old_at].order(key) == .lt) old_at += 1;
        const known = old_at < old_keys.len and old_keys[old_at].order(key) == .eq;
        if (!known) try index.add_posting(gpa, key, id);
    }
    var new_at: usize = 0;
    for (old_keys) |key| {
        while (new_at < new_keys.len and new_keys[new_at].order(key) == .lt) new_at += 1;
        const kept = new_at < new_keys.len and new_keys[new_at].order(key) == .eq;
        // A top-level def and a nested def of one name share the one `defs` set.
        const other_def: PostingKey = .{
            .name_hash = key.name_hash,
            .role = .defs,
            .top_level = !key.top_level,
        };
        const shared = key.role == .defs and contains_key(new_keys, other_def);
        if (!kept and !shared) try index.remove_posting(gpa, key, id);
    }
    keys.clearRetainingCapacity();
    keys.appendSliceAssumeCapacity(new_keys);
}

fn add_posting(
    index: *RepoIrIndex,
    gpa: Allocator,
    key: PostingKey,
    id: FileId,
) Allocator.Error!void {
    const entry = try index.names.getOrPut(gpa, key.name_hash);
    if (!entry.found_existing) entry.value_ptr.* = .{};
    _ = try entry.value_ptr.of(key.role).add(gpa, id);
}

fn remove_posting(
    index: *RepoIrIndex,
    gpa: Allocator,
    key: PostingKey,
    id: FileId,
) Allocator.Error!void {
    const value = index.names.getPtr(key.name_hash) orelse return;
    _ = try value.of(key.role).remove(gpa, id);
    if (value.is_empty()) {
        value.deinit(gpa);
        _ = index.names.remove(key.name_hash);
    }
}

/// Whether the sorted `keys` hold `key`.
fn contains_key(keys: []const PostingKey, key: PostingKey) bool {
    var low: usize = 0;
    var high: usize = keys.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        switch (keys[middle].order(key)) {
            .lt => low = middle + 1,
            .gt => high = middle,
            .eq => return true,
        }
    }
    return false;
}

fn drop_edges(index: *RepoIrIndex, id: FileId) void {
    var kept: usize = 0;
    for (index.reexports.items) |edge| {
        if (edge.from == id) continue;
        index.reexports.items[kept] = edge;
        kept += 1;
    }
    index.reexports.shrinkRetainingCapacity(kept);
}

fn merge_keys(
    scratch: Allocator,
    a: []const PostingKey,
    b: []const PostingKey,
) Allocator.Error![]PostingKey {
    const out = try scratch.alloc(PostingKey, a.len + b.len);
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..], b);
    return unique_sorted(out);
}

fn unique_sorted(keys: []PostingKey) []PostingKey {
    std.mem.sort(PostingKey, keys, {}, PostingKey.less_than);
    var kept: usize = 0;
    for (keys) |key| {
        if (kept > 0 and keys[kept - 1].order(key) == .eq) continue;
        keys[kept] = key;
        kept += 1;
    }
    return keys[0..kept];
}

/// The posting keys of `view`, sorted and unique. `cut_off`: the item keys come from
/// `old_keys` and the rest from `view`.
fn keys_of(
    scratch: Allocator,
    view: CodeIr.View,
    old_keys: []const PostingKey,
    cut_off: bool,
) Allocator.Error![]PostingKey {
    var keys: std.ArrayList(PostingKey) = .empty;
    if (cut_off) {
        for (old_keys) |key| {
            if (key.is_item()) try keys.append(scratch, key);
        }
    }
    const count = view.node_count();
    var node: u32 = 1;
    while (node < count) : (node += 1) {
        const name = view.names[node];
        if (name == .empty) continue;
        const name_hash = view.string_hashes[@backingInt(name)];
        const key: PostingKey = switch (view.tags[node]) {
            .def => .{
                .name_hash = name_hash,
                .role = .defs,
                .top_level = view.parents[node] == .none,
            },
            .import => .{ .name_hash = name_hash, .role = .imports },
            .ref => .{ .name_hash = name_hash, .role = .refs },
            .call => .{ .name_hash = name_hash, .role = .calls },
            else => continue,
        };
        if (cut_off and key.is_item()) continue;
        try keys.append(scratch, key);
        if (key.role == .calls) {
            const callee = view.string(name);
            // The leaf as the name filter of the buffer takes it (`builder.build_filter`).
            const leaf = universal.split_callee_parts(callee).leaf;
            if (leaf.len > 0 and leaf.len < callee.len) {
                const leaf_hash = binary_fuse.hash_key(leaf);
                try keys.append(scratch, .{ .name_hash = leaf_hash, .role = .calls });
            }
        }
    }
    return unique_sorted(keys.items);
}

fn edges_of(scratch: Allocator, view: CodeIr.View, id: FileId) Allocator.Error![]ReexportEdge {
    var edges: std.ArrayList(ReexportEdge) = .empty;
    const count = view.node_count();
    var node: u32 = 1;
    while (node < count) : (node += 1) {
        if (view.tags[node] != .import) continue;
        if (!view.flags[node].exported) continue;
        const target = view.names[node];
        if (target == .empty) continue;
        const alias: CodeIr.StringId = @fromBackingInt(view.datas[node].a);
        try edges.append(scratch, .{
            .from = id,
            .target_hash = view.string_hashes[@backingInt(target)],
            .name_hash = if (alias == .empty) 0 else view.string_hashes[@backingInt(alias)],
        });
    }
    return edges.items;
}
