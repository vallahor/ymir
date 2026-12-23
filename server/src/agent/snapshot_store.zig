//! The file snapshot store of a project: a git object store of its own under
//! `<root>/.ymir/local/snapshots`. Every git call gets the store's `GIT_DIR`, `GIT_INDEX_FILE`
//! and refs, with `GIT_WORK_TREE` = root: the user's `.git`, index, stash, refs and branches
//! are never read or written, and a root without git works the same.
//!
//! A snapshot holds the files of the work tree that git does not ignore (`.gitignore`, the
//! global excludes, and the store's own `info/exclude`, which leaves out `.ymir/local/`). A
//! text file over `TEXT_BYTES_MAX` and a binary file over `BINARY_BYTES_MAX` are left out: a
//! restore does not touch them. A snapshot is a tree object; the ref
//! `refs/ymir/<key>/<group ns>/<kind>` keeps it until a prune drops it. The key is the session
//! id: the sessions of one project share the objects, and each has its own index, so a take
//! reads again only what changed since that session's last take.

const Store = @This();

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

gpa: Allocator,
io: Io,
/// The work tree; owned.
root: []u8,
/// `<root>/.ymir/local/snapshots`, its `git` folder, the key's index and the key's input
/// file (path lists for git); owned.
dir: []u8,
git_dir: []u8,
index: []u8,
input: []u8,
key: []u8,
/// The caller's environment without `GIT_*` and `LC_ALL`, as `NAME\x00VALUE\x00` records;
/// owned. A copy of the bytes only: the map of the git calls is made from it later.
inherited: []u8,
/// The environment of every git call: `inherited`, then the store's own. Made at the
/// first git call: a session that never writes makes none.
env: ?Environ.Map = null,
limits: Limits,
why_buffer: [WHY_BYTES_MAX]u8 = undefined,
why_len: u16 = 0,

/// The store's folder below the root.
pub const FOLDER = [_][]const u8{ ".ymir", "local", "snapshots" };
/// A text file over this size is left out of a snapshot.
pub const TEXT_BYTES_MAX: u64 = 2 << 20;
/// A binary file (a NUL byte in its first `BINARY_PROBE_BYTES`) over this size is left out.
pub const BINARY_BYTES_MAX: u64 = 256 << 10;
/// A take that adds more files or bytes is refused: a home folder, not a project.
pub const TAKE_FILES_MAX: u32 = 100_000;
pub const TAKE_BYTES_MAX: u64 = 256 << 20;
/// A prune drops the groups older than this, then the oldest ones while the objects take
/// more than `KEEP_BYTES_MAX`.
pub const KEEP_AGE_NS: u64 = 7 * std.time.ns_per_day;
pub const KEEP_BYTES_MAX: u64 = 1 << 30;
/// `prune_due` prunes at most once in this time.
pub const PRUNE_EVERY_NS: u64 = std.time.ns_per_day;
/// The most refs a list reads.
pub const REFS_MAX: u32 = 100_000;
/// The longest key; a longer session id is cut.
pub const KEY_BYTES_MAX = 128;
/// A tree id: SHA-1 in hex (the store is made with the SHA-1 object format).
pub const TREE_HEX = 40;
pub const TreeId = [TREE_HEX]u8;

const PRUNE_ROUNDS_MAX: u32 = 64;
const INDEX_FILES_MAX: u32 = 4096;
const GIT_OUTPUT_MAX: usize = 64 << 20;
const GIT_ERROR_MAX: usize = 64 << 10;
const GIT_TIMEOUT_S: i64 = 300;
const GIT_ARGS_MAX = 32;
/// Use a packed check-in for this many paths in a new private index.
const PACK_FILES_MIN = 256;
const BINARY_PROBE_BYTES = 8000;
const WHY_BYTES_MAX = 512;
const REF_PREFIX = "refs/ymir/";
/// The parts of a snapshot ref: refs, ymir, key, group ns, kind.
const REF_PARTS = 5;

/// What a snapshot ref keeps. A turn's group: the state before its first batch that may write
/// (`before`), the state after its last such batch (`after`) and the blob of its files
/// (`files`). An undo's group: the state before the undo and after it (`undo_before`,
/// `undo_after`) and the refs of the turn it undid (`turn_before`, `turn_after`,
/// `turn_files`), which a redo makes a turn again. A checkpoint's group: the state a rewind
/// with files goes back to (`cp`, the ref name the store's format uses).
pub const Kind = enum {
    before,
    after,
    files,
    undo_before,
    undo_after,
    turn_before,
    turn_after,
    turn_files,
    cp,
};

pub const Error = error{
    OutOfMemory,
    /// A git command failed, did not start, timed out or gave too much output.
    GitFailed,
    /// More files or bytes than the limits allow.
    TooMuch,
    /// A file or folder of the store or the work tree could not be read or written.
    FileSystem,
};

/// The bounds of a take. The defaults are the store's limits.
pub const Limits = struct {
    files_max: u32 = TAKE_FILES_MAX,
    bytes_max: u64 = TAKE_BYTES_MAX,
    text_bytes_max: u64 = TEXT_BYTES_MAX,
    binary_bytes_max: u64 = BINARY_BYTES_MAX,
};

/// One snapshot ref.
pub const Snapshot = struct {
    key: []const u8,
    group_ns: u64,
    kind: Kind,
    /// A tree id; a blob id for `files` and `turn_files`.
    tree: TreeId,
};

/// The refs a list reads: the store's key, or every key (a prune).
pub const Scope = enum { own, all };

/// A path that differs from tree a to tree b.
pub const Change = struct {
    path: []const u8,
    status: Status,

    pub const Status = enum { added, deleted, modified };
};

/// What a restore did: the paths it put back (sorted), or the paths that changed outside the
/// agent after its last state and stopped it (sorted; nothing was put back).
pub const Restored = struct {
    restored: []const []const u8,
    conflicts: []const []const u8,
};

/// A path to put back: it takes its content from tree `base`; `added` (base does not have it)
/// removes it.
pub const Back = struct {
    path: []const u8,
    base: TreeId,
    status: Change.Status,
};

/// What tells a changed file from the same one without its content.
pub const Stamp = struct {
    size: u64,
    mtime_ns: i96,
    inode: Io.File.INode,

    pub fn of(stat: Io.File.Stat) Stamp {
        return .{ .size = stat.size, .mtime_ns = stat.mtime.nanoseconds, .inode = stat.inode };
    }
};

/// The files that a take left out by size, keyed by path.
pub const LeftOut = std.hash_map.String(Stamp);

/// What a restore of single paths did, and the work tree's state before it.
pub const RestoredEach = struct {
    restored: []const []const u8,
    conflicts: []const []const u8,
    now: TreeId,
};

/// The variables of `parent` that the git calls get (all but `GIT_*` and `LC_ALL`), as
/// `NAME\x00VALUE\x00` records in one allocation of `gpa`.
fn inherited_of(gpa: Allocator, parent: *const Environ.Map) error{OutOfMemory}![]u8 {
    assert(parent.count() < 1 << 20);
    var bytes: usize = 0;
    var sizes = parent.iterator();
    while (sizes.next()) |entry| {
        if (git_inherits(entry.key_ptr.*)) bytes += entry.key_ptr.len + entry.value_ptr.len + 2;
    }
    const out = try gpa.alloc(u8, bytes);
    var writer: std.Io.Writer = .fixed(out);
    var entries = parent.iterator();
    while (entries.next()) |entry| {
        if (!git_inherits(entry.key_ptr.*)) continue;
        writer.print("{s}\x00{s}\x00", .{ entry.key_ptr.*, entry.value_ptr.* }) catch unreachable;
    }
    assert(writer.end == bytes);
    return out;
}

fn git_inherits(name: []const u8) bool {
    return name.len > 0 and !std.mem.startsWith(
        u8,
        name,
        "GIT_",
    ) and !std.mem.eql(u8, name, "LC_ALL");
}

pub fn init(
    gpa: Allocator,
    io: Io,
    root: []const u8,
    key: []const u8,
    parent: *const Environ.Map,
    limits: Limits,
) error{OutOfMemory}!Store {
    assert(root.len > 0);
    const owned_root = try gpa.dupe(u8, root);
    errdefer gpa.free(owned_root);
    const owned_key = try key_of(gpa, key);
    errdefer gpa.free(owned_key);
    const dir = try std.fs.path.join(gpa, &.{ root, FOLDER[0], FOLDER[1], FOLDER[2] });
    errdefer gpa.free(dir);
    const git_dir = try std.fs.path.join(gpa, &.{ dir, "git" });
    errdefer gpa.free(git_dir);
    const index = try gpa.print(
        "{s}{c}index-{s}",
        .{ dir, std.fs.path.sep, owned_key },
    );
    errdefer gpa.free(index);
    const input = try gpa.print("{s}.in", .{index});
    errdefer gpa.free(input);
    const inherited = try inherited_of(gpa, parent);
    return .{
        .gpa = gpa,
        .io = io,
        .root = owned_root,
        .dir = dir,
        .git_dir = git_dir,
        .index = index,
        .input = input,
        .key = owned_key,
        .inherited = inherited,
        .limits = limits,
    };
}

pub fn deinit(store: *Store) void {
    const gpa = store.gpa;
    if (store.env) |*env| env.deinit();
    gpa.free(store.inherited);
    gpa.free(store.root);
    gpa.free(store.dir);
    gpa.free(store.git_dir);
    gpa.free(store.index);
    gpa.free(store.input);
    gpa.free(store.key);
    store.* = undefined;
}

/// Why the last call failed, for a person.
pub fn why(store: *const Store) []const u8 {
    return store.why_buffer[0..store.why_len];
}

/// The work tree's state now: the tree id. Only what changed since this key's last take
/// is read again.
pub fn take(store: *Store, scratch: Allocator) Error!TreeId {
    var left: LeftOut = .empty;
    return store.take_noting(scratch, &left);
}

/// `take`, and each file it leaves out by size goes in `left` (keys and table in `scratch`): the
/// tree does not tell such a file from one that is not there.
pub fn take_noting(store: *Store, scratch: Allocator, left: *LeftOut) Error!TreeId {
    try store.ensure(scratch);
    const listed = try store.run_ok(
        scratch,
        &.{ "ls-files", "-z", "-t", "--others", "--modified", "--deleted", "--exclude-standard" },
        null,
    );
    var adds: std.ArrayList(u8) = .empty;
    var drops: std.ArrayList(u8) = .empty;
    var files: u32 = 0;
    var bytes: u64 = 0;
    var entries = std.mem.splitScalar(u8, listed, 0);
    while (entries.next()) |entry| {
        // A tag, a space and at least one path byte.
        if (entry.len < 3) continue;
        const tag = entry[0];
        const path = entry[2..];
        // A nested repository.
        if (path[path.len - 1] == '/') continue;
        const full = try std.fs.path.join(scratch, &.{ store.root, path });
        const stat: ?Io.File.Stat = Io.Dir.cwd().statFile(
            store.io,
            full,
            .{ .follow_symlinks = false },
        ) catch null;
        if (stat) |s| {
            if (s.kind == .directory) continue;
            if (s.kind == .file and store.left_out(full, s.size)) {
                try left.put(scratch, path, .of(s));
                // In the index from an older take: out of it.
                if (tag != '?') try append_path(scratch, &drops, path);
                continue;
            }
            if (s.kind == .file) bytes += s.size;
        }
        try append_path(scratch, &adds, path);
        files += 1;
        if (files > store.limits.files_max or bytes > store.limits.bytes_max) {
            return store.fail(
                error.TooMuch,
                "too much to snapshot (over {d} files or {d} MiB): a home folder, not a project",
                .{ store.limits.files_max, store.limits.bytes_max >> 20 },
            );
        }
    }
    if (drops.items.len > 0) {
        try store.write_input(drops.items);
        const spec = try scratch.print("--pathspec-from-file={s}", .{store.input});
        _ = try store.run_ok(
            scratch,
            // -f: the index holds the content before the file grew. The file itself stays.
            &.{ "rm", "--cached", "-f", "-q", "--ignore-unmatch", spec, "--pathspec-file-nul" },
            null,
        );
    }
    if (adds.items.len > 0) {
        try store.write_input(adds.items);
        const new_index = if (files >= PACK_FILES_MIN) missing: {
            Io.Dir.cwd().access(store.io, store.index, .{}) catch |err|
                break :missing err == error.FileNotFound;
            break :missing false;
        } else false;
        if (new_index) {
            // Each path was admitted above. Pass file names, not thousands of pathspecs
            // for Git to match again. Stream blobs to one pack in our own object store.
            _ = try store.run_ok(scratch, &.{
                "-c",           "core.bigFileThreshold=1", "-c", "core.compression=1",
                "update-index", "--add",                   "-z", "--stdin",
            }, store.input);
        } else {
            const spec = try scratch.print("--pathspec-from-file={s}", .{store.input});
            _ = try store.run_ok(scratch, &.{ "add", "-A", "-f", spec, "--pathspec-file-nul" }, null);
        }
    }
    const written = try store.run_ok(scratch, &.{"write-tree"}, null);
    return store.tree_of(written);
}

/// The ref of a snapshot of this key: `refs/ymir/<key>/<group ns>/<kind>`.
pub fn ref_name(store: *const Store, arena: Allocator, group_ns: u64, kind: Kind) error{
    OutOfMemory,
}![]u8 {
    return arena.print(REF_PREFIX ++ "{s}/{d}/{t}", .{ store.key, group_ns, kind });
}

/// Keeps `tree` as the snapshot `kind` of group `group_ns` (a new ref or a moved one).
pub fn pin(store: *Store, scratch: Allocator, group_ns: u64, kind: Kind, tree: TreeId) Error!void {
    const name = try store.ref_name(scratch, group_ns, kind);
    _ = try store.run_ok(scratch, &.{ "update-ref", name, &tree }, null);
}

/// The snapshots of this key or of all keys, oldest group first, `before` before `after`.
/// A ref of another shape is skipped.
pub fn list(store: *Store, arena: Allocator, scope: Scope) Error![]Snapshot {
    if (!store.made(arena)) return &.{};
    const prefix = switch (scope) {
        .own => try arena.print(REF_PREFIX ++ "{s}/", .{store.key}),
        .all => REF_PREFIX,
    };
    const count = std.fmt.comptimePrint("--count={d}", .{REFS_MAX});
    const out = try store.run_ok(
        arena,
        &.{ "for-each-ref", count, "--format=%(refname) %(objectname)", prefix },
        null,
    );
    var snapshots: std.ArrayList(Snapshot) = .empty;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const snapshot = snapshot_of(line) orelse continue;
        try snapshots.append(arena, snapshot);
    }
    std.mem.sort(Snapshot, snapshots.items, {}, snapshot_less);
    return snapshots.items;
}

/// The paths that differ from tree `a` to tree `b`.
pub fn diff(store: *Store, arena: Allocator, a: TreeId, b: TreeId) Error![]Change {
    if (std.mem.eql(u8, &a, &b)) return &.{};
    const out = try store.run_ok(
        arena,
        &.{ "diff-tree", "-r", "-z", "--no-renames", "--name-status", &a, &b },
        null,
    );
    var changes: std.ArrayList(Change) = .empty;
    var fields = std.mem.splitScalar(u8, out, 0);
    while (fields.next()) |status| {
        const path = fields.next() orelse break;
        if (status.len == 0 or path.len == 0) continue;
        try changes.append(arena, .{ .path = path, .status = switch (status[0]) {
            'A' => .added,
            'D' => .deleted,
            else => .modified,
        } });
    }
    return changes.items;
}

/// Puts the work tree back to snapshot `base`: each path that differs from `base` to
/// `last` (the agent's last state; null: now) takes its content in `base`, and a path that
/// `base` does not have (a file made after it) is removed. Ignored files and files left
/// out by size are in no snapshot, so they stay. Unless `force`, a path of the restore
/// that changed from `last` to now (outside the agent) stops all of it: `conflicts`.
pub fn restore(
    store: *Store,
    arena: Allocator,
    base: TreeId,
    last: ?TreeId,
    force: bool,
) Error!Restored {
    const now = try store.take(arena);
    const until = last orelse now;
    const changes = try store.diff(arena, base, until);
    const backs = try arena.alloc(Back, changes.len);
    for (changes, backs) |change, *back| back.* = .{
        .path = change.path,
        .base = base,
        .status = change.status,
    };
    return store.put_back(arena, backs, until, now, force);
}

/// Puts each path of `backs` back to its own base. Unless `force`, a path that changed
/// from `last` (the agent's last state; null: now) to now stops all of it: `conflicts`.
pub fn restore_each(
    store: *Store,
    arena: Allocator,
    backs: []const Back,
    last: ?TreeId,
    force: bool,
) Error!RestoredEach {
    const now = try store.take(arena);
    const done = try store.put_back(arena, backs, last orelse now, now, force);
    return .{ .restored = done.restored, .conflicts = done.conflicts, .now = now };
}

/// Puts each path of `backs` back to its own base against an already-taken work-tree state `now`
/// (used for rollback on a failed write). Callers that already filtered conflicts use this helper
/// to avoid taking a second snapshot of the work tree.
pub fn restore_backs(
    store: *Store,
    arena: Allocator,
    backs: []const Back,
    now: TreeId,
) Error!Restored {
    if (backs.len == 0) return .{ .restored = &.{}, .conflicts = &.{} };
    return store.put_back(arena, backs, now, now, true);
}

fn put_back(
    store: *Store,
    arena: Allocator,
    backs: []const Back,
    last: TreeId,
    now: TreeId,
    force: bool,
) Error!Restored {
    if (!force and !std.mem.eql(u8, &last, &now)) {
        const moved = try store.diff(arena, last, now);
        var outside: std.hash_map.String(void) = .empty;
        for (moved) |change| try outside.put(arena, change.path, {});
        var conflicts: std.ArrayList([]const u8) = .empty;
        for (backs) |back| {
            if (outside.contains(back.path)) try conflicts.append(arena, back.path);
        }
        if (conflicts.items.len > 0) {
            std.mem.sort([]const u8, conflicts.items, {}, path_less);
            return .{ .restored = &.{}, .conflicts = conflicts.items };
        }
    }
    // A failed write puts the paths back to `now`: an error restores nothing.
    const existed = try arena.alloc(bool, backs.len);
    for (backs, existed) |back, *was| was.* = try store.exists(arena, back.path);
    store.write_backs(arena, backs) catch |err| {
        store.roll_back(arena, backs, existed, now);
        return err;
    };
    const restored = try arena.alloc([]const u8, backs.len);
    for (backs, restored) |back, *path| path.* = back.path;
    std.mem.sort([]const u8, restored, {}, path_less);
    return .{ .restored = restored, .conflicts = &.{} };
}

/// A path of the work tree is there now (a dangling link counts).
fn exists(store: *const Store, arena: Allocator, path: []const u8) error{OutOfMemory}!bool {
    const full = try std.fs.path.join(arena, &.{ store.root, path });
    _ = Io.Dir.cwd().statFile(store.io, full, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// Writes each path of `backs`: a remove, or its content in its base.
fn write_backs(store: *Store, arena: Allocator, backs: []const Back) Error!void {
    // One checkout per base: the bases in first-seen order, each with its paths.
    var bases: std.ArrayList(TreeId) = .empty;
    var lists: std.ArrayList(std.ArrayList(u8)) = .empty;
    for (backs) |back| {
        switch (back.status) {
            .added => {
                const full = try std.fs.path.join(arena, &.{ store.root, back.path });
                Io.Dir.cwd().deleteFile(store.io, full) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return store.fail(
                        error.FileSystem,
                        "cannot remove {s}: {t}",
                        .{ back.path, err },
                    ),
                };
            },
            .deleted, .modified => {
                const slot = for (bases.items, 0..) |base, index| {
                    if (std.mem.eql(u8, &base, &back.base)) break index;
                } else fresh: {
                    try bases.append(arena, back.base);
                    try lists.append(arena, .empty);
                    break :fresh bases.items.len - 1;
                };
                try append_path(arena, &lists.items[slot], back.path);
            },
        }
    }
    for (bases.items, lists.items) |base, paths| {
        try store.write_input(paths.items);
        const spec = try arena.print("--pathspec-from-file={s}", .{store.input});
        _ = try store.run_ok(arena, &.{ "checkout", &base, spec, "--pathspec-file-nul" }, null);
    }
}

/// After a failed write: each path of `backs` takes its state in `now` again, and a path
/// that was not there is removed. A file in no snapshot (left out by size) stays as it is.
/// The reason of the failure stays; a failed rollback adds its own.
fn roll_back(
    store: *Store,
    arena: Allocator,
    backs: []const Back,
    existed: []const bool,
    now: TreeId,
) void {
    var reason_buffer: [WHY_BYTES_MAX]u8 = undefined;
    const reason = reason_buffer[0..store.why_len];
    @memcpy(reason, store.why());
    store.put_now(arena, backs, existed, now) catch {
        var second_buffer: [WHY_BYTES_MAX]u8 = undefined;
        const second = second_buffer[0..store.why_len];
        @memcpy(second, store.why());
        store.set_why(
            "{s}; some files may be restored: the rollback failed: {s}",
            .{ reason, second },
        );
        return;
    };
    store.set_why("{s}", .{reason});
}

fn put_now(
    store: *Store,
    arena: Allocator,
    backs: []const Back,
    existed: []const bool,
    now: TreeId,
) Error!void {
    const listed = try store.run_ok(
        arena,
        &.{ "ls-tree", "-r", "-z", "--name-only", "--full-tree", &now },
        null,
    );
    var in_now: std.hash_map.String(void) = .empty;
    var names = std.mem.splitScalar(u8, listed, 0);
    while (names.next()) |name| {
        if (name.len > 0) try in_now.put(arena, name, {});
    }
    var again: std.ArrayList(u8) = .empty;
    for (backs, existed) |back, was| {
        if (was and in_now.contains(back.path)) try append_path(arena, &again, back.path);
    }
    if (again.items.len > 0) {
        try store.write_input(again.items);
        const spec = try arena.print("--pathspec-from-file={s}", .{store.input});
        _ = try store.run_ok(arena, &.{ "checkout", &now, spec, "--pathspec-file-nul" }, null);
    }
    for (backs, existed) |back, was| {
        if (was) continue;
        const full = try std.fs.path.join(arena, &.{ store.root, back.path });
        Io.Dir.cwd().deleteFile(store.io, full) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return store.fail(
                error.FileSystem,
                "cannot remove {s}: {t}",
                .{ back.path, err },
            ),
        };
    }
}

/// Keeps `data` as a blob object of the store: its id (a ref must keep it).
pub fn blob_write(store: *Store, scratch: Allocator, data: []const u8) Error!TreeId {
    try store.ensure(scratch);
    try store.write_input(data);
    const out = try store.run_ok(scratch, &.{ "hash-object", "-w", "--stdin" }, store.input);
    return store.tree_of(out);
}

/// The bytes of blob `id`.
pub fn blob_read(store: *Store, arena: Allocator, id: TreeId) Error![]u8 {
    return store.run_ok(arena, &.{ "cat-file", "blob", &id }, null);
}

/// Drops the refs of `snapshots` (of this key).
pub fn drop(store: *Store, scratch: Allocator, snapshots: []const Snapshot) Error!void {
    if (snapshots.len == 0) return;
    var lines: std.ArrayList(u8) = .empty;
    for (snapshots) |snapshot| {
        try lines.print(
            scratch,
            "delete " ++ REF_PREFIX ++ "{s}/{d}/{t}\n",
            .{ store.key, snapshot.group_ns, snapshot.kind },
        );
    }
    try store.write_input(lines.items);
    _ = try store.run_ok(scratch, &.{ "update-ref", "--stdin" }, store.input);
}

/// Drops the groups older than `keep_age_ns` before `now_ns`, then the oldest half of the
/// rest while the objects take more than `keep_bytes_max`; git gc removes the trees only
/// they kept. gc reads no key's index, so every index goes too (the next take adds all
/// again): an index must not name objects gc removed. A `stop` ends it after its current
/// round, so a next turn waits for one round at most. Returns the groups dropped.
pub fn prune(
    store: *Store,
    scratch: Allocator,
    now_ns: u64,
    keep_age_ns: u64,
    keep_bytes_max: u64,
    stop: *const std.atomic.Value(bool),
) Error!u32 {
    if (!store.made(scratch)) return 0;
    const snapshots = try store.list(scratch, .all);
    var groups: std.ArrayList(u64) = .empty;
    for (snapshots) |snapshot| {
        const fresh = groups.items.len == 0 or
            groups.items[groups.items.len - 1] != snapshot.group_ns;
        if (fresh) try groups.append(scratch, snapshot.group_ns);
    }
    const cut = now_ns -| keep_age_ns;
    var gone: usize = 0;
    while (gone < groups.items.len and groups.items[gone] < cut) gone += 1;
    var dropped_refs: usize = 0;
    var rounds: u32 = 0;
    while (rounds < PRUNE_ROUNDS_MAX) : (rounds += 1) {
        if (gone > 0) {
            const last_ns = groups.items[gone - 1];
            var lines: std.ArrayList(u8) = .empty;
            while (dropped_refs < snapshots.len and
                snapshots[dropped_refs].group_ns <= last_ns) : (dropped_refs += 1)
            {
                const snapshot = snapshots[dropped_refs];
                try lines.print(
                    scratch,
                    "delete " ++ REF_PREFIX ++ "{s}/{d}/{t}\n",
                    .{ snapshot.key, snapshot.group_ns, snapshot.kind },
                );
            }
            if (lines.items.len > 0) {
                try store.write_input(lines.items);
                _ = try store.run_ok(scratch, &.{ "update-ref", "--stdin" }, store.input);
            }
        }
        _ = try store.run_ok(scratch, &.{ "gc", "-q", "--prune=now" }, null);
        if (try store.objects_bytes(scratch) <= keep_bytes_max or gone >= groups.items.len) break;
        if (stop.load(.acquire)) break;
        gone += @max((groups.items.len - gone) / 2, 1);
    }
    try store.drop_indexes(scratch);
    return @intCast(gone);
}

/// Prunes at most once per `PRUNE_EVERY_NS` (the change time of `<store>/pruned`) with
/// the store's limits. Null: not due, or no store yet.
pub fn prune_due(
    store: *Store,
    scratch: Allocator,
    now_ns: u64,
    stop: *const std.atomic.Value(bool),
) Error!?u32 {
    if (!store.made(scratch)) return null;
    const stamp = try std.fs.path.join(scratch, &.{ store.dir, "pruned" });
    if (Io.Dir.cwd().statFile(store.io, stamp, .{})) |stat| {
        const then: u64 = std.math.cast(u64, stat.mtime.nanoseconds) orelse 0;
        if (now_ns -| then < PRUNE_EVERY_NS) return null;
    } else |_| {}
    Io.Dir.cwd().writeFile(
        store.io,
        .{ .sub_path = stamp, .data = "" },
    ) catch |err| return store.fail(error.FileSystem, "cannot write {s}: {t}", .{ stamp, err });
    return try store.prune(scratch, now_ns, KEEP_AGE_NS, KEEP_BYTES_MAX, stop);
}

pub const Presence = enum { absent, present, unknown };

/// Only a missing HEAD proves the store absent. Keep maintenance due on a failed probe.
pub fn presence(store: *const Store, scratch: Allocator) Presence {
    const head = std.fs.path.join(scratch, &.{ store.git_dir, "HEAD" }) catch return .unknown;
    Io.Dir.cwd().access(store.io, head, .{}) catch |err| return switch (err) {
        error.FileNotFound => .absent,
        else => .unknown,
    };
    return .present;
}

fn made(store: *const Store, scratch: Allocator) bool {
    return store.presence(scratch) == .present;
}

/// Makes the store on first use.
fn ensure(store: *Store, scratch: Allocator) Error!void {
    if (store.made(scratch)) return;
    const io = store.io;
    Io.Dir.cwd().createDirPath(io, store.git_dir) catch |err| return store.fail(
        error.FileSystem,
        "cannot make {s}: {t}",
        .{ store.git_dir, err },
    );
    // The user's git status does not list the store: a folder of ignored files only is
    // not shown.
    try store.write(scratch, &.{ store.dir, ".gitignore" }, "*\n");
    _ = try store.run_ok(scratch, &.{ "init", "-q" }, null);
    const info = try std.fs.path.join(scratch, &.{ store.git_dir, "info" });
    Io.Dir.cwd().createDirPath(
        io,
        info,
    ) catch |err| return store.fail(error.FileSystem, "cannot make {s}: {t}", .{ info, err });
    // Its own folder is no part of a snapshot: the user's .gitignore may not list it.
    try store.write(scratch, &.{ info, "exclude" }, "/.ymir/local/\n");
}

fn write(
    store: *Store,
    scratch: Allocator,
    parts: []const []const u8,
    data: []const u8,
) Error!void {
    const path = try std.fs.path.join(scratch, parts);
    Io.Dir.cwd().writeFile(
        store.io,
        .{ .sub_path = path, .data = data },
    ) catch |err| return store.fail(error.FileSystem, "cannot write {s}: {t}", .{ path, err });
}

fn write_input(store: *Store, data: []const u8) Error!void {
    Io.Dir.cwd().writeFile(
        store.io,
        .{ .sub_path = store.input, .data = data },
    ) catch |err| return store.fail(
        error.FileSystem,
        "cannot write {s}: {t}",
        .{ store.input, err },
    );
}

/// A file a snapshot leaves out: a text file over the text bound, or a binary one over the
/// binary bound.
fn left_out(store: *const Store, full: []const u8, size: u64) bool {
    if (size > store.limits.text_bytes_max) return true;
    if (size <= store.limits.binary_bytes_max) return false;
    return is_binary(store.io, full);
}

fn tree_of(store: *Store, text: []const u8) Error!TreeId {
    const id = std.mem.trim(u8, text, " \t\r\n");
    if (id.len != TREE_HEX) return store.fail(error.GitFailed, "git: not an object id: {s}", .{id});
    for (id) |c| {
        if (!std.ascii.isHex(c)) return store.fail(
            error.GitFailed,
            "git: not an object id: {s}",
            .{id},
        );
    }
    return id[0..TREE_HEX].*;
}

/// The bytes of the store's objects (`git count-objects`: loose and packed, in KiB).
fn objects_bytes(store: *Store, scratch: Allocator) Error!u64 {
    const SizeField = enum { size, size_pack };
    const fields = std.StaticStringMap(SizeField).initComptime(.{
        .{ "size", .size },
        .{ "size-pack", .size_pack },
    });
    const out = try store.run_ok(scratch, &.{ "count-objects", "-v" }, null);
    var kib: u64 = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const name, const value = std.mem.cutScalar(u8, line, ':') orelse continue;
        switch (fields.get(name) orelse continue) {
            .size, .size_pack => {
                kib += std.fmt.parseInt(u64, std.mem.trim(u8, value, " "), 10) catch 0;
            },
        }
    }
    return kib * 1024;
}

/// Removes every key's index (after a gc).
fn drop_indexes(store: *Store, scratch: Allocator) Error!void {
    const io = store.io;
    var dir = Io.Dir.cwd().openDir(
        io,
        store.dir,
        .{ .iterate = true },
    ) catch |err| return store.fail(error.FileSystem, "cannot open {s}: {t}", .{ store.dir, err });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    var seen: u32 = 0;
    while (seen < INDEX_FILES_MAX) : (seen += 1) {
        const entry = (entries.next(io) catch |err| return store.fail(
            error.FileSystem,
            "cannot read {s}: {t}",
            .{ store.dir, err },
        )) orelse break;
        if (std.mem.startsWith(u8, entry.name, "index-")) try names.append(
            scratch,
            try scratch.dupe(u8, entry.name),
        );
    }
    for (names.items) |name| dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return store.fail(error.FileSystem, "cannot remove {s}: {t}", .{ name, err }),
    };
}

/// Runs git and returns its stdout; a failure is `GitFailed` with git's stderr.
fn run_ok(
    store: *Store,
    arena: Allocator,
    args: []const []const u8,
    stdin_path: ?[]const u8,
) Error![]u8 {
    return switch (try store.git(arena, args, stdin_path)) {
        .succeeded => |out| out,
        .failed => |err_text| store.fail(
            error.GitFailed,
            "git {s}: {s}",
            .{ args[0], std.mem.trim(u8, err_text, " \t\r\n") },
        ),
    };
}

const Outcome = union(enum) {
    succeeded: []u8,
    failed: []u8,
};

/// The environment of the git calls, made on first use.
fn environment(store: *Store) error{OutOfMemory}!*const Environ.Map {
    if (store.env) |*env| return env;
    var env: Environ.Map = .init(store.gpa);
    errdefer env.deinit();
    var fields = std.mem.splitScalar(u8, store.inherited, 0);
    while (fields.next()) |name| {
        if (name.len == 0) break;
        try env.put(name, fields.next().?);
    }
    try env.put("GIT_DIR", store.git_dir);
    try env.put("GIT_WORK_TREE", store.root);
    try env.put("GIT_INDEX_FILE", store.index);
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("LC_ALL", "C");
    store.env = env;
    return &store.env.?;
}

/// Runs git in the root with the store's environment; stdin from `stdin_path` when set.
fn git(
    store: *Store,
    arena: Allocator,
    args: []const []const u8,
    stdin_path: ?[]const u8,
) Error!Outcome {
    const head = [_][]const u8{
        "git", "--literal-pathspecs",
        "-c",  "core.autocrlf=false",
        "-c",  "core.safecrlf=false",
        "-c",  "core.fsmonitor=false",
        "-c",  "core.quotepath=false",
        "-c",  "core.untrackedCache=false",
        "-c",  "gc.auto=0",
        "-c",  "init.defaultObjectFormat=sha1",
    };
    assert(args.len > 0);
    assert(head.len + args.len <= GIT_ARGS_MAX);
    var argv: [GIT_ARGS_MAX][]const u8 = undefined;
    @memcpy(argv[0..head.len], &head);
    @memcpy(argv[head.len..][0..args.len], args);
    const io = store.io;
    var stdin_file: ?Io.File = null;
    if (stdin_path) |path| {
        stdin_file = Io.Dir.cwd().openFile(
            io,
            path,
            .{},
        ) catch |err| return store.fail(error.FileSystem, "cannot open {s}: {t}", .{ path, err });
    }
    defer if (stdin_file) |file| file.close(io);
    const env = try store.environment();
    var child = std.process.spawn(io, .{
        .argv = argv[0 .. head.len + args.len],
        .cwd = .{ .path = store.root },
        .environ_map = env,
        .stdin = if (stdin_file) |file| .{ .file = file } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| return store.fail(
        error.GitFailed,
        "git {s} did not start: {t}",
        .{ args[0], err },
    );
    defer child.kill(io);
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi.deinit();
    const timeout: Io.Timeout = .{
        .duration = .{ .raw = .fromSeconds(GIT_TIMEOUT_S), .clock = .awake },
    };
    const deadline = timeout.toDeadline(io);
    while (multi.fill(64, deadline)) |_| {
        if (multi.reader(0).buffered().len > GIT_OUTPUT_MAX or
            multi.reader(1).buffered().len > GIT_ERROR_MAX)
        {
            return store.fail(error.GitFailed, "git {s}: its output is over the limit", .{args[0]});
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return store.failed_run(args[0], err),
    }
    multi.checkAnyError() catch |err| return store.failed_run(args[0], err);
    const term = child.wait(io) catch |err| return store.failed_run(args[0], err);
    const stdout = try multi.toOwnedSlice(0);
    const stderr = try multi.toOwnedSlice(1);
    return if (term.eql(.success)) .{ .succeeded = stdout } else .{ .failed = stderr };
}

/// The errors of reading a git call's output and of waiting for its end.
const RunError = Io.File.MultiReader.FillError || Io.File.MultiReader.UnendingError ||
    std.process.Child.WaitError;

fn failed_run(store: *Store, command: []const u8, err: RunError) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return store.fail(error.GitFailed, "git {s}: {t}", .{ command, err });
}

/// Keeps the reason (cut at the buffer) and returns `err`.
fn fail(store: *Store, err: Error, comptime format: []const u8, args: anytype) Error {
    store.set_why(format, args);
    return err;
}

/// Keeps the reason, cut at the buffer.
fn set_why(store: *Store, comptime format: []const u8, args: anytype) void {
    var w: Io.Writer = .fixed(&store.why_buffer);
    w.print(format, args) catch |write_err| switch (write_err) {
        // The reason is cut at the buffer's end.
        error.WriteFailed => {},
    };
    store.why_len = @intCast(w.end);
}

/// The key of a session id: `A-Z a-z 0-9 - _` kept, another byte `_`, at most
/// `KEY_BYTES_MAX`; empty: `main`.
fn key_of(gpa: Allocator, id: []const u8) error{OutOfMemory}![]u8 {
    if (id.len == 0) return gpa.dupe(u8, "main");
    const key = try gpa.dupe(u8, id[0..@min(id.len, KEY_BYTES_MAX)]);
    for (key) |*c| {
        const kept = std.ascii.isAlphanumeric(c.*) or c.* == '-' or c.* == '_';
        if (!kept) c.* = '_';
    }
    return key;
}

fn append_path(arena: Allocator, buffer: *std.ArrayList(u8), path: []const u8) error{
    OutOfMemory,
}!void {
    try buffer.appendSlice(arena, path);
    try buffer.append(arena, 0);
}

fn is_binary(io: Io, path: []const u8) bool {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var buffer: [BINARY_PROBE_BYTES]u8 = undefined;
    const count = file.readPositional(io, &.{&buffer}, 0) catch return false;
    return std.mem.findScalar(u8, buffer[0..count], 0) != null;
}

/// A `for-each-ref` line `refs/ymir/<key>/<ns>/<kind> <tree>`; null: another shape.
fn snapshot_of(line: []const u8) ?Snapshot {
    const name, const tree = std.mem.cutScalar(u8, line, ' ') orelse return null;
    if (tree.len != TREE_HEX) return null;
    var parts: [REF_PARTS][]const u8 = undefined;
    var count: usize = 0;
    var pieces = std.mem.splitScalar(u8, name, '/');
    while (pieces.next()) |piece| {
        if (count == REF_PARTS) return null;
        parts[count] = piece;
        count += 1;
    }
    if (count != REF_PARTS) return null;
    const group_ns = std.fmt.parseInt(u64, parts[3], 10) catch return null;
    const kind = std.meta.stringToEnum(Kind, parts[4]) orelse return null;
    return .{ .key = parts[2], .group_ns = group_ns, .kind = kind, .tree = tree[0..TREE_HEX].* };
}

fn snapshot_less(_: void, a: Snapshot, b: Snapshot) bool {
    if (a.group_ns != b.group_ns) return a.group_ns < b.group_ns;
    return @backingInt(a.kind) < @backingInt(b.kind);
}

fn path_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const testing = std.testing;

/// Skips the test when git does not run here.
fn need_git() !void {
    const result = std.process.run(
        testing.allocator,
        testing.io,
        .{ .argv = &.{ "git", "--version" } },
    ) catch return error.SkipZigTest; // skip: missing git binary on PATH.
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    // skip: missing git binary on PATH.
    if (!result.term.eql(.success)) return error.SkipZigTest;
}

/// A temporary work tree, the test's environment and an arena for the results.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    env: Environ.Map,

    fn init(fixture: *Fixture) !void {
        try need_git();
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        fixture.arena_state = .init(testing.allocator);
        errdefer fixture.arena_state.deinit();
        fixture.root = try fixture.tmp.dir.realPathFileAlloc(
            testing.io,
            ".",
            fixture.arena_state.allocator(),
        );
        fixture.env = try testing.environ.createMap(testing.allocator);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.env.deinit();
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn arena(fixture: *Fixture) Allocator {
        return fixture.arena_state.allocator();
    }

    fn store(fixture: *Fixture, key: []const u8, limits: Limits) !Store {
        return Store.init(testing.allocator, testing.io, fixture.root, key, &fixture.env, limits);
    }

    fn put(fixture: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent|
            try fixture.tmp.dir.createDirPath(testing.io, parent);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn get(fixture: *Fixture, path: []const u8) ![]u8 {
        return fixture.tmp.dir.readFileAlloc(testing.io, path, fixture.arena(), .limited(1 << 20));
    }

    fn exists(fixture: *Fixture, path: []const u8) bool {
        fixture.tmp.dir.access(testing.io, path, .{}) catch return false;
        return true;
    }

    /// The user's git in the work tree; reads take no optional lock, so they write no index.
    fn user_git(fixture: *Fixture, args: []const []const u8) ![]const u8 {
        var argv: [16][]const u8 = undefined;
        const head = [_][]const u8{
            "git",
            "--no-optional-locks",
            "-C",
            fixture.root,
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@example.com",
            "-c",
            "commit.gpgsign=false",
        };
        @memcpy(argv[0..head.len], &head);
        @memcpy(argv[head.len..][0..args.len], args);
        const result = try std.process.run(
            fixture.arena(),
            testing.io,
            .{ .argv = argv[0 .. head.len + args.len] },
        );
        if (!result.term.eql(.success)) return error.GitFailed;
        return result.stdout;
    }
};

fn expect_paths(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}

fn clock_ns() u64 {
    return std.math.cast(u64, Io.Timestamp.now(testing.io, .real).nanoseconds) orelse 0;
}

test "snapshot store: a snapshot, a change and a restore give the old bytes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    try f.put("sub/b.txt", "two\n");
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const before = try store.take(f.arena());
    try f.put("a.txt", "changed\n");
    try f.tmp.dir.deleteFile(testing.io, "sub/b.txt");
    const result = try store.restore(f.arena(), before, null, false);
    try testing.expectEqual(0, result.conflicts.len);
    try expect_paths(&.{ "a.txt", "sub/b.txt" }, result.restored);
    try testing.expectEqualStrings("one\n", try f.get("a.txt"));
    try testing.expectEqualStrings("two\n", try f.get("sub/b.txt"));
    // The same state again: the same tree, nothing to restore.
    try testing.expectEqualSlices(u8, &before, &(try store.take(f.arena())));
    try testing.expectEqual(0, (try store.restore(f.arena(), before, null, false)).restored.len);
}

test "snapshot store: packed first take has the literal add tree and keeps its restore base" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var paths: std.ArrayList(u8) = .empty;
    for (0..PACK_FILES_MIN) |i| {
        const path = try arena.print("files/{d}", .{i});
        try f.put(path, "contents for the packed check-in\n");
        try append_path(arena, &paths, path);
    }
    try f.put(".gitignore", "*.ignored\n");
    try f.put(".gitattributes", "*.txt text eol=lf\n");
    try f.put("[x].txt", "one\r\n");
    try f.put("keep", "bytes before the edit\n");
    try f.put("skip.ignored", "not in the base");
    for ([_][]const u8{ ".gitignore", ".gitattributes", "[x].txt", "keep" }) |path|
        try append_path(arena, &paths, path);
    var oracle = try f.store("literal", .{});
    defer oracle.deinit();
    try oracle.ensure(arena);
    try oracle.write_input(paths.items);
    _ = try oracle.run_ok(arena, &.{ "add", "-A", "-f", "--pathspec-from-file=-", "--pathspec-file-nul" }, oracle.input);
    const expected = try oracle.tree_of(try oracle.run_ok(arena, &.{"write-tree"}, null));
    var plain = try f.store("plain", .{});
    defer plain.deinit();
    try testing.expectEqual(expected, try plain.take(arena));
    _ = try f.user_git(&.{ "init", "-q" });
    try f.put("keep", "commit bytes\n");
    try f.put("deleted", "delete this\n");
    _ = try f.user_git(&.{ "add", "keep", "deleted" });
    _ = try f.user_git(&.{ "commit", "-qm", "base" });
    try f.put("keep", "staged\n");
    _ = try f.user_git(&.{ "add", "keep" });
    try f.put("keep", "bytes before the edit\n");
    try f.tmp.dir.deleteFile(testing.io, "deleted");
    const index = try f.get(".git/index");
    var repo = try f.store("dirty", .{});
    defer repo.deinit();
    const before = try repo.take(arena);
    try testing.expectEqual(expected, before);
    try testing.expectEqualStrings(index, try f.get(".git/index"));
    _ = try f.user_git(&.{ "commit", "-qm", "move HEAD" });
    _ = try f.user_git(&.{ "gc", "--prune=now" });
    try f.put("keep", "after the write\n");
    const restored = try repo.restore(arena, before, null, false);
    try expect_paths(&.{"keep"}, restored.restored);
    try testing.expectEqualStrings("bytes before the edit\n", try f.get("keep"));
    try testing.expectEqualStrings("not in the base", try f.get("skip.ignored"));
}

test "snapshot store: a file made after the snapshot is removed; an ignored one stays" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put(".gitignore", "*.log\n");
    try f.put("a.txt", "one\n");
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const before = try store.take(f.arena());
    try f.put("new.txt", "new\n");
    try f.put("run.log", "kept\n");
    const result = try store.restore(f.arena(), before, null, false);
    try expect_paths(&.{"new.txt"}, result.restored);
    try testing.expect(!f.exists("new.txt"));
    try testing.expectEqualStrings("kept\n", try f.get("run.log"));
    // The store's own folder is in no snapshot.
    try testing.expect(f.exists(".ymir/local/snapshots/git/HEAD"));
}

test "snapshot store: the user's HEAD, index, refs, stash and status do not change" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    try f.put("b.txt", "two\n");
    _ = try f.user_git(&.{ "init", "-q" });
    _ = try f.user_git(&.{ "add", "-A" });
    _ = try f.user_git(&.{ "commit", "-q", "-m", "a" });
    try f.put("b.txt", "work in progress\n");
    const head = try f.user_git(&.{ "rev-parse", "HEAD" });
    const index = try f.get(".git/index");
    const refs = try f.user_git(&.{"for-each-ref"});
    const stash = try f.user_git(&.{ "stash", "list" });
    const status = try f.user_git(&.{ "status", "--porcelain", "-uall" });
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const before = try store.take(f.arena());
    try store.pin(f.arena(), 1, .before, before);
    try f.put("a.txt", "agent edit\n");
    try f.put("c.txt", "agent file\n");
    try store.pin(f.arena(), 1, .after, try store.take(f.arena()));
    const result = try store.restore(f.arena(), before, null, false);
    try expect_paths(&.{ "a.txt", "c.txt" }, result.restored);
    try testing.expectEqualStrings(index, try f.get(".git/index"));
    try testing.expectEqualStrings(head, try f.user_git(&.{ "rev-parse", "HEAD" }));
    try testing.expectEqualStrings(refs, try f.user_git(&.{"for-each-ref"}));
    try testing.expectEqualStrings(stash, try f.user_git(&.{ "stash", "list" }));
    try testing.expectEqualStrings(status, try f.user_git(&.{ "status", "--porcelain", "-uall" }));
    try testing.expectEqualStrings("work in progress\n", try f.get("b.txt"));
}

test "snapshot store: list gives this key's snapshots in group order; all gives every key's" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    var store = try f.store("s_1", .{});
    defer store.deinit();
    try testing.expectEqual(0, (try store.list(f.arena(), .own)).len);
    const tree = try store.take(f.arena());
    try store.pin(f.arena(), 20, .after, tree);
    try store.pin(f.arena(), 20, .before, tree);
    try store.pin(f.arena(), 5, .before, tree);
    var other = try f.store("s/2", .{});
    defer other.deinit();
    try other.pin(f.arena(), 7, .before, try other.take(f.arena()));
    const own = try store.list(f.arena(), .own);
    try testing.expectEqual(3, own.len);
    try testing.expectEqual(5, own[0].group_ns);
    try testing.expectEqual(Kind.before, own[1].kind);
    try testing.expectEqual(Kind.after, own[2].kind);
    try testing.expectEqualSlices(u8, &tree, &own[2].tree);
    const all = try store.list(f.arena(), .all);
    try testing.expectEqual(4, all.len);
    try testing.expectEqualStrings("s_2", all[1].key);
}

test "snapshot store: over the file or byte limit a take is refused with the reason" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    try f.put("b.txt", "two\n");
    try f.put("c.txt", "three\n");
    var by_files = try f.store("s_1", .{ .files_max = 2 });
    defer by_files.deinit();
    try testing.expectError(error.TooMuch, by_files.take(f.arena()));
    try testing.expectEqualStrings(
        "too much to snapshot (over 2 files or 256 MiB): a home folder, not a project",
        by_files.why(),
    );
    var by_bytes = try f.store("s_2", .{ .bytes_max = 8 });
    defer by_bytes.deinit();
    try testing.expectError(error.TooMuch, by_bytes.take(f.arena()));
}

test "snapshot store: a text file over the text bound and a binary over the binary bound are left out" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("big.txt", "0123456789\n");
    try f.put("blob.bin", "\x00abc");
    try f.put("small.txt", "abc\n");
    var store = try f.store("s_1", .{ .text_bytes_max = 8, .binary_bytes_max = 2 });
    defer store.deinit();
    const before = try store.take(f.arena());
    try f.put("big.txt", "changed and still big\n");
    try f.put("blob.bin", "\x00xyz");
    try f.put("small.txt", "new\n");
    const result = try store.restore(f.arena(), before, null, false);
    try expect_paths(&.{"small.txt"}, result.restored);
    try testing.expectEqualStrings("changed and still big\n", try f.get("big.txt"));
    try testing.expectEqualStrings("\x00xyz", try f.get("blob.bin"));
    try testing.expectEqualStrings("abc\n", try f.get("small.txt"));
}

test "snapshot store: a change outside the agent after its last state stops a restore unless forced" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    try f.put("b.txt", "bee\n");
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const before = try store.take(f.arena());
    try f.put("a.txt", "two\n");
    const last = try store.take(f.arena());
    try f.put("a.txt", "three\n");
    // b.txt changed outside too, but the agent did not change it: no conflict of its own.
    try f.put("b.txt", "outside\n");
    const refused = try store.restore(f.arena(), before, last, false);
    try expect_paths(&.{"a.txt"}, refused.conflicts);
    try testing.expectEqual(0, refused.restored.len);
    try testing.expectEqualStrings("three\n", try f.get("a.txt"));
    const forced = try store.restore(f.arena(), before, last, true);
    try expect_paths(&.{"a.txt"}, forced.restored);
    try testing.expectEqualStrings("one\n", try f.get("a.txt"));
    try testing.expectEqualStrings("outside\n", try f.get("b.txt"));
}

test "snapshot store: prune drops old groups, then the oldest over the byte bound, and every index" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const tree = try store.take(f.arena());
    const now = clock_ns();
    // One nanosecond past the age bound: the group is old.
    const old = now - KEEP_AGE_NS - 1;
    try store.pin(f.arena(), old, .before, tree);
    try store.pin(f.arena(), old, .after, tree);
    try store.pin(f.arena(), now - 1, .before, tree);
    try testing.expect(f.exists(".ymir/local/snapshots/index-s_1"));
    const no_stop: std.atomic.Value(bool) = .init(false);
    try testing.expectEqual(
        1,
        try store.prune(f.arena(), now, KEEP_AGE_NS, KEEP_BYTES_MAX, &no_stop),
    );
    const left = try store.list(f.arena(), .all);
    try testing.expectEqual(1, left.len);
    try testing.expectEqual(now - 1, left[0].group_ns);
    try testing.expect(!f.exists(".ymir/local/snapshots/index-s_1"));
    // Over the byte bound every group goes, in bounded rounds.
    try testing.expectEqual(1, try store.prune(f.arena(), now, KEEP_AGE_NS, 0, &no_stop));
    try testing.expectEqual(0, (try store.list(f.arena(), .all)).len);
    // A take after a prune adds the work tree again.
    try testing.expectEqualSlices(u8, &tree, &(try store.take(f.arena())));
}

test "snapshot store: in a git repo an edit, a removal and a new file go back; the user's staged index stays" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.user_git(&.{ "init", "-q" });
    try f.put("a.txt", "one\n");
    try f.put(".gitignore", "ignored.txt\n");
    try f.put("ignored.txt", "secret\n");
    _ = try f.user_git(&.{ "add", "a.txt", ".gitignore" });
    _ = try f.user_git(&.{ "commit", "-qm", "first" });
    // A staged change: the user's index must keep it.
    try f.put("b.txt", "staged\n");
    _ = try f.user_git(&.{ "add", "b.txt" });
    try f.put("c.txt", "c\n");
    const head = try f.user_git(&.{ "rev-parse", "HEAD" });
    const index = try f.get(".git/index");
    const refs = try f.user_git(&.{"for-each-ref"});
    const stash = try f.user_git(&.{ "stash", "list" });
    const status = try f.user_git(&.{ "status", "--porcelain" });

    var store = try f.store("s1", .{});
    defer store.deinit();
    const before = try store.take(f.arena());
    const group = clock_ns();
    try store.pin(f.arena(), group, .before, before);
    // The ignored file and the store's own folder are not in it.
    const listed = try store.run_ok(f.arena(), &.{ "ls-tree", "-r", "--name-only", &before }, null);
    try testing.expectEqualStrings(".gitignore\na.txt\nb.txt\nc.txt\n", listed);

    // The turn: an edit, a removal and a new file.
    try f.put("a.txt", "two\n");
    try f.tmp.dir.deleteFile(testing.io, "c.txt");
    try f.put("new.txt", "new\n");
    const after = try store.take(f.arena());
    try store.pin(f.arena(), group, .after, after);
    try testing.expectEqual(2, (try store.list(f.arena(), .own)).len);

    const result = try store.restore(f.arena(), before, after, false);
    try testing.expectEqual(0, result.conflicts.len);
    try expect_paths(&.{ "a.txt", "c.txt", "new.txt" }, result.restored);
    try testing.expectEqualStrings("one\n", try f.get("a.txt"));
    try testing.expectEqualStrings("c\n", try f.get("c.txt"));
    try testing.expect(!f.exists("new.txt"));
    try testing.expectEqualStrings("secret\n", try f.get("ignored.txt"));

    // The user's index bytes, HEAD, refs, stash and status are as they were.
    try testing.expectEqualStrings(index, try f.get(".git/index"));
    try testing.expectEqualStrings(head, try f.user_git(&.{ "rev-parse", "HEAD" }));
    const refs_after = try f.user_git(&.{"for-each-ref"});
    try testing.expectEqualStrings(refs, refs_after);
    try testing.expect(std.mem.find(u8, refs_after, "ymir") == null);
    try testing.expectEqualStrings(stash, try f.user_git(&.{ "stash", "list" }));
    try testing.expectEqualStrings(status, try f.user_git(&.{ "status", "--porcelain" }));
}

test "snapshot store: without git a file over the text bound is left out, no .git is made, and a change outside stops a restore unless forced" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    const big = try f.arena().alloc(u8, TEXT_BYTES_MAX + 1);
    @memset(big, 'x');
    try f.put("big.txt", big);
    var store = try f.store("s2", .{});
    defer store.deinit();
    const before = try store.take(f.arena());
    const listed = try store.run_ok(f.arena(), &.{ "ls-tree", "-r", "--name-only", &before }, null);
    try testing.expectEqualStrings("a.txt\n", listed);
    try testing.expect(!f.exists(".git"));

    try f.put("a.txt", "ymir\n");
    const after = try store.take(f.arena());
    // Changed outside ymir after the turn.
    try f.put("a.txt", "user\n");
    const refused = try store.restore(f.arena(), before, after, false);
    try testing.expectEqual(0, refused.restored.len);
    try expect_paths(&.{"a.txt"}, refused.conflicts);
    try testing.expectEqualStrings("user\n", try f.get("a.txt"));

    const forced = try store.restore(f.arena(), before, after, true);
    try expect_paths(&.{"a.txt"}, forced.restored);
    try testing.expectEqualStrings("one\n", try f.get("a.txt"));
}

test "snapshot store: a stop ends the prune after its first round" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const tree = try store.take(f.arena());
    const now = clock_ns();
    try store.pin(f.arena(), now - 2, .before, tree);
    try store.pin(f.arena(), now - 1, .before, tree);
    // Over the byte bound the rounds would drop both groups; the stop (a next turn's start)
    // ends the prune after the first round, which drops no young group.
    const stop: std.atomic.Value(bool) = .init(true);
    try testing.expectEqual(0, try store.prune(f.arena(), now, KEEP_AGE_NS, 0, &stop));
    try testing.expectEqual(2, (try store.list(f.arena(), .all)).len);
    // The first round's gc ran: every index went.
    try testing.expect(!f.exists(".ymir/local/snapshots/index-s_1"));
}

test "snapshot store: prune_due prunes at most once a day and not before the store exists" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const no_stop: std.atomic.Value(bool) = .init(false);
    try testing.expectEqual(null, try store.prune_due(f.arena(), clock_ns(), &no_stop));
    _ = try store.take(f.arena());
    try testing.expectEqual(0, (try store.prune_due(f.arena(), clock_ns(), &no_stop)).?);
    try testing.expectEqual(null, try store.prune_due(f.arena(), clock_ns(), &no_stop));
}

test "snapshot store: a key keeps A-Z a-z 0-9 - _, cuts at the bound, and an empty one is main" {
    const cases = [_]struct { id: []const u8, key: []const u8 }{
        .{ .id = "s_1-A", .key = "s_1-A" },
        .{ .id = "a/b c", .key = "a_b_c" },
        .{ .id = "", .key = "main" },
    };
    for (cases) |case| {
        const key = try key_of(testing.allocator, case.id);
        defer testing.allocator.free(key);
        try testing.expectEqualStrings(case.key, key);
    }
    const long: [KEY_BYTES_MAX + 5]u8 = @splat('k');
    const cut = try key_of(testing.allocator, &long);
    defer testing.allocator.free(cut);
    try testing.expectEqual(KEY_BYTES_MAX, cut.len);
}

test "snapshot store: a blob goes in and comes back; a files ref keeps it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const id = try store.blob_write(f.arena(), "ymir-files 1\x00x\x00");
    try testing.expectEqualStrings("ymir-files 1\x00x\x00", try store.blob_read(f.arena(), id));
    try store.pin(f.arena(), 3, .files, id);
    try store.pin(f.arena(), 4, .undo_before, try store.take(f.arena()));
    const listed = try store.list(f.arena(), .own);
    try testing.expectEqual(2, listed.len);
    try testing.expectEqual(Kind.files, listed[0].kind);
    try testing.expectEqualSlices(u8, &id, &listed[0].tree);
    try testing.expectEqual(Kind.undo_before, listed[1].kind);
}

test "snapshot store: restore_each puts each path back to its own base and stops on a change outside" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "a1\n");
    try f.put("b.txt", "b1\n");
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const first = try store.take(f.arena());
    try f.put("a.txt", "a2\n");
    const second = try store.take(f.arena());
    try f.put("b.txt", "b2\n");
    try f.put("c.txt", "c\n");
    const last = try store.take(f.arena());
    // a.txt to its first state, b.txt to the second one (its first), c.txt removed.
    const backs = [_]Back{
        .{ .path = "a.txt", .base = first, .status = .modified },
        .{ .path = "b.txt", .base = second, .status = .modified },
        .{ .path = "c.txt", .base = second, .status = .added },
    };
    try f.put("b.txt", "outside\n");
    const stopped = try store.restore_each(f.arena(), &backs, last, false);
    try expect_paths(&.{"b.txt"}, stopped.conflicts);
    try testing.expectEqual(0, stopped.restored.len);
    try testing.expectEqualStrings("a2\n", try f.get("a.txt"));
    const forced = try store.restore_each(f.arena(), &backs, last, true);
    try expect_paths(&.{ "a.txt", "b.txt", "c.txt" }, forced.restored);
    try testing.expectEqualSlices(u8, &stopped.now, &forced.now);
    try testing.expectEqualStrings("a1\n", try f.get("a.txt"));
    try testing.expectEqualStrings("b1\n", try f.get("b.txt"));
    try testing.expect(!f.exists("c.txt"));
}

test "snapshot store: a write that fails in a restore puts the paths written before it back" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "one\n");
    try f.put("gone.txt", "gone\n");
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const before = try store.take(f.arena());
    try f.tmp.dir.deleteFile(testing.io, "gone.txt");
    try f.put("a.txt", "two\n");
    try f.put("new.txt", "new\n");
    // new.txt is removed and gone.txt made again, then the checkout of a tree that does not
    // exist fails.
    const missing: TreeId = @splat('0');
    const backs = [_]Back{
        .{ .path = "new.txt", .base = before, .status = .added },
        .{ .path = "gone.txt", .base = before, .status = .deleted },
        .{ .path = "a.txt", .base = missing, .status = .modified },
    };
    try testing.expectError(error.GitFailed, store.restore_each(f.arena(), &backs, null, false));
    try testing.expect(std.mem.find(u8, store.why(), "checkout") != null);
    try testing.expectEqualStrings("new\n", try f.get("new.txt"));
    try testing.expect(!f.exists("gone.txt"));
    try testing.expectEqualStrings("two\n", try f.get("a.txt"));
}

test "snapshot store: drop removes the named refs of the key only" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.put("a.txt", "a\n");
    var store = try f.store("s_1", .{});
    defer store.deinit();
    const tree = try store.take(f.arena());
    try store.pin(f.arena(), 1, .before, tree);
    try store.pin(f.arena(), 1, .after, tree);
    try store.pin(f.arena(), 2, .before, tree);
    const listed = try store.list(f.arena(), .own);
    try store.drop(f.arena(), listed[0..2]);
    const left = try store.list(f.arena(), .own);
    try testing.expectEqual(1, left.len);
    try testing.expectEqual(2, left[0].group_ns);
}
