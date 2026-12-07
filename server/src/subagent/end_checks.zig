//! Host end checks: the host runs fmt, diff_lint and acceptance commands itself before a
//! code, fix or integrate pass. A row the host ran counts as proof; a check the model only
//! claims does not.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;
const testing = std.testing;
const result = @import("result.zig");

/// Maximum bytes kept from the stdout and from the stderr of one check command.
pub const OUTPUT_BYTES_MAX: usize = 64 * 1024;
/// Maximum bytes of the output line in a row snippet and in a failure detail.
pub const SNIPPET_BYTES_MAX: usize = 160;
/// Maximum number of specs in one `run_specs` call.
pub const SPECS_MAX: usize = 16;
/// Maximum number of files in one `zig fmt --check` call.
pub const FMT_FILES_MAX: usize = 256;
/// Maximum run time of one check command; at the limit the row fails with `Timeout`.
pub const TIMEOUT_SECONDS_MAX: i64 = 300;
/// Exit value of a row whose command did not start or did not exit normally.
pub const NO_EXIT: i32 = -1;

pub const EndCheckKind = enum { fmt, diff_lint, accept_cmd };

pub const CheckOrigin = enum { host, model_claim };

pub const HostCheckRow = struct {
    kind: EndCheckKind,
    cmd: []const u8,
    exit: i32,
    origin: CheckOrigin = .host,
    snippet: []const u8 = "",
};

pub const EndCheckSpec = struct {
    kind: EndCheckKind,
    argv: []const []const u8,
    label: []const u8,
};

/// Every slice lives in the arena given to `run_specs`; the arena owner frees them in bulk.
pub const EndCheckSummary = struct {
    passed: bool,
    rows: []HostCheckRow,
    first_failure_detail: []const u8,
};

pub const RunError = error{ OutOfMemory, Canceled, TooManySpecs, TooManyFiles };

/// The task kinds whose pass needs checks that the host ran itself.
pub fn requires_host_end_checks(kind: result.TaskKind) bool {
    return switch (kind) {
        .code, .fix, .integrate => true,
        .review, .investigate, .design, .docs, .eval, .summarize => false,
    };
}

/// True only when the host ran at least one check and it exited 0.
pub fn has_host_verified_check(rows: []const HostCheckRow) bool {
    for (rows) |row| {
        switch (row.origin) {
            .host => if (row.exit == 0) return true,
            .model_claim => {},
        }
    }
    return false;
}

/// One line for `PassGuards.failed_host_check`: the command, its exit and its first output line.
pub fn format_failure_detail(arena: Allocator, row: HostCheckRow) Allocator.Error![]u8 {
    const snippet = bounded_snippet(row.snippet);
    if (snippet.len == 0) {
        return std.fmt.allocPrint(arena, "{s} failed (exit {d})", .{ row.cmd, row.exit });
    }
    return std.fmt.allocPrint(
        arena,
        "{s} failed (exit {d}): {s}",
        .{ row.cmd, row.exit, snippet },
    );
}

/// Run every spec in `cwd` and keep one host row per spec. The first failure gives the detail.
pub fn run_specs(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    specs: []const EndCheckSpec,
) RunError!EndCheckSummary {
    if (specs.len > SPECS_MAX) return error.TooManySpecs;
    const rows = try arena.alloc(HostCheckRow, specs.len);
    var passed = true;
    var first_failure_detail: []const u8 = "";
    for (specs, rows) |spec, *row| {
        row.* = try run_one(arena, io, cwd, spec.kind, spec.argv, spec.label);
        if (row.exit != 0 and passed) {
            passed = false;
            first_failure_detail = try format_failure_detail(arena, row.*);
        }
    }
    if (!passed) assert(first_failure_detail.len > 0);
    return .{ .passed = passed, .rows = rows, .first_failure_detail = first_failure_detail };
}

/// Run `zig fmt --check <files...>` in `cwd`; null when there is no Zig file to check.
pub fn run_zig_fmt_check(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    zig_files: []const []const u8,
) RunError!?HostCheckRow {
    if (zig_files.len == 0) return null;
    if (zig_files.len > FMT_FILES_MAX) return error.TooManyFiles;
    const argv = try arena.alloc([]const u8, zig_files.len + 3);
    argv[0] = "zig";
    argv[1] = "fmt";
    argv[2] = "--check";
    @memcpy(argv[3..], zig_files);
    return try run_one(arena, io, cwd, .fmt, argv, "zig fmt --check");
}

fn run_one(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    kind: EndCheckKind,
    argv: []const []const u8,
    label: []const u8,
) error{ OutOfMemory, Canceled }!HostCheckRow {
    assert(argv.len > 0);
    assert(label.len > 0);
    const outcome = std.process.run(arena, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(OUTPUT_BYTES_MAX),
        .timeout = .{ .duration = .{
            .raw = .fromSeconds(TIMEOUT_SECONDS_MAX),
            .clock = .awake,
        } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => |failure| return .{
            .kind = kind,
            .cmd = label,
            .exit = NO_EXIT,
            .snippet = @errorName(failure),
        },
    };
    const exit: i32 = switch (outcome.term) {
        .exited => |code| code,
        .signal, .stopped, .unknown => NO_EXIT,
    };
    const stderr_line = bounded_snippet(outcome.stderr);
    const output_line = if (stderr_line.len > 0) stderr_line else bounded_snippet(outcome.stdout);
    const snippet = if (output_line.len > 0) output_line else switch (outcome.term) {
        .exited => "",
        .signal => "terminated by a signal",
        .stopped => "stopped by a signal",
        .unknown => "unknown termination",
    };
    return .{ .kind = kind, .cmd = label, .exit = exit, .snippet = snippet };
}

/// The first non-empty line of `text`, trimmed, cut at `SNIPPET_BYTES_MAX` on a UTF-8 boundary.
fn bounded_snippet(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (trimmed.len <= SNIPPET_BYTES_MAX) return trimmed;
        var end = SNIPPET_BYTES_MAX;
        while (end > 0 and (trimmed[end] & 0xC0) == 0x80) end -= 1;
        return trimmed[0..end];
    }
    return "";
}

test "end_checks: requires_host_end_checks for every TaskKind" {
    try testing.expect(requires_host_end_checks(.code));
    try testing.expect(requires_host_end_checks(.fix));
    try testing.expect(requires_host_end_checks(.integrate));
    try testing.expect(!requires_host_end_checks(.review));
    try testing.expect(!requires_host_end_checks(.investigate));
    try testing.expect(!requires_host_end_checks(.design));
    try testing.expect(!requires_host_end_checks(.docs));
    try testing.expect(!requires_host_end_checks(.eval));
    try testing.expect(!requires_host_end_checks(.summarize));
}

test "end_checks: has_host_verified_check needs a passing host row" {
    const claim: HostCheckRow = .{
        .kind = .accept_cmd,
        .cmd = "zig build check",
        .exit = 0,
        .origin = .model_claim,
    };
    const host_failed: HostCheckRow = .{ .kind = .fmt, .cmd = "zig fmt --check", .exit = 1 };
    const host_passed: HostCheckRow = .{ .kind = .fmt, .cmd = "zig fmt --check", .exit = 0 };
    try testing.expect(!has_host_verified_check(&.{}));
    try testing.expect(!has_host_verified_check(&.{claim}));
    try testing.expect(!has_host_verified_check(&.{host_failed}));
    try testing.expect(!has_host_verified_check(&.{ claim, host_failed }));
    try testing.expect(has_host_verified_check(&.{host_passed}));
    try testing.expect(has_host_verified_check(&.{ claim, host_failed, host_passed }));
}

test "end_checks: format_failure_detail names the command, the exit and one bounded line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "zig fmt --check failed (exit 1): server/src/a.zig",
        try format_failure_detail(arena, .{
            .kind = .fmt,
            .cmd = "zig fmt --check",
            .exit = 1,
            .snippet = "\n  server/src/a.zig \nserver/src/b.zig\n",
        }),
    );
    try testing.expectEqualStrings(
        "make test failed (exit 2)",
        try format_failure_detail(arena, .{ .kind = .accept_cmd, .cmd = "make test", .exit = 2 }),
    );
    const long_line: [SNIPPET_BYTES_MAX + 40]u8 = @splat('x');
    const detail = try format_failure_detail(arena, .{
        .kind = .diff_lint,
        .cmd = "diff_lint",
        .exit = 1,
        .snippet = &long_line,
    });
    try testing.expectEqualStrings("diff_lint failed (exit 1): ", detail[0..27]);
    try testing.expectEqual(27 + SNIPPET_BYTES_MAX, detail.len);
}

test "end_checks: run_specs passes on exit 0 and fails with a detail on a nonzero exit" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const green = try run_specs(arena, testing.io, ".", &.{.{
        .kind = .accept_cmd,
        .argv = &.{ "/bin/sh", "-c", "echo ok; exit 0" },
        .label = "sh ok",
    }});
    try testing.expect(green.passed);
    try testing.expectEqualStrings("", green.first_failure_detail);
    try testing.expectEqual(1, green.rows.len);
    try testing.expectEqual(0, green.rows[0].exit);
    try testing.expectEqual(CheckOrigin.host, green.rows[0].origin);
    try testing.expect(has_host_verified_check(green.rows));

    const red = try run_specs(arena, testing.io, ".", &.{
        .{
            .kind = .accept_cmd,
            .argv = &.{ "/bin/sh", "-c", "exit 0" },
            .label = "sh ok",
        },
        .{
            .kind = .diff_lint,
            .argv = &.{ "/bin/sh", "-c", "printf '\\n  boom here  \\nsecond\\n' >&2; exit 3" },
            .label = "sh boom",
        },
        .{
            .kind = .accept_cmd,
            .argv = &.{"/nonexistent/end_checks_missing_tool"},
            .label = "missing tool",
        },
    });
    try testing.expect(!red.passed);
    try testing.expectEqualStrings("sh boom failed (exit 3): boom here", red.first_failure_detail);
    try testing.expectEqual(3, red.rows.len);
    try testing.expectEqual(0, red.rows[0].exit);
    try testing.expectEqual(3, red.rows[1].exit);
    try testing.expectEqual(EndCheckKind.diff_lint, red.rows[1].kind);
    try testing.expectEqual(NO_EXIT, red.rows[2].exit);
    try testing.expectEqualStrings("FileNotFound", red.rows[2].snippet);
    for (red.rows) |row| try testing.expectEqual(CheckOrigin.host, row.origin);
}

test "end_checks: run_zig_fmt_check fails on an unformatted file and passes on a formatted one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.zig", .data = "const  a = 1;\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "good.zig", .data = "const a = 1;\n" });

    try testing.expectEqual(null, try run_zig_fmt_check(arena, testing.io, cwd, &.{}));

    const red = (try run_zig_fmt_check(arena, testing.io, cwd, &.{"bad.zig"})).?;
    try testing.expectEqual(EndCheckKind.fmt, red.kind);
    try testing.expectEqual(CheckOrigin.host, red.origin);
    try testing.expectEqual(1, red.exit);
    try testing.expectEqualStrings(
        "zig fmt --check failed (exit 1): bad.zig",
        try format_failure_detail(arena, red),
    );

    const green = (try run_zig_fmt_check(arena, testing.io, cwd, &.{"good.zig"})).?;
    try testing.expectEqual(0, green.exit);
    try testing.expect(has_host_verified_check(&.{green}));
}

test "end_checks: a failed summary gives the host_check_failed refusal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const code_ok: result.Result = .{ .code = .{
        .tests = &.{.{ .name = "a.test", .green = true }},
        .checks = &.{.{ .cmd = "zig build check", .exit = 0 }},
    } };
    const summary = try run_specs(arena, testing.io, ".", &.{.{
        .kind = .fmt,
        .argv = &.{ "/bin/sh", "-c", "echo server/src/a.zig; exit 1" },
        .label = "zig fmt --check",
    }});
    try testing.expect(!summary.passed);
    const refusal = (try result.validate_pass_with_guards(arena, .report, code_ok, .ok, .{
        .failed_host_check = summary.first_failure_detail,
    })).?;
    try testing.expectEqual(result.ResultRefusal.host_check_failed, refusal.kind);
    const expected = try std.fmt.allocPrint(
        arena,
        "done{{}}: host check failed: zig fmt --check failed (exit 1): server/src/a.zig; " ++
            "fix it and call done{{}} again. Form: {s}",
        .{refusal.hint},
    );
    try testing.expectEqualStrings(expected, refusal.text);

    const passed = try run_specs(arena, testing.io, ".", &.{.{
        .kind = .fmt,
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .label = "zig fmt --check",
    }});
    try testing.expect(passed.passed);
    try testing.expect((try result.validate_pass_with_guards(arena, .report, code_ok, .ok, .{
        .failed_host_check = passed.first_failure_detail,
    })) == null);
}
