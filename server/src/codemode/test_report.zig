//! The report of a test or headless run, read from the runner's output: the counts and the
//! failures. The parsers read what the tools already print; a runner's `format` in checks.json
//! picks one, and an unknown format reads as `lines`.
//!
//! lines: `path:line[:col]: message` diagnostics (errors and issues, not warnings or notes),
//! `FAIL name ...` lines, and the last count line (`3 passed; 1 failed`) for the counts.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const outcome = @import("../harness/outcome.zig");
const model_text = @import("../harness/model_text.zig");
const checks_config = @import("checks_config.zig");

/// The failures a report keeps; the counts still count the others.
pub const FAILURES_MAX: u32 = 10_000;
/// The failures the text and the result table show.
pub const FAILURES_SHOWN_MAX: u32 = 30;
/// The bytes of a failure's message in the text.
pub const MESSAGE_MAX: u32 = 300;
/// The failure name of a run whose test name filter matched no test.
pub const NO_MATCH = "no test matched";

pub const Failure = struct {
    name: []const u8,
    pkg: []const u8 = "",
    path: []const u8 = "",
    line: u32 = 0,
    message: []const u8 = "",
    log_excerpt: []const u8 = "",
};

pub const Report = struct {
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    timed_out: bool = false,
    /// Why the run did not run to its own end, with its command and last lines; "": it did.
    not_ran: []const u8 = "",
    failures: []const Failure = &.{},
};

/// The parsers of this server, by the `format` name of a runner.
pub const Format = enum { lines };

/// The format names, for the text of a call without a runner.
pub const FORMAT_NAMES = blk: {
    var text: []const u8 = "";
    for (std.meta.fieldNames(Format), 0..) |name, i| text = text ++ (if (i > 0) ", " else "") ++ name;
    break :blk text;
};

pub const Kind = checks_config.Kind;

/// The cause of a run that ended with no exit because its time limit passed.
pub const TIMED_OUT = "timed out (the run's time limit passed)";
/// The cause of a run that ended with no exit for another reason.
pub const INTERRUPTED = "interrupted (cancelled by the user or a steer, or the run ended before its exit was written)";
/// The output bytes a failure with no test result keeps.
pub const TAIL_BYTES_MAX: u32 = 1500;
/// The bytes of the output line a failure with no test result quotes.
const QUOTE_BYTES_MAX: u32 = 300;

/// The report of a run that failed and printed no result a parser knows: one failure named
/// after the kind, with the exit (`exit_code` -1: none) and the output's first line. A run
/// that did not run to its own end (`cause`, or a not-started or killed exit) also gets
/// `not_ran`: why, its command and its last lines.
pub fn without_result(arena: Allocator, report: Report, kind: Kind, exit_code: i64, cause_given: []const u8, command: []const u8, output: []const u8) Allocator.Error!Report {
    assert(exit_code != 0);
    const tail = output[output.len -| TAIL_BYTES_MAX..];
    var message: std.ArrayList(u8) = .empty;
    if (exit_code < 0) try message.appendSlice(arena, "no exit (timeout or cancel)") else try message.print(arena, "exit {d}", .{exit_code});
    var lines = std.mem.splitScalar(u8, tail, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0) continue;
        try message.print(arena, ", no test result: {s}", .{t[0..@min(t.len, QUOTE_BYTES_MAX)]});
        break;
    }
    var cause = cause_given;
    if (cause.len == 0 and exit_code > 0) {
        if (try outcome.exit_cause(arena, @intCast(@min(exit_code, std.math.maxInt(u32))), output)) |found| cause = found.report;
    }
    var result = report;
    if (cause.len > 0) {
        var not_ran: std.ArrayList(u8) = .empty;
        try not_ran.appendSlice(arena, cause);
        if (command.len > 0) try not_ran.print(arena, "\ncommand: {s}", .{command});
        const trimmed = std.mem.trim(u8, output, " \t\r\n");
        if (trimmed.len > 0) {
            try not_ran.appendSlice(arena, "\nlast output:");
            var all: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, trimmed, '\n');
            while (it.next()) |line| try all.append(arena, line);
            for (all.items[all.items.len -| outcome.NOT_RAN_LINES..]) |line| try not_ran.print(arena, "\n  {s}", .{line});
        }
        result.not_ran = not_ran.items;
        message.clearRetainingCapacity();
        try message.print(arena, "did not run: {s}", .{cause});
    }
    const failures = try arena.alloc(Failure, 1);
    failures[0] = .{ .name = @tagName(kind), .message = message.items, .log_excerpt = tail };
    result.failures = failures;
    result.failed = 1;
    return result;
}

/// The parser of a format name; an unknown name reads as lines.
pub fn format_of(name: []const u8) Format {
    return std.meta.stringToEnum(Format, name) orelse .lines;
}

pub fn parse(arena: Allocator, format: Format, text: []const u8) Allocator.Error!Report {
    return switch (format) {
        .lines => parse_lines(arena, text),
    };
}

pub const Severity = enum { @"error", warning, note, issue };

pub const Diagnostic = struct {
    path: []const u8,
    line: u32,
    col: u32,
    severity: Severity,
    message: []const u8,
};

pub fn parse_lines(arena: Allocator, text: []const u8) Allocator.Error!Report {
    var failures: std.ArrayList(Failure) = .empty;
    var failed: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const failure = failure_of(line) orelse continue;
        failed +|= 1;
        if (failures.items.len < FAILURES_MAX) try failures.append(arena, failure);
    }
    var report: Report = .{ .failed = failed, .failures = failures.items };
    if (outcome.Parser.words.parse(text)) |counts| {
        report.passed = counts.passed;
        report.failed = @max(counts.failed, failed);
        report.skipped = counts.skipped;
    }
    return report;
}

/// The failure one output line names: a diagnostic that is an error or an issue, or a
/// `FAIL name` line; null: none.
fn failure_of(line: []const u8) ?Failure {
    if (parse_line(line)) |d| {
        return switch (d.severity) {
            .note, .warning => null,
            .@"error", .issue => .{ .name = d.path, .path = d.path, .line = d.line, .message = d.message, .log_excerpt = line },
        };
    }
    return fail_line(line);
}

/// `FAIL name rest`, `FAIL: name rest` or `--- FAIL: name rest`: the name is the next word, the
/// message the whole line. A `FAIL` followed by a tab (go's package summary) is none.
fn fail_line(line: []const u8) ?Failure {
    var rest = line;
    if (std.mem.startsWith(u8, rest, "--- ")) rest = rest["--- ".len..];
    if (!std.mem.startsWith(u8, rest, "FAIL")) return null;
    rest = rest["FAIL".len..];
    if (std.mem.startsWith(u8, rest, ":")) rest = rest[1..];
    if (!std.mem.startsWith(u8, rest, " ")) return null;
    rest = std.mem.trimStart(u8, rest, " ");
    const end = std.mem.findAny(u8, rest, " \t") orelse rest.len;
    const name = std.mem.trimEnd(u8, rest[0..end], ":");
    if (name.len == 0) return null;
    return .{ .name = name, .message = std.mem.trim(u8, line, " \t"), .log_excerpt = line };
}

/// One output line as a diagnostic: `path(L:C) msg` or `path(L,C): msg` (Odin, tsc), or
/// `path:L[:C]: msg` (go, ruff, cargo, clang). An indented line (a source excerpt, a caret) is
/// none, and so is a "path" with a space, a `://` or neither a `.` nor a `/`.
pub fn parse_line(raw_line: []const u8) ?Diagnostic {
    const s = std.mem.trimEnd(u8, raw_line, " \t\r\n");
    if (s.len == 0 or s[0] == ' ' or s[0] == '\t') return null;
    var path: []const u8 = "";
    var line: u32 = 0;
    var col: u32 = 0;
    var rest: []const u8 = "";
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '(') {
            const l = digits(s, i + 1);
            if (l.end == i + 1 or l.end >= s.len or (s[l.end] != ':' and s[l.end] != ',')) continue;
            const c = digits(s, l.end + 1);
            if (c.end == l.end + 1 or c.end >= s.len or s[c.end] != ')') continue;
            path, line, col, rest = .{ s[0..i], l.n, c.n, s[c.end + 1 ..] };
            break;
        }
        if (s[i] == ':') {
            const l = digits(s, i + 1);
            if (l.end == i + 1) continue;
            var end = l.end;
            var c: u32 = 0;
            if (end < s.len and s[end] == ':') {
                const c2 = digits(s, end + 1);
                if (c2.end > end + 1) {
                    c = c2.n;
                    end = c2.end;
                }
            }
            if (end < s.len and s[end] != ':' and s[end] != ' ') continue;
            path, line, col, rest = .{ s[0..i], l.n, c, s[end..] };
            break;
        }
    }
    if (path.len == 0 or std.mem.find(u8, path, "://") != null or std.mem.findAny(u8, path, " \t") != null) return null;
    if (std.mem.findAny(u8, path, "./") == null) return null;
    rest = std.mem.trimStart(u8, rest, ": ");
    const head = rest[0..@min(rest.len, 16)];
    const severity: Severity = if (starts_ignore_case(head, "error") or starts_ignore_case(head, "syntax error") or starts_ignore_case(head, "fatal"))
        .@"error"
    else if (starts_ignore_case(head, "warning"))
        .warning
    else if (starts_ignore_case(head, "note") or starts_ignore_case(head, "info") or starts_ignore_case(head, "hint"))
        .note
    else
        .issue;
    for ([_][]const u8{ "Syntax Error:", "syntax error:", "Error:", "error:", "Warning:", "warning:" }) |prefix| {
        if (std.mem.startsWith(u8, rest, prefix)) {
            rest = std.mem.trim(u8, rest[prefix.len..], " \t");
            break;
        }
    }
    return .{ .path = path, .line = line, .col = col, .severity = severity, .message = rest };
}

fn starts_ignore_case(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

const Digits = struct { n: u32, end: usize };

/// The decimal number at `at` (saturated at the u32 limit) and the index after its digits.
fn digits(s: []const u8, at: usize) Digits {
    var n: u32 = 0;
    var end = at;
    while (end < s.len and std.ascii.isDigit(s[end])) : (end += 1) {
        n = n *| 10 +| (s[end] - '0');
    }
    return .{ .n = n, .end = end };
}

/// The short text of a report: the summary line, then at most `count` failures in fx2 (the
/// ones without a file as `name: message` lines, then rows per file).
pub fn report_text(arena: Allocator, report: Report, ok: bool, kind: Kind, exit_code: i64, count: u32) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    write_report(&out.writer, report, ok, kind, exit_code, count) catch return error.OutOfMemory;
    return out.written();
}

fn write_report(w: *Writer, report: Report, ok: bool, kind: Kind, exit_code: i64, count: u32) Writer.Error!void {
    const noun = switch (kind) {
        .tests => "tests",
        .headless => "scripts",
    };
    if (ok) {
        // "ok 0 tests" would read as nothing checked: it still says what passed.
        try w.print("ok {d} {s}", .{ report.passed, if (report.passed == 1) noun[0 .. noun.len - 1] else noun });
    } else if (report.not_ran.len > 0) {
        try w.print("FAIL: the {s} did not run: {s}", .{ noun, report.not_ran });
        return;
    } else if (none_ran(report)) {
        try w.print("FAIL 0 {s} ran", .{noun});
    } else {
        try w.print("FAIL {d} of {d} {s}", .{ report.failed, report.passed +| report.failed, noun });
        if (report.timed_out) {
            try w.writeAll(" (timed out)");
        } else if (exit_code != 0 and report.failed == 0) {
            try w.print(" (exit {d})", .{exit_code});
        }
    }
    const shown = report.failures[0..@min(count, report.failures.len)];
    try failures_text(w, shown, report.failures.len);
}

/// Nothing ran: no pass, and every failure is a name filter that matched no test.
fn none_ran(report: Report) bool {
    if (report.passed > 0 or report.failures.len == 0) return false;
    for (report.failures) |f| {
        if (!std.mem.eql(u8, f.name, NO_MATCH)) return false;
    }
    return true;
}

/// The failures after the summary line: `shown: S of T failures` when cut, the ones without a
/// file as `name: message` lines, then `"path"[n]{line,test,message,code:raw}:` groups.
fn failures_text(w: *Writer, shown: []const Failure, total: usize) Writer.Error!void {
    if (total > shown.len) try w.print("\nshown: {d} of {d} failures", .{ shown.len, total });
    for (shown) |f| {
        if (f.path.len == 0) try w.print("\n{s}: {s}", .{ f.name, first_line(f.message) });
    }
    var group: u32 = 0;
    for (shown, 0..) |f, i| {
        if (f.path.len == 0 or seen_before(shown[0..i], f.path)) continue;
        var n: u32 = 0;
        for (shown) |g| {
            if (std.mem.eql(u8, g.path, f.path)) n += 1;
        }
        try w.writeByte('\n');
        try model_text.key(w, f.path);
        try w.print("[{d}]", .{n});
        if (group == 0) try w.writeAll("{line,test,message,code:raw}");
        try w.writeByte(':');
        group += 1;
        for (shown) |g| {
            if (!std.mem.eql(u8, g.path, f.path)) continue;
            try w.print("\n  {d},", .{g.line});
            try model_text.cell(w, g.name);
            try w.writeByte(',');
            try model_text.cell(w, first_line(g.message));
            try w.writeByte(',');
        }
    }
}

fn seen_before(earlier: []const Failure, path: []const u8) bool {
    for (earlier) |f| {
        if (std.mem.eql(u8, f.path, path)) return true;
    }
    return false;
}

/// A message as the text shows it: its first line, at most MESSAGE_MAX bytes of whole UTF-8
/// sequences.
fn first_line(message: []const u8) []const u8 {
    var m = message;
    if (std.mem.findScalar(u8, m, '\n')) |nl| m = m[0..nl];
    if (m.len <= MESSAGE_MAX) return m;
    var n: usize = MESSAGE_MAX;
    while (n > 0 and (m[n] & 0xC0) == 0x80) n -= 1;
    return m[0..n];
}

const testing = std.testing;

test "test_report lines: an error and an issue line are failures; a warning and a note are not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try parse_lines(arena_state.allocator(),
        \\src/a.zig:12:5: error: bad thing
        \\src/b.zig:3: warning: unused
        \\src/c.py:4:1: note: see here
        \\pkg/d.go:7: wrong value
        \\    src/e.zig:1:1: error: an indented excerpt
        \\Error:12: not a path
    );
    try testing.expectEqual(@as(u32, 2), r.failed);
    try testing.expectEqualStrings("src/a.zig", r.failures[0].path);
    try testing.expectEqual(@as(u32, 12), r.failures[0].line);
    try testing.expectEqualStrings("bad thing", r.failures[0].message);
    try testing.expectEqualStrings("pkg/d.go", r.failures[1].name);
    try testing.expectEqualStrings("wrong value", r.failures[1].message);
}

test "test_report lines: the parenthesized form gives the line and the column" {
    const d = parse_line("src/a.odin(12:5) Error: bad").?;
    try testing.expectEqualStrings("src/a.odin", d.path);
    try testing.expectEqual(@as(u32, 12), d.line);
    try testing.expectEqual(@as(u32, 5), d.col);
    try testing.expectEqual(Severity.@"error", d.severity);
    try testing.expectEqualStrings("bad", d.message);
    try testing.expect(parse_line("http://host:80: x") == null);
}

test "test_report lines: FAIL lines are failures by name; a FAIL with a tab is not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try parse_lines(arena_state.allocator(), "FAIL t1\nmore detail\n--- FAIL: TestX (0.00s)\nFAIL: test_y: boom\nFAIL\tpkg 0.1s\nFAILED x\n");
    try testing.expectEqual(@as(u32, 3), r.failed);
    try testing.expectEqualStrings("t1", r.failures[0].name);
    try testing.expectEqualStrings("TestX", r.failures[1].name);
    try testing.expectEqualStrings("test_y", r.failures[2].name);
    try testing.expectEqualStrings("FAIL: test_y: boom", r.failures[2].message);
}

test "test_report lines: the last count line gives the counts; failures raise the failed count" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const counted = try parse_lines(arena, "ok a\n7 passed; 1 failed; 2 skipped\n");
    try testing.expectEqual(@as(u32, 7), counted.passed);
    try testing.expectEqual(@as(u32, 1), counted.failed);
    try testing.expectEqual(@as(u32, 2), counted.skipped);
    const more = try parse_lines(arena, "FAIL a\nFAIL b\n3 passed, 1 failed\n");
    try testing.expectEqual(@as(u32, 2), more.failed);
    try testing.expectEqual(@as(u32, 3), more.passed);
    const none = try parse_lines(arena, "nothing here\n");
    try testing.expectEqual(@as(u32, 0), none.failed);
    try testing.expectEqual(@as(u32, 0), none.passed);
}

test "test_report: a failed run with no result is one failure; a not-started one says why" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try without_result(arena, .{}, .tests, 2, "", "./t.sh", "\n  precheck failed\nmore\n");
    try testing.expectEqual(@as(u32, 1), plain.failed);
    try testing.expectEqualStrings("tests", plain.failures[0].name);
    try testing.expectEqualStrings("exit 2, no test result: precheck failed", plain.failures[0].message);
    try testing.expectEqualStrings("", plain.not_ran);
    const missing = try without_result(arena, .{}, .tests, 127, "", "./t.sh", "bash: ./t.sh: not found\n");
    try testing.expectEqualStrings("did not run: not started: command not found (exit 127)", missing.failures[0].message);
    try testing.expectEqualStrings("not started: command not found (exit 127)\ncommand: ./t.sh\nlast output:\n  bash: ./t.sh: not found", missing.not_ran);
    const stopped = try without_result(arena, .{}, .headless, -1, TIMED_OUT, "h.sh", "");
    try testing.expectEqualStrings("did not run: " ++ TIMED_OUT, stopped.failures[0].message);
    try testing.expectEqualStrings(TIMED_OUT ++ "\ncommand: h.sh", stopped.not_ran);
}

test "test_report: an unknown format reads as lines" {
    try testing.expectEqual(Format.lines, format_of("lines"));
    try testing.expectEqual(Format.lines, format_of("no such format"));
}

test "test_report text: pass, failures by file, not ran and nothing ran" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("ok 1 test", try report_text(arena, .{ .passed = 1 }, true, .tests, 0, FAILURES_SHOWN_MAX));
    try testing.expectEqualStrings("ok 0 scripts", try report_text(arena, .{}, true, .headless, 0, FAILURES_SHOWN_MAX));
    const failures = [_]Failure{
        .{ .name = "t1", .message = "boom\nmore" },
        .{ .name = "a.zig", .path = "a.zig", .line = 3, .message = "bad" },
        .{ .name = "a.zig", .path = "a.zig", .line = 9, .message = "worse" },
    };
    try testing.expectEqualStrings(
        "FAIL 3 of 5 tests\nshown: 2 of 3 failures\nt1: boom\n\"a.zig\"[1]{line,test,message,code:raw}:\n  3,a.zig,bad,",
        try report_text(arena, .{ .passed = 2, .failed = 3, .failures = &failures }, false, .tests, 1, 2),
    );
    try testing.expectEqualStrings("FAIL 0 of 0 tests (exit 2)", try report_text(arena, .{}, false, .tests, 2, FAILURES_SHOWN_MAX));
    try testing.expectEqualStrings("FAIL: the tests did not run: timed out", try report_text(arena, .{ .not_ran = "timed out" }, false, .tests, -1, FAILURES_SHOWN_MAX));
    const no_match = [_]Failure{.{ .name = NO_MATCH, .message = "no test named x" }};
    try testing.expectEqualStrings("FAIL 0 tests ran\nno test matched: no test named x", try report_text(arena, .{ .failed = 1, .failures = &no_match }, false, .tests, 1, FAILURES_SHOWN_MAX));
}
