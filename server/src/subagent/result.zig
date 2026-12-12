//! Typed subagent results per task kind, validated at done{} and stored with the run result.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const run_module = @import("run.zig");
const branch_ledger = @import("branch_ledger.zig");
const link_module = @import("link.zig");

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
    /// A stored row with no origin is a claim.
    origin: Origin = .claim,

    /// `recorded`: a steps{}, tests{} or check{} call of the run gave this command this exit.
    /// `claim`: the model typed the row and the run holds no such call.
    pub const Origin = enum { recorded, claim };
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

pub const DoneSince = struct {
    item: []const u8 = "",
    evidence: []const u8 = "",
};

pub const Summarize = struct {
    doing: []const u8 = "",
    done_since: []const DoneSince = &.{},
    blockers: []const []const u8 = &.{},
    decisions_needed: []const []const u8 = &.{},
    next: []const []const u8 = &.{},
    cursor: []const u8 = "",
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
    summarize: Summarize,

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
        .summarize => .{ .summarize = try parse_member(Summarize, arena, json, opts) },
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
        .summarize => |v| {
            if (v.done_since.len > LIST_MAX or v.blockers.len > LIST_MAX or
                v.decisions_needed.len > LIST_MAX or v.next.len > LIST_MAX)
            {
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
        .summarize => |v| {
            try w.print(" · summarize: {d} done, {d} blockers", .{
                v.done_since.len,
                v.blockers.len,
            });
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
        .summarize => "done{status, summary, doing, done_since, blockers, " ++
            "decisions_needed, next, cursor}",
    };
}

/// Caller verb for shared pass validation and refusal prefixes (`done{}` vs `deliver{}`).
pub const ReportVerb = enum {
    report,
    deliver,

    pub fn prefix(self: ReportVerb) []const u8 {
        return switch (self) {
            .report => "report{}",
            .deliver => "deliver{}",
        };
    }

    pub fn call_name(self: ReportVerb) []const u8 {
        return switch (self) {
            .report => "done",
            .deliver => "deliver",
        };
    }
};

/// Result of checking a design `doc_path` against the checkout.
pub const DesignDocStatus = enum { ok, outside, missing };

/// Fields required at `status="pass"` and optional fields for one `TaskKind`.
pub const PassSchema = struct {
    required_at_pass: []const []const u8,
    optional: []const []const u8,
};

pub fn pass_schema(kind: TaskKind) PassSchema {
    return switch (kind) {
        .code, .integrate => .{
            .required_at_pass = &.{"checks"},
            .optional = &.{ "summary", "red_green", "text_changes", "not_checked", "issues" },
        },
        .fix => .{
            .required_at_pass = &.{ "cause", "red_green", "checks" },
            .optional = &.{
                "summary", "red_green_verify", "text_changes", "not_checked", "issues",
            },
        },
        .investigate => .{
            .required_at_pass = &.{"answer"},
            .optional = &.{ "summary", "findings", "open_questions", "checks" },
        },
        .design => .{
            .required_at_pass = &.{ "doc_path", "slices" },
            .optional = &.{ "summary", "decisions_needed", "checks" },
        },
        .docs => .{
            .required_at_pass = &.{"checks"},
            .optional = &.{ "summary", "not_checked", "issues" },
        },
        .review => .{
            .required_at_pass = &.{"verdict"},
            .optional = &.{ "summary", "blockers", "notes", "checks" },
        },
        .eval => .{
            .required_at_pass = &.{ "verdict", "criteria" },
            .optional = &.{ "summary", "rework", "checks" },
        },
        .summarize => .{
            .required_at_pass = &.{},
            .optional = &.{
                "summary",          "doing", "done_since", "blockers",
                "decisions_needed", "next",  "cursor",
            },
        },
    };
}

/// Caller values preserved in a `done{}` or `deliver{}` refusal `Form:`.
pub const CallValues = struct {
    status: []const u8 = "",
    summary: []const u8 = "",
    checks: []const Check = &.{},

    fn is_empty(self: CallValues) bool {
        return self.status.len == 0 and self.summary.len == 0 and self.checks.len == 0;
    }
};

/// Short done{} call hint for subagent refusals and no-done nudges.
pub fn done_hint(kind: TaskKind) []const u8 {
    return switch (kind) {
        .code, .integrate, .docs => "done{status=\"pass\", summary=\"...\", " ++
            "checks={{cmd=\"...\", exit=0}}}",
        .fix => "done{status=\"pass\", summary=\"...\", cause=\"...\", " ++
            "red_green={\"<test>\"}, checks={{cmd=\"...\", exit=0}}}",
        .investigate => "done{status=\"pass\", summary=\"...\", answer=\"...\", " ++
            "findings={{path=\"...\", line=1, claim=\"...\", evidence=\"...\"}}}",
        .design => "done{status=\"pass\", summary=\"...\", doc_path=\"docs/x.md\", " ++
            "slices={{title=\"...\", accept=\"...\", files={\"...\"}}}}",
        .review => "done{status=\"pass\", summary=\"...\", verdict=\"approve\"|\"changes\"}",
        .eval => "done{status=\"pass\", summary=\"...\", verdict=\"pass\"|\"fail\", " ++
            "criteria={{text=\"...\", verdict=\"pass\", evidence={cmd=\"...\"}}}}",
        .summarize => "done{status=\"pass\", summary=\"...\", doing=\"...\", " ++
            "done_since={{item=\"...\", evidence=\"...\"}}, blockers={}, " ++
            "decisions_needed={}, next={}, cursor=\"...\"}",
    };
}

/// Short deliver{} call hint for inline stage contracts.
pub fn deliver_hint(kind: TaskKind) []const u8 {
    return switch (kind) {
        .code => "deliver{verb=\"code\", status=\"pass\", summary=\"...\", " ++
            "checks={{cmd=\"...\", exit=0}}}",
        .integrate => "deliver{verb=\"integrate\", status=\"pass\", summary=\"...\", " ++
            "checks={{cmd=\"...\", exit=0}}}",
        .fix => "deliver{verb=\"fix\", status=\"pass\", summary=\"...\", " ++
            "result={cause=\"...\", red_green={\"pkg.test\"}}, checks={{cmd=\"...\", exit=0}}}",
        .investigate => "deliver{verb=\"investigate\", status=\"pass\", summary=\"...\", " ++
            "result={answer=\"...\", findings={{path=\"...\", line=1, claim=\"...\", " ++
            "evidence=\"...\"}}}}",
        .design => "deliver{verb=\"design\", status=\"pass\", summary=\"...\", " ++
            "result={doc_path=\"docs/x.md\", slices={{title=\"...\", accept=\"...\", " ++
            "files={\"...\"}}}}}",
        .docs => "deliver{verb=\"docs\", status=\"pass\", summary=\"...\", " ++
            "checks={{cmd=\"...\", exit=0}}}",
        .review => "deliver{verb=\"review\", status=\"pass\", summary=\"...\", " ++
            "result={verdict=\"approve\"|\"changes\"}}",
        .eval => "deliver{verb=\"eval\", status=\"pass\", summary=\"...\", " ++
            "result={verdict=\"pass\"|\"fail\", criteria={{text=\"...\", verdict=\"pass\", " ++
            "evidence={cmd=\"...\"}}}}}",
        .summarize => "deliver{verb=\"summarize\", status=\"pass\", summary=\"...\", " ++
            "result={doing=\"...\", done_since={{item=\"...\", evidence=\"...\"}}, " ++
            "blockers={}, decisions_needed={}, next={}, cursor=\"...\"}}",
    };
}

const HINT_SUMMARY_MAX: usize = 120;
const HINT_CHECKS_MAX: usize = 3;

fn append_lua_quoted(
    out: *std.ArrayList(u8),
    allocator: Allocator,
    text: []const u8,
    max_len: usize,
) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const clipped = if (trimmed.len > max_len) blk: {
        var end = max_len;
        while (end > 0 and (trimmed[end] & 0xc0) == 0x80) end -= 1;
        break :blk trimmed[0..end];
    } else trimmed;
    const quoted = try link_module.quote_alloc(allocator, clipped);
    defer allocator.free(quoted);
    try out.appendSlice(allocator, quoted);
}

fn append_checks_hint(
    out: *std.ArrayList(u8),
    allocator: Allocator,
    checks: []const Check,
) Allocator.Error!void {
    try out.appendSlice(allocator, ", checks={");
    const shown = @min(checks.len, HINT_CHECKS_MAX);
    for (checks[0..shown], 0..) |c, i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, "{cmd=");
        try append_lua_quoted(out, allocator, c.cmd, HINT_SUMMARY_MAX);
        try out.print(allocator, ", exit={d}}}", .{c.exit});
    }
    try out.append(allocator, '}');
}

/// Formats a `done{}` or `deliver{}` form hint for `verb` and `kind`, filling in the caller's
/// `status`, `summary`, and `checks` when provided.
pub fn call_hint(
    allocator: Allocator,
    verb: ReportVerb,
    kind: TaskKind,
    values: CallValues,
) Allocator.Error![]u8 {
    if (values.is_empty()) {
        return allocator.dupe(u8, switch (verb) {
            .report => done_hint(kind),
            .deliver => deliver_hint(kind),
        });
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const status_val = if (values.status.len > 0) values.status else "pass";
    switch (verb) {
        .report => try out.appendSlice(allocator, "done{status="),
        .deliver => try out.print(allocator, "deliver{{verb=\"{t}\", status=", .{kind}),
    }
    try append_lua_quoted(&out, allocator, status_val, 32);
    try out.appendSlice(allocator, ", summary=");
    if (values.summary.len > 0) {
        try append_lua_quoted(&out, allocator, values.summary, HINT_SUMMARY_MAX);
    } else {
        try out.appendSlice(allocator, "\"...\"");
    }
    switch (verb) {
        .report => {
            switch (kind) {
                .code, .integrate, .docs => {},
                .fix => try out.appendSlice(allocator, ", cause=\"...\", red_green={\"<test>\"}"),
                .investigate => try out.appendSlice(
                    allocator,
                    ", answer=\"...\", findings={{path=\"...\", line=1, " ++
                        "claim=\"...\", evidence=\"...\"}}",
                ),
                .design => try out.appendSlice(
                    allocator,
                    ", doc_path=\"docs/x.md\", slices={{title=\"...\", " ++
                        "accept=\"...\", files={\"...\"}}}",
                ),
                .review => try out.appendSlice(allocator, ", verdict=\"approve\"|\"changes\""),
                .eval => try out.appendSlice(
                    allocator,
                    ", verdict=\"pass\"|\"fail\", criteria={{text=\"...\", " ++
                        "verdict=\"pass\", evidence={cmd=\"...\"}}}",
                ),
                .summarize => try out.appendSlice(
                    allocator,
                    ", doing=\"...\", done_since={{item=\"...\", evidence=\"...\"}}, " ++
                        "blockers={}, decisions_needed={}, next={}, cursor=\"...\"",
                ),
            }
            if (values.checks.len > 0) {
                try append_checks_hint(&out, allocator, values.checks);
            } else switch (kind) {
                .code, .integrate, .fix, .docs => try out.appendSlice(
                    allocator,
                    ", checks={{cmd=\"...\", exit=0}}",
                ),
                .investigate, .design, .review, .eval, .summarize => {},
            }
        },
        .deliver => {
            switch (kind) {
                .code, .integrate, .docs => {},
                .fix => try out.appendSlice(
                    allocator,
                    ", result={cause=\"...\", red_green={\"pkg.test\"}}",
                ),
                .investigate => try out.appendSlice(
                    allocator,
                    ", result={answer=\"...\", findings={{path=\"...\", line=1, " ++
                        "claim=\"...\", evidence=\"...\"}}}",
                ),
                .design => try out.appendSlice(
                    allocator,
                    ", result={doc_path=\"docs/x.md\", slices={{title=\"...\", " ++
                        "accept=\"...\", files={\"...\"}}}}",
                ),
                .review => try out.appendSlice(
                    allocator,
                    ", result={verdict=\"approve\"|\"changes\"}",
                ),
                .eval => try out.appendSlice(
                    allocator,
                    ", result={verdict=\"pass\"|\"fail\", criteria={{text=\"...\", " ++
                        "verdict=\"pass\", evidence={cmd=\"...\"}}}}",
                ),
                .summarize => try out.appendSlice(
                    allocator,
                    ", result={doing=\"...\", done_since={{item=\"...\", evidence=\"...\"}}, " ++
                        "blockers={}, decisions_needed={}, next={}, cursor=\"...\"}",
                ),
            }
            if (values.checks.len > 0) {
                try append_checks_hint(&out, allocator, values.checks);
            } else switch (kind) {
                .code, .integrate, .fix, .docs => try out.appendSlice(
                    allocator,
                    ", checks={{cmd=\"...\", exit=0}}",
                ),
                .investigate, .design, .review, .eval, .summarize => {},
            }
        },
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

/// Closed set of pass-validation refusal reasons for `done{}` and `deliver{}`.
pub const ResultRefusal = enum {
    missing_field,
    bad_value,
    no_checks,
    no_red_green,
    live_children,
    request_unaccounted,
    host_check_failed,
};

/// Structured pass-validation refusal carrying the enum tag, formatted text, and call hint.
pub const PassRefusal = struct {
    kind: ResultRefusal,
    text: []const u8,
    hint: []const u8,
};

/// Optional host-side pass guards checked alongside the typed result fields.
pub const PassGuards = struct {
    live_children: []const u8 = "",
    unaccounted_request: []const u8 = "",
    failed_host_check: []const u8 = "",
    require_checks: bool = false,
    values: CallValues = .{},
};

/// Format one `ResultRefusal` variant consistently with `done{}` form (`verb = .report`).
pub fn refusal_text(
    allocator: Allocator,
    refusal: ResultRefusal,
    detail: []const u8,
    kind: TaskKind,
) Allocator.Error![]u8 {
    return refusal_text_for(allocator, .report, refusal, detail, kind, .{});
}

/// Format one `ResultRefusal` variant for `verb` (`done{}` for `.report`, `deliver{}` for
/// `.deliver`) and append ` Form: <call_hint>` with the caller's own values filled in.
pub fn refusal_text_for(
    allocator: Allocator,
    verb: ReportVerb,
    refusal: ResultRefusal,
    detail: []const u8,
    kind: TaskKind,
    values: CallValues,
) Allocator.Error![]u8 {
    const hint = try call_hint(allocator, verb, kind, values);
    defer allocator.free(hint);
    return switch (refusal) {
        .missing_field => if (detail.len > 0)
            std.fmt.allocPrint(
                allocator,
                "done{{}}: missing required field: {s}. Form: {s}",
                .{ detail, hint },
            )
        else
            std.fmt.allocPrint(
                allocator,
                "done{{}}: missing required field. Form: {s}",
                .{hint},
            ),
        .bad_value => if (detail.len > 0)
            std.fmt.allocPrint(
                allocator,
                "done{{}}: invalid result value: {s}. Form: {s}",
                .{ detail, hint },
            )
        else
            std.fmt.allocPrint(
                allocator,
                "done{{}}: invalid result value. Form: {s}",
                .{hint},
            ),
        .no_checks => if (detail.len > 0)
            std.fmt.allocPrint(
                allocator,
                "done{{}}: pass needs at least one passing check: {s}. Form: {s}",
                .{ detail, hint },
            )
        else
            std.fmt.allocPrint(
                allocator,
                "done{{}}: pass needs at least one passing check. Form: {s}",
                .{hint},
            ),
        .no_red_green => if (detail.len > 0)
            std.fmt.allocPrint(
                allocator,
                "done{{}}: pass needs a verified red_green test: {s}. Form: {s}",
                .{ detail, hint },
            )
        else
            std.fmt.allocPrint(
                allocator,
                "done{{}}: pass needs a verified red_green test. Form: {s}",
                .{hint},
            ),
        .live_children => if (detail.len > 0)
            std.fmt.allocPrint(
                allocator,
                "done{{}}: {s} still run. subagent.wait{{ids={{...}}}} or " ++
                    "subagent.cancel{{id=...}} first. Form: {s}",
                .{ detail, hint },
            )
        else
            std.fmt.allocPrint(
                allocator,
                "done{{}}: live children still run. subagent.wait{{ids={{...}}}} or " ++
                    "subagent.cancel{{id=...}} first. Form: {s}",
                .{hint},
            ),
        .request_unaccounted => if (detail.len > 0)
            std.fmt.allocPrint(
                allocator,
                "done{{}}: request {s} is linked to this run; add " ++
                    "result.requests={{{{id=..., state=\"done\"|\"open\", note=...}}}}. Form: {s}",
                .{ detail, hint },
            )
        else
            std.fmt.allocPrint(
                allocator,
                "done{{}}: a linked request is unaccounted; add " ++
                    "result.requests={{{{id=..., state=\"done\"|\"open\", note=...}}}}. Form: {s}",
                .{hint},
            ),
        .host_check_failed => if (detail.len > 0)
            std.fmt.allocPrint(
                allocator,
                "done{{}}: host check failed: {s}; fix it and call done{{}} again. Form: {s}",
                .{ detail, hint },
            )
        else
            std.fmt.allocPrint(
                allocator,
                "done{{}}: host check failed; fix it and call done{{}} again. Form: {s}",
                .{hint},
            ),
    };
}

/// Shared pass-time validator for both subagent `done{}`/`report{}` and inline `deliver{}`.
pub fn validate_pass(
    arena: Allocator,
    verb: ReportVerb,
    typed: Result,
    design_doc: DesignDocStatus,
) Allocator.Error!?[]const u8 {
    const refusal = (try validate_pass_refusal(arena, verb, typed, design_doc)) orelse
        return null;
    return refusal.text;
}

/// Structured pass-time validator returning a closed `ResultRefusal` and deliver hint.
pub fn validate_pass_refusal(
    arena: Allocator,
    verb: ReportVerb,
    typed: Result,
    design_doc: DesignDocStatus,
) Allocator.Error!?PassRefusal {
    return validate_pass_with_guards(arena, verb, typed, design_doc, .{});
}

/// Shared pass-time validator preserving caller `status`, `summary`, and `checks` in the Form.
pub fn validate_pass_with_values(
    arena: Allocator,
    verb: ReportVerb,
    typed: Result,
    design_doc: DesignDocStatus,
    values: CallValues,
) Allocator.Error!?[]const u8 {
    const refusal = (try validate_pass_with_guards(
        arena,
        verb,
        typed,
        design_doc,
        .{ .values = values },
    )) orelse return null;
    return refusal.text;
}

fn make_pass_refusal(
    arena: Allocator,
    verb: ReportVerb,
    kind: ResultRefusal,
    detail: []const u8,
    task_kind: TaskKind,
    values: CallValues,
) Allocator.Error!PassRefusal {
    return .{
        .kind = kind,
        .text = try refusal_text_for(arena, verb, kind, detail, task_kind, values),
        .hint = try call_hint(arena, verb, task_kind, values),
    };
}

/// Structured pass-time validator with optional host-side pass guards.
pub fn validate_pass_with_guards(
    arena: Allocator,
    verb: ReportVerb,
    typed: Result,
    design_doc: DesignDocStatus,
    guards: PassGuards,
) Allocator.Error!?PassRefusal {
    const task_kind = std.meta.activeTag(typed);
    if (guards.live_children.len > 0) {
        return try make_pass_refusal(
            arena,
            verb,
            .live_children,
            guards.live_children,
            task_kind,
            guards.values,
        );
    }
    if (guards.unaccounted_request.len > 0) {
        return try make_pass_refusal(
            arena,
            verb,
            .request_unaccounted,
            guards.unaccounted_request,
            task_kind,
            guards.values,
        );
    }
    if (guards.failed_host_check.len > 0) {
        return try make_pass_refusal(
            arena,
            verb,
            .host_check_failed,
            guards.failed_host_check,
            task_kind,
            guards.values,
        );
    }

    if (try validate_typed_fields(arena, verb, typed, design_doc, guards.values)) |refusal| {
        return refusal;
    }

    if (guards.require_checks) {
        const checks_opt: ?[]const Check = switch (typed) {
            .code, .integrate => |v| v.checks,
            .fix => |v| v.checks,
            .docs => |v| v.checks,
            .investigate, .design, .review, .eval, .summarize => null,
        };
        if (checks_opt) |checks| {
            if (!has_passing_check(checks)) {
                return try make_pass_refusal(arena, verb, .no_checks, "", task_kind, guards.values);
            }
        }
    }
    return null;
}

fn validate_typed_fields(
    arena: Allocator,
    verb: ReportVerb,
    typed: Result,
    design_doc: DesignDocStatus,
    values: CallValues,
) Allocator.Error!?PassRefusal {
    return switch (typed) {
        .code, .integrate, .docs, .summarize => null,
        .fix => |v| blk: {
            if (v.cause.len == 0) {
                break :blk try make_pass_refusal(
                    arena,
                    verb,
                    .missing_field,
                    "cause (explain the root cause)",
                    .fix,
                    values,
                );
            }
            var has_verified = false;
            for (v.tests) |t| {
                if (t.green) {
                    has_verified = true;
                    break;
                }
            }
            if (!has_verified) {
                const rg_detail = if (v.tests.len > 0)
                    try arena.print(
                        "red before the fix, green at HEAD; run tests{{names={{{s}}}}} red then " ++
                            "green or pass red_green_verify=true",
                        .{try link_module.quote_alloc(arena, v.tests[0].name)},
                    )
                else
                    "red before the fix, green at HEAD; run tests{names={\"<test>\"}} red then " ++
                        "green or pass red_green_verify=true";
                break :blk try make_pass_refusal(
                    arena,
                    verb,
                    .no_red_green,
                    rg_detail,
                    .fix,
                    values,
                );
            }
            break :blk null;
        },
        .investigate => |v| if (v.answer.len == 0)
            try make_pass_refusal(arena, verb, .missing_field, "answer", .investigate, values)
        else
            null,
        .design => |v| blk: {
            if (v.doc_path.len == 0) {
                break :blk try make_pass_refusal(
                    arena,
                    verb,
                    .missing_field,
                    "doc_path (a file that exists in the checkout)",
                    .design,
                    values,
                );
            }
            switch (design_doc) {
                .ok => {},
                .outside => break :blk try make_pass_refusal(
                    arena,
                    verb,
                    .bad_value,
                    "design doc_path must be a relative path inside the checkout",
                    .design,
                    values,
                ),
                .missing => break :blk try make_pass_refusal(
                    arena,
                    verb,
                    .bad_value,
                    try arena.print(
                        "design doc_path {s} does not exist in the checkout",
                        .{try link_module.quote_alloc(arena, v.doc_path)},
                    ),
                    .design,
                    values,
                ),
            }
            if (v.slices.len == 0) {
                break :blk try make_pass_refusal(
                    arena,
                    verb,
                    .missing_field,
                    "slices (at least one slice)",
                    .design,
                    values,
                );
            }
            break :blk null;
        },
        .review => |v| if (v.verdict == null)
            try make_pass_refusal(
                arena,
                verb,
                .missing_field,
                "verdict (\"approve\" or \"changes\")",
                .review,
                values,
            )
        else
            null,
        .eval => |v| blk: {
            const verdict = v.verdict orelse break :blk try make_pass_refusal(
                arena,
                verb,
                .missing_field,
                "verdict (\"pass\" or \"fail\")",
                .eval,
                values,
            );
            for (v.criteria, 1..) |c, k| {
                if (c.verdict == .pass and c.evidence == null) {
                    break :blk try make_pass_refusal(
                        arena,
                        verb,
                        .missing_field,
                        try arena.print(
                            "eval criterion {d} has verdict \"pass\" without evidence " ++
                                "(give evidence={{cmd=\"...\"}} or {{path=\"...\", line=N}})",
                            .{k},
                        ),
                        .eval,
                        values,
                    );
                }
                if (verdict == .pass and c.verdict != .pass) {
                    break :blk try make_pass_refusal(
                        arena,
                        verb,
                        .bad_value,
                        try arena.print(
                            "eval verdict \"pass\" requires every criterion to pass " ++
                                "(criterion {d} is \"{t}\")",
                            .{ k, c.verdict },
                        ),
                        .eval,
                        values,
                    );
                }
                if (c.verdict == .fail and !has_rework_for(v.rework, k, c.text)) {
                    break :blk try make_pass_refusal(
                        arena,
                        verb,
                        .missing_field,
                        try arena.print(
                            "eval criterion {d} failed without a rework entry " ++
                                "(add rework={{{{criterion=..., hint=\"...\"}}}})",
                            .{k},
                        ),
                        .eval,
                        values,
                    );
                }
            }
            break :blk null;
        },
    };
}

fn has_passing_check(checks: []const Check) bool {
    for (checks) |c| {
        if (c.cmd.len > 0 and c.exit == 0) return true;
    }
    return false;
}

fn has_rework_for(
    rework: []const EvalRework,
    index_1: usize,
    criterion_text: []const u8,
) bool {
    var num_buf: [24]u8 = undefined;
    const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{index_1}) catch "";
    for (rework) |entry| {
        if (entry.hint.len == 0) continue;
        if (criterion_text.len > 0 and std.mem.eql(u8, entry.criterion, criterion_text)) {
            return true;
        }
        if (num_str.len > 0 and std.mem.eql(u8, entry.criterion, num_str)) return true;
    }
    return false;
}

const testing = std.testing;

test "subagents result: encode and decode round-trip for every task kind" {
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

test "subagents result: decode rejects invalid verdict and oversized lists" {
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

test "subagents result: write_line_segment formats each kind and leaves code empty" {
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
}

test "orch-flow: pass_schema and validate_pass share rules for report and deliver" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Schema required fields for every kind.
    try testing.expectEqual(@as(usize, 3), pass_schema(.fix).required_at_pass.len);
    try testing.expectEqualStrings("cause", pass_schema(.fix).required_at_pass[0]);
    try testing.expectEqualStrings("red_green", pass_schema(.fix).required_at_pass[1]);
    try testing.expectEqualStrings("checks", pass_schema(.fix).required_at_pass[2]);
    try testing.expectEqualStrings("answer", pass_schema(.investigate).required_at_pass[0]);
    try testing.expectEqualStrings("doc_path", pass_schema(.design).required_at_pass[0]);
    try testing.expectEqualStrings("verdict", pass_schema(.review).required_at_pass[0]);
    try testing.expectEqualStrings("criteria", pass_schema(.eval).required_at_pass[1]);

    // Shared validator formats every refusal via refusal_text_for with done_hint/deliver_hint.
    const fix_no_red: Result = .{ .fix = .{ .cause = "off by one" } };
    const want_fix_done = try refusal_text_for(
        arena,
        .report,
        .no_red_green,
        "red before the fix, green at HEAD; run tests{names={\"<test>\"}} red then green or " ++
            "pass red_green_verify=true",
        .fix,
        .{},
    );
    const want_fix_deliver = try refusal_text_for(
        arena,
        .deliver,
        .no_red_green,
        "red before the fix, green at HEAD; run tests{names={\"<test>\"}} red then green or " ++
            "pass red_green_verify=true",
        .fix,
        .{},
    );
    try testing.expectEqualStrings(
        want_fix_done,
        (try validate_pass(arena, .report, fix_no_red, .ok)).?,
    );
    try testing.expectEqualStrings(
        want_fix_deliver,
        (try validate_pass(arena, .deliver, fix_no_red, .ok)).?,
    );

    const inv_empty: Result = .{ .investigate = .{} };
    try testing.expectEqualStrings(
        try refusal_text_for(arena, .deliver, .missing_field, "answer", .investigate, .{}),
        (try validate_pass(arena, .deliver, inv_empty, .ok)).?,
    );
    const des_out: Result = .{ .design = .{ .doc_path = "../x.md" } };
    try testing.expectEqualStrings(
        try refusal_text_for(
            arena,
            .deliver,
            .bad_value,
            "design doc_path must be a relative path inside the checkout",
            .design,
            .{},
        ),
        (try validate_pass(arena, .deliver, des_out, .outside)).?,
    );
}

test "orch-verbs summarize: result summarize round-trip, bounds, line segment, and done hints" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const value: Result = .{ .summarize = .{
        .doing = "implementing summarize verb",
        .done_since = &.{
            .{ .item = "merged flow", .evidence = "yw_1" },
            .{ .item = "ran check", .evidence = "yw_1:2" },
        },
        .blockers = &.{"disk space low"},
        .decisions_needed = &.{"pick default model"},
        .next = &.{"run tests"},
        .cursor = "2000:check:yw_1:2",
    } };
    const encoded = try encode(arena, value);
    const decoded = try decode(arena, .summarize, encoded);
    try testing.expectEqual(TaskKind.summarize, std.meta.activeTag(decoded));
    try testing.expectEqualStrings("implementing summarize verb", decoded.summarize.doing);
    try testing.expectEqual(@as(usize, 2), decoded.summarize.done_since.len);
    try testing.expectEqualStrings("yw_1", decoded.summarize.done_since[0].evidence);
    try testing.expectEqual(@as(usize, 1), decoded.summarize.blockers.len);
    try testing.expectEqualStrings("2000:check:yw_1:2", decoded.summarize.cursor);

    var line_buf: Io.Writer.Allocating = .init(arena);
    try write_line_segment(&line_buf.writer, decoded);
    try testing.expectEqualStrings(" · summarize: 2 done, 1 blockers", line_buf.written());

    var zero_buf: Io.Writer.Allocating = .init(arena);
    try write_line_segment(&zero_buf.writer, .{ .summarize = .{} });
    try testing.expectEqualStrings(" · summarize: 0 done, 0 blockers", zero_buf.written());

    // LIST_MAX + 1 items fail decode with LimitExceeded.
    var over: [LIST_MAX + 1][]const u8 = undefined;
    for (&over) |*slot| slot.* = "x";
    const over_json = try encode(arena, .{ .summarize = .{ .blockers = &over } });
    try testing.expectError(error.LimitExceeded, decode(arena, .summarize, over_json));

    // Pinned step_done_hint.
    try testing.expectEqualStrings(
        "done{status, summary, doing, done_since, blockers, decisions_needed, next, cursor}",
        step_done_hint(.summarize),
    );
}

test "result refusal: every ResultRefusal variant has refusal_text with Form hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct {
        refusal: ResultRefusal,
        detail: []const u8,
        kind: TaskKind,
        want_prefix: []const u8,
    }{
        .{
            .refusal = .missing_field,
            .detail = "cause",
            .kind = .fix,
            .want_prefix = "done{}: missing required field: cause. Form: ",
        },
        .{
            .refusal = .bad_value,
            .detail = "doc_path outside checkout",
            .kind = .design,
            .want_prefix = "done{}: invalid result value: doc_path outside checkout. Form: ",
        },
        .{
            .refusal = .no_checks,
            .detail = "zig build check",
            .kind = .code,
            .want_prefix = "done{}: pass needs at least one passing check: " ++
                "zig build check. Form: ",
        },
        .{
            .refusal = .no_red_green,
            .detail = "fix.test",
            .kind = .fix,
            .want_prefix = "done{}: pass needs a verified red_green test: fix.test. Form: ",
        },
        .{
            .refusal = .live_children,
            .detail = "w12",
            .kind = .code,
            .want_prefix = "done{}: w12 still run. subagent.wait{ids={...}} or " ++
                "subagent.cancel{id=...} first. Form: ",
        },
        .{
            .refusal = .request_unaccounted,
            .detail = "#23",
            .kind = .code,
            .want_prefix = "done{}: request #23 is linked to this run; add " ++
                "result.requests={{id=..., state=\"done\"|\"open\", note=...}}. Form: ",
        },
        .{
            .refusal = .host_check_failed,
            .detail = "zig fmt --check",
            .kind = .code,
            .want_prefix = "done{}: host check failed: zig fmt --check; " ++
                "fix it and call done{} again. Form: ",
        },
    };
    for (cases) |c| {
        const text = try refusal_text(arena, c.refusal, c.detail, c.kind);
        try testing.expect(std.mem.startsWith(u8, text, c.want_prefix));
        try testing.expect(std.mem.endsWith(u8, text, done_hint(c.kind)));
    }
}

test "result refusal: validate_pass_refusal and guards cover every ResultRefusal variant" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // missing_field: positive (refused) and negative (accepted).
    const fix_no_cause: Result = .{ .fix = .{} };
    const r_missing = (try validate_pass_refusal(arena, .report, fix_no_cause, .ok)).?;
    try testing.expectEqual(ResultRefusal.missing_field, r_missing.kind);
    try testing.expect(std.mem.indexOf(u8, r_missing.text, "Form: ") != null);
    try testing.expectEqualStrings(done_hint(.fix), r_missing.hint);

    const fix_ok: Result = .{ .fix = .{
        .cause = "off by one",
        .tests = &.{.{ .name = "a.test", .green = true }},
        .checks = &.{.{ .cmd = "zig build check", .exit = 0 }},
    } };
    try testing.expect((try validate_pass_refusal(arena, .report, fix_ok, .ok)) == null);

    // bad_value: positive (design doc outside checkout) and negative (ok).
    const des_bad: Result = .{ .design = .{
        .doc_path = "../escape.md",
        .slices = &.{.{ .title = "s1", .accept = "check" }},
    } };
    const r_bad = (try validate_pass_refusal(arena, .deliver, des_bad, .outside)).?;
    try testing.expectEqual(ResultRefusal.bad_value, r_bad.kind);
    try testing.expect(std.mem.indexOf(u8, r_bad.text, "Form: ") != null);
    try testing.expectEqualStrings(deliver_hint(.design), r_bad.hint);
    try testing.expect((try validate_pass_refusal(arena, .deliver, des_bad, .ok)) == null);

    // no_red_green: positive (unverified test) and negative (green test).
    const fix_no_rg: Result = .{ .fix = .{ .cause = "off by one" } };
    const r_rg = (try validate_pass_refusal(arena, .report, fix_no_rg, .ok)).?;
    try testing.expectEqual(ResultRefusal.no_red_green, r_rg.kind);
    try testing.expect(std.mem.indexOf(u8, r_rg.text, "Form: ") != null);
    try testing.expectEqualStrings(done_hint(.fix), r_rg.hint);
    try testing.expect((try validate_pass_refusal(arena, .report, fix_ok, .ok)) == null);

    // no_checks: positive (require_checks with empty checks) and negative (passing check).
    const code_empty: Result = .{ .code = .{} };
    const r_nc = (try validate_pass_with_guards(
        arena,
        .report,
        code_empty,
        .ok,
        .{ .require_checks = true },
    )).?;
    try testing.expectEqual(ResultRefusal.no_checks, r_nc.kind);
    try testing.expect(std.mem.indexOf(u8, r_nc.text, "Form: ") != null);
    try testing.expectEqualStrings(done_hint(.code), r_nc.hint);
    const code_ok: Result = .{ .code = .{
        .checks = &.{.{ .cmd = "zig build check", .exit = 0 }},
    } };
    try testing.expect((try validate_pass_with_guards(
        arena,
        .report,
        code_ok,
        .ok,
        .{ .require_checks = true },
    )) == null);

    // live_children: positive (running child) and negative (empty).
    const r_live = (try validate_pass_with_guards(
        arena,
        .report,
        code_ok,
        .ok,
        .{ .live_children = "yw_child1" },
    )).?;
    try testing.expectEqual(ResultRefusal.live_children, r_live.kind);
    try testing.expect(std.mem.indexOf(u8, r_live.text, "Form: ") != null);
    try testing.expectEqualStrings(done_hint(.code), r_live.hint);
    try testing.expect((try validate_pass_with_guards(
        arena,
        .report,
        code_ok,
        .ok,
        .{ .live_children = "" },
    )) == null);

    // request_unaccounted: positive (open request) and negative (empty).
    const r_req = (try validate_pass_with_guards(
        arena,
        .report,
        code_ok,
        .ok,
        .{ .unaccounted_request = "#7" },
    )).?;
    try testing.expectEqual(ResultRefusal.request_unaccounted, r_req.kind);
    try testing.expect(std.mem.indexOf(u8, r_req.text, "Form: ") != null);
    try testing.expectEqualStrings(done_hint(.code), r_req.hint);
    try testing.expect((try validate_pass_with_guards(
        arena,
        .report,
        code_ok,
        .ok,
        .{ .unaccounted_request = "" },
    )) == null);

    // host_check_failed: positive (failed host check) and negative (empty).
    const r_host = (try validate_pass_with_guards(
        arena,
        .report,
        code_ok,
        .ok,
        .{ .failed_host_check = "zig fmt --check" },
    )).?;
    try testing.expectEqual(ResultRefusal.host_check_failed, r_host.kind);
    try testing.expect(std.mem.indexOf(u8, r_host.text, "Form: ") != null);
    try testing.expectEqualStrings(done_hint(.code), r_host.hint);
    try testing.expect((try validate_pass_with_guards(
        arena,
        .report,
        code_ok,
        .ok,
        .{ .failed_host_check = "" },
    )) == null);
}

test "done refusal: done{} forms never show deliver{} and keep caller status, summary, and checks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. validate_pass_refusal for .report never emits deliver{}.
    const fix_no_rg: Result = .{ .fix = .{ .cause = "off by one" } };
    const r_rg = (try validate_pass_refusal(arena, .report, fix_no_rg, .ok)).?;
    try testing.expect(std.mem.find(u8, r_rg.text, "deliver{") == null);
    try testing.expect(std.mem.find(u8, r_rg.text, "Form: done{") != null);

    // 2. refusal_text_for keeps caller's status, summary, and checks in the done{} form.
    const kept_checks = [_]Check{.{ .cmd = "zig build check -Dui=none", .exit = 0 }};
    const text = try refusal_text_for(
        arena,
        .report,
        .no_red_green,
        "red before the fix, green at HEAD",
        .fix,
        .{ .status = "pass", .summary = "fixed parser", .checks = &kept_checks },
    );
    try testing.expect(std.mem.find(u8, text, "deliver{") == null);
    try testing.expect(std.mem.find(u8, text, "Form: done{") != null);
    try testing.expect(std.mem.find(u8, text, "status=\"pass\"") != null);
    try testing.expect(std.mem.find(u8, text, "summary=\"fixed parser\"") != null);
    try testing.expect(
        std.mem.find(u8, text, "checks={{cmd=\"zig build check -Dui=none\", exit=0}}") != null,
    );

    // 3. .deliver keeps deliver{} form.
    const del = (try validate_pass_refusal(arena, .deliver, fix_no_rg, .ok)).?;
    try testing.expect(std.mem.find(u8, del.text, "Form: deliver{") != null);
}
