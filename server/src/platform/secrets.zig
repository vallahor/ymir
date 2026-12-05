//! The secrets of the user's home, from the OS modes: a file in a dot entry of the home (hidden
//! config and state: ~/.config, ~/.docker, the shell histories; not SKIP), outside the
//! session's writable trees and the tool caches (`keep`), that only its owner can read (no
//! group or other read bit) is a secret; a folder with no group or other access hides its
//! whole tree. The floor (`policy/check.zig` SECRET_FLOOR) adds the cases that this rule
//! misses. One set serves the shells' sandbox (`Profile.hide`) and the in-process tools' hard
//! locks. The set comes from a shallow, pruned walk at the session start (`Set`);
//! `private_of` also reads the modes at access time, so a new secret is caught there at once.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The end of a hard lock's reason on a path that only its owner can read.
pub const WHY = ": it is treated as a secret because only its owner can read it";
/// The cards one call may raise (each grant checks the call again: it may name more hidden
/// paths); the last round refuses.
pub const GRANT_ROUNDS: u32 = 5;
/// The walk lists folders up to this depth under the home (its children: 1).
pub const DEPTH_MAX: u32 = 4;
/// The most items of one walk; the shallowest come first in the set.
pub const ITEMS_MAX: u32 = 4096;
/// The most entries one walk lists.
const ENTRIES_MAX: u32 = 1 << 16;
/// The most folders above a path that the modes check stats.
const PARTS_MAX: u32 = 256;
/// Never walked, at any depth.
const PRUNE = [_][]const u8{ "node_modules", ".git" };
/// Dot entries of the home that the mode rule skips: the trash is the user's content; the
/// secrets of ~/.ymir are the floor's, and its state has its own lock.
const SKIP = [_][]const u8{ ".Trash", ".ymir" };

/// A path to hide: a file, or a folder and its tree.
pub const Secret = struct { path: []const u8, tree: bool };

/// What the checks read: the real home, the trees that are never secret (real paths), the
/// walk's items, and the paths the user allowed (an item at or under one is not a secret).
pub const Policy = struct {
    home: []const u8 = "",
    keep: []const []const u8 = &.{},
    items: []const Secret = &.{},
    allow: []const []const u8 = &.{},
};

/// `path` is `dir` or lies in it.
pub fn inside(path: []const u8, dir: []const u8) bool {
    if (dir.len == 0) return false;
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (path.len == dir.len) return true;
    if (dir[dir.len - 1] == '/') return true;
    return path[dir.len] == '/';
}

fn kept(path: []const u8, trees: []const []const u8) bool {
    for (trees) |tree| {
        if (inside(path, tree)) return true;
    }
    return false;
}

fn holds(path: []const u8, trees: []const []const u8) bool {
    for (trees) |tree| {
        if (inside(tree, path)) return true;
    }
    return false;
}

/// `abs` (under `home`) lies in a dot entry of the home that the mode rule covers. The
/// visible folders (Desktop, Downloads; macOS makes them 0700) are the user's content.
fn scoped(abs: []const u8, home: []const u8) bool {
    if (abs.len <= home.len + 1) return false;
    var first = abs[home.len + 1 ..];
    if (std.mem.findScalar(u8, first, '/')) |end| first = first[0..end];
    if (!std.mem.startsWith(u8, first, ".")) return false;
    for (SKIP) |skip| {
        if (std.ascii.eqlIgnoreCase(first, skip)) return false;
    }
    return true;
}

/// Only its owner can read it: a file with no group or other read bit, a folder with no
/// group or other access. Windows has no such modes: never.
pub fn private(stat: Io.File.Stat) bool {
    if (builtin.os.tag == .windows) return false;
    const mode: u32 = @intCast(@backingInt(stat.permissions));
    return switch (stat.kind) {
        .directory => mode & 0o077 == 0,
        .file => mode & 0o044 == 0,
        else => false,
    };
}

/// The hidden path that `abs` (a real path) is or lies in, from the set or from the modes
/// now (with `io`); null: none. The result is `abs` or a part of it, or an item's path.
pub fn private_of(io: ?Io, policy: Policy, abs: []const u8) ?[]const u8 {
    const home = policy.home;
    if (home.len == 0 or !inside(abs, home) or !scoped(abs, home)) return null;
    if (kept(abs, policy.keep) or kept(abs, policy.allow)) return null;
    for (policy.items) |item| {
        if (std.mem.eql(u8, item.path, abs)) return item.path;
        if (item.tree and inside(abs, item.path)) return item.path;
    }
    const files = io orelse return null;
    var path = abs;
    var count: u32 = 0;
    while (path.len > home.len and inside(path, home)) : (count += 1) {
        if (count >= PARTS_MAX) return null;
        if (Io.Dir.cwd().statFile(files, path, .{})) |stat| {
            const keeps = stat.kind == .directory and holds(path, policy.keep);
            if (private(stat) and !keeps) return path;
        } else |_| {}
        path = std.fs.path.dirname(path) orelse return null;
    }
    return null;
}

/// The first item of the set under the folder `abs` that is not allowed; null: none.
pub fn item_under(policy: Policy, abs: []const u8) ?[]const u8 {
    for (policy.items) |item| {
        if (std.mem.eql(u8, item.path, abs) or !inside(item.path, abs)) continue;
        if (kept(item.path, policy.allow)) continue;
        return item.path;
    }
    return null;
}

/// The items not at or under an allowed path, at most `count_max`, in `arena`.
pub fn items_allowed(
    arena: Allocator,
    policy: Policy,
    count_max: usize,
) Allocator.Error![]const Secret {
    var out: std.ArrayList(Secret) = .empty;
    for (policy.items) |item| {
        if (out.items.len >= count_max) break;
        if (kept(item.path, policy.allow)) continue;
        try out.append(arena, item);
    }
    return out.items;
}

/// The hidden path a hard lock's reason names when the lock is a grantable secret; empty:
/// none. Such a reason ends with WHY and names the path last ("reads /p", "touches /p",
/// "grep on /d reads /p").
pub fn grant_path(reason: []const u8) []const u8 {
    if (!std.mem.endsWith(u8, reason, WHY)) return "";
    const named = reason[0 .. reason.len - WHY.len];
    const space = std.mem.findLast(u8, named, " /") orelse return "";
    return named[space + 1 ..];
}

/// The user's answer to a hidden path's grant card: `granted`, or the note on why not.
pub const Offered = struct { granted: bool, note: []const u8 = "" };

/// Asks the user whether `tool` may use the hidden path `path` (`what`: the command or the
/// path the call names). The seam the policy gate gives a grantable hard lock to.
pub const Offer = struct {
    context: *anyopaque,
    offer_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        tool: []const u8,
        what: []const u8,
    ) Allocator.Error!Offered,

    pub fn offer(
        seam: Offer,
        arena: Allocator,
        path: []const u8,
        tool: []const u8,
        what: []const u8,
    ) Allocator.Error!Offered {
        return seam.offer_fn(seam.context, arena, path, tool, what);
    }
};

/// A walk's items, in its own arena.
pub const Scan = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Secret) = .empty,

    pub fn deinit(found: *Scan) void {
        found.arena.deinit();
        found.* = undefined;
    }
};

pub const ScanError = error{ OutOfMemory, Canceled };

/// The secrets under `home` outside `keep` (real paths), the shallowest first. A home that
/// does not open gives none; a stop gives Canceled.
pub fn scan(
    gpa: Allocator,
    io: Io,
    home: []const u8,
    keep: []const []const u8,
    stop: *const std.atomic.Value(bool),
) ScanError!Scan {
    var found: Scan = .{ .arena = .init(gpa) };
    errdefer found.arena.deinit();
    if (builtin.os.tag == .windows or home.len == 0) return found;
    const arena = found.arena.allocator();
    const real = Io.Dir.cwd().realPathFileAlloc(io, home, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return found,
    };
    var dir = Io.Dir.cwd().openDir(io, real, .{ .iterate = true }) catch return found;
    defer dir.close(io);
    var walk: Walk = .{
        .io = io,
        .arena = arena,
        .keep = keep,
        .stop = stop,
        .items = &found.items,
    };
    _ = try walk.folder(dir, real, 1);
    if (stop.load(.acquire)) return error.Canceled;
    std.mem.sort(Secret, found.items.items, {}, shallower);
    return found;
}

fn shallower(_: void, a: Secret, b: Secret) bool {
    return std.mem.count(u8, a.path, "/") < std.mem.count(u8, b.path, "/");
}

const Walk = struct {
    io: Io,
    arena: Allocator,
    keep: []const []const u8,
    stop: *const std.atomic.Value(bool),
    items: *std.ArrayList(Secret),
    entries: u32 = 0,

    /// Lists `dir` (at `path`); true when most of its entries are secrets: the caller then
    /// hides the folder whole (one rule, not many).
    fn folder(walk: *Walk, dir: Io.Dir, path: []const u8, depth: u32) Allocator.Error!bool {
        assert(depth >= 1 and depth <= DEPTH_MAX);
        if (walk.stop.load(.acquire)) return false;
        var iterator = dir.iterate();
        var count: u32 = 0;
        var secret: u32 = 0;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        while (walk.entries < ENTRIES_MAX) {
            const entry = (iterator.next(walk.io) catch break) orelse break;
            walk.entries += 1;
            count += 1;
            const child = std.mem.print(&buffer, "{s}/{s}", .{ path, entry.name }) catch continue;
            var pruned = depth == 1 and !scoped(child, path);
            for (PRUNE) |name| {
                if (std.mem.eql(u8, entry.name, name)) pruned = true;
            }
            if (pruned or kept(child, walk.keep)) continue;
            const keeps = holds(child, walk.keep);
            const stat = dir.statFile(walk.io, entry.name, .{ .follow_symlinks = false }) catch
                continue;
            if (stat.kind == .directory and private(stat) and !keeps) {
                try walk.add(child, true);
                secret += 1;
            } else if (stat.kind == .directory and depth < DEPTH_MAX) {
                var sub = dir.openDir(walk.io, entry.name, .{ .iterate = true }) catch continue;
                defer sub.close(walk.io);
                const start = walk.items.items.len;
                const name = try walk.arena.dupe(u8, child);
                if (try walk.folder(sub, name, depth + 1) and !keeps) {
                    walk.items.shrinkRetainingCapacity(start);
                    try walk.add(name, true);
                    secret += 1;
                }
            } else if (stat.kind == .file and private(stat)) {
                try walk.add(child, false);
                secret += 1;
            }
        }
        return secret * 2 > count;
    }

    fn add(walk: *Walk, path: []const u8, tree: bool) Allocator.Error!void {
        if (walk.items.items.len >= ITEMS_MAX) return;
        const own = try walk.arena.dupe(u8, path);
        try walk.items.append(walk.arena, .{ .path = own, .tree = tree });
    }
};

/// The session's set: the walk of the home runs in the background from `start`; until it
/// ends, the set has no items (the modes check at access time still holds). The grants
/// (`secret_grants`) come from the settings in force. Must not move after `start`.
pub const Set = struct {
    gpa: Allocator,
    io: Io,
    /// Borrowed: they outlive the set.
    home: []const u8,
    keep: []const []const u8,
    mutex: Io.Mutex = .init,
    /// The walk's result, set once; its items never change after.
    found: ?Scan = null,
    /// The allowed paths, in `allow_arena`, under `mutex`.
    allow: std.ArrayList([]const u8) = .empty,
    allow_arena: std.heap.ArenaAllocator,
    /// Changes with the items or the grants: the shells' profile changes with it.
    generation: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    future: ?Io.Future(void) = null,

    pub fn init(gpa: Allocator, io: Io, home: []const u8, keep: []const []const u8) Set {
        return .{ .gpa = gpa, .io = io, .home = home, .keep = keep, .allow_arena = .init(gpa) };
    }

    pub fn start(set: *Set) void {
        assert(set.future == null);
        set.future = set.io.concurrent(run, .{set}) catch set.io.async(run, .{set});
    }

    fn run(set: *Set) void {
        const found = scan(set.gpa, set.io, set.home, set.keep, &set.stop) catch return;
        set.mutex.lockUncancelable(set.io);
        set.found = found;
        set.mutex.unlock(set.io);
        _ = set.generation.fetchAdd(1, .release);
    }

    pub fn deinit(set: *Set) void {
        set.stop.store(true, .release);
        if (set.future) |*future| future.await(set.io);
        if (set.found) |*found| found.deinit();
        set.allow_arena.deinit();
        set.* = undefined;
    }

    /// The set as the checks see it: the items (stable once walked), the kept trees and a
    /// copy of the grants in `arena`. `home` stays empty: the check fills it.
    pub fn policy(set: *Set, arena: Allocator) Allocator.Error!Policy {
        set.mutex.lockUncancelable(set.io);
        defer set.mutex.unlock(set.io);
        const allow = try arena.alloc([]const u8, set.allow.items.len);
        for (allow, set.allow.items) |*copy, path| copy.* = try arena.dupe(u8, path);
        const items = if (set.found) |found| found.items.items else &.{};
        return .{ .keep = set.keep, .items = items, .allow = allow };
    }

    /// The grants in force from now on; they replace the earlier ones.
    pub fn set_allow(set: *Set, paths: []const []const u8) Allocator.Error!void {
        var next: std.heap.ArenaAllocator = .init(set.gpa);
        errdefer next.deinit();
        var list: std.ArrayList([]const u8) = .empty;
        for (paths) |path| try list.append(next.allocator(), try next.allocator().dupe(u8, path));
        set.mutex.lockUncancelable(set.io);
        std.mem.swap(std.heap.ArenaAllocator, &set.allow_arena, &next);
        set.allow = list;
        set.mutex.unlock(set.io);
        next.deinit();
        _ = set.generation.fetchAdd(1, .release);
    }
};

const testing = std.testing;

test "secrets: owner-only modes, the walk of a fake home and a grant path" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try tmp.dir.createDirPath(io, "proj");
    try tmp.dir.createDirPath(io, ".docs");
    try tmp.dir.createDirPath(io, ".priv/deep");
    try tmp.dir.createDirPath(io, "Desktop");
    try tmp.dir.writeFile(io, .{ .sub_path = ".docs/token", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".docs/readme", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".docs/more", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Desktop/note", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/own", .data = "x" });
    const owner_only: Io.File.Permissions = @fromBackingInt(0o600);
    for ([_][]const u8{ ".docs/token", "Desktop/note", "proj/own" }) |name|
        try tmp.dir.setFilePermissions(io, name, owner_only, .{});
    // The test sets every mode it needs: the umask may hide new entries.
    const open: Io.File.Permissions = @fromBackingInt(0o755);
    for ([_][]const u8{ "proj", ".docs", ".priv/deep", "Desktop" }) |name|
        try tmp.dir.setFilePermissions(io, name, open, .{});
    const readable: Io.File.Permissions = @fromBackingInt(0o644);
    for ([_][]const u8{ ".docs/readme", ".docs/more" }) |name|
        try tmp.dir.setFilePermissions(io, name, readable, .{});
    try tmp.dir.setFilePermissions(io, ".priv", @fromBackingInt(0o700), .{});
    const home = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const token = try std.fs.path.join(arena, &.{ home, ".docs/token" });
    const priv = try std.fs.path.join(arena, &.{ home, ".priv" });
    var stop: std.atomic.Value(bool) = .init(false);
    var found = try scan(testing.allocator, io, home, &.{}, &stop);
    defer found.deinit();
    try testing.expectEqual(@as(usize, 2), found.items.items.len);
    try testing.expectEqualStrings(priv, found.items.items[0].path);
    try testing.expect(found.items.items[0].tree);
    try testing.expectEqualStrings(token, found.items.items[1].path);
    try testing.expect(!found.items.items[1].tree);

    const policy: Policy = .{ .home = home };
    try testing.expectEqualStrings(token, private_of(io, policy, token).?);
    const deep = try std.fs.path.join(arena, &.{ priv, "deep/x" });
    try testing.expectEqualStrings(priv, private_of(io, policy, deep).?);
    // A visible folder and the project's own files are not secrets.
    const note = try std.fs.path.join(arena, &.{ home, "Desktop/note" });
    try testing.expect(private_of(io, policy, note) == null);
    const proj = try std.fs.path.join(arena, &.{ home, "proj" });
    const own = try std.fs.path.join(arena, &.{ proj, "own" });
    try testing.expect(private_of(io, policy, own) == null);
    const kept_docs: Policy = .{ .home = home, .keep = &.{try std.fs.path.join(arena, &.{
        home,
        ".docs",
    })} };
    try testing.expect(private_of(io, kept_docs, token) == null);
    // A grant: the path is no secret any more.
    try testing.expect(private_of(io, .{ .home = home, .allow = &.{token} }, token) == null);
    const with_items: Policy = .{ .home = home, .items = found.items.items };
    // The shallowest item first.
    try testing.expectEqualStrings(priv, item_under(with_items, home).?);
    try testing.expect(item_under(.{
        .home = home,
        .items = found.items.items[1..],
        .allow = &.{token},
    }, home) == null);

    const reason = try std.mem.concat(arena, u8, &.{ "grep on /d reads ", token, WHY });
    try testing.expectEqualStrings(token, grant_path(reason));
    try testing.expectEqualStrings("", grant_path("reads ~/.ssh"));

    stop.store(true, .release);
    try testing.expectError(error.Canceled, scan(testing.allocator, io, home, &.{}, &stop));
}
