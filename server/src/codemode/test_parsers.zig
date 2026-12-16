//! The parsers of the test runners' own output: cargo test, go test, pytest, zig test and the Odin
//! test runner (core:testing, and the FAIL / ok / cached lines of a runner script like test.sh).
//! Each reads the plain output, with no special output mode, into a test_report.Report.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const test_report = @import("test_report.zig");

const Report = test_report.Report;
const Failure = test_report.Failure;
const Leak = test_report.Leak;
const Frame = test_report.Frame;

/// The bytes of output lines a failure's excerpt collects.
const EXCERPT_MAX: usize = 1200;
/// The lines of a package's output the Odin parser keeps for a failure with no known cause.
const TAIL_LINES_MAX: usize = 400;
/// The lines of that tail the failure quotes.
const TAIL_SHOWN: usize = 15;
/// The other errors of an Odin test its message quotes, and the bytes of each.
const MORE_SHOWN: u32 = 3;
const MORE_BYTES: usize = 160;
/// The most tests, packages or lines a parser keeps in its lists.
const ITEMS_MAX: usize = test_report.FAILURES_MAX;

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

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, WHITESPACE);
}

fn starts(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

fn ends(s: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, s, suffix);
}

fn has(s: []const u8, part: []const u8) bool {
    return std.mem.find(u8, s, part) != null;
}

const Leading = struct { n: u32, len: usize };

/// The number at the start of `s` (saturated) and its digit count (0: none).
fn leading_int(s: []const u8) Leading {
    var n: u32 = 0;
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) n = n *| 10 +| (s[i] - '0');
    return .{ .n = n, .len = i };
}

/// `s` as a whole decimal number, with an optional sign; null: it is not one.
fn int_of(s: []const u8) ?i64 {
    const digits = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) s[1..] else s;
    if (digits.len == 0) return null;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(i64, s, 10) catch null;
}

const Location = struct { path: []const u8 = "", line: u32 = 0, ok: bool = false };

/// "path:12:5" or "path:12" (trailing colons dropped).
fn loc_of(s: []const u8) Location {
    const t = std.mem.trimEnd(u8, trim(s), ":");
    const a = std.mem.findScalar(u8, t, ':') orelse return .{};
    if (a == 0) return .{};
    const number = leading_int(t[a + 1 ..]);
    if (number.len == 0) return .{};
    return .{ .path = t[0..a], .line = number.n, .ok = true };
}

/// The words of `s`, split at whitespace.
fn fields(arena: Allocator, s: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, WHITESPACE);
    while (it.next()) |word| try out.append(arena, word);
    return out.items;
}

/// A test being read: its location, message and the output lines of its excerpt.
const Pending = struct {
    name: []const u8,
    path: []const u8 = "",
    line: u32 = 0,
    message: []const u8 = "",
    excerpt: Excerpt = .{},
    failed: bool = false,

    fn add_line(p: *Pending, arena: Allocator, s: []const u8) Allocator.Error!void {
        try p.excerpt.add(arena, s);
    }

    fn failure(p: *const Pending) Failure {
        return .{
            .name = p.name,
            .path = p.path,
            .line = p.line,
            .message = if (p.message.len > 0) p.message else "failed",
            .log_excerpt = p.excerpt.text(),
        };
    }
};

/// Output lines joined by newlines: a line joins while the lines so far, each with its newline,
/// are under EXCERPT_MAX bytes.
const Excerpt = struct {
    list: std.ArrayList(u8) = .empty,
    lines: u32 = 0,

    fn add(e: *Excerpt, arena: Allocator, s: []const u8) Allocator.Error!void {
        // The lines so far, each with its newline.
        const used = e.list.items.len + @intFromBool(e.lines > 0);
        if (used >= EXCERPT_MAX) return;
        if (e.lines > 0) try e.list.append(arena, '\n');
        try e.list.appendSlice(arena, s);
        e.lines += 1;
    }

    fn text(e: *const Excerpt) []const u8 {
        return std.mem.trimEnd(u8, e.list.items, WHITESPACE);
    }
};

/// The tests read so far, in the order they first showed.
const Tests = struct {
    items: std.ArrayList(Pending) = .empty,

    /// The index of the test of that name; a new one when none.
    fn get(tests: *Tests, arena: Allocator, name: []const u8) Allocator.Error!usize {
        for (tests.items.items, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, name)) return i;
        }
        if (tests.items.items.len >= ITEMS_MAX) return tests.items.items.len - 1;
        try tests.items.append(arena, .{ .name = name });
        return tests.items.items.len - 1;
    }
};

/// The failures of a parse and the state of a build error being read.
const Out = struct {
    failures: std.ArrayList(Failure) = .empty,
    /// The first line of an "error…" whose location comes on a later "--> path:line:col" line.
    error_message: []const u8 = "",

    fn add(out: *Out, arena: Allocator, f: Failure) Allocator.Error!void {
        if (out.failures.items.len < ITEMS_MAX) try out.failures.append(arena, f);
    }

    /// A build error in a test run's output is a failure named "build": a `path:line:col: msg`
    /// error line, or an "error…" line followed by "--> path:line:col". True: the line was one.
    fn build_error(out: *Out, arena: Allocator, s: []const u8) Allocator.Error!bool {
        const t = trim(s);
        if ((starts(t, "error") and !starts(t, "error:")) or starts(t, "error: ")) {
            out.error_message = t;
            return false;
        }
        if (starts(t, "--> ") and out.error_message.len > 0) {
            const loc = loc_of(t[4..]);
            if (!loc.ok) return false;
            try out.add(
                arena,
                .{
                    .name = "build",
                    .path = loc.path,
                    .line = loc.line,
                    .message = out.error_message,
                    .log_excerpt = s,
                },
            );
            out.error_message = "";
            return true;
        }
        const d = test_report.parse_line(s) orelse return false;
        switch (d.severity) {
            .warning, .note => return false,
            .@"error", .issue => {
                try out.add(
                    arena,
                    .{
                        .name = "build",
                        .path = d.path,
                        .line = d.line,
                        .message = d.message,
                        .log_excerpt = s,
                    },
                );
                return true;
            },
        }
    }

    fn report(out: *const Out, base: Report) Report {
        var r = base;
        r.failures = out.failures.items;
        r.failed = @intCast(out.failures.items.len);
        return r;
    }
};

/// cargo test: "test x ... ok/FAILED/ignored", the "---- x stdout ----" blocks with their panic
/// location and message, build errors.
pub fn parse_cargo(arena: Allocator, text: []const u8) Allocator.Error!Report {
    var r: Report = .{};
    var out: Out = .{};
    var tests: Tests = .{};
    var failed: std.ArrayList([]const u8) = .empty;
    var listed: std.ArrayList(test_report.Passed) = .empty;
    var current: ?usize = null;
    var want_message = false;
    var lines: Lines = .{ .text = text };
    while (lines.next()) |s| {
        if (starts(s, "test ") and ends(s, " ... ok")) {
            r.passed +|= 1;
            try test_report.list_pass(arena, &listed, .{
                .name = s["test ".len .. s.len - " ... ok".len],
            });
            r.listed = listed.items;
            continue;
        }
        if (starts(s, "test ") and ends(s, " ... FAILED")) {
            if (failed.items.len < ITEMS_MAX) try failed.append(
                arena,
                s["test ".len .. s.len - " ... FAILED".len],
            );
            continue;
        }
        if (starts(s, "test ") and ends(s, " ... ignored")) {
            r.skipped +|= 1;
            continue;
        }
        if (starts(s, "---- ") and ends(s, " ----") and s.len >= 10) {
            var name = s[5 .. s.len - 5];
            if (ends(name, " stdout")) name = name[0 .. name.len - " stdout".len];
            current = try tests.get(arena, name);
            continue;
        }
        if (std.mem.eql(u8, s, "failures:") or starts(s, "test result: ")) {
            current = null;
            continue;
        }
        const index = current orelse {
            _ = try out.build_error(arena, s);
            continue;
        };
        const p = &tests.items.items[index];
        try p.add_line(arena, s);
        if (want_message) {
            p.message = trim(s);
            want_message = false;
            continue;
        }
        // "thread 'x' panicked at src/lib.rs:12:5:" (the message on the next line) or
        // "… panicked at 'msg', src/lib.rs:12:5".
        const k = std.mem.find(u8, s, "panicked at ") orelse continue;
        const rest = s[k + "panicked at ".len ..];
        if (starts(rest, "'")) {
            const q = std.mem.findLast(u8, rest, "', ") orelse continue;
            if (q == 0) continue;
            p.message = rest[1..q];
            const loc = loc_of(rest[q + 3 ..]);
            p.path, p.line = .{ loc.path, loc.line };
        } else {
            const loc = loc_of(rest);
            p.path, p.line = .{ loc.path, loc.line };
            want_message = true;
        }
    }
    for (failed.items) |name| {
        const index = try tests.get(arena, name);
        try out.add(arena, tests.items.items[index].failure());
    }
    return out.report(r);
}

/// go test: === RUN, --- FAIL/PASS/SKIP, panics, "file_test.go:12: msg" lines, build errors.
pub fn parse_gotest(arena: Allocator, text: []const u8) Allocator.Error!Report {
    var r: Report = .{};
    var out: Out = .{};
    var tests: Tests = .{};
    var current: ?usize = null;
    var panicking = false;
    var listed: std.ArrayList(test_report.Passed) = .empty;
    var package_start: usize = 0;
    var lines: Lines = .{ .text = text };
    while (lines.next()) |s| {
        const t = trim(s);
        if (starts(t, "ok\t")) {
            var summary = std.mem.tokenizeScalar(u8, t["ok\t".len..], '\t');
            if (summary.next()) |package| {
                for (listed.items[package_start..]) |*pass| pass.package = trim(package);
                package_start = listed.items.len;
            }
        }
        if (starts(t, "=== RUN ") or starts(t, "=== CONT ")) {
            const space = std.mem.findScalarPos(u8, t, 4, ' ').?;
            current = try tests.get(arena, trim(t[space + 1 ..]));
            continue;
        }
        if (starts(t, "--- FAIL: ") or starts(t, "--- PASS: ") or starts(t, "--- SKIP: ")) {
            const rest = t["--- FAIL: ".len..];
            const name = rest[0 .. std.mem.findScalar(u8, rest, ' ') orelse rest.len];
            switch (t[4]) {
                'F' => {
                    const index = try tests.get(arena, name);
                    tests.items.items[index].failed = true;
                    current = index;
                },
                'P' => {
                    r.passed +|= 1;
                    try test_report.list_pass(arena, &listed, .{ .name = name });
                    r.listed = listed.items;
                },
                else => r.skipped +|= 1,
            }
            continue;
        }
        if (starts(t, "panic: ")) {
            panicking = true;
            const index = current orelse try tests.get(arena, "panic");
            current = index;
            const p = &tests.items.items[index];
            p.failed = true;
            if (p.message.len == 0) p.message = t;
            try p.add_line(arena, s);
            continue;
        }
        if (panicking) {
            if (current) |index| {
                try tests.items.items[index].add_line(arena, s);
                continue;
            }
        }
        if (try out.build_error(arena, s)) continue;
        const index = current orelse continue;
        if (!starts(s, " ")) continue;
        const p = &tests.items.items[index];
        // "    peak_test.go:12: expected 9, got 8"
        if (std.mem.find(u8, t, ": ")) |k| {
            const loc = loc_of(t[0..k]);
            if (loc.ok and ends(loc.path, ".go") and p.path.len == 0) {
                p.path, p.line = .{ loc.path, loc.line };
                p.message = trim(t[k + 2 ..]);
            }
        }
        try p.add_line(arena, s);
    }
    for (tests.items.items) |*p| {
        if (!p.failed) continue;
        // A parent test fails with its subtest: the subtest is the failure.
        var parent = false;
        for (tests.items.items) |q| {
            if (q.failed and q.name.len > p.name.len and starts(
                q.name,
                p.name,
            ) and q.name[p.name.len] == '/') parent = true;
        }
        if (!parent) try out.add(arena, p.failure());
    }
    return out.report(r);
}

/// pytest (and -q): the FAILURES and ERRORS blocks ("E   " lines, path:line locations), the
/// FAILED and ERROR summary lines, the counts line.
pub fn parse_pytest(arena: Allocator, text: []const u8) Allocator.Error!Report {
    var r: Report = .{};
    var out: Out = .{};
    var tests: Tests = .{};
    // The block's "path:line: …" lines, outermost first.
    var locations: std.ArrayList([]const u8) = .empty;
    var listed: std.ArrayList(test_report.Passed) = .empty;
    var current: ?usize = null;
    var in_failures = false;
    var lines: Lines = .{ .text = text };
    while (lines.next()) |s| {
        if (pytest_pass(s)) |pass| {
            try test_report.list_pass(arena, &listed, pass);
            r.listed = listed.items;
        }
        const lead = leading_int(s);
        if (lead.len > 0 and (starts(s[lead.len..], " failed") or starts(
            s[lead.len..],
            " passed",
        ))) {
            // -q: "3 failed, 1 passed in 0.01s" without the = bar.
            pytest_counts(&r, s);
            continue;
        }
        if (starts(s, "=====") or starts(s, "_____")) {
            var title = std.mem.trim(u8, s, "=_ ");
            try pytest_close(arena, &tests, current, &locations);
            current = null;
            if (s[0] == '=') {
                in_failures = std.meta.stringToEnum(enum { FAILURES, ERRORS }, title) != null;
                // "1 failed, 2 passed in 0.03s"
                pytest_counts(&r, title);
            } else if (in_failures) {
                if (starts(title, "ERROR at setup of ")) title = title["ERROR at setup of ".len..];
                current = try tests.get(arena, title);
            }
            continue;
        }
        if (starts(s, "FAILED ") or starts(s, "ERROR ")) {
            // "FAILED tests/test_m.py::test_peak - assert 8 == 9"
            const rest = s[std.mem.findScalar(u8, s, ' ').? + 1 ..];
            const dash = std.mem.find(u8, rest, " - ");
            const id = if (dash) |d| rest[0..d] else rest;
            const message = if (dash) |d| rest[d + 3 ..] else "";
            const colons = std.mem.find(u8, id, "::");
            const path = if (colons) |c| id[0..c] else id;
            const joined = try std.mem.replaceOwned(
                u8,
                arena,
                if (colons) |c| id[c + 2 ..] else "",
                "::",
                ".",
            );
            const name = if (joined.len == 0) path else joined;
            const p = &tests.items.items[try tests.get(arena, name)];
            if (p.message.len == 0) p.message = message;
            if (p.path.len == 0) p.path = path;
            continue;
        }
        const index = current orelse continue;
        const p = &tests.items.items[index];
        if (starts(s, "E ")) {
            if (p.message.len == 0) p.message = trim(s[1..]);
            try p.add_line(arena, s);
            continue;
        }
        if (std.mem.find(u8, s, ".py:")) |c| {
            if (c > 0 and !starts(s, " ")) {
                const k = std.mem.find(u8, s, ": ");
                if (loc_of(
                    if (k) |at| s[0..at] else s,
                ).ok and locations.items.len < ITEMS_MAX) try locations.append(arena, s);
            }
        }
    }
    try pytest_close(arena, &tests, current, &locations);
    for (tests.items.items) |*p| try out.add(arena, p.failure());
    return out.report(r);
}

/// The end of a block: the deepest location first (where it raised, then its callers up to the
/// test) gives the test's place, and all of them join its excerpt.
fn pytest_close(
    arena: Allocator,
    tests: *Tests,
    current: ?usize,
    locations: *std.ArrayList([]const u8),
) Allocator.Error!void {
    defer locations.clearRetainingCapacity();
    const index = current orelse return;
    const p = &tests.items.items[index];
    var i = locations.items.len;
    while (i > 0) {
        i -= 1;
        const l = locations.items[i];
        if (p.path.len == 0) {
            const k = std.mem.find(u8, l, ": ");
            const loc = loc_of(if (k) |at| l[0..at] else l);
            p.path, p.line = .{ loc.path, loc.line };
        }
        try p.add_line(arena, l);
    }
}

/// A verbose pytest line: path::test or path::class::test, followed by PASSED.
fn pytest_pass(s: []const u8) ?test_report.Passed {
    const id, const status = std.mem.cutScalar(u8, s, ' ') orelse return null;
    if (!starts(status, "PASSED ") and !std.mem.eql(u8, status, "PASSED")) return null;
    const first = std.mem.find(u8, id, "::") orelse return null;
    const last = std.mem.findLast(u8, id, "::").?;
    return .{ .name = id[last + 2 ..], .package = id[0..first] };
}

fn pytest_counts(r: *Report, s: []const u8) void {
    var parts = std.mem.splitSequence(u8, s, ", ");
    while (parts.next()) |part| {
        const lead = leading_int(part);
        if (lead.len == 0) continue;
        assert(lead.len <= part.len);
        if (starts(part[lead.len..], " passed")) r.passed = lead.n;
        if (starts(part[lead.len..], " skipped")) r.skipped = lead.n;
    }
}

// ---- zig test and zig build test ----

/// A `zig build test` summary identifies the format even when run through a script.
pub fn has_zig_build_counts(text: []const u8) bool {
    var lines: Lines = .{ .text = text };
    while (lines.next()) |line| {
        if (starts(line, "Build Summary: ") and zig_counts(line) != null) return true;
    }
    return false;
}

/// The bytes of a Zig failure's message: its lines before the first frame.
const ZIG_MESSAGE_MAX: usize = 600;

/// `zig build test` and `zig test`: an "error: 'MODULE.test.NAME' failed:" block of the build
/// runner, or a "N/M MODULE.test.NAME...FAIL (ERROR)" line of the plain test runner (a test binary
/// run without the build runner, as tools/test_impact.zig runs a filtered one), is a failure with
/// its message and its stack frames (the standard library's are left out); its place is the
/// frame of the test function. A compile error is a "build" failure. The counts come from the
/// "Build Summary" line and from each binary's "N passed; M skipped; K failed." or "All N tests
/// passed." line, summed; a run that printed none and no failure passed with no count.
pub fn parse_zig(arena: Allocator, text: []const u8) Allocator.Error!Report {
    var r: Report = .{};
    var failures: std.ArrayList(Failure) = .empty;
    var frames: std.ArrayList(Frame) = .empty;
    var message: std.ArrayList(u8) = .empty;
    // The failure whose following lines are its message and frames, by the runner that printed
    // it: the build runner indents them, the plain runner does not.
    var open: enum { none, build_runner, plain_runner } = .none;
    // The open failure showed a frame: its message lines are over.
    var framed = false;
    var counted = false;
    // The plain runner's test whose result line has not come yet: its output is the message.
    var running: ?ZigPlain = null;
    var listed: std.ArrayList(test_report.Passed) = .empty;
    var lines: Lines = .{ .text = text };
    while (lines.next()) |s| {
        const block = switch (open) {
            .none => false,
            .build_runner => starts(s, " ") or starts(s, "\t"),
            // The plain runner's frames, each with its indented source line and caret line.
            .plain_runner => starts(s, " ") or starts(s, "\t") or zig_frame(trim(s)) != null,
        };
        if (block) {
            const t = trim(s);
            const f = &failures.items[failures.items.len - 1];
            if (zig_frame(t)) |frame| {
                framed = true;
                if (f.line == 0 and starts(frame.symbol, "test.")) {
                    f.path = frame.path;
                    f.line = frame.line;
                }
                if (!std_frame(
                    frame.path,
                ) and frames.items.len < test_report.FRAMES_MAX) try frames.append(arena, frame);
                f.frames = frames.items;
            } else if (open == .build_runner and !framed) {
                try add_message(arena, &message, t);
                f.message = message.items;
            }
            continue;
        }
        open = .none;
        // The plain runner's step: a test's result line, or the next line of the running test.
        var step: ?ZigResult = null;
        if (zig_plain(s)) |plain| {
            message = .empty;
            frames = .empty;
            framed = false;
            running = plain;
            step = plain.result;
        } else if (zig_counts(s)) |counts| {
            counted = true;
            r.passed +|= counts.passed;
            r.failed +|= counts.failed;
            r.skipped +|= counts.skipped;
            continue;
        } else if (running != null) {
            step = zig_result(s) orelse .{ .output = s };
        }
        if (step) |result| {
            const plain = running.?;
            switch (result) {
                .output => |line| {
                    const t = trim(line);
                    if (zig_frame(t)) |frame| {
                        framed = true;
                        if (frames.items.len < test_report.FRAMES_MAX) {
                            try frames.append(arena, frame);
                        }
                    } else if (!framed) {
                        try add_message(arena, &message, t);
                    }
                },
                .ok => {
                    running = null;
                    try list_zig_pass(arena, &listed, plain.full);
                    r.listed = listed.items;
                },
                .skip => running = null,
                .fail => |err| {
                    running = null;
                    if (try add_plain_failure(arena, &failures, plain, message.items, err)) {
                        const f = &failures.items[failures.items.len - 1];
                        if (frames.items.len > 0) {
                            var kept: std.ArrayList(Frame) = .empty;
                            for (frames.items) |frame| {
                                if (f.line == 0 and starts(frame.symbol, "test.")) {
                                    f.path = frame.path;
                                    f.line = frame.line;
                                }
                                if (!std_frame(frame.path)) try kept.append(arena, frame);
                            }
                            frames = kept;
                            f.frames = frames.items;
                        } else {
                            frames = .empty;
                            framed = false;
                        }
                        open = .plain_runner;
                    }
                },
            }
            continue;
        }
        if (zig_failed(s)) |full| {
            if (failures.items.len >= ITEMS_MAX) continue;
            try failures.append(arena, zig_failure(full, s));
            // Each failure gets its own lists.
            frames = .empty;
            message = .empty;
            open = .build_runner;
            framed = false;
            continue;
        }
        const d = test_report.parse_line(s) orelse continue;
        if (d.severity != .@"error" or failures.items.len >= ITEMS_MAX) continue;
        try failures.append(
            arena,
            .{
                .name = "build",
                .path = d.path,
                .line = d.line,
                .message = d.message,
                .log_excerpt = s,
            },
        );
    }
    // A failure with frames and no source frame of a test keeps its innermost frame's place.
    for (failures.items) |*f| {
        if (f.line == 0 and f.frames.len > 0) {
            f.path = f.frames[0].path;
            f.line = f.frames[0].line;
        }
    }
    r.failures = failures.items;
    r.failed = @max(r.failed, @as(u32, @intCast(failures.items.len)));
    if (!counted and failures.items.len == 0) r.ok_uncounted = 1;
    return r;
}

/// What the plain test runner printed for a test after its "N/M FULL..." start.
const ZigResult = union(enum) {
    ok,
    skip,
    /// "FAIL (ERROR)": the error's name.
    fail: []const u8,
    /// A line of the test's own output; the result comes on a later line.
    output: []const u8,
};

const ZIG_RESULTS = std.StaticStringMap(ZigResult).initComptime(.{
    .{ "OK", ZigResult.ok },
    .{ "SKIP", ZigResult.skip },
});

/// The result that line `s` is; null: the test's output.
fn zig_result(s: []const u8) ?ZigResult {
    if (ZIG_RESULTS.get(s)) |result| return result;
    if (!starts(s, "FAIL (") or !ends(s, ")")) return null;
    return .{ .fail = s["FAIL (".len .. s.len - 1] };
}

/// A line of the plain test runner, "N/M FULL...REST".
const ZigPlain = struct { full: []const u8, result: ZigResult, line: []const u8 };

fn zig_plain(s: []const u8) ?ZigPlain {
    const count, const after = std.mem.cutScalar(u8, s, ' ') orelse return null;
    const left, const right = std.mem.cutScalar(u8, count, '/') orelse return null;
    if (leading_int(left).len != left.len or left.len == 0) return null;
    if (leading_int(right).len != right.len or right.len == 0) return null;
    // A name with "..." in it: a result at the line's end follows the last one.
    const last = std.mem.findLast(u8, after, "...") orelse return null;
    if (zig_result(after[last + "...".len ..])) |result| {
        if (last == 0) return null;
        return .{ .full = after[0..last], .result = result, .line = s };
    }
    const first = std.mem.find(u8, after, "...").?;
    if (first == 0) return null;
    const rest = after[first + "...".len ..];
    return .{ .full = after[0..first], .result = .{ .output = rest }, .line = s };
}

/// The failure of a plain runner's test: its output as the message, else its error. False: the
/// list is full.
fn add_plain_failure(
    arena: Allocator,
    failures: *std.ArrayList(Failure),
    plain: ZigPlain,
    message: []const u8,
    err: []const u8,
) Allocator.Error!bool {
    if (failures.items.len >= ITEMS_MAX) return false;
    var f = zig_failure(plain.full, plain.line);
    f.message = if (message.len > 0) message else err;
    try failures.append(arena, f);
    return true;
}

/// The failure of the full test name MODULE.test.NAME, with its first output line.
fn zig_failure(full: []const u8, line: []const u8) Failure {
    const cut = std.mem.find(u8, full, ".test.");
    return .{
        .name = if (cut) |c| full[c + ".test.".len ..] else full,
        .pkg = if (cut) |c| full[0..c] else "",
        .log_excerpt = line,
    };
}

/// A message line joins the message while it is under ZIG_MESSAGE_MAX bytes.
fn add_message(arena: Allocator, message: *std.ArrayList(u8), t: []const u8) Allocator.Error!void {
    if (t.len == 0 or message.items.len >= ZIG_MESSAGE_MAX) return;
    if (message.items.len > 0) try message.append(arena, ' ');
    try message.appendSlice(arena, utf8_cut(t, ZIG_MESSAGE_MAX - message.items.len));
}

/// A passed test of the full name MODULE.test.NAME in the listed passes.
fn list_zig_pass(
    arena: Allocator,
    listed: *std.ArrayList(test_report.Passed),
    full: []const u8,
) Allocator.Error!void {
    const module, const name = std.mem.cut(u8, full, ".test.") orelse return;
    try test_report.list_pass(arena, listed, .{ .name = name, .package = module });
}

/// The full test name of an "error: 'NAME' failed:" line; null: not one.
fn zig_failed(s: []const u8) ?[]const u8 {
    if (!starts(s, "error: '") or !ends(s, "' failed:")) return null;
    const name = s["error: '".len .. s.len - "' failed:".len];
    if (name.len == 0) return null;
    return name;
}

/// "PATH:LINE:COL: 0xADDR in SYMBOL (MODULE)": a stack frame; null: not one.
fn zig_frame(t: []const u8) ?Frame {
    const at = std.mem.find(u8, t, ": 0x") orelse return null;
    const place = t[0..at];
    const col_colon = std.mem.findScalarLast(u8, place, ':') orelse return null;
    const line_colon = std.mem.findScalarLast(u8, place[0..col_colon], ':') orelse return null;
    assert(line_colon < col_colon);
    const line = std.fmt.parseInt(u32, place[line_colon + 1 .. col_colon], 10) catch return null;
    if (line_colon == 0) return null;
    const rest = t[at + 2 ..];
    const in = std.mem.find(u8, rest, " in ") orelse return null;
    var symbol = rest[in + " in ".len ..];
    if (std.mem.findLast(u8, symbol, " (")) |paren| symbol = symbol[0..paren];
    return .{ .path = place[0..line_colon], .line = line, .symbol = symbol };
}

/// A frame of Zig's own library (std, compiler_rt, the test runner).
fn std_frame(path: []const u8) bool {
    return has(path, "/lib/std/") or has(path, "/lib/compiler") or has(path, "\\lib\\std\\") or has(
        path,
        "\\lib\\compiler",
    );
}

const ZigCounts = struct { passed: u32 = 0, failed: u32 = 0, skipped: u32 = 0 };

/// "Build Summary: … ; 1/3 tests passed (2 failed)", "1 passed; 0 skipped; 2 failed." or "All 3
/// tests passed.": the counts; null: not a count line.
fn zig_counts(s: []const u8) ?ZigCounts {
    if (starts(s, "Build Summary:")) {
        var parts = std.mem.splitScalar(u8, s, ';');
        while (parts.next()) |part| {
            const at = std.mem.find(u8, part, " tests passed") orelse continue;
            const words = trim(part[0..at]);
            const start = (std.mem.findScalarLast(u8, words, ' ') orelse 0);
            const ratio = trim(words[start..]);
            const slash = std.mem.findScalar(u8, ratio, '/') orelse ratio.len;
            return .{
                .passed = count_of(int_of(ratio[0..slash])),
                .failed = count_of(int_before(part, "failed")),
                .skipped = count_of(int_before(part, "skipped")),
            };
        }
        return null;
    }
    if (starts(s, "All ") and ends(s, " tests passed.")) {
        return .{ .passed = count_of(int_of(s["All ".len .. s.len - " tests passed.".len])) };
    }
    if (has(s, " passed; ") and has(s, " failed.")) {
        return .{
            .passed = count_of(int_before(s, "passed")),
            .failed = count_of(int_before(s, "failed")),
            .skipped = count_of(int_before(s, "skipped")),
        };
    }
    return null;
}

fn count_of(n: ?i64) u32 {
    return std.math.cast(u32, n orelse 0) orelse 0;
}

// ---- the Odin test runner ----

/// One `[ERROR]`, `[FATAL]` or `[WARN ]` line of core:testing's log.
const Entry = struct {
    file: []const u8,
    line: u32,
    procname: []const u8,
    message: []const u8,
    raw: []const u8,
};

/// One package of a runner's output: from its FAIL line, or a bare run.
const Package = struct {
    name: []const u8,
    failed: bool,
    entries: std.ArrayList(Entry) = .empty,
    /// The summary's " - name\tmessage" lines.
    summary: std.ArrayList([2][]const u8) = .empty,
    /// The tests still running at a timeout.
    running: []const []const u8 = &.{},
    timeout: []const u8 = "",
    finished: bool = false,
    builds: std.ArrayList(Failure) = .empty,
    tail: std.ArrayList([]const u8) = .empty,
};

const LogLocation = struct {
    file: []const u8 = "",
    line: u32 = 0,
    procname: []const u8 = "",
    ok: bool = false,
};

/// "file.odin:14:proc()": the file, the line and the proc.
fn parse_loc(s: []const u8) LogLocation {
    const a = std.mem.findScalar(u8, s, ':') orelse return .{};
    const rest = s[a + 1 ..];
    const b = std.mem.findScalar(u8, rest, ':') orelse return .{};
    const n = int_of(rest[0..b]) orelse return .{};
    var procname = rest[b + 1 ..];
    if (ends(procname, "()")) procname = procname[0 .. procname.len - 2];
    return .{
        .file = s[0..a],
        .line = std.math.cast(u32, n) orelse 0,
        .procname = procname,
        .ok = true,
    };
}

/// "[ERROR] --- [date] [file:line:proc()] message": the location (file "" when the line has
/// none) and the message; null: no log line.
fn log_line(s: []const u8) ?Entry {
    if (!(starts(s, "[ERROR]") or starts(s, "[FATAL]") or starts(s, "[WARN ]"))) return null;
    const i = std.mem.find(u8, s, "--- ") orelse return null;
    var rest = s[i + 4 ..];
    var entry: Entry = .{ .file = "", .line = 0, .procname = "", .message = "", .raw = s };
    // A log line has a few bracketed fields; the loop ends at the message.
    while (starts(rest, "[")) {
        const e = std.mem.find(u8, rest, "] ") orelse break;
        // rest starts with "[", so "] " is not at 0
        assert(e >= 1);
        const loc = parse_loc(rest[1..e]);
        if (loc.ok and has(loc.file, ".")) entry.file, entry.line, entry.procname = .{
            loc.file,
            loc.line,
            loc.procname,
        };
        rest = rest[e + 2 ..];
    }
    entry.message = rest;
    return entry;
}

fn short_name(name: []const u8) []const u8 {
    const i = std.mem.findScalarLast(u8, name, '.') orelse return name;
    return name[i + 1 ..];
}

/// The number just before " word" in `s`.
fn int_before(s: []const u8, word: []const u8) ?i64 {
    const i = std.mem.find(u8, s, word) orelse return null;
    if (i < 2) return null;
    var j = i - 1;
    while (j > 0 and std.ascii.isDigit(s[j - 1])) j -= 1;
    return int_of(s[j .. i - 1]);
}

const Finished = struct { total: i64, failed: i64 };

/// "Finished 8 tests in 2ms. 5 tests failed." (or "1 test was left undone.", "The test failed."):
/// the tests run and failed.
fn finished_counts(s: []const u8) Finished {
    assert(starts(s, "Finished "));
    const rest = s["Finished ".len..];
    const space = std.mem.findScalar(u8, rest, ' ');
    const total = int_of(if (space) |sp| rest[0..sp] else "") orelse 0;
    if (has(s, "The test failed")) return .{ .total = total, .failed = 1 };
    if (int_before(s, "tests failed")) |n| return .{ .total = total, .failed = n };
    if (int_before(s, "test failed")) |n| return .{ .total = total, .failed = n };
    return .{ .total = total, .failed = 0 };
}

fn error_line(s: []const u8) bool {
    const d = test_report.parse_line(s) orelse return false;
    return d.severity == .@"error";
}

/// At most `max` bytes of `s`, cut before a UTF-8 continuation byte.
fn utf8_cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

/// core:testing's log and summary, and the FAIL / ok / cached lines of a runner like test.sh:
/// failures with their first error's location, leaks and bad frees, timeouts, build errors, the
/// packages that passed or came from a cache.
pub fn parse_odin(arena: Allocator, text: []const u8) Allocator.Error!Report {
    var r: Report = .{ .tracks_leaks = true };
    var passed: i64 = 0;
    var packages: std.ArrayList(Package) = .empty;
    var leaks: std.ArrayList(Leak) = .empty;
    var uncounted: std.ArrayList([]const u8) = .empty;
    var cached: std.ArrayList([]const u8) = .empty;
    var current: ?usize = null;
    var memory_test: []const u8 = "";
    var in_summary = false;
    var lines: Lines = .{ .text = text };
    while (lines.next()) |s| {
        if (starts(s, "FAIL ")) {
            const rest = s[5..];
            const name = rest[0 .. std.mem.findScalar(u8, rest, ' ') orelse rest.len];
            if (packages.items.len >= ITEMS_MAX) {
                current = null;
                continue;
            }
            try packages.append(arena, .{ .name = name, .failed = true });
            current = packages.items.len - 1;
            const p = &packages.items[current.?];
            in_summary = false;
            memory_test = "";
            if (std.mem.find(u8, rest, "timeout after ")) |t| {
                r.timed_out = true;
                var message = rest[t..];
                if (std.mem.find(u8, message, "; still running:")) |k| {
                    p.running = try fields(arena, trim(message[k + "; still running:".len ..]));
                    message = message[0..k];
                }
                p.timeout = message;
            }
            continue;
        }
        if (starts(s, "ok   ")) {
            const rest = s[5..];
            if (has(rest, " of ") and ends(rest, "scripts")) continue;
            // The last one: a test that runs the test binary as a child puts the child's
            // "Finished 1 test" before the package's own summary.
            if (std.mem.findLast(u8, rest, "Finished ")) |k| {
                const counts = finished_counts(rest[k..]);
                passed += counts.total - counts.failed;
            } else {
                r.ok_uncounted +|= 1;
                const words = try fields(arena, rest);
                if (words.len > 0 and uncounted.items.len < ITEMS_MAX) try uncounted.append(
                    arena,
                    words[0],
                );
            }
            current = null;
            continue;
        }
        if (starts(s, "cached ")) {
            r.cached +|= 1;
            const words = try fields(arena, s[7..]);
            if (words.len > 0 and cached.items.len < ITEMS_MAX) try cached.append(arena, words[0]);
            current = null;
            continue;
        }
        if (current == null) {
            // A bare odin test run: one package, no FAIL header.
            if (!(starts(s, "[") or starts(s, "Finished ") or error_line(s))) continue;
            if (packages.items.len >= ITEMS_MAX) continue;
            try packages.append(arena, .{ .name = "", .failed = false });
            current = packages.items.len - 1;
        }
        const p = &packages.items[current.?];
        if (p.tail.items.len < TAIL_LINES_MAX) try p.tail.append(arena, s);
        if (starts(s, test_report.NO_MATCH)) {
            // A name filter that matched no test.
            if (p.builds.items.len < ITEMS_MAX) try p.builds.append(
                arena,
                .{ .name = test_report.NO_MATCH, .pkg = p.name, .message = s, .log_excerpt = s },
            );
            continue;
        }
        if (log_line(s)) |found| {
            var entry = found;
            const stop = "Caught signal to stop test #";
            if (starts(entry.message, stop)) {
                // "Caught signal to stop test #1 pkg.name for: Segmentation_Fault."
                const rest = entry.message[stop.len..];
                if (std.mem.findScalar(u8, rest, ' ')) |space| {
                    var name = rest[space + 1 ..];
                    if (std.mem.find(u8, name, " for: ")) |f| name = name[0..f];
                    entry.procname = short_name(name);
                }
            }
            const k = std.mem.find(u8, entry.message, ":: ");
            if (k != null and starts(entry.message, "<")) {
                memory_test = trim(entry.message[k.? + 3 ..]);
            } else if (p.entries.items.len < ITEMS_MAX) {
                try p.entries.append(arena, entry);
            }
            continue;
        }
        const t = std.mem.trimStart(u8, s, WHITESPACE);
        if (starts(t, "+++ ") and memory_test.len > 0) {
            const bad_free = starts(t, "+++ bad free");
            var leak: Leak = .{
                .name = memory_test,
                .pkg = p.name,
                .kind = if (bad_free) .@"bad free" else .leak,
            };
            if (!bad_free) {
                const words = try fields(arena, t[4..]);
                if (words.len > 1) leak.bytes = std.math.cast(
                    u64,
                    int_of(std.mem.trimEnd(u8, words[1], "BKMGi")) orelse 0,
                ) orelse 0;
            }
            if (std.mem.findScalarLast(u8, t, '[')) |o| {
                if (ends(t, "]")) {
                    const loc = parse_loc(t[o + 1 .. t.len - 1]);
                    leak.path, leak.line = .{ loc.file, loc.line };
                }
            }
            if (leaks.items.len < ITEMS_MAX) try leaks.append(arena, leak);
            continue;
        }
        if (starts(s, "Finished ")) {
            p.finished = true;
            in_summary = true;
            const counts = finished_counts(s);
            passed += counts.total - counts.failed;
            continue;
        }
        if (in_summary and starts(s, " - ")) {
            const body = s[3..];
            var item: [2][]const u8 = .{ body, "" };
            if (std.mem.findScalar(u8, body, '\t')) |tab| item = .{
                trim(body[0..tab]),
                trim(body[tab + 1 ..]),
            };
            if (p.summary.items.len < ITEMS_MAX) try p.summary.append(arena, item);
            continue;
        }
        if (test_report.parse_line(s)) |d| {
            if (d.severity == .@"error" and p.builds.items.len < ITEMS_MAX) {
                try p.builds.append(
                    arena,
                    .{
                        .name = "build",
                        .pkg = p.name,
                        .path = d.path,
                        .line = d.line,
                        .message = d.message,
                        .log_excerpt = s,
                    },
                );
            }
        }
    }
    var out: Out = .{};
    for (packages.items) |*p| try odin_package_failures(arena, &out, p, leaks.items);
    r.passed = std.math.cast(u32, @max(passed, 0)) orelse std.math.maxInt(u32);
    r.leaks = leaks.items;
    r.uncounted_items = uncounted.items;
    r.cached_items = cached.items;
    return out.report(r);
}

/// The failures of one package: its summary's tests with their first error's place and the
/// other errors in the message, the tests still running at a timeout, its build errors, and
/// one failure with the log's end when it failed with nothing known.
fn odin_package_failures(
    arena: Allocator,
    out: *Out,
    p: *const Package,
    leaks: []Leak,
) Allocator.Error!void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (p.summary.items) |x| {
        var f: Failure = .{ .name = x[0], .pkg = p.name, .message = x[1] };
        if (f.pkg.len == 0) {
            if (std.mem.findScalarLast(u8, x[0], '.')) |d| f.pkg = x[0][0..d];
        }
        const short = short_name(x[0]);
        var excerpt: Excerpt = .{};
        var first = false;
        var crashed = false;
        for (p.entries.items) |e| {
            // A crash's FATAL line has no proc name.
            const mine = std.mem.eql(u8, e.procname, short) or has(e.message, x[0]) or std.mem.eql(
                u8,
                e.message,
                x[1],
            );
            if (mine and starts(e.raw, "[FATAL]")) crashed = true;
            // The summary has the test's last error; its first one (in the test's own proc) is
            // the first frame.
            const own = std.mem.eql(u8, e.procname, short);
            if (e.file.len > 0 and !std.mem.eql(
                u8,
                e.file,
                "runner.odin",
            ) and !first and (own or (f.path.len == 0 and std.mem.eql(u8, e.message, x[1])))) {
                f.path, f.line = .{ e.file, e.line };
                first = own;
                if (first) f.message = e.message;
            }
            if (mine) try excerpt.add(arena, e.raw);
        }
        for (leaks) |*l| {
            if (!std.mem.eql(u8, l.name, x[0])) continue;
            l.after_crash = crashed;
            if (f.path.len == 0) f.path, f.line = .{ l.path, l.line };
            try excerpt.add(
                arena,
                try arena.print("{s} {s}:{d}", .{ @tagName(l.kind), l.path, l.line }),
            );
        }
        f.log_excerpt = excerpt.text();
        // The test's other errors join its message: a projection of name, line and message
        // keeps them.
        if (first) f.message = try other_errors(arena, f, short, p.entries.items);
        try seen.put(arena, x[0], {});
        try out.add(arena, f);
    }
    for (p.running) |name| {
        if (seen.contains(name)) continue;
        try seen.put(arena, name, {});
        try out.add(
            arena,
            .{
                .name = name,
                .pkg = p.name,
                .message = if (p.timeout.len > 0) p.timeout else "timeout",
            },
        );
    }
    for (p.builds.items) |b| {
        var build = b;
        build.finished = p.finished;
        try out.add(arena, build);
    }
    if (p.failed and p.summary.items.len == 0 and p.running.len == 0 and p.builds.items.len == 0) {
        // Failed with nothing known (a crash before the summary, a link error): the log's end.
        var message: []const u8 = if (p.timeout.len > 0) p.timeout else "failed";
        for (p.entries.items) |e| {
            if (e.message.len > 0) {
                message = e.message;
                break;
            }
        }
        const tail = p.tail.items[p.tail.items.len -| TAIL_SHOWN..];
        var f: Failure = .{
            .name = p.name,
            .pkg = p.name,
            .message = message,
            .log_excerpt = try std.mem.join(arena, "\n", tail),
        };
        for (p.entries.items) |e| {
            if (e.file.len > 0 and !std.mem.eql(u8, e.file, "runner.odin")) {
                f.path, f.line = .{ e.file, e.line };
                break;
            }
        }
        try out.add(arena, f);
    }
}

/// The message of a test with its other [ERROR] lines: "msg (+N more errors: line 9: m; …)".
fn other_errors(
    arena: Allocator,
    f: Failure,
    short: []const u8,
    entries: []const Entry,
) Allocator.Error![]const u8 {
    var extra: std.ArrayList(u8) = .empty;
    var n: u32 = 0;
    for (entries) |e| {
        if (!std.mem.eql(u8, e.procname, short) or !starts(e.raw, "[ERROR]")) continue;
        if (std.mem.eql(u8, e.file, f.path) and e.line == f.line) continue;
        n += 1;
        if (n > MORE_SHOWN) continue;
        if (n > 1) try extra.appendSlice(arena, "; ");
        if (!std.mem.eql(u8, e.file, f.path)) {
            try extra.print(arena, "{s}:{d}: ", .{ e.file, e.line });
        } else {
            try extra.print(arena, "line {d}: ", .{e.line});
        }
        try extra.appendSlice(arena, utf8_cut(e.message, MORE_BYTES));
    }
    if (n > MORE_SHOWN) try extra.print(arena, "; {d} more", .{n - MORE_SHOWN});
    if (n == 0) return f.message;
    return arena.print(
        "{s} (+{d} more error{s}: {s})",
        .{ f.message, n, if (n == 1) "" else "s", extra.items },
    );
}

const testing = std.testing;

fn find(r: Report, name: []const u8) ?Failure {
    for (r.failures) |f| {
        if (std.mem.eql(u8, f.name, name)) return f;
    }
    return null;
}

const ODIN_FAIL = "FAIL zz_parse_probe (1s)\n" ++
    "[INFO ] --- [2026-11-10 22:25:08] Starting test runner with 8 threads. Set with " ++
    "-define:ODIN_TEST_THREADS=n.\n" ++
    "[ERROR] --- [2026-11-10 22:25:08] [runner.odin:191:run_test_task()] Memory failure in " ++
    "`zz_parse_probe.test_bad_free` with 0 leaks and 1 bad free.\n" ++
    "[ERROR] --- [2026-11-10 22:25:08] [probe_test.odin:14:test_expect_fails()] expected 1 + 1 " ++
    "to be 3, got 2\n" ++
    "[ERROR] --- [2026-11-10 22:25:08] [runner.odin:191:run_test_task()] Memory failure in " ++
    "`zz_parse_probe.test_leaks` with 1 leak and 0 bad frees.\n" ++
    "[FATAL] --- [2026-11-10 22:27:22] Caught signal to stop test #1 zz_parse_probe.test_crash " ++
    "for: Segmentation_Fault.\n" ++
    "[FATAL] --- [2026-11-10 22:25:08] [probe_test.odin:43:test_panics()] runtime assertion: " ++
    "probe assertion\n" ++
    "[ERROR] --- [2026-11-10 22:25:08] <        0B/        0B> <        0B> (    0/    0) :: " ++
    "zz_parse_probe.test_bad_free\n" ++
    "        +++ bad free        @ 0x16D9CA958 [probe_test.odin:31:test_bad_free()]\n" ++
    "[ERROR] --- [2026-11-10 22:25:08] <        8B/        8B> <        8B> (    0/    1) :: " ++
    "zz_parse_probe.test_leaks\n" ++
    "        +++ leak         8B @ 0x427000038 [probe_test.odin:24:test_leaks()]\n" ++
    "\n" ++
    "Finished 8 tests in 275\u{b5}s. 5 tests failed.\n" ++
    " - zz_parse_probe.test_bad_free      \tMemory failure in `zz_parse_probe.test_bad_free` " ++
    "with 0 leaks and 1 bad free.\n" ++
    " - zz_parse_probe.test_crash         \tSignal caught: Segmentation_Fault\n" ++
    " - zz_parse_probe.test_expect_fails  \texpected 1 + 1 to be 3, got 2\n" ++
    " - zz_parse_probe.test_leaks         \tMemory failure in `zz_parse_probe.test_leaks` with " ++
    "1 leak and 0 bad frees.\n" ++
    " - zz_parse_probe.test_panics        \truntime assertion: probe assertion\n" ++
    "\n" ++
    "To run only the failed tests, use:\n" ++
    "\t-define:ODIN_TEST_NAMES=zz_parse_probe.test_bad_free\n" ++
    "ok   checks (2s) Finished 40 tests in 1.2s.\n" ++
    "cached harness\n";

test "test_report odin: failures with their first error's place, crashes, leaks and bad frees" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try test_report.parse(arena_state.allocator(), .odin, ODIN_FAIL);
    try testing.expectEqual(@as(u32, 5), r.failed);
    try testing.expectEqual(@as(u32, 3 + 40), r.passed);
    try testing.expectEqual(@as(u32, 1), r.cached);
    const expect_fails = find(r, "zz_parse_probe.test_expect_fails").?;
    try testing.expectEqualStrings("probe_test.odin", expect_fails.path);
    try testing.expectEqual(@as(u32, 14), expect_fails.line);
    try testing.expectEqualStrings("zz_parse_probe", expect_fails.pkg);
    try testing.expectEqualStrings("expected 1 + 1 to be 3, got 2", expect_fails.message);
    try testing.expectEqual(@as(u32, 43), find(r, "zz_parse_probe.test_panics").?.line);
    const leaks = find(r, "zz_parse_probe.test_leaks").?;
    try testing.expectEqualStrings("probe_test.odin", leaks.path);
    try testing.expectEqual(@as(u32, 24), leaks.line);
    try testing.expect(
        has(find(r, "zz_parse_probe.test_crash").?.log_excerpt, "Segmentation_Fault"),
    );
    try testing.expectEqual(@as(usize, 2), r.leaks.len);
    try testing.expectEqual(test_report.LeakKind.leak, r.leaks[1].kind);
    try testing.expectEqual(@as(u64, 8), r.leaks[1].bytes);
    try testing.expectEqual(test_report.LeakKind.@"bad free", r.leaks[0].kind);
    try testing.expectEqual(@as(u32, 31), r.leaks[0].line);
}

test "test_report odin: a timeout names the tests still running; a build error is a failure" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try test_report.parse(arena_state.allocator(), .odin, "FAIL zz (15s): timeout " ++
        "after 15 s; still running: zz.test_hangs zz.test_panics\n" ++
        "[FATAL] --- [d] [probe_test.odin:43:test_panics()] runtime assertion: probe assertion\n" ++
        "\n" ++
        "Finished 7 tests in 13.8s. 1 test was left undone. 1 test failed.\n" ++
        " - zz.test_panics        \truntime assertion: probe assertion\n" ++
        "FAIL app (3s)\n" ++
        "/w/src/gui/app.odin(12:5) Error: Undeclared name: foo\n");
    try testing.expect(r.timed_out);
    try testing.expectEqual(@as(u32, 6), r.passed);
    try testing.expect(starts(find(r, "zz.test_hangs").?.message, "timeout after 15 s"));
    const build = find(r, "build").?;
    try testing.expectEqualStrings("/w/src/gui/app.odin", build.path);
    try testing.expectEqual(@as(u32, 12), build.line);
    try testing.expectEqualStrings("Undeclared name: foo", build.message);
    try testing.expectEqual(@as(u32, 3), r.failed);
}

test "test_report odin: a failure with no summary quotes the log's end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one = try test_report.parse(
        arena,
        .odin,
        "FAIL p (1s)\nFinished 1 test in 188\u{b5}s. The test failed.\n - p.t \tboom\nok   q " ++
            "(1s) Finished 1 test in 1ms. The test was successful.\n",
    );
    try testing.expectEqual(@as(u32, 1), one.passed);
    try testing.expectEqual(@as(u32, 1), one.failed);
    const r = try test_report.parse(
        arena,
        .odin,
        "FAIL net (1s)\nld: library not found for -lcurl\nclang: error: linker command failed\n",
    );
    try testing.expectEqual(@as(u32, 1), r.failed);
    try testing.expectEqualStrings("net", r.failures[0].name);
    try testing.expect(has(r.failures[0].log_excerpt, "-lcurl"));
}

const Want = struct { name: []const u8, path: []const u8, line: u32, message: []const u8 };

fn expect_same(r: Report, passed: u32, want: []const Want) !void {
    try testing.expectEqual(passed, r.passed);
    try testing.expectEqual(@as(u32, @intCast(want.len)), r.failed);
    try testing.expectEqual(want.len, r.failures.len);
    for (want, r.failures) |w, f| {
        try testing.expectEqualStrings(w.name, f.name);
        try testing.expectEqualStrings(w.path, f.path);
        try testing.expectEqual(w.line, f.line);
        try testing.expectEqualStrings(w.message, f.message);
    }
}

test "test_report: the plain output of go test, cargo test and pytest; build errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const go = try test_report.parse(
        arena,
        .gotest,
        @embedFile("testdata/test_report/go_test.txt"),
    );
    try expect_same(go, 0, &.{
        .{ .name = "TestSum", .path = "m_test.go", .line = 7, .message = "Sum = 3, want 12" },
        .{ .name = "TestSub/inner", .path = "m_test.go", .line = 13, .message = "inner broke" },
        .{
            .name = "TestPanic",
            .path = "",
            .line = 0,
            .message = "panic: runtime error: index out of range [1] with length 1 [recovered, " ++
                "repanicked]",
        },
    });
    try testing.expect(has(go.failures[2].log_excerpt, "/tmp/p713real/go/m.go:12"));
    const cargo = try test_report.parse(
        arena,
        .cargo,
        @embedFile("testdata/test_report/cargo_test.txt"),
    );
    try expect_same(cargo, 1, &.{
        .{
            .name = "tests::test_sum",
            .path = "src/lib.rs",
            .line = 11,
            .message = "assertion `left == right` failed",
        },
        .{
            .name = "tests::test_index",
            .path = "src/lib.rs",
            .line = 20,
            .message = "index out of bounds: the len is 1 but the index is 3",
        },
    });
    try testing.expect(has(cargo.failures[0].log_excerpt, "right: 12"));
    const pytest = try test_report.parse(
        arena,
        .pytest,
        @embedFile("testdata/test_report/pytest.txt"),
    );
    try expect_same(pytest, 1, &.{
        .{
            .name = "test_total",
            .path = "tests/test_m.py",
            .line = 5,
            .message = "assert 3 == 12",
        },
        .{
            .name = "test_at",
            .path = "m.py",
            .line = 6,
            .message = "IndexError: list index out of range",
        },
        .{
            .name = "TestK.test_k",
            .path = "tests/test_m.py",
            .line = 18,
            .message = "assert 1 == 2",
        },
    });
    const quiet = try test_report.parse(
        arena,
        .pytest,
        "F.\n====== FAILURES ======\n_______ test_a _______\nE   assert 1 == " ++
            "2\ntests/test_a.py:3: AssertionError\n====== short test summary info " ++
            "======\nFAILED tests/test_a.py::test_a - assert 1 == 2\n1 failed, 1 passed in 0.01s\n",
    );
    try expect_same(
        quiet,
        1,
        &.{.{ .name = "test_a", .path = "tests/test_a.py", .line = 3, .message = "assert 1 == 2" }},
    );
    const go_build = try test_report.parse(
        arena,
        .gotest,
        "# m [m.test]\n./m.go:5:2: undefined: x\nFAIL\tm [build failed]\n",
    );
    try expect_same(
        go_build,
        0,
        &.{.{ .name = "build", .path = "./m.go", .line = 5, .message = "undefined: x" }},
    );
    const cargo_build = try test_report.parse(
        arena,
        .cargo,
        "error[E0425]: cannot find value `x` in this scope\n --> src/lib.rs:2:5\n  |\n2 |     " ++
            "x\n  |     ^ not found\n",
    );
    try expect_same(
        cargo_build,
        0,
        &.{
            .{
                .name = "build",
                .path = "src/lib.rs",
                .line = 2,
                .message = "error[E0425]: cannot find value `x` in this scope",
            },
        },
    );
}

test "test_report zig: failures with their message, place and frames; compile errors; counts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const output =
        \\test
        \\+- run test 1 pass, 2 fail (3 total)
        \\error: 'a_test.test.add fails' failed:
        \\       expected 3, found 1
        \\       /zig/lib/std/testing.zig:93:17: 0x100e169bb in expectEqualInner__func_999 (test)
        \\                       return error.TestExpectedEqual;
        \\                       ^
        \\       /w/src/a_test.zig:4:5: 0x100e16b43 in test.add fails (test)
        \\           try std.testing.expectEqual(@as(u32, 3), try a.check(1));
        \\           ^
        \\error: 'a_test.test.check errors' failed:
        \\       /w/src/a.zig:2:16: 0x100e167e3 in check (test)
        \\           if (x > 2) return error.TooBig;
        \\                      ^
        \\       /w/src/a_test.zig:7:9: 0x100e1691f in test.check errors (test)
        \\           _ = try a.check(5);
        \\               ^
        \\failed command: ./.zig-cache/o/20c3/test --cache-dir=./.zig-cache --seed=0x8de8033a --listen=-
        \\
        \\Build Summary: 1/3 steps succeeded (1 failed); 1/3 tests passed (2 failed)
        \\
    ;
    const r = try test_report.parse(arena, .zig, output);
    // The counts come from the Build Summary line.
    try expect_same(r, 1, &.{
        .{
            .name = "add fails",
            .path = "/w/src/a_test.zig",
            .line = 4,
            .message = "expected 3, found 1",
        },
        .{ .name = "check errors", .path = "/w/src/a_test.zig", .line = 7, .message = "" },
    });
    // The module is the failure's package.
    try testing.expectEqualStrings("a_test", r.failures[0].pkg);
    // The standard library's frames are left out.
    try testing.expectEqual(@as(usize, 1), r.failures[0].frames.len);
    // The frames keep their order: the code under test first, then the test.
    try testing.expectEqual(@as(usize, 2), r.failures[1].frames.len);
    try testing.expectEqualStrings("/w/src/a.zig", r.failures[1].frames[0].path);
    try testing.expectEqual(@as(u32, 2), r.failures[1].frames[0].line);
    try testing.expectEqualStrings("check", r.failures[1].frames[0].symbol);
    try testing.expectEqualStrings("test.check errors", r.failures[1].frames[1].symbol);
    // A compile error is a build failure.
    const build = try test_report.parse(
        arena,
        .zig,
        "test\n+- compile test Debug native 1 errors\nsrc/a.zig:2:12: error: expected ';' after " ++
            "statement\nsrc/a.zig:1:1: note: here\n",
    );
    try expect_same(
        build,
        0,
        &.{
            .{
                .name = "build",
                .path = "src/a.zig",
                .line = 2,
                .message = "expected ';' after statement",
            },
        },
    );
    // zig test's own count line.
    const direct = try test_report.parse(
        arena,
        .zig,
        "1/2 a_test.test.x...OK\n1 passed; 1 skipped; 0 failed.\n",
    );
    try testing.expectEqual(@as(u32, 1), direct.passed);
    try testing.expectEqual(@as(u32, 1), direct.skipped);
    const all = try test_report.parse(arena, .zig, "All 3 tests passed.\n");
    try testing.expectEqual(@as(u32, 3), all.passed);
    // A quiet pass has no count: it passed uncounted, not "nothing ran".
    const quiet = try test_report.parse(arena, .zig, "");
    try testing.expectEqual(@as(u32, 1), quiet.ok_uncounted);
}

test "test_report zig: a filtered run's plain test runner lines give failures and summed counts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // zig build test_server -Dfilter=...: tools/test_impact.zig runs each test binary without
    // the build runner's protocol, so the test runner prints its own lines.
    const output = @embedFile("testdata/test_report/zig_plain.txt");
    const r = try test_report.parse(arena, .zig, output);
    try expect_same(r, 1, &.{
        .{
            .name = "fails",
            .path = "/w/src/a_test.zig",
            .line = 8,
            .message = "expected 1, found 2",
        },
    });
    try testing.expectEqualStrings("a_test", r.failures[0].pkg);
    // The standard library's frames are left out.
    try testing.expectEqual(@as(usize, 1), r.failures[0].frames.len);
    try testing.expectEqualStrings("test.fails", r.failures[0].frames[0].symbol);
    // A failure that printed nothing has its error as the message; each binary's count adds up.
    const two = try test_report.parse(
        arena,
        .zig,
        "1/1 b_test.test.x...OK\nAll 1 tests passed.\n1/2 c_test.test.y...OK\n" ++
            "2/2 c_test.test.z...FAIL (TestUnexpectedResult)\n1 passed; 0 skipped; 1 failed.\n",
    );
    try expect_same(two, 2, &.{
        .{ .name = "z", .path = "", .line = 0, .message = "TestUnexpectedResult" },
    });
}

test "test_report odin: a name filter that matched no test is a failure, never a pass" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try test_report.parse(
        arena_state.allocator(),
        .odin,
        "FAIL test_run (1s)\nNo test found for the name: \"nope\"\nNo tests to run.\nno test " ++
            "matched ODIN_TEST_NAMES=nope\nFAILED: test_run\n",
    );
    const f = find(r, test_report.NO_MATCH).?;
    try testing.expectEqualStrings("test_run", f.pkg);
    try testing.expectEqualStrings("no test matched ODIN_TEST_NAMES=nope", f.message);
    try testing.expectEqual(@as(u32, 1), r.failed);
    try testing.expectEqual(@as(u32, 0), r.passed);
}

test "test_report odin: a test's other errors join its message" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const r = try test_report.parse(arena_state.allocator(), .odin, "FAIL agent (2s)\n" ++
        "[ERROR] --- [2026-11-17 12:59:18] [api_events_test.odin:135:test_api_tool_null_args()] " ++
        "no pending change\n" ++
        "[ERROR] --- [2026-11-17 12:59:18] [api_events_test.odin:137:test_api_tool_null_args()] " ++
        "DEBUG title=\"null\" input=\"\"\n" ++
        "[ERROR] --- [2026-11-17 12:59:18] [api_events_test.odin:139:test_api_tool_null_args()] " ++
        "\"null\" shows null\n" ++
        "[ERROR] --- [2026-11-17 12:59:18] [api_events_test.odin:20:test_other()] other test\n" ++
        "\n" ++
        "Finished 2 tests in 1ms. 2 tests failed.\n" ++
        " - agent.test_api_tool_null_args \t\"null\" shows null\n" ++
        " - agent.test_other \tother test\n");
    const f = find(r, "agent.test_api_tool_null_args").?;
    try testing.expectEqual(@as(u32, 135), f.line);
    try testing.expectEqualStrings(
        "no pending change (+2 more errors: line 137: DEBUG title=\"null\" input=\"\"; line " ++
            "139: \"null\" shows null)",
        f.message,
    );
    try testing.expectEqualStrings("other test", find(r, "agent.test_other").?.message);
    try testing.expectEqual(@as(u32, 0), r.ok_uncounted);
}

test "test_report odin: a pass with no test count and a cached one say what happened" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{
            "ok   a (2s)\ncached b\n",
            "ok a ran and passed (no test count printed), 1 cached (passed before with these " ++
                "same files; not run again), 0 leaks",
        },
        .{
            "cached b\n",
            "ok 1 cached (passed before with these same files; not run again), 0 leaks",
        },
        .{ "ok   a (2s) Finished 3 tests in 2ms.\n", "ok 3 tests, 0 leaks" },
        .{ "ok   a (2s) Finished 1 test in 2ms.\n", "ok 1 test, 0 leaks" },
        // A child test run's summary comes first in the package log; the package's own is the last.
        .{
            "ok   subagent_host (24s) Finished 1 test in 6.9s. The test was successful. " ++
                "Finished 226 tests in 18.4s. \n",
            "ok 226 tests, 0 leaks",
        },
    };
    for (cases) |c| {
        const r = try test_report.parse(arena, .odin, c[0]);
        try testing.expectEqualStrings(
            c[1],
            try test_report.report_text(arena, r, true, .tests, 0, 1),
        );
    }
    try testing.expectEqual(
        @as(u32, 1),
        (try test_report.parse(arena, .odin, "ok   a (2s)\n")).ok_uncounted,
    );
    // A runner that does not check memory says nothing of leaks.
    const tap = try test_report.parse(arena, .tap, "ok 1 - a\n");
    try testing.expectEqualStrings(
        "ok 1 test",
        try test_report.report_text(arena, tap, true, .tests, 0, 1),
    );
}
