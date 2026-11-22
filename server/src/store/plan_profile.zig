//! project.db `plan_profile`: a plan's token profile at its end, one row per plan. A later
//! save of the same plan replaces the row. The table is made on the first save, so a read of
//! a file without it finds nothing and makes nothing.

const std = @import("std");
const assert = std.debug.assert;
const sqlite = @import("sqlite.zig");
const store = @import("store.zig");
const schema = @import("schema.zig");

const Db = sqlite.Db;
pub const Error = store.OpenError || std.mem.Allocator.Error;

/// The most rows `list` reads.
pub const ROWS_MAX: u32 = 1024;

pub const Row = struct {
    /// The plan's id as text.
    plan: []const u8,
    ended_ms: i64,
    /// The version of the JSON in `data`.
    schema: u32,
    data: []const u8,
};

const UPSERT =
    \\INSERT INTO plan_profile (plan, ended, schema, data) VALUES (?1, ?2, ?3, ?4)
    \\ ON CONFLICT(plan) DO UPDATE SET ended = excluded.ended, schema = excluded.schema, data = excluded.data
;

/// Saves the row of `row.plan`, or replaces it. A read-only connection gives `ReadOnly`.
pub fn put(db: Db, row: Row) store.OpenError!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.plan_profile, &refusal);
    var statement = try db.prepare(UPSERT);
    defer statement.finalize();
    try statement.bind_text(1, row.plan);
    try statement.bind_int(2, row.ended_ms);
    try statement.bind_int(3, row.schema);
    try statement.bind_text(4, row.data);
    const has_row = try statement.step();
    assert(!has_row);
}

/// The row of `plan`, its texts in `arena`; null when there is none or no table yet.
pub fn get(db: Db, arena: std.mem.Allocator, plan: []const u8) Error!?Row {
    if (!try has_table(db)) return null;
    var statement = try db.prepare(
        "SELECT plan, ended, schema, data FROM plan_profile WHERE plan = ?1",
    );
    defer statement.finalize();
    try statement.bind_text(1, plan);
    if (!try statement.step()) return null;
    return try row_of(&statement, arena);
}

/// Every row, the last ended first, at most `ROWS_MAX`; empty when there is no table yet.
pub fn list(db: Db, arena: std.mem.Allocator) Error![]Row {
    if (!try has_table(db)) return &.{};
    var statement = try db.prepare(
        "SELECT plan, ended, schema, data FROM plan_profile " ++
            "ORDER BY ended DESC, plan DESC LIMIT ?1",
    );
    defer statement.finalize();
    try statement.bind_int(1, ROWS_MAX);
    var rows: std.ArrayList(Row) = .empty;
    while (rows.items.len < ROWS_MAX and try statement.step()) {
        try rows.append(arena, try row_of(&statement, arena));
    }
    return rows.items;
}

fn has_table(db: Db) sqlite.Error!bool {
    var statement = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'plan_profile'",
    );
    defer statement.finalize();
    return statement.step();
}

fn row_of(statement: *sqlite.Statement, arena: std.mem.Allocator) Error!Row {
    return .{
        .plan = try arena.dupe(u8, statement.column_text(0)),
        .ended_ms = statement.column_int(1),
        .schema = std.math.cast(u32, statement.column_int(2)) orelse return error.Mismatch,
        .data = try arena.dupe(u8, statement.column_text(3)),
    };
}

const testing = std.testing;

test "plan profile: a saved row reads back read-only, a read-only save is refused, and a later save replaces it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(
        &buffer,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var refusal: store.Refusal = .{};
    {
        var db = try store.open(.project, path, .read_write, &refusal);
        defer db.close();
        // No table yet: nothing found and nothing made.
        try testing.expectEqual(null, try get(db, arena, "2"));
        try testing.expectEqual(0, (try list(db, arena)).len);
        try testing.expect(!try has_table(db));
        try put(db, .{ .plan = "2", .ended_ms = 100, .schema = 1, .data = "{\"old\":1}" });
    }
    {
        var db = try store.open(.project, path, .read_only, &refusal);
        defer db.close();
        const row = (try get(db, arena, "2")).?;
        try testing.expectEqualStrings("2", row.plan);
        try testing.expectEqual(100, row.ended_ms);
        try testing.expectEqualStrings("{\"old\":1}", row.data);
        try testing.expectError(
            error.ReadOnly,
            put(db, .{ .plan = "3", .ended_ms = 1, .schema = 1, .data = "{}" }),
        );
    }
    var db = try store.open(.project, path, .read_write, &refusal);
    defer db.close();
    try testing.expectEqual(1, (try list(db, arena)).len);
    try put(db, .{ .plan = "2", .ended_ms = 200, .schema = 1, .data = "{\"new\":1}" });
    const row = (try get(db, arena, "2")).?;
    try testing.expectEqual(200, row.ended_ms);
    try testing.expectEqual(1, row.schema);
    try testing.expectEqualStrings("{\"new\":1}", row.data);
    try put(db, .{ .plan = "10", .ended_ms = 300, .schema = 1, .data = "{}" });
    const rows = try list(db, arena);
    try testing.expectEqual(2, rows.len);
    try testing.expectEqualStrings("10", rows[0].plan);
    try testing.expectEqualStrings("2", rows[1].plan);
}
