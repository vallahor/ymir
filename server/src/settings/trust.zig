//! Workspace trust. A working tree that the server opens for the first time is untrusted, so a
//! cloned repository cannot steer the agent or run its commands before the user agrees. The
//! trusted working-tree roots are rows of `trusted_root` in `<state>/trust.db`: a consent store
//! with the owner checks of `store/private.zig`, never a file in the repository.
//!
//! - The key is the canonical working-tree root: the nearest folder at or above the working
//!   folder with a `.git` entry (the `.git` file of a linked worktree makes it its own root),
//!   else the working folder itself.
//! - Every failure of the store is an untrusted answer: the check fails closed.
//! - There is no "known before" rule: only a row that a user's act wrote trusts a tree.
//! - The host's `--trust DIR` trusts a tree for its process only: its runners get the root in
//!   `YMIR_TRUST_ROOTS` (`ENV`), and nothing is written to the store.

const std = @import("std");
const store = @import("../store/store.zig");
const private = @import("../store/private.zig");
const paths = @import("../platform/paths.zig");

const assert = std.debug.assert;

/// The store's file in the global state folder.
pub const STORE_FILE = "trust.db";
/// The process-only trusted roots, joined by the path list delimiter (`:`, Windows `;`).
pub const ENV = "YMIR_TRUST_ROOTS";
/// Folders walked up from the working folder to its working-tree root.
pub const LEVELS_MAX = 64;
/// The most roots of `ENV` that are read.
pub const ENV_ROOTS_MAX = 64;

/// Why the store gave no answer; the tree then counts as untrusted.
pub const Failure = enum {
    /// The working folder does not resolve, or a `.git` entry above it does not read.
    no_tree_root,
    /// The store or its folder is a link, another user's, or open to others.
    store_unsafe,
    /// The store did not open or did not answer.
    store_unreadable,

    pub fn text(failure: Failure) []const u8 {
        return switch (failure) {
            .no_tree_root => "the working-tree root is unavailable",
            .store_unsafe => "the trust store's ownership or permissions are unsafe",
            .store_unreadable => "the trust store cannot be read",
        };
    }
};

pub const Answer = struct {
    trusted: bool,
    /// The canonical working-tree root; empty when it did not resolve.
    root: []const u8,
    /// Why the store gave no answer (then `trusted` is false); null: it answered.
    failure: ?Failure = null,
};

pub const TreeRootError = error{ OutOfMemory, NoTreeRoot };

/// The canonical working-tree root of `folder`, in `arena`.
pub fn tree_root(arena: std.mem.Allocator, io: std.Io, folder: []const u8) TreeRootError![]const u8 {
    const real = paths.real_path(arena, io, folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoTreeRoot,
    };
    var current: []const u8 = real;
    for (0..LEVELS_MAX) |_| {
        const git = try std.fs.path.join(arena, &.{ current, ".git" });
        if (std.Io.Dir.cwd().access(io, git, .{})) |_| {
            return current;
        } else |err| switch (err) {
            error.FileNotFound => {},
            // A `.git` that does not read could be the root: no guess at a higher one.
            else => return error.NoTreeRoot,
        }
        current = std.fs.path.dirname(current) orelse return real;
    }
    return real;
}

/// Is the working tree of `folder` trusted? `store_path`: `<state>/trust.db`. `process_roots`:
/// the value of `ENV` (empty: none). A missing store trusts nothing and is not made.
pub fn check(arena: std.mem.Allocator, io: std.Io, store_path: []const u8, folder: []const u8, process_roots: []const u8) error{OutOfMemory}!Answer {
    const root = tree_root(arena, io, folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoTreeRoot => return .{ .trusted = false, .root = "", .failure = .no_tree_root },
    };
    if (listed(process_roots, root)) return .{ .trusted = true, .root = root };
    std.Io.Dir.cwd().access(io, store_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .trusted = false, .root = root },
        else => return .{ .trusted = false, .root = root, .failure = .store_unreadable },
    };
    const found = stored(arena, store_path, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsafe => return .{ .trusted = false, .root = root, .failure = .store_unsafe },
        else => return .{ .trusted = false, .root = root, .failure = .store_unreadable },
    };
    return .{ .trusted = found, .root = root };
}

pub const TrustError = private.OpenError || TreeRootError;

/// Records the working tree of `folder` as trusted by the user at `now_ns` (unix
/// nanoseconds). Returns its canonical root, in `arena`. The store and its folder are made
/// when missing.
pub fn trust(arena: std.mem.Allocator, io: std.Io, store_path: []const u8, folder: []const u8, now_ns: i64) TrustError![]const u8 {
    const root = try tree_root(arena, io, folder);
    if (std.fs.path.dirname(store_path)) |state| std.Io.Dir.cwd().createDirPath(io, state) catch return error.Unsafe;
    const path_z = try arena.dupeSentinel(u8, store_path, 0);
    var refusal: store.Refusal = .{};
    var db = try private.open_consent(.trust, path_z, &refusal);
    defer db.close();
    try db.begin_immediate();
    errdefer db.rollback();
    // When the store first recorded a root: other readers of the file use it.
    var since = try db.prepare("INSERT OR IGNORE INTO trust_meta(k, v) VALUES('since', ?1)");
    defer since.finalize();
    try since.bind_int(1, now_ns);
    _ = try since.step();
    var row = try db.prepare("INSERT INTO trusted_root(root, how, at) VALUES(?1, 'user', ?2) ON CONFLICT(root) DO UPDATE SET how = 'user', at = excluded.at");
    defer row.finalize();
    try row.bind_text(1, root);
    try row.bind_int(2, now_ns);
    _ = try row.step();
    try db.commit();
    return root;
}

fn stored(arena: std.mem.Allocator, store_path: []const u8, root: []const u8) (private.OpenError || error{OutOfMemory})!bool {
    assert(root.len > 0);
    const path_z = try arena.dupeSentinel(u8, store_path, 0);
    var refusal: store.Refusal = .{};
    var db = try private.open_consent(.trust, path_z, &refusal);
    defer db.close();
    var statement = try db.prepare("SELECT 1 FROM trusted_root WHERE root = ?1");
    defer statement.finalize();
    try statement.bind_text(1, root);
    return statement.step();
}

/// `root` is one of the roots of `list` (an `ENV` value), at most `ENV_ROOTS_MAX` read.
pub fn listed(list: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    var entries = std.mem.splitScalar(u8, list, std.fs.path.delimiter);
    for (0..ENV_ROOTS_MAX) |_| {
        const entry = entries.next() orelse return false;
        if (std.mem.eql(u8, entry, root)) return true;
    }
    return false;
}

const testing = std.testing;
const IS_WINDOWS = @import("builtin").os.tag == .windows;

/// A temporary folder with two repositories (`repo` with `repo/sub`, and `other`) and a state
/// folder; the paths are real paths in `arena`.
const Fixture = struct {
    tmp: testing.TmpDir,
    base: []const u8,

    fn init(arena: std.mem.Allocator) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for ([_][]const u8{ "repo/.git", "repo/sub", "other/.git", "state" }) |folder| try tmp.dir.createDirPath(testing.io, folder);
        const base = try paths.real_path(arena, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
        return .{ .tmp = tmp, .base = base };
    }

    fn path(fixture: *const Fixture, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ fixture.base, name });
    }
};

test "workspace trust: a new tree is untrusted until trust; trust is per working-tree root and lives in the state folder" {
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const sub = try fixture.path(arena, "repo/sub");
    const first = try check(arena, testing.io, store_path, sub, "");
    try testing.expect(!first.trusted);
    try testing.expect(first.failure == null);
    try testing.expectEqualStrings(try fixture.path(arena, "repo"), first.root);
    // A check makes no store.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, store_path, .{}));
    const root = try trust(arena, testing.io, store_path, sub, 1);
    try testing.expectEqualStrings(first.root, root);
    // Trusted at its root and below.
    for ([_][]const u8{ "repo", "repo/sub" }) |name| {
        const answer = try check(arena, testing.io, store_path, try fixture.path(arena, name), "");
        try testing.expect(answer.trusted);
        try testing.expect(answer.failure == null);
    }
    // Another root stays untrusted.
    try testing.expect(!(try check(arena, testing.io, store_path, try fixture.path(arena, "other"), "")).trusted);
    // The store is in the state folder, not in the repository.
    try std.Io.Dir.cwd().access(testing.io, store_path, .{});
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "repo/.ymir/" ++ STORE_FILE, .{}));
    // A second trust keeps one row.
    _ = try trust(arena, testing.io, store_path, sub, 2);
    var refusal: store.Refusal = .{};
    var db = try private.open_consent(.trust, try arena.dupeSentinel(u8, store_path, 0), &refusal);
    defer db.close();
    var statement = try db.prepare("SELECT count(*), max(at), min(how) FROM trusted_root");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 1), statement.column_int(0));
    try testing.expectEqual(@as(i64, 2), statement.column_int(1));
    try testing.expectEqualStrings("user", statement.column_text(2));
}

test "workspace trust: a linked worktree is its own root" {
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    try fixture.tmp.dir.createDirPath(testing.io, "repo/.ymir/local/worktrees/w/src");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/.ymir/local/worktrees/w/.git", .data = "gitdir: ../../../../.git/worktrees/w\n" });
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    _ = try trust(arena, testing.io, store_path, try fixture.path(arena, "repo"), 1);
    const answer = try check(arena, testing.io, store_path, try fixture.path(arena, "repo/.ymir/local/worktrees/w/src"), "");
    try testing.expect(!answer.trusted);
    try testing.expectEqualStrings(try fixture.path(arena, "repo/.ymir/local/worktrees/w"), answer.root);
}

test "workspace trust: no known-before rule: a project.db older than the store trusts nothing" {
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    try fixture.tmp.dir.createDirPath(testing.io, "repo/.ymir/local");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/.ymir/local/project.db", .data = "" });
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    // The store is made after the project.db, by a trust of another tree.
    _ = try trust(arena, testing.io, store_path, try fixture.path(arena, "other"), std.math.maxInt(i64));
    try testing.expect(!(try check(arena, testing.io, store_path, try fixture.path(arena, "repo"), "")).trusted);
}

test "workspace trust: an unsafe store is untrusted, fails closed and is not written" {
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const repo = try fixture.path(arena, "repo");
    _ = try trust(arena, testing.io, store_path, repo, 1);
    try testing.expect((try check(arena, testing.io, store_path, repo, "")).trusted);
    // Open to others: no answer, and no write.
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(try arena.dupeSentinel(u8, store_path, 0), 0o644));
    const answer = try check(arena, testing.io, store_path, repo, "");
    try testing.expect(!answer.trusted);
    try testing.expectEqual(Failure.store_unsafe, answer.failure.?);
    try testing.expectError(error.Unsafe, trust(arena, testing.io, store_path, repo, 2));
    // A store that is not a database: no answer.
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(try arena.dupeSentinel(u8, store_path, 0), 0o600));
    try fixture.tmp.dir.deleteFile(testing.io, "state/" ++ STORE_FILE);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/" ++ STORE_FILE, .data = "not a database, not a database, not a database, not a database, not a database, not a database, not a database" });
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(try arena.dupeSentinel(u8, store_path, 0), 0o600));
    const garbled = try check(arena, testing.io, store_path, repo, "");
    try testing.expect(!garbled.trusted);
    try testing.expectEqual(Failure.store_unreadable, garbled.failure.?);
    // A working folder that does not resolve.
    const missing = try check(arena, testing.io, store_path, try fixture.path(arena, "gone"), "");
    try testing.expect(!missing.trusted);
    try testing.expectEqual(Failure.no_tree_root, missing.failure.?);
}

test "workspace trust: a process-only root trusts its tree and writes nothing" {
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const repo = try fixture.path(arena, "repo");
    const list = try std.mem.join(arena, &.{std.fs.path.delimiter}, &.{ "/elsewhere", repo });
    try testing.expect((try check(arena, testing.io, store_path, try fixture.path(arena, "repo/sub"), list)).trusted);
    try testing.expect(!(try check(arena, testing.io, store_path, try fixture.path(arena, "other"), list)).trusted);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, store_path, .{}));
    // A prefix is not the root; an empty root is never listed.
    try testing.expect(!listed(repo[0 .. repo.len - 1], repo));
    try testing.expect(!listed("", ""));
}
