//! The user's plugin consent: `<state>/plugins.db`, table `plugin_policy(project_root,
//! plugin_id, policy)`. One row per working-tree root and plugin id holds the policy JSON
//! `{"trusted":FINGERPRINT,"enabled":BOOL,"config":OBJECT}`. Trust names the content it was
//! given to: an update of the package changes its fingerprint, and the old trust no longer
//! holds. Only the user's own store grants consent: a repository's files never do. A row
//! that does not decode grants nothing (fail closed).
const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const private = @import("../store/private.zig");

pub const STORE_FILE = "plugins.db";
/// The most bytes of one plugin's configuration object.
pub const CONFIG_BYTES_MAX: u32 = 1 << 20;

pub const Policy = struct {
    /// The fingerprint of the content the user trusted ("" for none).
    trusted: []const u8 = "",
    enabled: bool = false,
    /// A JSON object: the configuration the plugin gets with each call.
    config: []const u8 = "{}",
};

pub const OpenError = private.OpenError;

/// Opens `path` after the owner checks; a missing file is made private first.
pub fn open_store(path: [:0]const u8, refusal: *store.Refusal) OpenError!sqlite.Db {
    return private.open_consent(.plugins, path, refusal);
}

/// The policy of plugin `id` for `root`; the default (no consent) when there is no row or the
/// row does not decode.
pub fn read(
    arena: Allocator,
    db: sqlite.Db,
    root: []const u8,
    id: []const u8,
) (sqlite.Error || Allocator.Error)!Policy {
    var statement = try db.prepare(
        "SELECT policy FROM plugin_policy WHERE project_root = ?1 AND plugin_id = ?2",
    );
    defer statement.finalize();
    try statement.bind_text(1, root);
    try statement.bind_text(2, id);
    if (!try statement.step()) return .{};
    return decode(arena, statement.column_text(0));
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
