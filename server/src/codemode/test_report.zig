//! The report of a test or headless run, read from the runner's output: the counts and the
//! failures. The parsers read what the tools already print; a runner's `format` in checks.json
//! picks one, and an unknown format reads as `lines`.
//!
//! lines: `path:line[:col]: message` diagnostics (errors and issues, not warnings or notes),
//! `FAIL name ...` lines, and the last count line (`3 passed; 1 failed`) for the counts.
//! tap, junit and headless (tools/headless_check.sh) are generic formats; cargo, gotest, odin and
//! pytest read the language runners' own output (test_parsers.zig).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const outcome = @import("../harness/outcome.zig");
const model_text = @import("../harness/model_text.zig");
const checks_config = @import("checks_config.zig");
const failure_lines = @import("../harness/failure_lines.zig");
const test_parsers = @import("test_parsers.zig");

/// The failures a report keeps; the counts still count the others.
pub const FAILURES_MAX: u32 = 10_000;
/// The failures the text and the result table show.
pub const FAILURES_SHOWN_MAX: u32 = 30;
/// The bytes of a failure's message in the text.
pub const MESSAGE_MAX: u32 = 300;
/// The failure name of a run whose test name filter matched no test.
pub const NO_MATCH = "no test matched";

/// The frames of a failure's stack that a parser keeps at most.
pub const FRAMES_MAX: u32 = 16;

/// The frames that log_frames reads from a failure's log at most.
pub const LOG_FRAMES_MAX: u32 = 8;

/// One frame of a failure's stack: where it ran and the function.
pub const Frame = struct {
    path: []const u8,
    line: u32 = 0,
    symbol: []const u8 = "",
    /// The enclosing definition's first line, cut to SIGNATURE_MAX; "": none, or only its name.
    signature: []const u8 = "",
    /// The frame's source line, trimmed; "": the file is not in the project.
    text: []const u8 = "",
};

/// The bytes of a frame's signature.
pub const SIGNATURE_MAX: u32 = 80;

pub const Failure = struct {
    name: []const u8,
    pkg: []const u8 = "",
    path: []const u8 = "",
    line: u32 = 0,
    message: []const u8 = "",
    log_excerpt: []const u8 = "",
    /// A "build" failure of a package that printed its Finished line: it compiled.
    finished: bool = false,
    /// The stack of the failure, the innermost frame first, without the standard library's
    /// frames; empty: the output shows none.
    frames: []const Frame = &.{},
    /// The test's definition in the project; "": not found.
    body: []const u8 = "",
    /// "abc1234 subject": the last commit of the top frame's file; "": none.
    commit: []const u8 = "",
};

pub const LeakKind = enum { leak, @"bad free" };

pub const Leak = struct {
    name: []const u8,
    pkg: []const u8 = "",
    path: []const u8 = "",
    line: u32 = 0,
    kind: LeakKind = .leak,
    bytes: u64 = 0,
    /// Its test crashed: the crash skipped the frees, so the leak is a consequence.
    after_crash: bool = false,
};

/// One script of a headless run.
pub const ScriptResult = struct {
    script: []const u8,
    ok: bool = false,
    /// The failed command (expect, wait …).
    step: []const u8 = "",
    line: u32 = 0,
    /// The script's line.
    expected: []const u8 = "",
    /// What the app reported.
    got: []const u8 = "",
    /// The last shot before the failure.
    screenshot: []const u8 = "",
};

/// An explicit pass from the runner. An empty package means the format did not name it.
pub const Passed = struct { name: []const u8, package: []const u8 = "" };
pub const LISTED_MAX: u32 = 1024;

pub fn list_pass(
    arena: Allocator,
    listed: *std.ArrayList(Passed),
    pass: Passed,
) Allocator.Error!void {
    if (pass.name.len == 0 or listed.items.len >= LISTED_MAX) return;
    try listed.append(arena, pass);
}

pub const Report = struct {
    listed: []const Passed = &.{},
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
    /// The "cached <pkg>" lines: packages that passed before and did not run again.
    cached: u32 = 0,
    /// Of passed: the named tests of cached packages (they passed before, not run again).
    cached_tests: u32 = 0,
    /// The "ok <pkg>" lines with no test count: they passed, the count was not printed.
    ok_uncounted: u32 = 0,
    uncounted_items: []const []const u8 = &.{},
    cached_items: []const []const u8 = &.{},
    /// The runner checks memory (odin's test runner): a pass says "0 leaks".
    tracks_leaks: bool = false,
    timed_out: bool = false,
    /// Why the run did not run to its own end, with its command and last lines; "": it did.
    not_ran: []const u8 = "",
    failures: []const Failure = &.{},
    leaks: []const Leak = &.{},
    scripts: []const ScriptResult = &.{},
};

/// The parsers of this server, by the `format` name of a runner: the generic ones, then the
/// language runners' in name order.
pub const Format = enum { tap, junit, lines, headless, cargo, gotest, odin, pytest, zig };

pub const Kind = checks_config.Kind;

/// The cause of a run that ended with no exit because its time limit passed.
pub const TIMED_OUT = "timed out (the run's time limit passed)";
/// The cause of a run that ended with no exit for another reason.
pub const INTERRUPTED = "interrupted (cancelled by the user or a steer, or the run ended before " ++
    "its exit was written)";
/// The output bytes a failure with no test result keeps.
pub const TAIL_BYTES_MAX: u32 = 1500;
/// The bytes of the output line a failure with no test result quotes.
const QUOTE_BYTES_MAX: u32 = 300;
/// The line that `harness/bash.zig` puts between stdout and stderr: no runner's output.
const STDERR_LABEL = "[stderr]";

/// The report of a run that failed and printed no result a parser knows: one failure named
/// after the kind, with the exit (`exit_code` -1: none) and the output's first line (bash's
/// stderr label is skipped: the runner did not print it). A run
/// that did not run to its own end (`cause`, or a not-started or killed exit) also gets
/// `not_ran`: why, its command and its last lines.
pub fn without_result(
    arena: Allocator,
    report: Report,
    kind: Kind,
    exit_code: i64,
    cause_given: []const u8,
    command: []const u8,
    output: []const u8,
) Allocator.Error!Report {
    assert(exit_code != 0);
    const sliced = output.len > TAIL_BYTES_MAX and
        output[output.len - TAIL_BYTES_MAX - 1] != '\n';
    const tail = output[output.len -| TAIL_BYTES_MAX..];
    var message: std.ArrayList(u8) = .empty;
    if (exit_code < 0) try message.appendSlice(
        arena,
        "no exit (timeout or cancel)",
    ) else try message.print(arena, "exit {d}", .{exit_code});
    if (first_diagnostic_line(output)) |diag| {
        try message.print(
            arena,
            ", no test result: {s}",
            .{diag[0..@min(diag.len, QUOTE_BYTES_MAX)]},
        );
    } else {
        var lines = std.mem.splitScalar(u8, tail, '\n');
        if (sliced) _ = lines.next();
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len == 0) continue;
            if (std.mem.eql(u8, t, STDERR_LABEL)) continue;
            try message.print(
                arena,
                ", no test result: {s}",
                .{t[0..@min(t.len, QUOTE_BYTES_MAX)]},
            );
            break;
        }
    }
    var cause = cause_given;
    if (cause.len == 0 and exit_code > 0) {
        if (try outcome.exit_cause(
            arena,
            @intCast(@min(exit_code, std.math.maxInt(u32))),
            output,
        )) |found| cause = found.report;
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
            for (all.items[all.items.len -| outcome.NOT_RAN_LINES..]) |line| try not_ran.print(
                arena,
                "\n  {s}",
                .{line},
            );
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

/// First high-signal compiler/build error line in `output`, skipping generic runner exit noise.
fn first_diagnostic_line(output: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0) continue;
        if (std.mem.startsWith(u8, t, "error: process exited with code")) continue;
        if (std.mem.startsWith(u8, t, "error: the following command")) continue;
        if (std.mem.find(u8, t, ": error:") != null or std.mem.startsWith(u8, t, "error: ")) {
            return t;
        }
    }
    return null;
}
/// The parser of a format name; an unknown name reads as lines.
pub fn format_of(name: []const u8) Format {
    return std.meta.stringToEnum(Format, name) orelse .lines;
}

pub fn parse(arena: Allocator, format: Format, text: []const u8) Allocator.Error!Report {
    return switch (format) {
        .tap => parse_tap(arena, text),
        .junit => parse_junit(arena, text),
        .lines => parse_lines(arena, text),
        .headless => parse_headless(arena, text),
        .cargo => test_parsers.parse_cargo(arena, text),
        .gotest => test_parsers.parse_gotest(arena, text),
        .odin => test_parsers.parse_odin(arena, text),
        .pytest => test_parsers.parse_pytest(arena, text),
        .zig => test_parsers.parse_zig(arena, text),
    };
}

// ---- TAP ----

/// The bytes a TAP failure's excerpt grows to.
const TAP_EXCERPT_MAX: usize = 1200;

/// The keys of a TAP failure's YAML block that the parse reads.
const TapField = enum { message, @"error", file, line, at, location };

/// The JUnit elements that the parse reads.
const JunitElement = enum { testcase, skipped, failure, @"error" };

/// The named XML entities.
const XML_ENTITIES = std.StaticStringMap(u8).initComptime(.{
    .{ "lt", '<' },
    .{ "gt", '>' },
    .{ "amp", '&' },
    .{ "quot", '"' },
    .{ "apos", '\'' },
});

const TapYamlMarker = enum { start, end };
const TAP_YAML_MARKERS = std.StaticStringMap(TapYamlMarker).initComptime(.{
    .{ "...", .end },
    .{ "---", .start },
});

/// TAP 13/14: `ok` and `not ok` test points, `# SKIP` and `# TODO` directives, a failure's
/// YAML block (message or error, file, line, at or location) and `# path:line` comments.
pub fn parse_tap(arena: Allocator, text: []const u8) Allocator.Error!Report {
    var report: Report = .{};
    var failures: std.ArrayList(Failure) = .empty;
    var listed: std.ArrayList(Passed) = .empty;
    // The failure the YAML block and comments belong to.
    var current: ?usize = null;
    var in_yaml = false;
    // The indent of a `key: |` block's key: its deeper lines are text, not keys.
    var block: ?usize = null;
    // The block is error's or message's: its first line is the message.
    var block_message = false;
    var lines = Lines{ .text = text };
    while (lines.next()) |s| {
        const t = std.mem.trimStart(u8, s, WHITESPACE);
        if (TAP_YAML_MARKERS.get(t)) |marker| switch (marker) {
            .end => if (in_yaml) {
                in_yaml = false;
                continue;
            },
            .start => if (!in_yaml) {
                in_yaml, block = .{ true, null };
                continue;
            },
        };
        if (in_yaml) {
            const index = current orelse continue;
            const f = &failures.items[index];
            if (f.log_excerpt.len < TAP_EXCERPT_MAX) f.log_excerpt = try arena.print(
                "{s}\n{s}",
                .{ f.log_excerpt, s },
            );
            const indent = s.len - t.len;
            if (block) |key_indent| {
                if (t.len == 0 or indent > key_indent) {
                    if (block_message and t.len > 0) {
                        f.message = t;
                        block_message = false;
                    }
                    continue;
                }
            }
            block, block_message = .{ null, false };
            const colon = std.mem.findScalar(u8, t, ':');
            const key = t[0 .. colon orelse t.len];
            const val = std.mem.trim(
                u8,
                std.mem.trim(u8, if (colon) |c| t[c + 1 ..] else "", WHITESPACE),
                "'\"",
            );
            const field = std.meta.stringToEnum(TapField, key);
            const is_message = field == .message or field == .@"error";
            if (std.mem.startsWith(u8, val, "|") or std.mem.startsWith(u8, val, ">")) {
                block, block_message = .{ indent, is_message };
                continue;
            }
            if (field) |known| switch (known) {
                .message, .@"error" => f.message = val,
                .file => f.path = val,
                .line => f.line = std.fmt.parseInt(u32, val, 10) catch 0,
                .at, .location => {
                    const place = try arena.print("{s}: x", .{trim_prefix(val, "file://")});
                    if (parse_line(place)) |d| f.path, f.line = .{ d.path, d.line };
                },
            };
            continue;
        }
        const not = std.mem.startsWith(u8, t, "not ok");
        if (!not and !std.mem.startsWith(u8, t, "ok")) {
            if (current) |index| {
                if (std.mem.startsWith(u8, t, "#")) {
                    if (parse_line(std.mem.trim(u8, t[1..], WHITESPACE))) |d| {
                        const f = &failures.items[index];
                        if (f.path.len == 0) f.path, f.line = .{ d.path, d.line };
                    }
                }
            }
            continue;
        }
        var rest = if (not) t["not ok".len..] else t["ok".len..];
        // "okay" is no test point.
        if (rest.len > 0 and rest[0] != ' ') continue;
        rest = std.mem.trimStart(u8, std.mem.trim(u8, rest, WHITESPACE), "0123456789");
        rest = trim_prefix(std.mem.trim(u8, rest, WHITESPACE), "- ");
        const hash = std.mem.find(u8, rest, " # ");
        const description = rest[0 .. hash orelse rest.len];
        const directive = if (hash) |h| rest[h + 3 ..] else "";
        if (starts_ignore_case(directive, "skip") or starts_ignore_case(directive, "todo")) {
            report.skipped +|= 1;
            current = null;
            continue;
        }
        if (!not) {
            report.passed +|= 1;
            try list_pass(arena, &listed, .{ .name = std.mem.trim(u8, description, WHITESPACE) });
            report.listed = listed.items;
            current = null;
            continue;
        }
        if (failures.items.len >= FAILURES_MAX) {
            current = null;
            continue;
        }
        const name = std.mem.trim(u8, description, WHITESPACE);
        try failures.append(arena, .{ .name = name, .message = name, .log_excerpt = s });
        current = failures.items.len - 1;
    }
    report.failures = failures.items;
    report.failed = @intCast(failures.items.len);
    return report;
}

fn trim_prefix(s: []const u8, prefix: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else s;
}

const WHITESPACE = " \t\n\r\x0b\x0c";

/// The lines of a text, each without its trailing `\r`s; a last empty line is none.
const Lines = struct {
    text: []const u8,
    at: usize = 0,

    fn next(it: *Lines) ?[]const u8 {
        if (it.at >= it.text.len) return null;
        const end = std.mem.findScalarPos(u8, it.text, it.at, '\n') orelse it.text.len;
        const line = it.text[it.at..end];
        it.at = end + 1;
        return std.mem.trimEnd(u8, line, "\r");
    }
};

// ---- JUnit XML ----

/// The element depth the JUnit reader follows.
const XML_DEPTH_MAX: usize = 256;
/// The bytes of a JUnit failure's excerpt.
const JUNIT_EXCERPT_MAX: usize = 1200;

const XmlError = error{ UnexpectedEof, InvalidToken, MismatchedClosingTag, NoRootElement, TooDeep };

/// JUnit XML (pytest --junitxml, gradle, jest-junit …): each testcase passes, is skipped, or
/// fails with its first failure or error child. A report that is not XML is one failure.
pub fn parse_junit(arena: Allocator, text: []const u8) Allocator.Error!Report {
    var reader: Junit = .{ .arena = arena };
    reader.scan(text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| {
            const failures = try arena.alloc(Failure, 1);
            failures[0] = .{
                .name = "junit",
                .message = try arena.print("the JUnit report is not XML: {s}", .{@errorName(e)}),
            };
            return .{ .failed = 1, .failures = failures };
        },
    };
    reader.report.failures = reader.failures.items;
    reader.report.failed = @intCast(reader.failures.items.len);
    return reader.report;
}

const Attribute = struct { key: []const u8, value: []const u8 };

const Junit = struct {
    arena: Allocator,
    report: Report = .{},
    failures: std.ArrayList(Failure) = .empty,
    listed: std.ArrayList(Passed) = .empty,
    /// The testcase being read: its depth, attributes and outcome.
    case_depth: u32 = 0,
    case_attributes: []const Attribute = &.{},
    bad: bool = false,
    skipped: bool = false,
    /// The failure or error element being read and its text.
    failure_depth: u32 = 0,
    failure: Failure = .{ .name = "" },
    body: std.ArrayList(u8) = .empty,

    fn scan(j: *Junit, text: []const u8) (XmlError || Allocator.Error)!void {
        var stack: [XML_DEPTH_MAX][]const u8 = undefined;
        var depth: usize = 0;
        var roots: u32 = 0;
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] != '<') {
                const end = std.mem.findScalarPos(u8, text, i, '<') orelse text.len;
                if (j.failure_depth > 0 and depth == j.failure_depth) try decode_into(
                    j.arena,
                    &j.body,
                    text[i..end],
                );
                i = end;
                continue;
            }
            const rest = text[i..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                i += 4 + (std.mem.find(u8, rest[4..], "-->") orelse return error.UnexpectedEof) + 3;
            } else if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
                const end = std.mem.find(u8, rest[9..], "]]>") orelse return error.UnexpectedEof;
                // A CDATA body comes unboxed, as is.
                if (j.failure_depth > 0 and depth == j.failure_depth) try j.body.appendSlice(
                    j.arena,
                    rest[9..][0..end],
                );
                i += 9 + end + 3;
            } else if (std.mem.startsWith(u8, rest, "<?")) {
                i += 2 + (std.mem.find(u8, rest[2..], "?>") orelse return error.UnexpectedEof) + 2;
            } else if (std.mem.startsWith(u8, rest, "<!")) {
                i += 2 + (std.mem.findScalar(
                    u8,
                    rest[2..],
                    '>',
                ) orelse return error.UnexpectedEof) + 1;
            } else if (std.mem.startsWith(u8, rest, "</")) {
                const name_end = name_end_of(text, i + 2);
                const name = text[i + 2 .. name_end];
                var k = skip_space(text, name_end);
                if (k >= text.len) return error.UnexpectedEof;
                if (text[k] != '>') return error.InvalidToken;
                if (depth == 0 or !std.mem.eql(
                    u8,
                    stack[depth - 1],
                    name,
                )) return error.MismatchedClosingTag;
                try j.close(depth, name);
                depth -= 1;
                k += 1;
                i = k;
            } else {
                const name_end = name_end_of(text, i + 1);
                if (name_end == i + 1) return error.InvalidToken;
                const name = text[i + 1 .. name_end];
                var attributes: std.ArrayList(Attribute) = .empty;
                var k = name_end;
                var self_closing = false;
                // Each pass takes one attribute or ends: bounded by the text.
                while (true) {
                    k = skip_space(text, k);
                    if (k >= text.len) return error.UnexpectedEof;
                    if (text[k] == '>') break;
                    if (std.mem.startsWith(u8, text[k..], "/>")) {
                        self_closing = true;
                        k += 1;
                        break;
                    }
                    const key_end = name_end_of(text, k);
                    if (key_end == k) return error.InvalidToken;
                    const key = text[k..key_end];
                    k = skip_space(text, key_end);
                    if (k >= text.len) return error.UnexpectedEof;
                    if (text[k] != '=') return error.InvalidToken;
                    k = skip_space(text, k + 1);
                    if (k >= text.len) return error.UnexpectedEof;
                    const quote = text[k];
                    if (quote != '"' and quote != '\'') return error.InvalidToken;
                    const value_end = std.mem.findScalarPos(
                        u8,
                        text,
                        k + 1,
                        quote,
                    ) orelse return error.UnexpectedEof;
                    var decoded: std.ArrayList(u8) = .empty;
                    try decode_into(j.arena, &decoded, text[k + 1 .. value_end]);
                    try attributes.append(j.arena, .{ .key = key, .value = decoded.items });
                    k = value_end + 1;
                }
                i = k + 1;
                if (depth == 0) roots += 1;
                if (depth >= XML_DEPTH_MAX) return error.TooDeep;
                stack[depth] = name;
                depth += 1;
                try j.open(depth, name, attributes.items);
                if (self_closing) {
                    try j.close(depth, name);
                    depth -= 1;
                }
            }
        }
        if (depth > 0) return error.UnexpectedEof;
        if (roots == 0) return error.NoRootElement;
    }

    fn open(
        j: *Junit,
        depth: usize,
        name: []const u8,
        attributes: []const Attribute,
    ) Allocator.Error!void {
        const element = std.meta.stringToEnum(JunitElement, name);
        // scan returns TooDeep before a depth past XML_DEPTH_MAX, so the depth fits u32
        assert(depth <= XML_DEPTH_MAX);
        const depth_u32: u32 = @intCast(depth);
        if (j.case_depth == 0) {
            if (element != .testcase) return;
            j.case_depth, j.case_attributes, j.bad, j.skipped = .{
                depth_u32,
                attributes,
                false,
                false,
            };
            return;
        }
        // The first failure or error ends the reading of a testcase's children.
        if (depth != j.case_depth + 1 or j.bad) return;
        if (element == .skipped) {
            j.skipped = true;
        } else if (element == .failure or element == .@"error") {
            j.bad = true;
            j.failure_depth = depth_u32;
            j.body = .empty;
            j.failure = .{
                .name = attribute(j.case_attributes, "name"),
                .pkg = attribute(j.case_attributes, "classname"),
                .path = attribute(j.case_attributes, "file"),
                .line = std.fmt.parseInt(u32, attribute(j.case_attributes, "line"), 10) catch 0,
                .message = attribute(attributes, "message"),
            };
        }
    }

    fn close(j: *Junit, depth: usize, name: []const u8) Allocator.Error!void {
        if (j.failure_depth > 0 and depth == j.failure_depth) {
            j.failure_depth = 0;
            var f = j.failure;
            const body = std.mem.trim(u8, j.body.items, WHITESPACE);
            f.log_excerpt = body[0..@min(body.len, JUNIT_EXCERPT_MAX)];
            if (f.message.len == 0) f.message = f.log_excerpt[0 .. std.mem.findScalar(
                u8,
                f.log_excerpt,
                '\n',
            ) orelse f.log_excerpt.len];
            if (f.path.len == 0) {
                var lines = std.mem.splitScalar(u8, f.log_excerpt, '\n');
                while (lines.next()) |l| {
                    const d = parse_line(std.mem.trim(u8, l, WHITESPACE)) orelse continue;
                    f.path, f.line = .{ d.path, d.line };
                    break;
                }
            }
            if (j.failures.items.len < FAILURES_MAX) try j.failures.append(j.arena, f);
            return;
        }
        if (j.case_depth > 0 and depth == j.case_depth and std.meta.stringToEnum(
            JunitElement,
            name,
        ) == .testcase) {
            j.case_depth = 0;
            if (j.skipped) {
                j.report.skipped +|= 1;
            } else if (!j.bad) {
                j.report.passed +|= 1;
                try list_pass(j.arena, &j.listed, .{
                    .name = attribute(j.case_attributes, "name"),
                    .package = attribute(j.case_attributes, "classname"),
                });
                j.report.listed = j.listed.items;
            }
        }
    }
};

fn attribute(attributes: []const Attribute, key: []const u8) []const u8 {
    for (attributes) |a| {
        if (std.mem.eql(u8, a.key, key)) return a.value;
    }
    return "";
}

/// The index after the XML name at `at`.
fn name_end_of(text: []const u8, at: usize) usize {
    var k = at;
    while (k < text.len) : (k += 1) {
        switch (text[k]) {
            ' ', '\t', '\r', '\n', '/', '>', '=', '<' => break,
            else => {},
        }
    }
    return k;
}

fn skip_space(text: []const u8, at: usize) usize {
    var k = at;
    while (k < text.len and std.ascii.isWhitespace(text[k])) k += 1;
    return k;
}

/// XML text with its entities decoded: the five named ones and `&#N;`, `&#xH;`. An unknown
/// entity stays as it is.
fn decode_into(arena: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const amp = std.mem.findScalarPos(u8, s, i, '&') orelse {
            try out.appendSlice(arena, s[i..]);
            return;
        };
        try out.appendSlice(arena, s[i..amp]);
        i = amp;
        const semi = std.mem.findScalarPos(u8, s, amp, ';') orelse {
            try out.appendSlice(arena, s[amp..]);
            return;
        };
        const entity = s[amp + 1 .. semi];
        if (XML_ENTITIES.get(entity)) |c| {
            try out.append(arena, c);
            i = semi + 1;
            continue;
        }
        if (entity.len > 1 and entity[0] == '#') {
            const code = if (entity[1] == 'x' or entity[1] == 'X') std.fmt.parseInt(
                u21,
                entity[2..],
                16,
            ) else std.fmt.parseInt(u21, entity[1..], 10);
            if (code) |cp| {
                var buffer: [4]u8 = undefined;
                if (std.unicode.utf8Encode(cp, &buffer)) |n| {
                    try out.appendSlice(arena, buffer[0..n]);
                    i = semi + 1;
                    continue;
                } else |_| {}
            } else |_| {}
        }
        try out.append(arena, '&');
        i = amp + 1;
    }
}

// ---- headless (tools/headless_check.sh) ----

/// headless_check.sh: `FAIL script (why)` with its `script line N: step: got` line, `ok   script`,
/// and the `ok   P of T scripts` count line.
pub fn parse_headless(arena: Allocator, text: []const u8) Allocator.Error!Report {
    var report: Report = .{};
    var scripts: std.ArrayList(ScriptResult) = .empty;
    var current: ?usize = null;
    var lines = Lines{ .text = text };
    while (lines.next()) |s| {
        if (std.mem.startsWith(u8, s, "FAIL ")) {
            const rest = s[5..];
            var result: ScriptResult = .{ .script = rest };
            if (std.mem.find(u8, rest, " (")) |k| {
                result.script = rest[0..k];
                result.got = trim_suffix(rest[k + 2 ..], ")");
                if (std.mem.startsWith(u8, result.got, "timeout after")) report.timed_out = true;
            }
            current = null;
            if (scripts.items.len < FAILURES_MAX) {
                try scripts.append(arena, result);
                current = scripts.items.len - 1;
            }
            continue;
        }
        if (std.mem.startsWith(u8, s, "ok   ")) {
            current = null;
            const rest = s[5..];
            const of = std.mem.find(u8, rest, " of ");
            if (of != null and std.mem.endsWith(u8, rest, "scripts")) {
                const passed = std.fmt.parseInt(i64, rest[0..of.?], 10) catch 0;
                const total = std.fmt.parseInt(
                    i64,
                    trim_suffix(rest[of.? + 4 ..], " scripts"),
                    10,
                ) catch 0;
                report.passed = std.math.cast(u32, @max(passed, 0)) orelse 0;
                report.failed = std.math.cast(u32, @max(total - passed, 0)) orelse 0;
            } else if (scripts.items.len < FAILURES_MAX) {
                try scripts.append(
                    arena,
                    .{ .script = std.mem.trim(u8, rest, WHITESPACE), .ok = true },
                );
            }
            continue;
        }
        const index = current orelse continue;
        const result = &scripts.items[index];
        const t = std.mem.trim(u8, s, WHITESPACE);
        const k = std.mem.find(u8, t, "script line ") orelse continue;
        if (result.line > 0) continue;
        const rest = t[k + "script line ".len ..];
        const colon = std.mem.find(u8, rest, ": ") orelse continue;
        result.line = std.fmt.parseInt(u32, rest[0..colon], 10) catch 0;
        const message = rest[colon + 2 ..];
        const c = std.mem.find(u8, message, ": ");
        if (c != null and std.mem.findScalar(u8, message[0..c.?], ' ') == null) {
            result.step, result.got = .{ message[0..c.?], message[c.? + 2 ..] };
        } else {
            result.got = message;
        }
    }
    var bad: u32 = 0;
    for (scripts.items) |x| {
        if (!x.ok) bad += 1;
    }
    report.failed = @max(report.failed, bad);
    report.scripts = scripts.items;
    return report;
}

fn trim_suffix(s: []const u8, suffix: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, s, suffix)) s[0 .. s.len - suffix.len] else s;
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
    var passed: u32 = 0;
    var failed: u32 = 0;
    var skipped: u32 = 0;
    var node_failed: u32 = 0;
    const node_info = "\xe2\x84\xb9 "; // "ℹ " from Node.js built-in test runner spec reporter
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, node_info)) {
            const rest = line[node_info.len..];
            if (std.mem.startsWith(u8, rest, "pass ")) {
                if (std.fmt.parseInt(u32, std.mem.trim(u8, rest[5..], " \t"), 10)) |n| passed +|= n else |_| {}
                continue;
            }
            if (std.mem.startsWith(u8, rest, "fail ")) {
                if (std.fmt.parseInt(u32, std.mem.trim(u8, rest[5..], " \t"), 10)) |n| node_failed +|= n else |_| {}
                continue;
            }
            if (std.mem.startsWith(u8, rest, "skipped ")) {
                if (std.fmt.parseInt(u32, std.mem.trim(u8, rest[8..], " \t"), 10)) |n| skipped +|= n else |_| {}
                continue;
            }
        }
        const failure = failure_of(line) orelse continue;
        failed +|= 1;
        if (failures.items.len < FAILURES_MAX) try failures.append(arena, failure);
    }
    return .{
        .passed = passed,
        .failed = @max(failed, node_failed),
        .skipped = skipped,
        .failures = failures.items,
    };
}

/// The failure one output line names: a diagnostic that is an error or an issue; null: none.
fn failure_of(line: []const u8) ?Failure {
    const d = parse_line(line) orelse return null;
    return switch (d.severity) {
        .note, .warning => null,
        .@"error", .issue => .{
            .name = d.path,
            .path = d.path,
            .line = d.line,
            .message = d.message,
            .log_excerpt = line,
        },
    };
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
    if (path.len == 0 or std.mem.find(u8, path, "://") != null or std.mem.findAny(
        u8,
        path,
        " \t",
    ) != null) return null;
    if (std.mem.findAny(u8, path, "./") == null) return null;
    rest = std.mem.trimStart(u8, rest, ": ");
    const head = rest[0..@min(rest.len, 16)];
    const severity: Severity = if (starts_ignore_case(head, "error") or starts_ignore_case(
        head,
        "syntax error",
    ) or starts_ignore_case(head, "fatal"))
        .@"error"
    else if (starts_ignore_case(head, "warning"))
        .warning
    else if (starts_ignore_case(head, "note") or starts_ignore_case(
        head,
        "info",
    ) or starts_ignore_case(head, "hint"))
        .note
    else
        .issue;
    for (
        [_][]const u8{
            "Syntax Error:",
            "syntax error:",
            "Error:",
            "error:",
            "Warning:",
            "warning:",
        },
    ) |prefix| {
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
pub fn report_text(
    arena: Allocator,
    report: Report,
    ok: bool,
    kind: Kind,
    exit_code: i64,
    count: u32,
) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    write_report(&out.writer, report, ok, kind, exit_code, count) catch return error.OutOfMemory;
    return out.written();
}

/// Formats bounded checkout source snippets (`±10` lines) for failing test and compile locations.
pub fn snippets_for(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    report: Report,
    count: u32,
) Allocator.Error![]const u8 {
    if (root.len == 0 or report.failures.len == 0) return "";
    const shown = report.failures[0..@min(count, report.failures.len)];
    var locs: std.ArrayList(failure_lines.FileLine) = .empty;
    for (shown) |f| {
        if (locs.items.len >= failure_lines.FAILURE_LINES_MAX) break;
        const before = locs.items.len;
        const row = row_of(f);
        if (row.path.len > 0 and row.line > 0) {
            try locs.append(arena, .{ .path = row.path, .line = row.line });
        }
        for (f.frames) |frame| {
            if (locs.items.len >= failure_lines.FAILURE_LINES_MAX) break;
            if (frame.path.len > 0 and frame.line > 0) {
                try locs.append(arena, .{ .path = frame.path, .line = frame.line });
            }
        }
        if (f.path.len > 0 and f.line > 0 and locs.items.len < failure_lines.FAILURE_LINES_MAX) {
            try locs.append(arena, .{ .path = f.path, .line = f.line });
        }
        if (locs.items.len == before) {
            if (failure_lines.parse_file_line(std.mem.trim(u8, f.message, " \t\r\n"))) |loc| {
                try locs.append(arena, loc);
            }
        }
        if (locs.items.len == before and f.log_excerpt.len > 0) {
            const excerpt_lines = try failure_lines.failure_lines_of_text(arena, f.log_excerpt);
            for (excerpt_lines) |line| {
                if (locs.items.len >= failure_lines.FAILURE_LINES_MAX) break;
                const trimmed = std.mem.trimStart(u8, line, " \t");
                if (failure_lines.parse_file_line(trimmed)) |loc| {
                    try locs.append(arena, loc);
                }
            }
        }
    }
    return failure_lines.format_snippets(arena, io, root, locs.items);
}

/// Appends bounded checkout source snippets (`±10` lines) for failing test locations.
pub fn attach_snippets(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    text: []const u8,
    report: Report,
    count: u32,
) Allocator.Error![]const u8 {
    if (std.mem.find(u8, text, "Source at the failures:\n") != null) return text;
    const snippets = try snippets_for(arena, io, root, report, count);
    if (snippets.len == 0) return text;
    if (std.mem.find(u8, text, snippets) != null) return text;
    return std.mem.concat(arena, u8, &.{ text, "\n", snippets });
}

fn write_report(
    w: *Writer,
    report: Report,
    ok: bool,
    kind: Kind,
    exit_code: i64,
    count: u32,
) Writer.Error!void {
    const noun = switch (kind) {
        .tests => "tests",
        .headless => "scripts",
    };
    if (ok) {
        // "ok 0 tests" would read as nothing checked: it says what passed, and that a cached
        // package did not run again.
        try w.writeAll("ok");
        var separator: []const u8 = " ";
        if (report.passed > 0 or (report.ok_uncounted == 0 and report.cached == 0)) {
            try w.print(
                " {d} {s}",
                .{ report.passed, if (report.passed == 1) noun[0 .. noun.len - 1] else noun },
            );
            separator = ", ";
        }
        if (report.cached_tests > 0) try w.print(
            " ({d} cached: passed before with these same files; not run again)",
            .{report.cached_tests},
        );
        if (report.ok_uncounted > 0) {
            // The runner printed no count: the text names the packages and says that they ran.
            if (report.uncounted_items.len == report.ok_uncounted) {
                try w.writeAll(separator);
                for (report.uncounted_items, 0..) |item, i| try w.print(
                    "{s}{s}",
                    .{ if (i > 0) ", " else "", item },
                );
                try w.writeAll(" ran and passed (no test count printed)");
            } else {
                try w.print(
                    "{s}{d} package{s} ran and passed (no test count printed)",
                    .{ separator, report.ok_uncounted, if (report.ok_uncounted == 1) "" else "s" },
                );
            }
            separator = ", ";
        }
        if (report.cached > 0 and report.cached_tests == 0) try w.print(
            "{s}{d} cached (passed before with these same files; not run again)",
            .{ separator, report.cached },
        );
    } else if (report.not_ran.len > 0) {
        try w.print("FAIL: the {s} did not run: {s}", .{ noun, report.not_ran });
        return;
    } else if (none_ran(report)) {
        try w.print("FAIL 0 {s} ran", .{noun});
    } else {
        try w.print(
            "FAIL {d} of {d} {s}",
            .{ report.failed, report.passed +| report.failed, noun },
        );
        if (report.timed_out) {
            try w.writeAll(" (timed out)");
        } else if (exit_code != 0 and report.failed == 0) {
            try w.print(" (exit {d})", .{exit_code});
        }
    }
    var crash_leaks: usize = 0;
    for (report.leaks) |l| {
        if (l.after_crash) crash_leaks += 1;
    }
    if (report.leaks.len > crash_leaks) try w.print(
        ", {d} memory problems (leaks)",
        .{report.leaks.len - crash_leaks},
    );
    if (crash_leaks > 0) try w.print(
        ", {d} leak{s} after a crash (its consequence: the crash skipped the frees)",
        .{ crash_leaks, if (crash_leaks == 1) "" else "s" },
    );
    // A pass that says nothing of memory would send the agent to the leaks: it says there are none.
    if (ok and report.tracks_leaks and report.leaks.len == 0) try w.writeAll(", 0 leaks");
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
/// file as `name: message` lines, then rows per file of the top frame,
/// `"path"[n]{line,test,message,in,last_change,code:raw}:` on the first group (in and
/// last_change only when a row has one).
fn failures_text(w: *Writer, shown: []const Failure, total: usize) Writer.Error!void {
    if (total > shown.len) try w.print("\nshown: {d} of {d} failures", .{ shown.len, total });
    var has_in = false;
    var has_change = false;
    for (shown) |f| {
        const row = row_of(f);
        if (row.path.len == 0) {
            try w.print("\n{s}: {s}", .{ f.name, first_line(f.message) });
            continue;
        }
        if (row.in.len > 0) has_in = true;
        if (f.commit.len > 0) has_change = true;
    }
    var group: u32 = 0;
    for (shown, 0..) |f, i| {
        const path = row_of(f).path;
        if (path.len == 0 or seen_before(shown[0..i], path)) continue;
        var n: u32 = 0;
        for (shown) |g| {
            if (std.mem.eql(u8, row_of(g).path, path)) n += 1;
        }
        try w.writeByte('\n');
        try model_text.key(w, path);
        try w.print("[{d}]", .{n});
        if (group == 0) try w.print("{{line,test,message,{s}{s}code:raw}}", .{
            if (has_in) "in," else "",
            if (has_change) "last_change," else "",
        });
        try w.writeByte(':');
        group += 1;
        for (shown) |g| {
            const row = row_of(g);
            if (!std.mem.eql(u8, row.path, path)) continue;
            try w.print("\n  {d},", .{row.line});
            try model_text.cell(w, g.name);
            try w.writeByte(',');
            try model_text.cell(w, first_line(g.message));
            try w.writeByte(',');
            if (has_in) {
                try model_text.cell(w, row.in);
                try w.writeByte(',');
            }
            if (has_change) {
                try write_last_change(w, g.commit);
                try w.writeByte(',');
            }
            try model_text.raw(w, row.code);
        }
    }
}

const LAST_CHANGE_BYTES_MAX: usize = 80;

fn write_last_change(w: *Writer, commit: []const u8) Writer.Error!void {
    if (commit.len <= LAST_CHANGE_BYTES_MAX) return model_text.cell(w, commit);
    var cut: usize = LAST_CHANGE_BYTES_MAX - 3;
    while (cut > 0 and (commit[cut] & 0xC0) == 0x80) cut -= 1;
    var buf: [LAST_CHANGE_BYTES_MAX]u8 = undefined;
    @memcpy(buf[0..cut], commit[0..cut]);
    @memcpy(buf[cut .. cut + 3], "...");
    return model_text.cell(w, buf[0 .. cut + 3]);
}
/// frame's definition when it is not the test itself, and the frame's line.
const Row = struct { path: []const u8, line: u32, in: []const u8 = "", code: []const u8 = "" };

fn row_of(f: Failure) Row {
    if (f.frames.len == 0) return .{ .path = f.path, .line = f.line };
    const top = f.frames[0];
    // The test's own definition says nothing the name does not: "pkg.test_x" in test_x, or
    // in test.test_x (a Zig test block's frame).
    const dot = if (std.mem.findScalarLast(u8, f.name, '.')) |d| d + 1 else 0;
    const short = f.name[dot..];
    const symbol = top.symbol;
    const own = std.mem.eql(u8, symbol, short) or (std.mem.startsWith(u8, symbol, "test.") and
        std.mem.eql(u8, symbol["test.".len..], short));
    return .{
        .path = top.path,
        .line = top.line,
        .in = if (own) "" else top.symbol,
        .code = top.text,
    };
}

fn seen_before(earlier: []const Failure, path: []const u8) bool {
    for (earlier) |f| {
        if (std.mem.eql(u8, row_of(f).path, path)) return true;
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

/// The locations in a failure's log, in order and once each, at most LOG_FRAMES_MAX:
/// "[file.odin:12:name()]", "path(12:5)", "path:12[:5]" and `File "x.py", line 12, in f`. The
/// paths are as printed; the symbol is the printed function, if any. A path without a file
/// extension (a time, a ratio) is no frame.
pub fn log_frames(arena: Allocator, log: []const u8) Allocator.Error![]const Frame {
    var out: std.ArrayList(Frame) = .empty;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (out.items.len == LOG_FRAMES_MAX) break;
        if (std.mem.find(u8, line, "File \"")) |i| {
            const rest = line[i + "File \"".len ..];
            const quote = std.mem.findScalar(u8, rest, '"') orelse continue;
            if (quote == 0) continue;
            const after = rest[quote + 1 ..];
            const at = std.mem.find(u8, after, "line ") orelse continue;
            var symbol: []const u8 = "";
            if (std.mem.find(u8, after, ", in ")) |k| {
                symbol = std.mem.trim(u8, after[k + ", in ".len ..], &std.ascii.whitespace);
            }
            try add_frame(arena, &out, .{
                .path = rest[0..quote],
                .line = leading_number(after[at + "line ".len ..]).value,
                .symbol = symbol,
            });
            continue;
        }
        var words = std.mem.tokenizeAny(u8, line, &std.ascii.whitespace);
        while (words.next()) |word| {
            var t = std.mem.trimEnd(u8, std.mem.trim(u8, word, "[]\"'`,;"), ":");
            // path(12:5)
            if (std.mem.findScalar(u8, t, '(')) |open| {
                if (open > 0 and std.mem.endsWith(u8, t, ")")) {
                    const inner = t[open + 1 .. t.len - 1];
                    const n = leading_number(inner);
                    if (n.len > 0 and n.len < inner.len and inner[n.len] == ':') {
                        try add_frame(arena, &out, .{ .path = t[0..open], .line = n.value });
                        continue;
                    }
                }
            }
            t = std.mem.trim(u8, t, "()");
            const colon = std.mem.findScalar(u8, t, ':') orelse continue;
            if (colon == 0) continue;
            const rest = t[colon + 1 ..];
            const n = leading_number(rest);
            if (n.len == 0) continue;
            var frame: Frame = .{ .path = t[0..colon], .line = n.value };
            if (n.len < rest.len and rest[n.len] == ':') {
                const more = rest[n.len + 1 ..];
                if (leading_number(more).len == 0) {
                    frame.symbol = if (std.mem.endsWith(u8, more, "()"))
                        more[0 .. more.len - 2]
                    else
                        more;
                }
            }
            try add_frame(arena, &out, frame);
        }
    }
    return out.items;
}

fn add_frame(arena: Allocator, out: *std.ArrayList(Frame), frame: Frame) Allocator.Error!void {
    if (out.items.len == LOG_FRAMES_MAX or frame.line == 0 or !has_extension(frame.path)) return;
    for (out.items) |x| {
        if (x.line == frame.line and std.mem.eql(u8, x.path, frame.path)) return;
    }
    try out.append(arena, frame);
}

/// The digits that start `text` as a number (0 when too big) and their count.
fn leading_number(text: []const u8) struct { value: u32, len: usize } {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return .{ .value = std.fmt.parseInt(u32, text[0..end], 10) catch 0, .len = end };
}

/// Whether `path` ends in a file extension: "a.odin", "src/x.go"; not "2026-11-11 09", "1.5".
fn has_extension(path: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return false;
    const start = if (std.mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else 0;
    if (dot <= start or std.mem.findAny(u8, path, " \t") != null) return false;
    const extension = path[dot + 1 ..];
    if (extension.len == 0 or extension.len > 5 or !std.ascii.isAlphabetic(extension[0])) {
        return false;
    }
    for (extension) |byte| if (!std.ascii.isAlphanumeric(byte)) return false;
    return true;
}

test "test_report: the frame forms of a log, once each, in order; a time or a ratio is none" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const log =
        \\[FATAL] --- [2026-11-11 09:33:43] [zz_probe_test.odin:25:test_zz_probe_assert()] probe
        \\/root/src/a/b.odin(12:5) Index 5 is out of range 0..<3
        \\    at render (src/web/app.js:40:7)
        \\  /home/u/x/y.go:88 +0x1d
        \\  File "tests/t_x.py", line 30, in test_bad
        \\    a_test.go:7: mismatch
        \\[zz_probe_test.odin:25:test_zz_probe_assert()] again
        \\took 1.5 s, 3:4 ratio
    ;
    const frames = try log_frames(arena_state.allocator(), log);
    const expected = [_]Frame{
        .{ .path = "zz_probe_test.odin", .line = 25, .symbol = "test_zz_probe_assert" },
        .{ .path = "/root/src/a/b.odin", .line = 12 },
        .{ .path = "src/web/app.js", .line = 40 },
        .{ .path = "/home/u/x/y.go", .line = 88 },
        .{ .path = "tests/t_x.py", .line = 30, .symbol = "test_bad" },
        .{ .path = "a_test.go", .line = 7 },
    };
    try std.testing.expectEqual(expected.len, frames.len);
    for (expected, frames) |want, got| {
        try std.testing.expectEqualStrings(want.path, got.path);
        try std.testing.expectEqual(want.line, got.line);
        try std.testing.expectEqualStrings(want.symbol, got.symbol);
    }
}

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

test "test_report lines: FAIL lines are not failures" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try parse_lines(
        arena_state.allocator(),
        "FAIL t1\nmore detail\n--- FAIL: TestX (0.00s)\nFAIL: test_y: boom\nFAIL\tpkg " ++
            "0.1s\nFAILED x\n",
    );
    try testing.expectEqual(@as(u32, 0), r.failed);
    try testing.expectEqual(0, r.failures.len);
}

test "test_report lines: count words give no counts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const counted = try parse_lines(arena, "ok a\n7 passed; 1 failed; 2 skipped\n");
    try testing.expectEqual(@as(u32, 0), counted.passed);
    try testing.expectEqual(@as(u32, 0), counted.failed);
    try testing.expectEqual(@as(u32, 0), counted.skipped);
    const more = try parse_lines(arena, "FAIL a\nFAIL b\n3 passed, 1 failed\n");
    try testing.expectEqual(@as(u32, 0), more.failed);
    try testing.expectEqual(@as(u32, 0), more.passed);
    const none = try parse_lines(arena, "nothing here\n");
    try testing.expectEqual(@as(u32, 0), none.failed);
    try testing.expectEqual(@as(u32, 0), none.passed);
}

test "test_report lines: an error diagnostic is one failure; a note and a warning are not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try parse_lines(
        arena_state.allocator(),
        "src/a.zig:2:5: error: boom\nsrc/b.zig:3: note: see\nsrc/c.zig:4: warning: unused\n",
    );
    try testing.expectEqual(@as(u32, 1), r.failed);
    try testing.expectEqual(1, r.failures.len);
    const f = r.failures[0];
    try testing.expectEqualStrings("src/a.zig", f.name);
    try testing.expectEqualStrings("src/a.zig", f.path);
    try testing.expectEqual(@as(u32, 2), f.line);
    try testing.expectEqualStrings("boom", f.message);
    try testing.expectEqualStrings("src/a.zig:2:5: error: boom", f.log_excerpt);
}

test "test_report: a failed run with no result is one failure; a not-started one says why" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try without_result(
        arena,
        .{},
        .tests,
        2,
        "",
        "./t.sh",
        "\n  precheck failed\nmore\n",
    );
    try testing.expectEqual(@as(u32, 1), plain.failed);
    try testing.expectEqualStrings("tests", plain.failures[0].name);
    try testing.expectEqualStrings(
        "exit 2, no test result: precheck failed",
        plain.failures[0].message,
    );
    try testing.expectEqualStrings("", plain.not_ran);
    const missing = try without_result(
        arena,
        .{},
        .tests,
        127,
        "",
        "./t.sh",
        "bash: ./t.sh: not found\n",
    );
    try testing.expectEqualStrings(
        "did not run: not started: command not found (exit 127)",
        missing.failures[0].message,
    );
    try testing.expectEqualStrings(
        "not started: command not found (exit 127)\ncommand: ./t.sh\nlast output:\n  bash: " ++
            "./t.sh: not found",
        missing.not_ran,
    );
    const stopped = try without_result(arena, .{}, .headless, -1, TIMED_OUT, "h.sh", "");
    try testing.expectEqualStrings("did not run: " ++ TIMED_OUT, stopped.failures[0].message);
    try testing.expectEqualStrings(TIMED_OUT ++ "\ncommand: h.sh", stopped.not_ran);
}

test "test_report: a run with no result quotes its first output line, not bash's stderr label" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { output: []const u8, message: []const u8 };
    const cases = [_]Case{
        // stdout only.
        .{ .output = "out-complaint\n", .message = "exit 2, no test result: out-complaint" },
        // stderr only: bash's output starts with its label line.
        .{
            .output = "\n[stderr]\nrunner-complaint\n",
            .message = "exit 2, no test result: runner-complaint",
        },
        // Both: bash puts stdout first, then the label and stderr.
        .{
            .output = "out-first\n[stderr]\nerr-second\n",
            .message = "exit 2, no test result: out-first",
        },
    };
    for (cases) |case| {
        const report = try without_result(arena, .{}, .tests, 2, "", "./t.sh", case.output);
        try testing.expectEqualStrings(case.message, report.failures[0].message);
    }
}

test "test_report: without_result prefers compiler error over sliced command tail" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(
        arena,
        "server/src/a.zig:12:5: error: no field named 'files'\nfailed command: zig",
    );
    for (0..60) |_| try out.appendSlice(arena, " -I zig-pkg/ghostty-1.4.1/pkg/wuffs/include");
    try out.append(arena, '\n');
    const report = try without_result(arena, .{}, .tests, 1, "", "zig build test", out.items);
    try testing.expectEqualStrings(
        "exit 1, no test result: server/src/a.zig:12:5: error: no field named 'files'",
        report.failures[0].message,
    );
}

test "test_report tap: passes, skips and todos, a failure's YAML message and place" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try parse(arena_state.allocator(), .tap,
        \\TAP version 13
        \\1..4
        \\ok 1 - adds
        \\not ok 2 - divides
        \\  ---
        \\  message: 'expected 2'
        \\  at: src/math.test.js:17:9
        \\  ...
        \\ok 3 - skip me # SKIP not here
        \\not ok 4 - todo # TODO later
        \\
    );
    try testing.expectEqual(@as(u32, 1), r.passed);
    try testing.expectEqual(@as(u32, 2), r.skipped);
    try testing.expectEqual(@as(u32, 1), r.failed);
    try testing.expectEqualStrings("divides", r.failures[0].name);
    try testing.expectEqualStrings("expected 2", r.failures[0].message);
    try testing.expectEqualStrings("src/math.test.js", r.failures[0].path);
    try testing.expectEqual(@as(u32, 17), r.failures[0].line);
}

test "test_report junit: passes, skips, a failure's attributes, a CDATA body; not XML is one failure" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try parse(arena, .junit,
        \\<?xml version="1.0"?>
        \\<testsuites><testsuite name="s">
        \\<testcase classname="pkg.A" name="ok_one"/>
        \\<testcase classname="pkg.A" name="bad" file="a/b_test.py" line="30"><failure message="assert 1 == 2">trace
        \\a/b_test.py:31: AssertionError</failure></testcase>
        \\<testcase classname="pkg.A" name="later"><failure><![CDATA[Traceback
        \\  x/y.py:9: in later <a & b>]]></failure></testcase>
        \\<testcase classname="pkg.A" name="sk"><skipped/></testcase>
        \\</testsuite></testsuites>
    );
    try testing.expectEqual(@as(u32, 1), r.passed);
    try testing.expectEqual(@as(u32, 1), r.skipped);
    try testing.expectEqual(@as(u32, 2), r.failed);
    try testing.expectEqualStrings("bad", r.failures[0].name);
    try testing.expectEqualStrings("pkg.A", r.failures[0].pkg);
    try testing.expectEqualStrings("a/b_test.py", r.failures[0].path);
    try testing.expectEqual(@as(u32, 30), r.failures[0].line);
    try testing.expectEqualStrings("assert 1 == 2", r.failures[0].message);
    try testing.expectEqualStrings("later", r.failures[1].name);
    try testing.expectEqualStrings("x/y.py", r.failures[1].path);
    try testing.expectEqual(@as(u32, 9), r.failures[1].line);
    try testing.expectEqualStrings("Traceback", r.failures[1].message);
    try testing.expect(std.mem.endsWith(u8, r.failures[1].log_excerpt, "in later <a & b>"));
    const bad = try parse(arena, .junit, "not xml <");
    try testing.expectEqual(@as(u32, 1), bad.failed);
    try testing.expectEqualStrings("junit", bad.failures[0].name);
}

test "test_report lines: a go diagnostic is a failure; a warning is not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try parse(
        arena_state.allocator(),
        .lines,
        "running\nsrc/a.go:12:3: want 1, got 2\nsrc/a.go:4: warning: unused\nok\n",
    );
    try testing.expectEqual(@as(u32, 1), r.failed);
    try testing.expectEqual(@as(u32, 12), r.failures[0].line);
    try testing.expectEqualStrings("want 1, got 2", r.failures[0].message);
}

test "test_report: real producers' output (node TAP, pytest JUnit, ruff concise)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tap = try parse(arena, .tap, @embedFile("testdata/test_report/node_tap.txt"));
    try testing.expectEqual(@as(u32, 1), tap.passed);
    try testing.expectEqual(@as(u32, 1), tap.skipped);
    try testing.expectEqual(@as(u32, 1), tap.failed);
    try testing.expectEqualStrings("divides", tap.failures[0].name);
    try testing.expectEqualStrings(
        "Expected values to be strictly equal:",
        tap.failures[0].message,
    );
    try testing.expectEqualStrings(
        "/private/tmp/yw6085/gen/test/math.test.mjs",
        tap.failures[0].path,
    );
    try testing.expectEqual(@as(u32, 8), tap.failures[0].line);
    try testing.expect(std.mem.find(u8, tap.failures[0].log_excerpt, "2 !== 3") != null);
    const junit = try parse(arena, .junit, @embedFile("testdata/test_report/pytest_junit.xml"));
    try testing.expectEqual(@as(u32, 1), junit.passed);
    try testing.expectEqual(@as(u32, 1), junit.skipped);
    try testing.expectEqual(@as(u32, 1), junit.failed);
    try testing.expectEqualStrings("test_bad", junit.failures[0].name);
    try testing.expectEqualStrings("assert 2 == 3", junit.failures[0].message);
    try testing.expectEqualStrings("py/test_calc.py", junit.failures[0].path);
    try testing.expectEqual(@as(u32, 10), junit.failures[0].line);
    try testing.expect(
        std.mem.find(u8, junit.failures[0].log_excerpt, ">       assert total == 3") != null,
    );
    const ruff = try parse(arena, .lines, @embedFile("testdata/test_report/ruff_concise.txt"));
    try testing.expectEqual(@as(u32, 3), ruff.failed);
    try testing.expectEqualStrings("py/lint_me.py", ruff.failures[2].path);
    try testing.expectEqual(@as(u32, 6), ruff.failures[2].line);
    try testing.expectEqualStrings(
        "F821 Undefined name `undefined_name`",
        ruff.failures[2].message,
    );
}

test "test_report headless: failed scripts with their line, step and got; the count line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try parse(arena_state.allocator(), .headless,
        \\FAIL testdata/headless/a.txt
        \\     script line 3: expect: "Saved" not drawn
        \\FAIL testdata/headless/b.txt (timeout after 120 s)
        \\ok   1 of 3 scripts
        \\
    );
    try testing.expectEqual(@as(u32, 1), r.passed);
    try testing.expectEqual(@as(u32, 2), r.failed);
    try testing.expect(r.timed_out);
    try testing.expectEqual(@as(u32, 3), r.scripts[0].line);
    try testing.expectEqualStrings("expect", r.scripts[0].step);
    try testing.expectEqualStrings("\"Saved\" not drawn", r.scripts[0].got);
    try testing.expectEqualStrings("timeout after 120 s", r.scripts[1].got);
}

test "test_report text: uncounted and cached packages, leaks, 0 leaks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = [_][]const u8{"src/plain"};
    try testing.expectEqualStrings(
        "ok src/plain ran and passed (no test count printed), 2 cached (passed before with " ++
            "these same files; not run again), 0 leaks",
        try report_text(
            arena,
            .{ .ok_uncounted = 1, .uncounted_items = &items, .cached = 2, .tracks_leaks = true },
            true,
            .tests,
            0,
            FAILURES_SHOWN_MAX,
        ),
    );
    try testing.expectEqualStrings(
        "ok 3 tests, 2 packages ran and passed (no test count printed)",
        try report_text(
            arena,
            .{ .passed = 3, .ok_uncounted = 2 },
            true,
            .tests,
            0,
            FAILURES_SHOWN_MAX,
        ),
    );
    const leaks = [_]Leak{ .{ .name = "a" }, .{ .name = "b", .after_crash = true } };
    try testing.expectEqualStrings(
        "FAIL 1 of 1 tests, 1 memory problems (leaks), 1 leak after a crash (its consequence: " ++
            "the crash skipped the frees)",
        try report_text(arena, .{ .failed = 1, .leaks = &leaks }, false, .tests, 1, 0),
    );
}

test "test_report text: pass, failures by file, not ran and nothing ran" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "ok 1 test",
        try report_text(arena, .{ .passed = 1 }, true, .tests, 0, FAILURES_SHOWN_MAX),
    );
    try testing.expectEqualStrings(
        "ok 0 scripts",
        try report_text(arena, .{}, true, .headless, 0, FAILURES_SHOWN_MAX),
    );
    const failures = [_]Failure{
        .{ .name = "t1", .message = "boom\nmore" },
        .{ .name = "a.zig", .path = "a.zig", .line = 3, .message = "bad" },
        .{ .name = "a.zig", .path = "a.zig", .line = 9, .message = "worse" },
    };
    try testing.expectEqualStrings(
        "FAIL 3 of 5 tests\nshown: 2 of 3 failures\nt1: " ++
            "boom\n\"a.zig\"[1]{line,test,message,code:raw}:\n  3,a.zig,bad,",
        try report_text(
            arena,
            .{ .passed = 2, .failed = 3, .failures = &failures },
            false,
            .tests,
            1,
            2,
        ),
    );
    try testing.expectEqualStrings(
        "FAIL 0 of 0 tests (exit 2)",
        try report_text(arena, .{}, false, .tests, 2, FAILURES_SHOWN_MAX),
    );
    try testing.expectEqualStrings(
        "FAIL: the tests did not run: timed out",
        try report_text(arena, .{ .not_ran = "timed out" }, false, .tests, -1, FAILURES_SHOWN_MAX),
    );
    const no_match = [_]Failure{.{ .name = NO_MATCH, .message = "no test named x" }};
    try testing.expectEqualStrings(
        "FAIL 0 tests ran\nno test matched: no test named x",
        try report_text(
            arena,
            .{ .failed = 1, .failures = &no_match },
            false,
            .tests,
            1,
            FAILURES_SHOWN_MAX,
        ),
    );
}

test "test_report text: a run that did not run names why, its command and its last line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { exit_code: i64, cause: []const u8, output: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{
            .exit_code = 127,
            .cause = "",
            .output = "sh: ./run-tests: not found\n",
            .want = "not started: command not found (exit 127)",
        },
        .{
            .exit_code = 126,
            .cause = "",
            .output = "sh: ./run-tests: Permission denied\n",
            .want = "not started: permission denied or not executable (exit 126)",
        },
        .{
            .exit_code = 137,
            .cause = "",
            .output = "about to die\n",
            .want = "killed by signal SIGKILL (exit 137)",
        },
        .{ .exit_code = -1, .cause = TIMED_OUT, .output = "slow test\n", .want = "timed out" },
        .{ .exit_code = -1, .cause = INTERRUPTED, .output = "slow test\n", .want = "interrupted" },
    };
    for (cases) |case| {
        const report = try without_result(
            arena,
            .{},
            .tests,
            case.exit_code,
            case.cause,
            "./run-tests",
            case.output,
        );
        try testing.expectEqual(@as(u32, 1), report.failed);
        const text = try report_text(
            arena,
            report,
            false,
            .tests,
            case.exit_code,
            FAILURES_SHOWN_MAX,
        );
        try testing.expect(std.mem.startsWith(u8, text, "FAIL"));
        const why = try arena.print("did not run: {s}", .{case.want});
        try testing.expect(std.mem.find(u8, text, why) != null);
        try testing.expect(std.mem.find(u8, text, "command: ./run-tests") != null);
        const last = std.mem.trim(u8, case.output, "\n");
        try testing.expect(std.mem.find(u8, text, last) != null);
        try testing.expect(std.mem.find(u8, text, "0 errors") == null);
        try testing.expect(std.mem.find(u8, text, "no problems") == null);
    }
}

test "test_report: attach_snippets adds bounded source context for failing test locations" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/calc_test.zig",
        .data = "test \"add\" {\n    const got = 2 + 2;\n    try expectEqual(5, got);\n}\n",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const failures = [_]Failure{.{
        .name = "add",
        .path = "src/calc_test.zig",
        .line = 3,
        .message = "expected 5, found 4",
    }};
    const rep: Report = .{ .failed = 1, .failures = &failures };
    const base = try report_text(arena, rep, false, .tests, 1, FAILURES_SHOWN_MAX);
    const with_ctx = try attach_snippets(arena, testing.io, root, base, rep, FAILURES_SHOWN_MAX);
    try testing.expect(std.mem.find(u8, with_ctx, "--- src/calc_test.zig:3") != null);
    try testing.expect(
        std.mem.find(u8, with_ctx, ">    3 |     try expectEqual(5, got);") != null,
    );
}

test "test_report: attach_snippets covers ±10 lines for compile errors and raw log excerpts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var content: std.ArrayList(u8) = .empty;
    for (1..31) |i| try content.print(arena, "const n_{d} = {d};\n", .{ i, i });
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "src/compile_err.zig", .data = content.items },
    );
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    const compile_failures = [_]Failure{.{
        .name = "build",
        .path = "src/compile_err.zig",
        .line = 15,
        .message = "undeclared identifier",
    }};
    const compile_rep: Report = .{ .failed = 1, .failures = &compile_failures };
    const base_compile = try report_text(arena, compile_rep, false, .tests, 1, FAILURES_SHOWN_MAX);
    const with_compile = try attach_snippets(
        arena,
        testing.io,
        root,
        base_compile,
        compile_rep,
        FAILURES_SHOWN_MAX,
    );
    try testing.expect(
        std.mem.find(u8, with_compile, "--- src/compile_err.zig:15 (lines 5-25) ---") != null,
    );
    try testing.expect(std.mem.find(u8, with_compile, "     5 | const n_5 = 5;") != null);
    try testing.expect(std.mem.find(u8, with_compile, ">   15 | const n_15 = 15;") != null);
    try testing.expect(std.mem.find(u8, with_compile, "    25 | const n_25 = 25;") != null);

    // Fallback when a failure has no parsed path/line but log_excerpt holds compiler diagnostics.
    const raw_rep = try without_result(
        arena,
        .{},
        .tests,
        1,
        "",
        "zig build test_server",
        "src/compile_err.zig:15:10: error: undeclared identifier\n",
    );
    const base_raw = try report_text(arena, raw_rep, false, .tests, 1, FAILURES_SHOWN_MAX);
    const with_raw = try attach_snippets(
        arena,
        testing.io,
        root,
        base_raw,
        raw_rep,
        FAILURES_SHOWN_MAX,
    );
    try testing.expect(
        std.mem.find(u8, with_raw, "--- src/compile_err.zig:15 (lines 5-25) ---") != null,
    );
    // Idempotent if called again.
    const again = try attach_snippets(
        arena,
        testing.io,
        root,
        with_raw,
        raw_rep,
        FAILURES_SHOWN_MAX,
    );
    try testing.expectEqualStrings(with_raw, again);
}

test "test_report: last_change truncates long commit subjects UTF-8 safely" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var long_commit: std.ArrayList(u8) = .empty;
    // 76 ASCII bytes + a 3-byte UTF-8 char ("é" / "€") straddling byte 77.
    for (0..76) |_| try long_commit.append(arena, 'a');
    try long_commit.appendSlice(arena, "€tail-beyond-limit");
    const failures = [_]Failure{.{
        .name = "pkg.test_long",
        .path = "src/a.zig",
        .line = 10,
        .message = "boom",
        .commit = long_commit.items,
    }};
    var out: Writer.Allocating = .init(arena);
    try failures_text(&out.writer, &failures, 1);
    const rendered = out.written();
    try testing.expect(std.unicode.utf8ValidateSlice(rendered));
    try testing.expect(std.mem.find(u8, rendered, "...") != null);
    try testing.expect(std.mem.find(u8, rendered, long_commit.items) == null);
}
