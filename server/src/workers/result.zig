//! Typed worker results per task kind, validated at done{} and stored with the run result.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const run_module = @import("run.zig");
const branch_ledger = @import("branch_ledger.zig");

pub const TaskKind = run_module.TaskKind;
pub const Verdict = branch_ledger.Verdict;

/// Maximum items in any result list (files, tests, checks, findings, slices, blockers, notes).
pub const LIST_MAX: usize = 64;
/// Maximum bytes in any result text field.
pub const TEXT_MAX: usize = 2000;
/// Maximum bytes of a clipped text snippet in a result line segment.
const LINE_SNIPPET_MAX: usize = 80;

pub const Test = struct {
    name: []const u8 = "",
    red_log: []const u8 = "",
    green: bool = false,
};

pub const Check = struct {
    cmd: []const u8 = "",
    exit: i64 = 0,
};

pub const TextChange = struct {
    old: []const u8 = "",
    new: []const u8 = "",
};

pub const Finding = struct {
    path: []const u8 = "",
    line: u32 = 0,
    claim: []const u8 = "",
    evidence: []const u8 = "",
};

pub const Slice = struct {
    title: []const u8 = "",
    accept: []const u8 = "",
    files: []const []const u8 = &.{},
};

pub const Blocker = struct {
    path: []const u8 = "",
    line: u32 = 0,
    why: []const u8 = "",
};

pub const Note = struct {
    text: []const u8 = "",
    owner: []const u8 = "",
};

pub const Code = struct {
    commit: []const u8 = "",
    files: []const []const u8 = &.{},
    files_cut: bool = false,
    tests: []const Test = &.{},
    checks: []const Check = &.{},
    text_changes: []const TextChange = &.{},
    not_checked: []const []const u8 = &.{},
};

pub const Integrate = Code;

pub const Fix = struct {
    commit: []const u8 = "",
    files: []const []const u8 = &.{},
    files_cut: bool = false,
    tests: []const Test = &.{},
    checks: []const Check = &.{},
    text_changes: []const TextChange = &.{},
    not_checked: []const []const u8 = &.{},
    cause: []const u8 = "",
};

pub const Investigate = struct {
    findings: []const Finding = &.{},
    answer: []const u8 = "",
    open_questions: []const []const u8 = &.{},
};

pub const Design = struct {
    doc_path: []const u8 = "",
    slices: []const Slice = &.{},
    decisions_needed: []const []const u8 = &.{},
};

pub const Docs = struct {
    files: []const []const u8 = &.{},
    files_cut: bool = false,
    checks: []const Check = &.{},
};

pub const Review = struct {
    verdict: ?Verdict = null,
    blockers: []const Blocker = &.{},
    notes: []const Note = &.{},
    checks: []const Check = &.{},
};

pub const EvalVerdict = enum {
    pass,
    fail,

    pub fn parse(text: []const u8) error{UnknownEvalVerdict}!EvalVerdict {
        return std.meta.stringToEnum(EvalVerdict, text) orelse error.UnknownEvalVerdict;
    }
};

pub const CriterionVerdict = enum {
    pass,
    fail,
    unverified,

    pub fn parse(text: []const u8) error{UnknownCriterionVerdict}!CriterionVerdict {
        return std.meta.stringToEnum(CriterionVerdict, text) orelse
            error.UnknownCriterionVerdict;
    }
};

pub const CmdEvidence = struct {
    cmd: []const u8 = "",
    exit: i64 = 0,
    log: []const u8 = "",
};

pub const FileEvidence = struct {
    path: []const u8 = "",
    line: u32 = 0,
};

pub const EvalEvidence = union(enum) {
    cmd: CmdEvidence,
    file: FileEvidence,

    pub fn jsonStringify(self: EvalEvidence, jw: *std.json.Stringify) Io.Writer.Error!void {
        switch (self) {
            .cmd => |c| try jw.write(c),
            .file => |f| try jw.write(f),
        }
    }

    pub fn jsonParse(
        arena: Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!EvalEvidence {
        const val = try std.json.innerParse(std.json.Value, arena, source, options);
        if (val != .object) return error.UnexpectedToken;
        const obj = val.object;
        if (obj.get("cmd")) |cmd_v| {
            if (cmd_v != .string) return error.UnexpectedToken;
            const exit_v: i64 = if (obj.get("exit")) |e| switch (e) {
                .integer => |n| n,
                else => return error.UnexpectedToken,
            } else 0;
            const log_v: []const u8 = if (obj.get("log")) |l| switch (l) {
                .string => |s| s,
                .null => "",
                else => return error.UnexpectedToken,
            } else "";
            return .{ .cmd = .{ .cmd = cmd_v.string, .exit = exit_v, .log = log_v } };
        }
        if (obj.get("path")) |path_v| {
            if (path_v != .string) return error.UnexpectedToken;
            const line_v: u32 = if (obj.get("line")) |l| switch (l) {
                .integer => |n| std.math.cast(u32, n) orelse return error.Overflow,
                else => return error.UnexpectedToken,
            } else 0;
            return .{ .file = .{ .path = path_v.string, .line = line_v } };
        }
        return error.UnexpectedToken;
    }
};

pub const EvalCriterion = struct {
    text: []const u8 = "",
    verdict: CriterionVerdict = .unverified,
    evidence: ?EvalEvidence = null,
};

pub const EvalRework = struct {
    criterion: []const u8 = "",
    hint: []const u8 = "",
};

pub const Eval = struct {
    criteria: []const EvalCriterion = &.{},
    verdict: ?EvalVerdict = null,
    rework: []const EvalRework = &.{},
};

pub const Result = union(TaskKind) {
    code: Code,
    fix: Fix,
    review: Review,
    investigate: Investigate,
    design: Design,
    docs: Docs,
    integrate: Integrate,
    eval: Eval,

    pub fn jsonStringify(self: Result, jw: *std.json.Stringify) Io.Writer.Error!void {
        switch (self) {
            inline else => |payload| try jw.write(payload),
        }
    }
};

pub const EncodeError = error{OutOfMemory};
pub const DecodeError = error{ OutOfMemory, InvalidJson, LimitExceeded };

pub fn encode(arena: Allocator, value: Result) EncodeError![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

pub fn decode(arena: Allocator, kind: TaskKind, json: []const u8) DecodeError!Result {
    const opts: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    };
    const parsed: Result = switch (kind) {
        .code => .{ .code = try parse_member(Code, arena, json, opts) },
        .fix => .{ .fix = try parse_member(Fix, arena, json, opts) },
        .review => .{ .review = try parse_member(Review, arena, json, opts) },
        .investigate => .{ .investigate = try parse_member(Investigate, arena, json, opts) },
        .design => .{ .design = try parse_member(Design, arena, json, opts) },
        .docs => .{ .docs = try parse_member(Docs, arena, json, opts) },
        .integrate => .{ .integrate = try parse_member(Integrate, arena, json, opts) },
        .eval => .{ .eval = try parse_member(Eval, arena, json, opts) },
    };
    try check_bounds(parsed);
    return parsed;
}

fn parse_member(
    comptime T: type,
    arena: Allocator,
    json: []const u8,
    opts: std.json.ParseOptions,
) DecodeError!T {
    return std.json.parseFromSliceLeaky(T, arena, json, opts) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
}

fn check_bounds(value: Result) DecodeError!void {
    switch (value) {
        .code, .integrate => |v| {
            if (v.files.len > LIST_MAX or v.tests.len > LIST_MAX or
                v.checks.len > LIST_MAX or v.text_changes.len > LIST_MAX or
                v.not_checked.len > LIST_MAX) return error.LimitExceeded;
        },
        .fix => |v| {
            if (v.files.len > LIST_MAX or v.tests.len > LIST_MAX or
                v.checks.len > LIST_MAX or v.text_changes.len > LIST_MAX or
                v.not_checked.len > LIST_MAX) return error.LimitExceeded;
        },
        .review => |v| {
            if (v.blockers.len > LIST_MAX or v.notes.len > LIST_MAX or
                v.checks.len > LIST_MAX) return error.LimitExceeded;
        },
        .investigate => |v| {
            if (v.findings.len > LIST_MAX or v.open_questions.len > LIST_MAX) {
                return error.LimitExceeded;
            }
        },
        .design => |v| {
            if (v.slices.len > LIST_MAX or v.decisions_needed.len > LIST_MAX) {
                return error.LimitExceeded;
            }
            for (v.slices) |s| {
                if (s.files.len > LIST_MAX) return error.LimitExceeded;
            }
        },
        .docs => |v| {
            if (v.files.len > LIST_MAX or v.checks.len > LIST_MAX) return error.LimitExceeded;
        },
        .eval => |v| {
            if (v.criteria.len > LIST_MAX or v.rework.len > LIST_MAX) {
                return error.LimitExceeded;
            }
        },
    }
}

/// Appends the short typed segment for `value` to `w` (preceded by " · ").
/// Code runs keep their existing result line unchanged.
pub fn write_line_segment(w: *Io.Writer, value: Result) Io.Writer.Error!void {
    switch (value) {
        .code => {},
        .fix => |v| {
            try w.writeAll(" · fix");
            if (v.cause.len > 0) {
                try w.writeAll(": ");
                try write_snippet(w, v.cause);
            }
        },
        .review => |v| {
            try w.writeAll(" · review");
            if (v.verdict) |verdict| {
                try w.print(": {t}", .{verdict});
                if (v.blockers.len > 0) {
                    const plural = if (v.blockers.len == 1) "" else "s";
                    try w.print(", {d} blocker{s}", .{ v.blockers.len, plural });
                } else if (v.notes.len > 0) {
                    const plural = if (v.notes.len == 1) "" else "s";
                    try w.print(", {d} note{s}", .{ v.notes.len, plural });
                }
            } else if (v.blockers.len > 0) {
                const plural = if (v.blockers.len == 1) "" else "s";
                try w.print(": {d} blocker{s}", .{ v.blockers.len, plural });
            }
        },
        .investigate => |v| {
            try w.writeAll(" · investigate");
            if (v.answer.len > 0) {
                try w.writeAll(": ");
                try write_snippet(w, v.answer);
            } else if (v.findings.len > 0) {
                const plural = if (v.findings.len == 1) "" else "s";
                try w.print(": {d} finding{s}", .{ v.findings.len, plural });
            }
        },
        .design => |v| {
            try w.writeAll(" · design");
            if (v.doc_path.len > 0 and v.slices.len > 0) {
                const plural = if (v.slices.len == 1) "" else "s";
                try w.print(": {s}, {d} slice{s}", .{ v.doc_path, v.slices.len, plural });
            } else if (v.doc_path.len > 0) {
                try w.print(": {s}", .{v.doc_path});
            } else if (v.slices.len > 0) {
                const plural = if (v.slices.len == 1) "" else "s";
                try w.print(": {d} slice{s}", .{ v.slices.len, plural });
            }
        },
        .docs => |v| {
            if (v.files.len > 0) {
                const plural = if (v.files.len == 1) "" else "s";
                try w.print(" · docs: {d} file{s}", .{ v.files.len, plural });
            } else {
                try w.writeAll(" · docs");
            }
        },
        .integrate => |v| {
            if (v.files.len > 0) {
                const plural = if (v.files.len == 1) "" else "s";
                try w.print(" · integrate: {d} file{s}", .{ v.files.len, plural });
            } else {
                try w.writeAll(" · integrate");
            }
        },
        .eval => |v| {
            try w.writeAll(" · eval");
            if (v.verdict) |verdict| {
                var passed: usize = 0;
                for (v.criteria) |c| {
                    if (c.verdict == .pass) passed += 1;
                }
                try w.print(": {t}, {d}/{d} criteria", .{ verdict, passed, v.criteria.len });
            }
        },
    }
}

fn write_snippet(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const cut = std.mem.findAny(u8, trimmed, "\r\n") orelse trimmed.len;
    const first = trimmed[0..cut];
    if (first.len <= LINE_SNIPPET_MAX) {
        try w.writeAll(first);
        return;
    }
    var end: usize = LINE_SNIPPET_MAX - 3;
    while (end > 0 and (first[end] & 0xc0) == 0x80) end -= 1;
    try w.writeAll(first[0..end]);
    try w.writeAll("...");
}

/// Short done{} call hint for step_task hand-off text. Code keeps its existing text.
pub fn step_done_hint(kind: TaskKind) []const u8 {
    return switch (kind) {
        .code, .integrate, .docs => "done{status, summary, checks}",
        .fix => "done{status, summary, checks, cause, red_green}",
        .review => "done{status, summary, verdict}",
        .investigate => "done{status, summary, answer}",
        .design => "done{status, summary, doc_path, slices}",
        .eval => "done{status, summary, verdict, criteria}",
    };
}

/// Short done{} call hint for close{} own-step refusal. Code keeps its existing text.
pub fn close_done_hint(kind: TaskKind) []const u8 {
    return switch (kind) {
        .code, .integrate, .docs => "done{status=\"pass\", summary=\"...\", " ++
            "checks={{cmd=\"...\", exit=0}}}",
        .fix => "done{status=\"pass\", summary=\"...\", cause=\"...\", " ++
            "red_green={\"pkg.test\"}, checks={{cmd=\"...\", exit=0}}}",
        .review => "done{status=\"pass\", summary=\"...\", verdict=\"approve\"|\"changes\"}",
        .investigate => "done{status=\"pass\", summary=\"...\", answer=\"...\"}",
        .design => "done{status=\"pass\", summary=\"...\", doc_path=\"...\", " ++
            "slices={{title=\"...\", accept=\"...\"}}}",
        .eval => "done{status=\"pass\", summary=\"...\", verdict=\"pass\"|\"fail\", " ++
            "criteria={{text=\"...\", verdict=\"pass\", evidence={cmd=\"...\"}}}}",
    };
}

const testing = std.testing;

test "workers result: encode and decode round-trip for every task kind" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]Result{
        .{ .code = .{
            .commit = "abc12345",
            .files = &.{"server/src/a.zig"},
            .files_cut = true,
            .tests = &.{.{ .name = "a.test", .red_log = "failed then passed", .green = true }},
            .checks = &.{.{ .cmd = "zig build check", .exit = 0 }},
            .text_changes = &.{.{ .old = "old msg", .new = "new msg" }},
            .not_checked = &.{"full suite"},
        } },
        .{ .fix = .{
            .commit = "def67890",
            .files = &.{"server/src/b.zig"},
            .tests = &.{.{ .name = "b.bug", .red_log = "red at base", .green = true }},
            .checks = &.{.{ .cmd = "zig build test", .exit = 0 }},
            .cause = "off by one in loop",
        } },
        .{ .review = .{
            .verdict = .changes,
            .blockers = &.{.{ .path = "src/c.zig", .line = 42, .why = "missing check" }},
            .notes = &.{.{ .text = "tidy helper", .owner = "author" }},
            .checks = &.{.{ .cmd = "zig build check", .exit = 0 }},
        } },
        .{ .investigate = .{
            .findings = &.{.{
                .path = "src/d.zig",
                .line = 12,
                .claim = "lock held across io",
                .evidence = "mutex.lock before read",
            }},
            .answer = "the stall is a lock held across network read",
            .open_questions = &.{"does reconnect hit it too?"},
        } },
        .{ .design = .{
            .doc_path = "docs/plan.md",
            .slices = &.{.{
                .title = "slice one",
                .accept = "unit tests pass",
                .files = &.{ "src/e.zig", "src/f.zig" },
            }},
            .decisions_needed = &.{"default timeout"},
        } },
        .{ .docs = .{
            .files = &.{"docs/guide.md"},
            .checks = &.{.{ .cmd = "zig build doc_check", .exit = 0 }},
        } },
        .{ .integrate = .{
            .commit = "11223344",
            .files = &.{"server/src/g.zig"},
            .checks = &.{.{ .cmd = "zig build check -Dgui", .exit = 0 }},
        } },
    };

    for (cases) |want| {
        const json = try encode(arena, want);
        const got = try decode(arena, std.meta.activeTag(want), json);
        try testing.expectEqualDeep(want, got);
    }
}

test "workers result: decode rejects invalid verdict and oversized lists" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(
        error.InvalidJson,
        decode(arena, .review, "{\"verdict\":\"shipit\"}"),
    );
    try testing.expectError(
        error.InvalidJson,
        decode(arena, .code, "not json"),
    );

    var files: [LIST_MAX + 1][]const u8 = undefined;
    for (&files) |*slot| slot.* = "a.zig";
    const big = try encode(arena, .{ .docs = .{ .files = &files } });
    try testing.expectError(error.LimitExceeded, decode(arena, .docs, big));
}

test "workers result: write_line_segment formats each kind and leaves code empty" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { value: Result, want: []const u8 };
    const cases = [_]Case{
        .{ .value = .{ .code = .{ .commit = "abc" } }, .want = "" },
        .{
            .value = .{ .fix = .{ .cause = "null deref in parse\nsecond line" } },
            .want = " · fix: null deref in parse",
        },
        .{
            .value = .{ .review = .{
                .verdict = .changes,
                .blockers = &.{
                    .{ .why = "one" },
                    .{ .why = "two" },
                },
            } },
            .want = " · review: changes, 2 blockers",
        },
        .{
            .value = .{ .review = .{ .verdict = .approve } },
            .want = " · review: approve",
        },
        .{
            .value = .{ .investigate = .{ .answer = "the cache key missed the branch name" } },
            .want = " · investigate: the cache key missed the branch name",
        },
        .{
            .value = .{ .design = .{
                .doc_path = "docs/x.md",
                .slices = &.{ .{ .title = "a" }, .{ .title = "b" }, .{ .title = "c" } },
            } },
            .want = " · design: docs/x.md, 3 slices",
        },
        .{
            .value = .{ .docs = .{ .files = &.{ "docs/a.md", "docs/b.md" } } },
            .want = " · docs: 2 files",
        },
        .{
            .value = .{ .integrate = .{ .files = &.{"a.zig"} } },
            .want = " · integrate: 1 file",
        },
    };
    for (cases) |c| {
        var out: Io.Writer.Allocating = .init(arena);
        try write_line_segment(&out.writer, c.value);
        try testing.expectEqualStrings(c.want, out.written());
    }
}

test "orch-verbs eval: result eval round-trip, line segment, and done hints" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kind = try TaskKind.parse("eval");

    const sample: Result = .{ .eval = .{
        .verdict = .fail,
        .criteria = &.{
            .{
                .text = "builds cleanly",
                .verdict = .pass,
                .evidence = .{ .cmd = .{ .cmd = "zig build", .exit = 0, .log = "ok" } },
            },
            .{
                .text = "handles edge case",
                .verdict = .fail,
                .evidence = .{ .file = .{ .path = "src/a.zig", .line = 42 } },
            },
            .{
                .text = "deploy check",
                .verdict = .unverified,
                .evidence = null,
            },
        },
        .rework = &.{.{ .criterion = "handles edge case", .hint = "guard empty input" }},
    } };
    const encoded = try encode(arena, sample);
    const decoded = try decode(arena, kind, encoded);
    try testing.expectEqual(EvalVerdict.fail, decoded.eval.verdict.?);
    try testing.expectEqual(@as(usize, 3), decoded.eval.criteria.len);
    try testing.expectEqualStrings("zig build", decoded.eval.criteria[0].evidence.?.cmd.cmd);
    try testing.expectEqual(@as(u32, 42), decoded.eval.criteria[1].evidence.?.file.line);
    try testing.expectEqual(CriterionVerdict.unverified, decoded.eval.criteria[2].verdict);
    try testing.expectEqual(@as(usize, 1), decoded.eval.rework.len);

    // Line segments: exact strings for pass and fail.
    var fail_out: Io.Writer.Allocating = .init(arena);
    try write_line_segment(&fail_out.writer, decoded);
    try testing.expectEqualStrings(" · eval: fail, 1/3 criteria", fail_out.written());

    const pass_res: Result = .{ .eval = .{
        .verdict = .pass,
        .criteria = &.{
            .{
                .text = "a",
                .verdict = .pass,
                .evidence = .{ .file = .{ .path = "x", .line = 1 } },
            },
            .{
                .text = "b",
                .verdict = .pass,
                .evidence = .{ .cmd = .{ .cmd = "t", .exit = 0 } },
            },
        },
    } };
    var pass_out: Io.Writer.Allocating = .init(arena);
    try write_line_segment(&pass_out.writer, pass_res);
    try testing.expectEqualStrings(" · eval: pass, 2/2 criteria", pass_out.written());

    // Invalid verdict and oversized criteria list.
    try testing.expectError(error.InvalidJson, decode(arena, .eval, "{\"verdict\":\"maybe\"}"));
    var big: Io.Writer.Allocating = .init(arena);
    try big.writer.writeAll("{\"criteria\":[");
    for (0..LIST_MAX + 1) |i| {
        if (i > 0) try big.writer.writeByte(',');
        try big.writer.writeAll("{\"text\":\"c\",\"verdict\":\"unverified\"}");
    }
    try big.writer.writeAll("]}");
    try testing.expectError(error.LimitExceeded, decode(arena, .eval, big.written()));

    // Hand-off done{} hints.
    try testing.expectEqualStrings(
        "done{status, summary, verdict, criteria}",
        step_done_hint(kind),
    );
    try testing.expectEqualStrings(
        "done{status=\"pass\", summary=\"...\", verdict=\"pass\"|\"fail\", " ++
            "criteria={{text=\"...\", verdict=\"pass\", evidence={cmd=\"...\"}}}}",
        close_done_hint(kind),
    );
}
