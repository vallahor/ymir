//! The user's plugin consent: `<state>/plugins.db`, table `plugin_policy(project_root,
//! plugin_id, policy)`. One row per working-tree root and plugin id holds the policy JSON
//! `{"trusted":FINGERPRINT,"enabled":BOOL,"config":OBJECT}`. Trust names the content it was
//! given to: an update of the package changes its fingerprint, and the old trust no longer
//! holds. Only the user's own store grants consent: a repository's files never do. A row
//! that does not decode grants nothing (fail closed).
//!
//! The row with the root `GLOBAL_ROOT` holds for every working tree. A row of the working
//! tree itself wins over it, so one project can disable a global plugin. Trust is bound to the
//! content fingerprint in both scopes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const private = @import("../store/private.zig");

pub const STORE_FILE = "plugins.db";
/// The most bytes of one plugin's configuration object.
pub const CONFIG_BYTES_MAX: u32 = 1 << 20;

/// Where a consent row holds: one working-tree root, or every root.
pub const Scope = enum { project, global };
/// The `project_root` key of the global row: a canonical root is an absolute path, never this.
pub const GLOBAL_ROOT = "*";

pub const Policy = struct {
    /// The fingerprint of the content the user trusted ("" for none).
    trusted: []const u8 = "",
    enabled: bool = false,
    /// A JSON object: the configuration the plugin gets with each call.
    config: []const u8 = "{}",
};

pub const OpenError = private.OpenError;
pub const OpenReadOnlyError = private.OpenReadOnlyError;

/// Opens `path` after the owner checks; a missing file is made private first.
pub fn open_store(path: [:0]const u8, refusal: *store.Refusal) OpenError!sqlite.Db {
    return private.open_consent(.plugins, path, refusal);
}

/// Opens an existing consent store read-only after the owner checks, without creating or
/// writing the file or changing its journal mode.
pub fn open_read_only(
    path: [:0]const u8,
    refusal: *store.Refusal,
) OpenReadOnlyError!sqlite.Db {
    return private.open_consent_read_only(.plugins, path, refusal);
}

/// The policy of plugin `id` for `root`; the default (no consent) when there is no row or the
/// row does not decode.
pub fn read(
    arena: Allocator,
    db: sqlite.Db,
    root: []const u8,
    id: []const u8,
) (sqlite.Error || Allocator.Error)!Policy {
    return try read_row(arena, db, root, id) orelse .{};
}

/// The policy in force for plugin `id` in `root`, and the scope of the row that gave it.
pub const Effective = struct {
    policy: Policy = .{},
    /// Null: no row; the policy is the default (no consent).
    scope: ?Scope = null,
};

/// The row of `root` when there is one (even a row that does not decode: it grants nothing
/// and still wins), else the global row, else no consent.
pub fn effective(
    arena: Allocator,
    db: sqlite.Db,
    root: []const u8,
    id: []const u8,
) (sqlite.Error || Allocator.Error)!Effective {
    if (try read_row(arena, db, root, id)) |policy| return .{ .policy = policy, .scope = .project };
    const global = try read_row(arena, db, GLOBAL_ROOT, id) orelse return .{};
    return .{ .policy = global, .scope = .global };
}

/// Null when there is no row; the default policy when the row does not decode.
fn read_row(
    arena: Allocator,
    db: sqlite.Db,
    root: []const u8,
    id: []const u8,
) (sqlite.Error || Allocator.Error)!?Policy {
    var statement = try db.prepare(
        "SELECT policy FROM plugin_policy WHERE project_root = ?1 AND plugin_id = ?2",
    );
    defer statement.finalize();
    try statement.bind_text(1, root);
    try statement.bind_text(2, id);
    if (!try statement.step()) return null;
    return try decode(arena, statement.column_text(0));
}

/// Writes the policy of plugin `id` for `root`, in place of the old one.
pub fn write(
    scratch: Allocator,
    db: sqlite.Db,
    root: []const u8,
    id: []const u8,
    policy: Policy,
) (sqlite.Error || Allocator.Error)!void {
    const text = try scratch.print(
        "{{\"trusted\":\"{s}\",\"enabled\":{},\"config\":{s}}}",
        .{ policy.trusted, policy.enabled, policy.config },
    );
    var statement =
        try db.prepare("INSERT INTO plugin_policy (project_root, plugin_id, policy) VALUES (?1, " ++
            "?2, ?3) " ++
            "ON CONFLICT (project_root, plugin_id) DO UPDATE SET policy = excluded.policy");
    defer statement.finalize();
    try statement.bind_text(1, root);
    try statement.bind_text(2, id);
    try statement.bind_text(3, text);
    _ = try statement.step();
}

/// True when `text` is one JSON object of at most `CONFIG_BYTES_MAX` bytes.
pub fn valid_config(scratch: Allocator, text: []const u8) Allocator.Error!bool {
    if (text.len > CONFIG_BYTES_MAX) return false;
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        scratch,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return value == .object;
}

fn decode(arena: Allocator, text: []const u8) Allocator.Error!Policy {
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    if (value != .object) return .{};
    const trusted = value.object.get("trusted") orelse return .{};
    const enabled = value.object.get("enabled") orelse return .{};
    const config = value.object.get("config") orelse return .{};
    if (trusted != .string or enabled != .bool or config != .object) return .{};
    return .{
        .trusted = try arena.dupe(u8, trusted.string),
        .enabled = enabled.bool,
        .config = try std.json.Stringify.valueAlloc(arena, config, .{}),
    };
}

const testing = std.testing;

test "plugin consent: a written policy reads back; another root has none" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &real);
    const path = try arena.printSentinel("{s}/" ++ STORE_FILE, .{real[0..length]}, 0);
    var refusal: store.Refusal = .{};
    var db = try open_store(path, &refusal);
    defer db.close();
    try write(
        arena,
        db,
        "/p",
        "demo",
        .{ .trusted = "ab", .enabled = true, .config = "{\"k\":1}" },
    );
    const policy = try read(arena, db, "/p", "demo");
    try testing.expectEqualStrings("ab", policy.trusted);
    try testing.expect(policy.enabled);
    try testing.expectEqualStrings("{\"k\":1}", policy.config);
    try testing.expectEqualStrings("", (try read(arena, db, "/q", "demo")).trusted);
}

fn open_test_store(arena: Allocator, tmp: *testing.TmpDir) !sqlite.Db {
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &real);
    const path = try arena.printSentinel("{s}/" ++ STORE_FILE, .{real[0..length]}, 0);
    var refusal: store.Refusal = .{};
    return open_store(path, &refusal);
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in /Users/vallahor/projects/odin/ymir finds none.
test "plugin consent: the global row holds for every root; a project row wins over it" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try open_test_store(arena, &tmp);
    defer db.close();
    try write(arena, db, GLOBAL_ROOT, "demo", .{ .trusted = "ab", .enabled = true });
    try write(arena, db, "/q", "demo", .{ .trusted = "ab", .enabled = false });
    const p = try effective(arena, db, "/p", "demo");
    try testing.expectEqual(@as(?Scope, .global), p.scope);
    try testing.expect(p.policy.enabled);
    try testing.expectEqualStrings("ab", p.policy.trusted);
    const q = try effective(arena, db, "/q", "demo");
    try testing.expectEqual(@as(?Scope, .project), q.scope);
    try testing.expect(!q.policy.enabled);
    const other = try effective(arena, db, "/p", "other");
    try testing.expectEqual(@as(?Scope, null), other.scope);
    try testing.expect(!other.policy.enabled);
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in /Users/vallahor/projects/odin/ymir finds none.
test "plugin consent: a project row that does not decode wins over a global enable" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try open_test_store(arena, &tmp);
    defer db.close();
    try write(arena, db, GLOBAL_ROOT, "demo", .{ .trusted = "ab", .enabled = true });
    var statement = try db.prepare("INSERT INTO plugin_policy (project_root, plugin_id, " ++
        "policy) VALUES ('/p', 'demo', 'not json')");
    defer statement.finalize();
    _ = try statement.step();
    const p = try effective(arena, db, "/p", "demo");
    try testing.expectEqual(@as(?Scope, .project), p.scope);
    try testing.expect(!p.policy.enabled);
    try testing.expectEqualStrings("", p.policy.trusted);
}

test "plugin consent: a row that does not decode grants nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const policy = try decode(
        arena_state.allocator(),
        "{\"trusted\":\"ab\",\"enabled\":\"yes\",\"config\":{}}",
    );
    try testing.expect(!policy.enabled);
    try testing.expectEqualStrings("", policy.trusted);
}
