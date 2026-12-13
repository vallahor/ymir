//! Evidence from the subagent's recorded test runs, in report results and end notices.
const std = @import("std");
const store = @import("../store/store.zig");
const git_facts = @import("git_facts.zig");
const git = @import("git_exec.zig").git;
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
    explicit_package: bool = false,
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
    const explicit_package = package.len > 0;
    if (package.len == 0) {
        const dot = std.mem.findLast(u8, test_name, ".") orelse 0;
        package = if (dot == 0) test_name else test_name[0..dot];
    }
    return .{ .@"test" = test_name, .package = package, .explicit_package = explicit_package };
}

pub const Kind = enum { tests, headless, check, fmt, step };

pub const Record = struct {
    kind: Kind,
    cmd: []const u8 = "",
    items: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
    state: []const u8 = "",
    ok: bool,
    exit: i64,
    passed: u32 = 0,
    failed: []const []const u8 = &.{},
    /// False for steps skipped after an earlier step failed (`not_run`).
    ran: bool = true,
    /// True when recorded by `steps{}` so `done{}` verifies checks strictly.
    from_steps: bool = false,
    /// Path to the captured check/test log file; empty when none.
    log: []const u8 = "",
};

pub const RecordedCheck = struct {
    kind: Kind,
    cmd: []const u8,
    exit: i64,
    ok: bool,
    ran: bool = true,
    state: []const u8 = "",
};

pub const RecordedChecks = struct {
    ran: []const RecordedCheck = &.{},
    not_run: []const RecordedCheck = &.{},
    has_steps: bool = false,

    pub fn matches_ran(self: RecordedChecks, cmd: []const u8, exit: i64) bool {
        for (self.ran) |item| {
            if (std.mem.eql(u8, item.cmd, cmd) and item.exit == exit) return true;
        }
        return false;
    }

    pub fn find_ran(self: RecordedChecks, cmd: []const u8) ?RecordedCheck {
        for (self.ran) |item| {
            if (std.mem.eql(u8, item.cmd, cmd)) return item;
        }
        return null;
    }

    pub fn find_not_run(self: RecordedChecks, cmd: []const u8) ?RecordedCheck {
        for (self.not_run) |item| {
            if (std.mem.eql(u8, item.cmd, cmd)) return item;
        }
        return null;
    }
};

fn same_check_slot(a: RecordedCheck, b_kind: Kind, b_cmd: []const u8, from_steps: bool) bool {
    if (std.mem.eql(u8, a.cmd, b_cmd)) return true;
    if (from_steps and (b_kind == .check or b_kind == .fmt) and a.kind == b_kind) return true;
    return false;
}

fn remove_matching(
    list: *std.ArrayList(RecordedCheck),
    kind: Kind,
    cmd: []const u8,
    from_steps: bool,
) void {
    var i: usize = 0;
    while (i < list.items.len) {
        if (same_check_slot(list.items[i], kind, cmd, from_steps)) {
            _ = list.orderedRemove(i);
        } else {
            i += 1;
        }
    }
}

pub fn record_cmd(arena: Allocator, record: Record) Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, record.cmd, SPACE);
    if (trimmed.len > 0) return trimmed;
    if (record.kind != .tests and record.kind != .headless) return "";
    if (record.items.len == 0) return @tagName(record.kind);
    return arena.print("{s} {s}", .{
        @tagName(record.kind),
        try std.mem.join(arena, " ", record.items),
    });
}

/// Latest recorded check executions from chronological `records`, separating ran steps from
/// skipped (`not_run`) steps that have not subsequently run.
pub fn recorded_checks(arena: Allocator, records: []const Record) Allocator.Error!RecordedChecks {
    var ran: std.ArrayList(RecordedCheck) = .empty;
    var not_run: std.ArrayList(RecordedCheck) = .empty;
    var has_steps = false;
    for (records) |record| {
        if (record.from_steps) has_steps = true;
        const cmd = try record_cmd(arena, record);
        if (cmd.len == 0) continue;
        const entry: RecordedCheck = .{
            .kind = record.kind,
            .cmd = cmd,
            .exit = record.exit,
            .ok = record.ok,
            .ran = record.ran,
            .state = record.state,
        };
        if (record.ran) {
            remove_matching(&not_run, record.kind, cmd, record.from_steps);
            remove_matching(&ran, record.kind, cmd, record.from_steps);
            try ran.append(arena, entry);
        } else {
            remove_matching(&ran, record.kind, cmd, record.from_steps);
            remove_matching(&not_run, record.kind, cmd, record.from_steps);
            try not_run.append(arena, entry);
        }
    }
    return .{
        .ran = ran.items,
        .not_run = not_run.items,
        .has_steps = has_steps,
    };
}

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
    return read_since(db, arena, run, 0, 0);
}

pub fn read_since(
    db: store.Db,
    arena: Allocator,
    run: []const u8,
    after_rowid: i64,
    since_ms: i64,
) ![]const Record {
    try ensure(db);
    var query = try db.prepare("SELECT data FROM (SELECT rowid, data FROM run_test " ++
        "WHERE run = ?1 AND rowid > ?2 AND at >= ?3 ORDER BY rowid DESC LIMIT ?4) ORDER BY rowid");
    defer query.finalize();
    try query.bind_text(1, run);
    try query.bind_int(2, after_rowid);
    try query.bind_int(3, since_ms);
    try query.bind_int(4, RECORDS_MAX);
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
    if (cwd.len == 0) return "";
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
    if (!record.ran) return false;
    switch (record.kind) {
        .tests, .headless => {},
        .check, .fmt, .step => return false,
    }
    if (record.names.len > 0) {
        if (whole(test_name)) {
            // A bare test name (e.g. Zig test without a dot) matches an exact recorded filter,
            // while a package name ("pkg") does not match a single test ("pkg.one").
            for (record.names) |name| if (std.mem.eql(u8, name, test_name.@"test")) return true;
            return false;
        }
        for (record.names) |name| if (matches(name, test_name.@"test")) return true;
        return false;
    }
    if (record.items.len == 0) return true;
    for (record.items) |item| if (std.mem.eql(u8, item, test_name.package)) return true;
    return false;
}

fn red(record: Record, test_name: Named) bool {
    if (!covered(record, test_name)) return false;
    for (record.failed) |failed| if (matches(failed, test_name.@"test")) return true;
    return !record.ok and (whole(test_name) or record.names.len > 0);
}

pub fn green(record: Record, test_name: Named) bool {
    return record.ok and covered(record, test_name);
}

/// True when `records` holds a passing run at `now` that explicitly filtered `test_name`
/// and executed at least one test (`passed > 0`).
pub fn has_explicit_green_at(
    records: []const Record,
    test_name: Named,
    now: []const u8,
) bool {
    if (now.len == 0) return false;
    for (records) |record| {
        if (record.names.len == 0 or record.passed == 0) continue;
        if (!std.mem.eql(u8, record.state, now)) continue;
        if (green(record, test_name)) return true;
    }
    return false;
}

/// Returns the single package argument from the most recent recorded `.tests` run that
/// explicitly filtered `test_name` (for example `tests{packages={"test_app"}, names={"..."}}`).
pub fn recorded_package(records: []const Record, test_name: Named) ?[]const u8 {
    var i = records.len;
    while (i > 0) {
        i -= 1;
        const record = records[i];
        if (!record.ran or record.kind != .tests) continue;
        if (record.names.len == 0 or record.items.len != 1) continue;
        if (covered(record, test_name)) return record.items[0];
    }
    return null;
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

fn append_unique_named(
    arena: Allocator,
    list: *std.ArrayList(Named),
    raw: []const u8,
    max: u32,
) Allocator.Error!void {
    if (list.items.len >= max) return;
    const trimmed = std.mem.trim(u8, raw, SPACE);
    if (trimmed.len == 0) return;
    if (std.mem.eql(u8, trimmed, "build") or std.mem.eql(u8, trimmed, "tests")) return;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing.@"test", trimmed)) return;
    }
    if (named(.{ .string = trimmed })) |cand| try list.append(arena, cand);
}

/// Discovers tests with a verified red-before-fix, green-at-HEAD transition in `records`.
pub fn inferred_tests(
    arena: Allocator,
    records: []const Record,
    now: []const u8,
    max: u32,
) Allocator.Error![]const Named {
    if (now.len == 0 or records.len == 0) return &.{};
    var candidates: std.ArrayList(Named) = .empty;
    for (records) |record| {
        if (!record.ran or record.ok) continue;
        switch (record.kind) {
            .tests, .headless => {},
            .check, .fmt, .step => continue,
        }
        if (record.state.len == 0 or std.mem.eql(u8, record.state, now)) continue;
        for (record.failed) |id| try append_unique_named(arena, &candidates, id, max * 4);
        if (record.failed.len == 0) {
            for (record.names) |id| try append_unique_named(arena, &candidates, id, max * 4);
        }
    }
    var verified_list: std.ArrayList(Named) = .empty;
    for (candidates.items) |cand| {
        if (verified_list.items.len >= max) break;
        switch (try history(arena, records, cand, now)) {
            .verified => try verified_list.append(arena, cand),
            .stale, .missing => {},
        }
    }
    return verified_list.items;
}

fn accept_covered(accept_item: []const u8, ran: []const RecordedCheck) bool {
    const trimmed = std.mem.trim(u8, accept_item, SPACE);
    if (trimmed.len == 0) return true;
    for (ran) |item| {
        if (!item.ok or item.exit != 0) continue;
        if (std.mem.eql(u8, std.mem.trim(u8, item.cmd, SPACE), trimmed)) return true;
        if (item.kind == .check and
            (std.mem.eql(u8, trimmed, "check") or std.mem.eql(u8, trimmed, "zig build check")))
        {
            return true;
        }
        var all_tokens = true;
        var token_count: u32 = 0;
        var toks = std.mem.tokenizeAny(u8, trimmed, SPACE);
        while (toks.next()) |tok| {
            token_count += 1;
            if (std.mem.find(u8, item.cmd, tok) == null) {
                all_tokens = false;
                break;
            }
        }
        if (token_count > 0 and all_tokens) return true;
    }
    return false;
}

/// Computes `not_checked` from skipped steps (`recorded.not_run`) and named `accept_items` that
/// have no passing record in `recorded.ran`.
pub fn derive_not_checked(
    arena: Allocator,
    accept_items: []const []const u8,
    recorded: RecordedChecks,
    max: u32,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (recorded.not_run) |item| {
        if (out.items.len >= max) break;
        const trimmed = std.mem.trim(u8, item.cmd, SPACE);
        if (trimmed.len == 0) continue;
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, trimmed)) {
                dup = true;
                break;
            }
        }
        if (!dup) try out.append(arena, trimmed);
    }
    for (accept_items) |raw| {
        if (out.items.len >= max) break;
        const trimmed = std.mem.trim(u8, raw, SPACE);
        if (trimmed.len == 0 or accept_covered(trimmed, recorded.ran)) continue;
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, trimmed)) {
                dup = true;
                break;
            }
        }
        if (!dup) try out.append(arena, trimmed);
    }
    return out.items;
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

test "red green: recorded_checks keeps latest executions and excludes non-test steps from history" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const records_fail = [_]Record{
        .{
            .kind = .check,
            .cmd = "zig build check",
            .ok = true,
            .exit = 0,
            .state = "s1",
            .from_steps = true,
        },
        .{
            .kind = .fmt,
            .cmd = "zig fmt --check a.zig",
            .ok = false,
            .exit = 1,
            .state = "s1",
            .from_steps = true,
        },
        .{
            .kind = .tests,
            .cmd = "zig build test -Dfilter=one",
            .ok = false,
            .exit = -1,
            .state = "s1",
            .ran = false,
            .from_steps = true,
        },
    };
    const r1 = try recorded_checks(arena, &records_fail);
    try testing.expect(r1.has_steps);
    try testing.expectEqual(@as(usize, 2), r1.ran.len);
    try testing.expectEqual(@as(usize, 1), r1.not_run.len);
    try testing.expect(r1.matches_ran("zig build check", 0));
    try testing.expect(r1.matches_ran("zig fmt --check a.zig", 1));
    try testing.expect(!r1.matches_ran("zig fmt --check a.zig", 0));
    try testing.expect(!r1.matches_ran("zig build test -Dfilter=one", 0));
    try testing.expect(r1.find_not_run("zig build test -Dfilter=one") != null);

    // Non-test / not_run records do not count as red or green test history.
    const hist = try history(arena, &records_fail, .{ .@"test" = "pk.one", .package = "pk" }, "s1");
    try testing.expect(hist == .missing);

    // After fix and re-run, newer fmt and tests supersede earlier failed/not_run entries.
    const records_pass = records_fail ++ [_]Record{
        .{
            .kind = .check,
            .cmd = "zig build check",
            .ok = true,
            .exit = 0,
            .state = "s2",
            .from_steps = true,
        },
        .{
            .kind = .fmt,
            .cmd = "zig fmt --check a.zig b.zig",
            .ok = true,
            .exit = 0,
            .state = "s2",
            .from_steps = true,
        },
        .{
            .kind = .tests,
            .cmd = "zig build test -Dfilter=one",
            .ok = true,
            .exit = 0,
            .state = "s2",
            .passed = 1,
            .from_steps = true,
        },
    };
    const r2 = try recorded_checks(arena, &records_pass);
    try testing.expectEqual(@as(usize, 3), r2.ran.len);
    try testing.expectEqual(@as(usize, 0), r2.not_run.len);
    try testing.expect(r2.matches_ran("zig build check", 0));
    try testing.expect(r2.matches_ran("zig fmt --check a.zig b.zig", 0));
    try testing.expect(r2.matches_ran("zig build test -Dfilter=one", 0));
}

test "red green: bare Zig test name recorded red then green verifies in history" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = switch (try names(arena, .{ .string = "done: signature and contract" }, 8)) {
        .tests => |t| t[0],
        .why => return error.BadName,
    };
    const records = [_]Record{
        .{
            .kind = .tests,
            .cmd = "zig build test_server -Dui=none '-Dfilter=done: signature and contract'",
            .names = &.{"done: signature and contract"},
            .state = "base1234",
            .ok = false,
            .exit = 1,
            .failed = &.{"codemode.helpers_test.done: signature and contract"},
        },
        .{
            .kind = .tests,
            .cmd = "zig build test_server -Dui=none '-Dfilter=done: signature and contract'",
            .names = &.{"done: signature and contract"},
            .state = "head5678",
            .ok = true,
            .exit = 0,
            .passed = 1,
        },
    };
    const h = try history(arena, &records, parsed, "head5678");
    try testing.expectEqual(std.meta.Tag(History).verified, std.meta.activeTag(h));
}

test "red green: inferred_tests and derive_not_checked cover red->green and accept" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const records = [_]Record{
        .{
            .kind = .tests,
            .cmd = "zig build test_server -Dui=none '-Dfilter=parser handles empty'",
            .names = &.{"parser handles empty"},
            .state = "base1111",
            .ok = false,
            .exit = 1,
            .failed = &.{"parser.parser handles empty"},
        },
        .{
            .kind = .check,
            .cmd = "zig build check -Dui=none",
            .state = "head2222",
            .ok = true,
            .exit = 0,
        },
        .{
            .kind = .tests,
            .cmd = "zig build test_server -Dui=none '-Dfilter=parser handles empty'",
            .names = &.{"parser handles empty"},
            .state = "head2222",
            .ok = true,
            .exit = 0,
            .passed = 1,
        },
    };
    const inferred = try inferred_tests(arena, &records, "head2222", 8);
    try testing.expectEqual(@as(usize, 1), inferred.len);
    try testing.expectEqualStrings("parser.parser handles empty", inferred[0].@"test");

    const rec = try recorded_checks(arena, &records);
    const nc = try derive_not_checked(
        arena,
        &.{ "zig build check", "zig build gui_test" },
        rec,
        8,
    );
    try testing.expectEqual(@as(usize, 1), nc.len);
    try testing.expectEqualStrings("zig build gui_test", nc[0]);
}

test "red green: has_explicit_green_at requires filtered passing run at HEAD and recorded_package resolves step" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = switch (try names(arena, .{ .string = "app: restores focus" }, 8)) {
        .tests => |t| t[0],
        .why => return error.BadName,
    };

    // Unfiltered passing run must not count as explicit proof for a newly-added test name.
    const unfiltered = [_]Record{.{
        .kind = .tests,
        .cmd = "zig build test_server -Dui=none",
        .state = "head9999",
        .ok = true,
        .exit = 0,
        .passed = 42,
    }};
    try testing.expect(!has_explicit_green_at(&unfiltered, parsed, "head9999"));
    try testing.expectEqual(@as(?[]const u8, null), recorded_package(&unfiltered, parsed));

    // Zero-test filtered run must not count as green.
    const zero_passed = [_]Record{.{
        .kind = .tests,
        .items = &.{"test_app"},
        .names = &.{"app: restores focus"},
        .state = "head9999",
        .ok = true,
        .exit = 0,
        .passed = 0,
    }};
    try testing.expect(!has_explicit_green_at(&zero_passed, parsed, "head9999"));

    // Filtered run at HEAD with passed > 0 counts and supplies its package step.
    const explicit = [_]Record{.{
        .kind = .tests,
        .items = &.{"test_app"},
        .names = &.{"app: restores focus"},
        .state = "head9999",
        .ok = true,
        .exit = 0,
        .passed = 1,
    }};
    try testing.expect(has_explicit_green_at(&explicit, parsed, "head9999"));
    try testing.expect(!has_explicit_green_at(&explicit, parsed, "other111"));
    try testing.expectEqualStrings("test_app", recorded_package(&explicit, parsed).?);
}
