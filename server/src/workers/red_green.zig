//! Evidence from the worker's recorded test runs, in report results and end notices.
const std = @import("std");
const store = @import("../store/store.zig");
const git_facts = @import("git_facts.zig");
const git = @import("risk_review.zig").git;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const SPACE = " \t\r\n\x0b\x0c";
const RECORDS_MAX = 200;
pub const RUN_MAX = 3;

pub const Verdict = enum { verified, not_red_at_base, not_green_at_head, could_not_run };
pub const Method = enum { history, base_run };
pub const Evidence = struct {
    @"test": []const u8,
    verdict: Verdict,
    how: Method,
    detail: []const u8,
};
pub const Report = struct { line: []const u8, evidence: []const Evidence };

pub const Named = struct {
    @"test": []const u8,
    package: []const u8,
};

pub const Names = union(enum) { tests: []const Named, why: []const u8 };

pub fn names(arena: Allocator, input: ?Value, max: u32) Allocator.Error!Names {
    var tests: std.ArrayList(Named) = .empty;
    switch (input orelse .null) {
        .null => {},
        .string => |s| if (named(.{ .string = s })) |test_name| {
            try tests.append(arena, test_name);
        },
        .array => |list| {
            if (list.items.len > max) return .{ .why = try arena.print(
                "report{{}}: red_green has {d} items; at most {d}.",
                .{ list.items.len, max },
            ) };
            for (list.items) |item| {
                if (item == .string and std.mem.trim(u8, item.string, SPACE).len == 0) continue;
                try tests.append(arena, named(item) orelse return .{ .why =
                    \\report{}: red_green holds test names, as red_green={"pkg.test_name"} (or {name="test", package="pkg"}).
                });
            }
        },
        .object => |object| if (object.count() > 0) {
            try tests.append(arena, named(.{ .object = object }) orelse return .{ .why =
                \\report{}: red_green holds test names, as red_green={"pkg.test_name"}.
            });
        },
        else => return .{ .why =
        \\report{}: red_green is a list of test names, as red_green={"pkg.test_name"}.
        },
    }
    return .{ .tests = tests.items };
}

fn string(input: ?Value) []const u8 {
    return switch (input orelse .null) {
        .string => |s| std.mem.trim(u8, s, SPACE),
        else => "",
    };
}

fn named(input: Value) ?Named {
    var test_name: []const u8 = "";
    var package: []const u8 = "";
    switch (input) {
        .string => test_name = string(input),
        .object => |object| {
            test_name = string(object.get("name"));
            if (test_name.len == 0) test_name = string(object.get("test"));
            package = string(object.get("package"));
        },
        else => return null,
    }
    if (test_name.len == 0) return null;
    if (package.len == 0) {
        const dot = std.mem.findLast(u8, test_name, ".") orelse 0;
        package = if (dot == 0) test_name else test_name[0..dot];
    }
    return .{ .@"test" = test_name, .package = package };
}

pub const Record = struct {
    kind: enum { tests, headless },
    items: []const []const u8,
    names: []const []const u8,
    state: []const u8 = "",
    ok: bool,
    exit: i64,
    passed: u32,
    failed: []const []const u8,
};

fn ensure(db: store.Db) store.OpenError!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.run_test, &refusal);
    try store.ensure(db, store.schema.in_place.run_test_run, &refusal);
}

pub fn save(db: store.Db, arena: Allocator, run: []const u8, at: i64, record: Record) !void {
    try ensure(db);
    var put = try db.prepare("INSERT INTO run_test (run, at, data) VALUES (?1, ?2, ?3)");
    defer put.finalize();
    try put.bind_text(1, run);
    try put.bind_int(2, at);
    try put.bind_text(3, try std.json.Stringify.valueAlloc(arena, record, .{}));
    _ = try put.step();
    var trim = try db.prepare("DELETE FROM run_test WHERE run = ?1 AND rowid NOT IN " ++
        "(SELECT rowid FROM run_test WHERE run = ?1 ORDER BY rowid DESC LIMIT ?2)");
    defer trim.finalize();
    try trim.bind_text(1, run);
    try trim.bind_int(2, RECORDS_MAX);
    _ = try trim.step();
}

pub fn read(db: store.Db, arena: Allocator, run: []const u8) ![]const Record {
    try ensure(db);
    var query = try db.prepare("SELECT data FROM (SELECT rowid, data FROM run_test " ++
        "WHERE run = ?1 ORDER BY rowid DESC LIMIT ?2) ORDER BY rowid");
    defer query.finalize();
    try query.bind_text(1, run);
    try query.bind_int(2, RECORDS_MAX);
    var records: std.ArrayList(Record) = .empty;
    while (try query.step()) {
        const record = std.json.parseFromSliceLeaky(Record, arena, query.column_text(0), .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        try records.append(arena, record);
    }
    return records.items;
}

pub fn tree_state(arena: Allocator, io: std.Io, cwd: []const u8) Allocator.Error![]const u8 {
    const head = (try git(arena, io, cwd, &.{ "rev-parse", "HEAD" })) orelse return "";
    const sha = std.mem.trim(u8, head, SPACE);
    const diff = (try git(arena, io, cwd, &.{ "diff", "HEAD" })) orelse "";
    const status = (try git(arena, io, cwd, &.{
        "status", "--porcelain", "--untracked-files=all",
    })) orelse "";
    if (std.mem.trim(u8, status, SPACE).len == 0) return sha;
    const hash = std.hash.Fnv1a_64.hash(diff) ^ (std.hash.Fnv1a_64.hash(status) *% 31);
    return arena.print("{s}+{x:0>16}", .{ sha, hash });
}

fn state_short(arena: Allocator, state: []const u8) Allocator.Error![]const u8 {
    const plus = std.mem.findScalar(u8, state, '+') orelse return git_facts.short(state);
    return arena.print("{s} (uncommitted edits)", .{git_facts.short(state[0..plus])});
}

pub fn failure_id(arena: Allocator, package: []const u8, name: []const u8) ![]const u8 {
    if (package.len == 0) return name;
    if (name.len > package.len and name[package.len] == '.' and
        std.mem.startsWith(u8, name, package)) return name;
    return arena.print("{s}.{s}", .{ package, name });
}

pub fn matches(id: []const u8, test_name: []const u8) bool {
    if (std.mem.eql(u8, id, test_name)) return true;
    const long, const short = if (id.len < test_name.len) .{ test_name, id } else .{ id, test_name };
    const prefix = long.len - short.len;
    return prefix > 0 and short.len > 0 and long[prefix - 1] == '.' and
        std.mem.endsWith(u8, long, short);
}

pub fn whole(test_name: Named) bool {
    return std.mem.eql(u8, test_name.@"test", test_name.package);
}

fn covered(record: Record, test_name: Named) bool {
    if (record.names.len > 0) {
        if (whole(test_name)) return false;
        for (record.names) |name| if (matches(name, test_name.@"test")) return true;
        return false;
    }
    if (record.items.len == 0) return true;
    for (record.items) |item| if (std.mem.eql(u8, item, test_name.package)) return true;
    return false;
}

fn red(record: Record, test_name: Named) bool {
    if (!covered(record, test_name)) return false;
    if (!whole(test_name)) {
        for (record.failed) |failed| if (matches(failed, test_name.@"test")) return true;
    }
    return !record.ok and (whole(test_name) or record.names.len > 0);
}

pub fn green(record: Record, test_name: Named) bool {
    return record.ok and covered(record, test_name);
}

pub const History = union(enum) { verified: []const u8, stale: []const u8, missing: []const u8 };

pub fn history(
    arena: Allocator,
    records: []const Record,
    test_name: Named,
    now: []const u8,
) Allocator.Error!History {
    var last_red: ?u32 = null;
    var pair: ?struct { red: u32, green: u32 } = null;
    for (records, 0..) |record, i| {
        if (red(record, test_name)) {
            last_red = @intCast(i);
            continue;
        }
        if (last_red) |index| {
            if (green(record, test_name) and !std.mem.eql(u8, record.state, records[index].state)) {
                pair = .{ .red = index, .green = @intCast(i) };
            }
        }
    }
    if (pair) |found| {
        const after = records[found.green].state;
        const detail = try arena.print("red at {s}, green at {s}", .{
            try state_short(arena, records[found.red].state), try state_short(arena, after),
        });
        if (now.len == 0 or after.len == 0) return .{
            .stale = try arena.print("{s}; no matching checkout recorded", .{detail}),
        };
        if (std.mem.eql(u8, after, now)) return .{ .verified = detail };
        return .{ .stale = try arena.print("{s}; the code changed since", .{detail}) };
    }
    return .{ .missing = if (last_red == null) "no red run recorded" else "a red run recorded, no green run after an edit" };
}

pub fn write_result_line(w: *std.Io.Writer, evidence: []const Evidence) std.Io.Writer.Error!void {
    if (evidence.len == 0) return;
    var counts: std.EnumArray(Verdict, u32) = .initFill(0);
    for (evidence) |item| counts.getPtr(item.verdict).* += 1;
    try w.writeAll(" · red_green: ");
    var first = true;
    for (std.enums.values(Verdict)) |verdict| {
        const count = counts.get(verdict);
        if (count == 0) continue;
        if (!first) try w.writeAll(", ");
        first = false;
        if (evidence.len > 1) try w.print("{d} ", .{count});
        try w.writeAll(@tagName(verdict));
    }
}

pub fn write_notice(w: *std.Io.Writer, report: Report) std.Io.Writer.Error!void {
    try w.print("Result: {s}", .{report.line});
    for (report.evidence) |item| {
        try w.print("\nRed-green: {s}: {t} ({t}", .{ item.@"test", item.verdict, item.how });
        if (item.detail.len > 0) try w.print(": {s}", .{item.detail});
        try w.writeByte(')');
    }
}
