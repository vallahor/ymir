//! The reference test gate: every Zig test that a branch adds or changes names its reference
//! test, or says why there is none.
//!
//!   reference_tests BASE [REFERENCE_REPO]
//!
//! Run it from the repository root. It reads the added lines of `git diff BASE...HEAD` in the
//! .zig files under server/ and ui/, without server/vendor (third-party sources, not tests).
//! Each `test "..."` block that holds an added line needs, inside the block or in the 3 lines
//! above it, `reference: <path>:<line>` (the file at REV) or `no reference test: <text>`. With
//! REFERENCE_REPO (default DEFAULT_REPO when it exists) each reference must name a file at REV
//! that has the line (read only: git cat-file and git show). It prints one line per test without
//! a marker and per bad reference, then the ledger counts per docs/parity/ledger_*.tsv (status
//! column 6) and the totals.
//! Exit 1 when a test has no marker or a bad reference, 0 otherwise, 2 on a usage error.
const std = @import("std");
const common = @import("common.zig");
const Io = std.Io;

const REV = "a0301b53d";
const DEFAULT_REPO = "/Users/vallahor/projects/odin/ymir";
const ROOTS = [_][]const u8{ "server", "ui" };
const ABOVE_LINES = 3;
const FILES_MAX = 10000;
const LINES_MAX = 1000000;
const GIT_SECONDS_MAX = 60;
const LEDGER_DIR = "docs/parity";
/// The ledger statuses that are counted, in the order they print.
const Status = enum { verified, missing, differs, excluded, blocked };
const USAGE = "usage: reference_tests BASE [REFERENCE_REPO]\n";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    if (args.len < 2 or args.len > 3 or args[1].len == 0) {
        try output.print_err(USAGE, .{});
        return 2;
    }
    var repo: ?[]const u8 = if (args.len == 3) args[2] else null;
    if (repo == null and common.exists(io, .cwd(), DEFAULT_REPO)) repo = DEFAULT_REPO;
    return check(arena, io, output, .{ .base = args[1], .repo = repo });
}

pub const Options = struct {
    base: []const u8,
    /// The repository that holds REV; null: references are not checked.
    repo: ?[]const u8,
    rev: []const u8 = REV,
    /// The folder of the checked repository; null: the current folder.
    root: ?[]const u8 = null,
};

const Range = struct {
    first: u32,
    count: u32,
};

const Marker = union(enum) {
    none,
    skip,
    reference: struct { path: []const u8, line: u64 },
};

const Checker = struct {
    arena: std.mem.Allocator,
    io: Io,
    options: Options,
    /// The line count of each reference file at REV, read once; null when the file is absent.
    reference_counts: std.StringHashMapUnmanaged(?u64) = .empty,

    fn git(c: *Checker, argv: []const []const u8) !common.RunResult {
        const full = try c.arena.alloc([]const u8, argv.len + 1);
        full[0] = "git";
        @memcpy(full[1..], argv);
        return common.run(c.arena, c.io, full, .{
            .cwd = c.options.root,
            .timeout_seconds = GIT_SECONDS_MAX,
        });
    }

    fn reference_lines(c: *Checker, repo: []const u8, path: []const u8) !?u64 {
        if (c.reference_counts.get(path)) |count| return count;
        const spec = try c.arena.print("{s}:{s}", .{ c.options.rev, path });
        var count: ?u64 = null;
        const present = try c.git(&.{ "-C", repo, "cat-file", "-e", spec });
        if (present.exit != null and present.exit.? == 0) {
            const shown = try c.git(&.{ "-C", repo, "show", spec });
            if (shown.exit != null and shown.exit.? == 0) {
                const text = shown.stdout;
                var n: u64 = std.mem.countScalar(u8, text, '\n');
                if (text.len > 0 and text[text.len - 1] != '\n') n += 1;
                count = n;
            }
        }
        try c.reference_counts.put(c.arena, path, count);
        return count;
    }
};

fn check(arena: std.mem.Allocator, io: Io, output: common.Output, options: Options) !u8 {
    var c: Checker = .{ .arena = arena, .io = io, .options = options };
    const root: Io.Dir = if (options.root) |path|
        try Io.Dir.cwd().openDir(io, path, .{})
    else
        .cwd();
    defer if (options.root != null) root.close(io);

    // The added lines of each changed file (new side numbers), from a diff without context.
    const base_range = try arena.print("{s}...HEAD", .{options.base});
    var diff_argv: std.ArrayList([]const u8) = .empty;
    try diff_argv.appendSlice(arena, &.{ "diff", "--no-color", "--no-ext-diff", "-U0" });
    try diff_argv.append(arena, base_range);
    try diff_argv.append(arena, "--");
    try diff_argv.appendSlice(arena, &ROOTS);
    // Third-party sources hold no tests, and their headers make the diff large.
    try diff_argv.append(arena, ":(exclude)server/vendor");
    const diff = try c.git(diff_argv.items);
    if (diff.exit == null or diff.exit.? != 0) {
        try output.print_err("reference_tests: git diff {s}: {s}\n", .{ base_range, diff.stderr });
        return 2;
    }
    var added: std.StringArrayHashMapUnmanaged(std.ArrayList(Range)) = .empty;
    var file: ?[]const u8 = null;
    var it: common.LineIterator = .init(diff.stdout);
    var line_count: u32 = 0;
    while (it.next()) |line| : (line_count += 1) {
        if (line_count >= LINES_MAX) break;
        if (std.mem.startsWith(u8, line, "+++ b/") and line.len > "+++ b/".len) {
            const name = line["+++ b/".len..];
            file = if (std.mem.endsWith(u8, name, ".zig")) name else null;
            if (file) |f| {
                if (!added.contains(f)) {
                    if (added.count() >= FILES_MAX) {
                        const message = "reference_tests: more than {d} files\n";
                        try output.print_err(message, .{FILES_MAX});
                        return 2;
                    }
                    try added.put(arena, f, .empty);
                }
            }
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            file = null;
        } else if (file) |f| {
            if (hunk_range(line)) |range| try added.getPtr(f).?.append(arena, range);
        }
    }

    var unmarked: u32 = 0;
    var bad: u32 = 0;
    var checked: u32 = 0;
    for (added.keys(), added.values()) |name, ranges| {
        const shown = try c.git(&.{ "show", try arena.print("HEAD:{s}", .{name}) });
        if (shown.exit == null or shown.exit.? != 0) continue;
        var lines: std.ArrayList([]const u8) = .empty;
        var line_it: common.LineIterator = .init(shown.stdout);
        while (line_it.next()) |line| {
            if (lines.items.len >= LINES_MAX) break;
            try lines.append(arena, line);
        }
        const all = lines.items;
        // Line numbers count from 1, as in the diff.
        var i: usize = 1;
        while (i <= all.len) {
            const head = test_head(all[i - 1]) orelse {
                i += 1;
                continue;
            };
            var last = all.len;
            for (i + 1..all.len + 1) |j| {
                const l = all[j - 1];
                if (l.len == head.indent.len + 1 and l[l.len - 1] == '}' and
                    std.mem.startsWith(u8, l, head.indent))
                {
                    last = j;
                    break;
                }
            }
            if (touched(ranges.items, i, last)) {
                checked += 1;
                const where = try arena.print("{s}:{d}: test \"{s}\"", .{ name, i, head.title });
                const from = if (i > ABOVE_LINES) i - ABOVE_LINES else 1;
                switch (marker_of(all[from - 1 .. last])) {
                    .none => {
                        unmarked += 1;
                        try output.print("{s}: no reference line\n", .{where});
                    },
                    .skip => {},
                    .reference => |ref| if (options.repo) |repo| {
                        if (try c.reference_lines(repo, ref.path)) |count| {
                            if (ref.line < 1 or ref.line > count) {
                                bad += 1;
                                try output.print("{s}: bad reference {s}:{d}: " ++
                                    "the file has {d} lines\n", .{
                                    where, ref.path, ref.line, count,
                                });
                            }
                        } else {
                            bad += 1;
                            try output.print("{s}: bad reference {s}:{d}: no such file at {s}\n", .{
                                where, ref.path, ref.line, options.rev,
                            });
                        }
                    },
                }
            }
            i = last + 1;
        }
    }
    try output.print(
        "reference_tests: {d} changed tests, {d} without a reference line, {d} bad references{s}\n",
        .{
            checked,
            unmarked,
            bad,
            if (options.repo == null) " (no reference repo: references not checked)" else "",
        },
    );

    // The ledger counts per file and the totals.
    var totals: std.enums.EnumArray(Status, u32) = .initFill(0);
    const names: []const []const u8 = switch (try common.list_sorted(arena, io, root, LEDGER_DIR)) {
        .ok => |names| names,
        .failed => &.{},
    };
    for (names) |ledger| {
        if (!(std.mem.startsWith(u8, ledger, "ledger_") and
            std.mem.endsWith(u8, ledger, ".tsv") and ledger.len >= "ledger_.tsv".len)) continue;
        var counts: std.enums.EnumArray(Status, u32) = .initFill(0);
        const path = try common.join(arena, &.{ LEDGER_DIR, ledger });
        const text = try common.read_or_null(arena, io, root, path) orelse "";
        var rows: common.LineIterator = .init(text);
        var row_count: u32 = 0;
        while (rows.next()) |row| : (row_count += 1) {
            if (row_count >= LINES_MAX) break;
            if (row_count == 0) continue;
            var fields = std.mem.splitScalar(u8, row, '\t');
            var field_index: u32 = 0;
            while (fields.next()) |field| : (field_index += 1) {
                if (field_index != 5) continue;
                if (std.meta.stringToEnum(Status, field)) |status| {
                    counts.getPtr(status).* += 1;
                    totals.getPtr(status).* += 1;
                }
                break;
            }
        }
        try counts_line(output, path, counts);
    }
    try counts_line(output, "total", totals);
    return if (unmarked > 0 or bad > 0) 1 else 0;
}

fn counts_line(
    output: common.Output,
    label: []const u8,
    counts: std.enums.EnumArray(Status, u32),
) !void {
    try output.out.print("{s}: ", .{label});
    for (std.enums.values(Status), 0..) |status, i| {
        if (i > 0) try output.out.writeAll(", ");
        try output.out.print("{t} {d}", .{ status, counts.get(status) });
    }
    try output.print("\n", .{});
}

/// The new side of a "@@ -A,B +C,D @@" line: C and D (1 when absent), or null.
fn hunk_range(line: []const u8) ?Range {
    if (!std.mem.startsWith(u8, line, "@@ -")) return null;
    var i: usize = "@@ -".len;
    const old_start = i;
    while (i < line.len and (std.ascii.isDigit(line[i]) or line[i] == ',')) i += 1;
    if (i == old_start or !std.mem.startsWith(u8, line[i..], " +")) return null;
    i += 2;
    const first_start = i;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i == first_start) return null;
    const first = std.fmt.parseInt(u32, line[first_start..i], 10) catch return null;
    if (i < line.len and line[i] == ',') i += 1;
    const count_start = i;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (!std.mem.startsWith(u8, line[i..], " @@")) return null;
    const count = if (i == count_start)
        1
    else
        std.fmt.parseInt(u32, line[count_start..i], 10) catch return null;
    return .{ .first = first, .count = count };
}

fn touched(ranges: []const Range, first: usize, last: usize) bool {
    for (ranges) |range| {
        if (range.count == 0) continue;
        const end = @as(usize, range.first) + range.count - 1;
        if (range.first <= last and end >= first) return true;
    }
    return false;
}

const TestHead = struct {
    indent: []const u8,
    title: []const u8,
};

/// The indent and title of a `test "TITLE" {` line (spaces may follow the brace), or null.
fn test_head(line: []const u8) ?TestHead {
    var i: usize = 0;
    while (i < line.len and common.is_space(line[i])) i += 1;
    const indent = line[0..i];
    if (!std.mem.startsWith(u8, line[i..], "test \"")) return null;
    const title_start = i + "test \"".len;
    var k = title_start;
    while (std.mem.findPos(u8, line, k, "\" {")) |at| : (k = at + 1) {
        const rest = line[at + "\" {".len ..];
        if (all_space(rest)) return .{ .indent = indent, .title = line[title_start..at] };
    }
    return null;
}

fn all_space(text: []const u8) bool {
    for (text) |c| {
        if (!common.is_space(c)) return false;
    }
    return true;
}

/// The marker of a block's lines: none, skip (no reference test), or the reference path and line.
fn marker_of(lines: []const []const u8) Marker {
    for (lines) |line| {
        const ref = find_reference(line, true) orelse find_reference(line, false);
        if (ref != null and std.mem.find(u8, line, "no reference test:") == null) return ref.?;
        if (has_skip(line)) return .skip;
    }
    return .none;
}

/// "reference: [REV:]PATH:LINE" in a line, PATH without spaces and ":". With `with_rev` REV is
/// required (hex digits).
fn find_reference(line: []const u8, with_rev: bool) ?Marker {
    const key = "reference: ";
    var from: usize = 0;
    while (std.mem.findPos(u8, line, from, key)) |at| : (from = at + 1) {
        var i = at + key.len;
        if (with_rev) {
            const hex_start = i;
            while (i < line.len and std.ascii.isHex(line[i])) i += 1;
            if (i == hex_start or i >= line.len or line[i] != ':') continue;
            i += 1;
        }
        const path_start = i;
        while (i < line.len and line[i] != ':' and !common.is_space(line[i])) i += 1;
        if (i == path_start or i >= line.len or line[i] != ':') continue;
        const path = line[path_start..i];
        i += 1;
        const digits_start = i;
        while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
        if (i == digits_start) continue;
        const number = std.fmt.parseInt(u64, line[digits_start..i], 10) catch
            std.math.maxInt(u64);
        return .{ .reference = .{ .path = path, .line = number } };
    }
    return null;
}

/// "no reference test:" with text after it.
fn has_skip(line: []const u8) bool {
    const key = "no reference test:";
    var from: usize = 0;
    while (std.mem.findPos(u8, line, from, key)) |at| : (from = at + 1) {
        var i = at + key.len;
        while (i < line.len and line[i] == ' ') i += 1;
        if (i < line.len and !common.is_space(line[i])) return true;
    }
    return false;
}

// no reference test: build tool moved from tools/reference_tests_test.lua; proof:
// reference_tests-lua.txt vs reference_tests-zig.txt
test "reference_tests: a marked test passes, an unmarked test and a bad reference are listed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "work/server");
    try tmp.dir.createDirPath(io, "reference/src/agent_core");
    const work = try common.join(arena, &.{ top, "work" });
    const reference = try common.join(arena, &.{ top, "reference" });

    // The reference repository: the cited file has 20 lines at its one commit.
    var odin: std.ArrayList(u8) = .empty;
    for (0..20) |n| try odin.print(arena, "line {d}\n", .{n + 1});
    try tmp.dir.writeFile(io, .{
        .sub_path = "reference/src/agent_core/prompt_test.odin",
        .data = odin.items,
    });
    try test_git(arena, io, reference, &.{ "init", "-q", "--template=" });
    try test_git(arena, io, reference, &.{ "add", "-A" });
    try test_git(arena, io, reference, &.{ "commit", "-q", "-m", "reference" });
    const rev_run = try common.run(arena, io, &.{ "git", "rev-parse", "HEAD" }, .{
        .cwd = reference,
        .timeout_seconds = 30,
    });
    try std.testing.expect(rev_run.ok());
    const rev = std.mem.trimEnd(u8, rev_run.stdout, "\n");

    try tmp.dir.writeFile(io, .{
        .sub_path = "work/server/a.zig",
        .data = "const std = @import(\"std\");\n",
    });
    try test_git(arena, io, work, &.{ "init", "-q", "--template=" });
    try test_git(arena, io, work, &.{ "add", "-A" });
    try test_git(arena, io, work, &.{ "commit", "-q", "-m", "base" });
    try test_git(arena, io, work, &.{ "tag", "base" });
    const zig_text =
        \\const std = @import("std");
        \\
        \\// reference: src/agent_core/prompt_test.odin:13
        \\test "marked" {
        \\    try std.testing.expect(true);
        \\}
        \\
        \\test "unmarked" {
        \\    try std.testing.expect(true);
        \\}
        \\
        \\test "bad reference" {
        \\    // reference: src/agent_core/prompt_test.odin:999999
        \\    try std.testing.expect(true);
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "work/server/a.zig", .data = zig_text });
    try test_git(arena, io, work, &.{ "add", "-A" });
    try test_git(arena, io, work, &.{ "commit", "-q", "-m", "tests" });

    var out: Io.Writer.Allocating = .init(arena);
    var err: Io.Writer.Allocating = .init(arena);
    const exit = try check(arena, io, .{ .out = &out.writer, .err = &err.writer }, .{
        .base = "base",
        .repo = reference,
        .rev = rev,
        .root = work,
    });
    const text = out.written();
    try std.testing.expectEqual(1, exit);
    // a test with a valid reference line passes
    try std.testing.expect(std.mem.find(u8, text, "test \"marked\"") == null);
    // a test without a marker is listed
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "server/a.zig:8: test \"unmarked\": no reference line",
    ) != null);
    // a reference past the end of the file is listed
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "server/a.zig:12: test \"bad reference\": bad reference " ++
            "src/agent_core/prompt_test.odin:999999: the file has ",
    ) != null);
}

fn test_git(arena: std.mem.Allocator, io: Io, cwd: []const u8, argv: []const []const u8) !void {
    const prefix = [_][]const u8{
        "git",                  "-c", "user.name=t", "-c", "user.email=t@t", "-c",
        "commit.gpgsign=false",
    };
    const full = try std.mem.concat(arena, []const u8, &.{ &prefix, argv });
    const r = try common.run(arena, io, full, .{ .cwd = cwd, .timeout_seconds = 30 });
    if (!r.ok()) {
        std.debug.print("git {s}: {s}\n", .{ argv[0], r.stderr });
        return error.GitFailed;
    }
}
