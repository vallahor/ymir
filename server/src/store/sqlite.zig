//! The server store API and its minimum SQLite version.

const std = @import("std");
const binding = @import("sqlite");

pub const sleep_ms = binding.sleep_ms;
pub const Interrupt = binding.Interrupt;
pub const Db = binding.Db;
pub const Statement = binding.Statement;
pub const Error = binding.Error;
pub const ColumnType = binding.ColumnType;
pub const OpenMode = binding.OpenMode;
pub const SQL_BYTES_MAX = binding.SQL_BYTES_MAX;
pub const library_version = binding.library_version;

/// The oldest SQLite the server runs on, in the form of sqlite3_libversion_number (major *
/// 1000000 + minor * 1000 + patch): 3.51.0, the release that build.zig.zon pins. Linux and Windows
/// build that release in; macOS links the system library, which can be older.
pub const LIBRARY_VERSION_MIN: c_int = 3_051_000;
/// LIBRARY_VERSION_MIN as text, for the error that names it.
pub const LIBRARY_VERSION_MIN_TEXT = "3.51.0";

/// Whether a library of this version number is new enough for the stores.
pub fn version_supported(version_number: c_int) bool {
    return version_number >= LIBRARY_VERSION_MIN;
}

/// Whether the linked library is new enough: the server checks it at startup.
pub fn library_supported() bool {
    return version_supported(binding.library_version_number());
}

const testing = std.testing;

test "sqlite: the minimum version is 3.51.0 and the linked library meets it" {
    var buffer: [16]u8 = undefined;
    const min = LIBRARY_VERSION_MIN;
    const text = try std.mem.print(&buffer, "{d}.{d}.{d}", .{
        @divFloor(min, 1_000_000),
        @mod(@divFloor(min, 1_000), 1_000),
        @mod(min, 1_000),
    });
    try testing.expectEqualStrings(LIBRARY_VERSION_MIN_TEXT, text);
    try testing.expectEqualStrings("3.51.0", LIBRARY_VERSION_MIN_TEXT);
    try testing.expect(!version_supported(3_050_004));
    try testing.expect(!version_supported(3_043_002));
    try testing.expect(version_supported(3_051_000));
    try testing.expect(version_supported(3_052_001));
    try testing.expect(library_supported());
}

test "sqlite: insert and read back every column type" {
    var db = try Db.open(":memory:", .read_write_create);
    defer db.close();
    try db.exec("CREATE TABLE t (i INTEGER, f REAL, s TEXT, b BLOB, n TEXT)");

    var insert = try db.prepare("INSERT INTO t VALUES (?1, ?2, ?3, ?4, ?5)");
    defer insert.finalize();
    var text_buffer = "héllo".*;
    try insert.bind_int(1, -42);
    try insert.bind_float(2, 1.5);
    try insert.bind_text(3, &text_buffer);
    try insert.bind_blob(4, &.{ 0, 1, 2 });
    try insert.bind_null(5);
    // The bind copied the text: changing the buffer now must not change the row.
    text_buffer[0] = 'X';
    try testing.expect(!try insert.step());
    try testing.expectEqual(@as(i64, 1), db.changes());
    try testing.expectEqual(@as(i64, 1), db.last_insert_rowid());

    var select = try db.prepare("SELECT i, f, s, b, n FROM t");
    defer select.finalize();
    try testing.expect(try select.step());
    try testing.expectEqual(ColumnType.integer, select.column_type(0));
    try testing.expectEqual(@as(i64, -42), select.column_int(0));
    try testing.expectEqual(@as(f64, 1.5), select.column_float(1));
    try testing.expectEqualStrings("héllo", select.column_text(2));
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, select.column_blob(3));
    try testing.expectEqual(ColumnType.null, select.column_type(4));
    try testing.expectEqualStrings("", select.column_text(4));
    try testing.expect(!try select.step());
}

test "sqlite: reset runs a statement again with new bindings" {
    var db = try Db.open(":memory:", .read_write_create);
    defer db.close();
    try db.exec("CREATE TABLE t (v INTEGER)");
    var insert = try db.prepare("INSERT INTO t VALUES (?1)");
    defer insert.finalize();
    for (0..3) |v| {
        insert.reset();
        try insert.bind_int(1, @intCast(v));
        try testing.expect(!try insert.step());
    }
    var sum = try db.prepare("SELECT sum(v) FROM t");
    defer sum.finalize();
    try testing.expect(try sum.step());
    try testing.expectEqual(@as(i64, 3), sum.column_int(0));
}

test "sqlite: user_version round trip" {
    var db = try Db.open(":memory:", .read_write_create);
    defer db.close();
    try testing.expectEqual(@as(u32, 0), try db.user_version());
    try db.set_user_version(6);
    try testing.expectEqual(@as(u32, 6), try db.user_version());
}

test "sqlite: errors map to named errors with a message" {
    var db = try Db.open(":memory:", .read_write_create);
    defer db.close();
    try testing.expectError(error.Sqlite, db.exec("SELEC 1"));
    try testing.expect(std.mem.find(u8, db.error_message(), "syntax error") != null);
    try testing.expectError(error.Misuse, db.prepare("-- only a comment"));

    try db.exec("CREATE TABLE t (v INTEGER PRIMARY KEY)");
    try db.exec("INSERT INTO t VALUES (1)");
    var insert = try db.prepare("INSERT INTO t VALUES (1)");
    defer insert.finalize();
    try testing.expectError(error.Constraint, insert.step());
    try testing.expect(std.mem.find(u8, insert.error_message(), "UNIQUE") != null);
}

test "sqlite: read-only open of a missing file fails without creating it" {
    try testing.expectError(error.CantOpen, Db.open("/nonexistent-ymir-dir/x.db", .read_only));
}
