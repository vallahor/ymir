//! Anti-shortcut completeness checks and surgical mutation calibration (decision #343).
//! Part A checks a 1:1 proof link between declared laws and executed tests.
//! Part B discovers and applies bounded comparison-operator mutations in memory.
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const end_checks = @import("end_checks.zig");

/// Default cap on surgical mutation sites sampled for one calibration pass.
pub const DEFAULT_MAX_SITES: usize = 3;

pub const CompletenessStatus = enum {
    complete,
    missing_law_proof,
    zero_tests_executed,
    unverified_test_claim,
};

pub const LawSpec = struct {
    id: []const u8,
    rule: []const u8,
};

pub const LawProof = struct {
    law_id: []const u8,
    test_name: []const u8,
    covers_negative: bool = false,
};

pub const ExecutionRecord = struct {
    command: []const u8,
    exit: i32,
    output: []const u8,
    executed_tests: []const []const u8 = &.{},
};

pub const CompletenessReport = struct {
    status: CompletenessStatus,
    missing_laws: []const []const u8,
    unverified_claims: []const []const u8,
    missing_negative_count: u32,
    summary: []const u8,
};

/// Verify that every declared law has a named test proof backed by a real test run.
pub fn verify_completeness(
    arena: Allocator,
    laws: []const LawSpec,
    proofs: []const LawProof,
    exec: ExecutionRecord,
) Allocator.Error!CompletenessReport {
    var missing: std.ArrayList([]const u8) = .empty;
    var missing_negative_count: u32 = 0;

    for (laws) |law| {
        var has_proof = false;
        var has_negative = false;
        for (proofs) |proof| {
            if (!std.mem.eql(u8, proof.law_id, law.id)) continue;
            if (trimmed_len(proof.test_name) == 0) continue;
            has_proof = true;
            if (proof.covers_negative) has_negative = true;
        }
        if (!has_proof) try missing.append(arena, law.id);
        if (!has_negative) missing_negative_count += 1;
    }

    var unverified: std.ArrayList([]const u8) = .empty;
    if (exec.executed_tests.len > 0) {
        for (proofs) |proof| {
            const name = std.mem.trim(u8, proof.test_name, " \t\r\n");
            if (name.len == 0) continue;
            if (!matches_executed_test(name, exec.executed_tests) and
                !slice_contains(unverified.items, name))
            {
                try unverified.append(arena, name);
            }
        }
    }

    const zero_tests = (exec.exit == 0 and end_checks.is_zero_test_run(exec.output)) or
        (laws.len > 0 and exec.exit != 0);

    const status: CompletenessStatus = if (zero_tests)
        .zero_tests_executed
    else if (missing.items.len > 0)
        .missing_law_proof
    else if (unverified.items.len > 0)
        .unverified_test_claim
    else
        .complete;

    const summary = try format_completeness_summary(
        arena,
        status,
        laws.len,
        missing.items,
        unverified.items,
        missing_negative_count,
        exec,
    );

    return .{
        .status = status,
        .missing_laws = missing.items,
        .unverified_claims = unverified.items,
        .missing_negative_count = missing_negative_count,
        .summary = summary,
    };
}

fn trimmed_len(text: []const u8) usize {
    return std.mem.trim(u8, text, " \t\r\n").len;
}

fn matches_executed_test(claimed: []const u8, executed_tests: []const []const u8) bool {
    for (executed_tests) |executed| {
        if (std.mem.find(u8, executed, claimed) != null) return true;
    }
    return false;
}

fn slice_contains(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn join_comma(arena: Allocator, items: []const []const u8) Allocator.Error![]u8 {
    return std.mem.join(arena, ", ", items);
}

fn format_completeness_summary(
    arena: Allocator,
    status: CompletenessStatus,
    law_count: usize,
    missing_laws: []const []const u8,
    unverified_claims: []const []const u8,
    missing_negative_count: u32,
    exec: ExecutionRecord,
) Allocator.Error![]u8 {
    return switch (status) {
        .complete => if (missing_negative_count == 0)
            std.fmt.allocPrint(
                arena,
                "completeness: complete ({d} laws proved; all negative cases covered)",
                .{law_count},
            )
        else
            std.fmt.allocPrint(
                arena,
                "completeness: complete ({d} laws proved; {d} missing negative-case coverage)",
                .{ law_count, missing_negative_count },
            ),
        .zero_tests_executed => if (exec.exit != 0)
            std.fmt.allocPrint(
                arena,
                "completeness: zero_tests_executed ({s} exited {d}). " ++
                    "Next step: fix the failing test run and rerun before claiming completion.",
                .{ exec.command, exec.exit },
            )
        else
            std.fmt.allocPrint(
                arena,
                "completeness: zero_tests_executed ({s} exited 0 with 0 tests run). " ++
                    "Next step: adjust the test filter so real tests execute.",
                .{exec.command},
            ),
        .missing_law_proof => {
            const joined = try join_comma(arena, missing_laws);
            return std.fmt.allocPrint(
                arena,
                "completeness: missing_law_proof ({d} missing: {s}). " ++
                    "Next step: add a test proving each missing law and record its LawProof.",
                .{ missing_laws.len, joined },
            );
        },
        .unverified_test_claim => {
            const joined = try join_comma(arena, unverified_claims);
            return std.fmt.allocPrint(
                arena,
                "completeness: unverified_test_claim ({d} unverified: {s}). " ++
                    "Next step: run the claimed tests and verify their names appear in output.",
                .{ unverified_claims.len, joined },
            );
        },
    };
}

pub const MutationKind = enum {
    lt_to_le,
    le_to_lt,
    gt_to_ge,
    ge_to_gt,
    eq_to_neq,
    neq_to_eq,

    pub fn original_token(kind: MutationKind) []const u8 {
        return switch (kind) {
            .lt_to_le => "<",
            .le_to_lt => "<=",
            .gt_to_ge => ">",
            .ge_to_gt => ">=",
            .eq_to_neq => "==",
            .neq_to_eq => "!=",
        };
    }

    pub fn replacement_token(kind: MutationKind) []const u8 {
        return switch (kind) {
            .lt_to_le => "<=",
            .le_to_lt => "<",
            .gt_to_ge => ">=",
            .ge_to_gt => ">",
            .eq_to_neq => "!=",
            .neq_to_eq => "==",
        };
    }
};

pub const LineRange = struct {
    start: u32,
    end: u32,
};

pub const MutationSite = struct {
    line: u32,
    start_byte: usize,
    end_byte: usize,
    kind: MutationKind,
    original: []const u8,
    replacement: []const u8,
};

pub const MutantVerdict = enum {
    killed,
    survived,
    build_error,
};

pub const CalibrationItem = struct {
    site: MutationSite,
    verdict: MutantVerdict,
};

pub const ApplyMutationError = error{
    OutOfMemory,
    InvalidSite,
};

/// Discover up to `max_sites` comparison-operator mutation sites in `source` whose 1-based line
/// falls within `changed_ranges`. Comments, strings, and `test` blocks are skipped.
pub fn discover_mutations(
    arena: Allocator,
    source: []const u8,
    changed_ranges: []const LineRange,
    max_sites: usize,
) Allocator.Error![]MutationSite {
    if (max_sites == 0 or changed_ranges.len == 0 or source.len == 0) return &.{};
    const buffer = try arena.alloc(u8, source.len + 1);
    @memcpy(buffer[0..source.len], source);
    buffer[source.len] = 0;
    var tokenizer: std.zig.Tokenizer = .init(buffer[0..source.len :0]);
    var sites: std.ArrayList(MutationSite) = .empty;

    var line: u32 = 1;
    var cursor: usize = 0;
    var brace_depth: u32 = 0;
    var awaiting_test_brace = false;
    var test_block_depth: ?u32 = null;

    while (true) {
        const token = tokenizer.next();
        if (token.loc.start > cursor) {
            line += @intCast(std.mem.countScalar(u8, source[cursor..token.loc.start], '\n'));
            cursor = token.loc.start;
        }
        switch (token.tag) {
            .eof => break,
            .keyword_test => {
                if (test_block_depth == null) awaiting_test_brace = true;
            },
            .l_brace => {
                if (awaiting_test_brace) {
                    test_block_depth = brace_depth;
                    awaiting_test_brace = false;
                }
                brace_depth += 1;
            },
            .r_brace => {
                brace_depth -|= 1;
                if (test_block_depth) |depth| {
                    if (brace_depth == depth) test_block_depth = null;
                }
            },
            .semicolon => awaiting_test_brace = false,
            else => if (test_block_depth == null) {
                if (mutation_kind_for_tag(token.tag)) |kind| {
                    if (in_changed_ranges(line, changed_ranges)) {
                        try sites.append(arena, .{
                            .line = line,
                            .start_byte = token.loc.start,
                            .end_byte = token.loc.end,
                            .kind = kind,
                            .original = kind.original_token(),
                            .replacement = kind.replacement_token(),
                        });
                        if (sites.items.len >= max_sites) break;
                    }
                }
            },
        }
    }
    return sites.items;
}

fn mutation_kind_for_tag(tag: std.zig.Token.Tag) ?MutationKind {
    return switch (tag) {
        .angle_bracket_left => .lt_to_le,
        .angle_bracket_left_equal => .le_to_lt,
        .angle_bracket_right => .gt_to_ge,
        .angle_bracket_right_equal => .ge_to_gt,
        .equal_equal => .eq_to_neq,
        .bang_equal => .neq_to_eq,
        else => null,
    };
}

fn in_changed_ranges(line: u32, ranges: []const LineRange) bool {
    for (ranges) |range| {
        if (line >= range.start and line <= range.end) return true;
    }
    return false;
}

/// Apply one mutation site in memory, returning a new buffer while leaving `source` untouched.
pub fn apply_mutation(
    arena: Allocator,
    source: []const u8,
    site: MutationSite,
) ApplyMutationError![]u8 {
    if (site.start_byte > site.end_byte or site.end_byte > source.len) {
        return error.InvalidSite;
    }
    if (!std.mem.eql(u8, source[site.start_byte..site.end_byte], site.original)) {
        return error.InvalidSite;
    }
    const prefix = source[0..site.start_byte];
    const suffix = source[site.end_byte..];
    const out = try arena.alloc(u8, prefix.len + site.replacement.len + suffix.len);
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len .. prefix.len + site.replacement.len], site.replacement);
    @memcpy(out[prefix.len + site.replacement.len ..], suffix);
    return out;
}

/// Classify a mutant test run: build failure first, nonzero exit kills, exit 0 survives.
pub fn classify_mutant_run(exit_code: i32, build_failed: bool) MutantVerdict {
    if (build_failed) return .build_error;
    if (exit_code != 0) return .killed;
    return .survived;
}

/// Format concise calibration counts and actionable gap lines for surviving mutants.
pub fn format_calibration_report(
    arena: Allocator,
    path: []const u8,
    items: []const CalibrationItem,
) Allocator.Error![]u8 {
    var killed: u32 = 0;
    var survived: u32 = 0;
    var build_errors: u32 = 0;
    for (items) |item| {
        switch (item.verdict) {
            .killed => killed += 1,
            .survived => survived += 1,
            .build_error => build_errors += 1,
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writer.print(
        "calibration: {d} killed, {d} survived, {d} build_error\n",
        .{ killed, survived, build_errors },
    ) catch return error.OutOfMemory;

    for (items) |item| {
        if (item.verdict != .survived) continue;
        writer.print(
            "gap: {s}:{d} survived ({s} -> {s}) \xe2\x80\x94 " ++
                "add an assertion that fails when this condition flips\n",
            .{ path, item.site.line, item.site.original, item.site.replacement },
        ) catch return error.OutOfMemory;
    }
    return out.written();
}

test "completeness: verify_completeness passes when all laws have verified proofs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const laws = [_]LawSpec{
        .{ .id = "L1", .rule = "Reject empty input" },
        .{ .id = "L2", .rule = "Preserve valid bytes" },
    };
    const proofs = [_]LawProof{
        .{ .law_id = "L1", .test_name = "rejects empty input", .covers_negative = true },
        .{ .law_id = "L2", .test_name = "preserves bytes", .covers_negative = false },
    };
    const exec: ExecutionRecord = .{
        .command = "zig build test_server -Dfilter=widget",
        .exit = 0,
        .output = "All 4 tests passed.",
        .executed_tests = &.{
            "widget.test.rejects empty input",
            "widget.test.preserves bytes",
        },
    };

    const report = try verify_completeness(arena, &laws, &proofs, exec);
    try testing.expectEqual(CompletenessStatus.complete, report.status);
    try testing.expectEqual(@as(usize, 0), report.missing_laws.len);
    try testing.expectEqual(@as(usize, 0), report.unverified_claims.len);
    try testing.expectEqual(@as(u32, 1), report.missing_negative_count);
    try testing.expect(std.mem.find(u8, report.summary, "complete") != null);
    try testing.expect(std.mem.find(u8, report.summary, "1 missing negative-case") != null);
}

test "completeness: verify_completeness reports missing law proofs and whitespace names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const laws = [_]LawSpec{
        .{ .id = "L1", .rule = "Bound retries" },
        .{ .id = "L2", .rule = "Emit error on timeout" },
        .{ .id = "L3", .rule = "Close handle" },
    };
    const proofs = [_]LawProof{
        .{ .law_id = "L1", .test_name = "retry bound", .covers_negative = true },
        .{ .law_id = "L2", .test_name = "   ", .covers_negative = true },
    };
    const exec: ExecutionRecord = .{
        .command = "zig build test_server -Dfilter=retry",
        .exit = 0,
        .output = "All 3 tests passed.",
    };

    const report = try verify_completeness(arena, &laws, &proofs, exec);
    try testing.expectEqual(CompletenessStatus.missing_law_proof, report.status);
    try testing.expectEqual(@as(usize, 2), report.missing_laws.len);
    try testing.expectEqualStrings("L2", report.missing_laws[0]);
    try testing.expectEqualStrings("L3", report.missing_laws[1]);
    try testing.expectEqual(@as(u32, 2), report.missing_negative_count);
    try testing.expect(std.mem.find(u8, report.summary, "Next step:") != null);
}

test "completeness: verify_completeness rejects zero-test runs and failed commands" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const laws = [_]LawSpec{
        .{ .id = "L1", .rule = "Validate limit" },
    };
    const proofs = [_]LawProof{
        .{ .law_id = "L1", .test_name = "validate limit", .covers_negative = true },
    };

    const zero_report = try verify_completeness(arena, &laws, &proofs, .{
        .command = "zig build test_server -Dfilter=typo",
        .exit = 0,
        .output = "All 0 tests passed.",
    });
    try testing.expectEqual(CompletenessStatus.zero_tests_executed, zero_report.status);
    try testing.expect(std.mem.find(u8, zero_report.summary, "Next step:") != null);

    const fail_report = try verify_completeness(arena, &laws, &proofs, .{
        .command = "zig build test_server -Dfilter=limit",
        .exit = 1,
        .output = "1 failed",
    });
    try testing.expectEqual(CompletenessStatus.zero_tests_executed, fail_report.status);
    try testing.expect(std.mem.find(u8, fail_report.summary, "exited 1") != null);
    try testing.expect(std.mem.find(u8, fail_report.summary, "Next step:") != null);
}

test "completeness: verify_completeness detects unverified test claims" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const laws = [_]LawSpec{
        .{ .id = "L1", .rule = "Reject overflow" },
        .{ .id = "L2", .rule = "Handle zero" },
    };
    const proofs = [_]LawProof{
        .{ .law_id = "L1", .test_name = "rejects overflow", .covers_negative = true },
        .{ .law_id = "L2", .test_name = "phantom_test", .covers_negative = true },
    };
    const exec: ExecutionRecord = .{
        .command = "zig build test_server -Dfilter=math",
        .exit = 0,
        .output = "All 2 tests passed.",
        .executed_tests = &.{
            "math.test.rejects overflow",
            "math.test.unrelated_case",
        },
    };

    const report = try verify_completeness(arena, &laws, &proofs, exec);
    try testing.expectEqual(CompletenessStatus.unverified_test_claim, report.status);
    try testing.expectEqual(@as(usize, 0), report.missing_laws.len);
    try testing.expectEqual(@as(usize, 1), report.unverified_claims.len);
    try testing.expectEqualStrings("phantom_test", report.unverified_claims[0]);
    try testing.expectEqual(@as(u32, 0), report.missing_negative_count);
    try testing.expect(std.mem.find(u8, report.summary, "phantom_test") != null);
    try testing.expect(std.mem.find(u8, report.summary, "Next step:") != null);
}

test "completeness: discover_mutations scans changed production lines and skips noise" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\fn untouched(a: u32, b: u32) bool {
        \\    return a < b;
        \\}
        \\fn check_bounds(a: u32, b: u32) bool {
        \\    // a < b and a == b in comment
        \\    const label = "a <= b != c";
        \\    _ = label;
        \\    if (a < b) return true;
        \\    if (a <= b) return false;
        \\    if (a == b) return true;
        \\    return a != b;
        \\}
        \\test "ignored test block" {
        \\    const Helper = struct {
        \\        fn inner(x: u32) bool { return x > 0; }
        \\    };
        \\    if (Helper.inner(1) and 1 >= 0) {}
        \\}
        \\fn after_test(x: u32) bool {
        \\    return x >= 5;
        \\}
        \\
    ;

    const ranges = [_]LineRange{
        .{ .start = 4, .end = 21 },
    };
    const capped = try discover_mutations(arena, source, &ranges, 3);
    try testing.expectEqual(@as(usize, 3), capped.len);
    try testing.expectEqual(@as(u32, 8), capped[0].line);
    try testing.expectEqual(MutationKind.lt_to_le, capped[0].kind);
    try testing.expectEqualStrings("<", capped[0].original);
    try testing.expectEqualStrings("<=", capped[0].replacement);

    try testing.expectEqual(@as(u32, 9), capped[1].line);
    try testing.expectEqual(MutationKind.le_to_lt, capped[1].kind);
    try testing.expectEqual(@as(u32, 10), capped[2].line);
    try testing.expectEqual(MutationKind.eq_to_neq, capped[2].kind);

    const all = try discover_mutations(arena, source, &ranges, 10);
    try testing.expectEqual(@as(usize, 5), all.len);
    try testing.expectEqual(@as(u32, 11), all[3].line);
    try testing.expectEqual(MutationKind.neq_to_eq, all[3].kind);
    try testing.expectEqual(@as(u32, 20), all[4].line);
    try testing.expectEqual(MutationKind.ge_to_gt, all[4].kind);
}

test "completeness: apply_mutation splices exact bytes without modifying source" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = "fn ok(n: u32) bool {\n    return n < 10;\n}\n";
    const sites = try discover_mutations(arena, source, &.{.{ .start = 1, .end = 3 }}, 3);
    try testing.expectEqual(@as(usize, 1), sites.len);

    const mutated = try apply_mutation(arena, source, sites[0]);
    try testing.expectEqualStrings("fn ok(n: u32) bool {\n    return n <= 10;\n}\n", mutated);
    try testing.expectEqualStrings("fn ok(n: u32) bool {\n    return n < 10;\n}\n", source);

    try testing.expectError(error.InvalidSite, apply_mutation(arena, source, .{
        .line = 2,
        .start_byte = 0,
        .end_byte = 2,
        .kind = .lt_to_le,
        .original = "<",
        .replacement = "<=",
    }));
}

test "completeness: classify_mutant_run and format_calibration_report surface gaps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(MutantVerdict.killed, classify_mutant_run(1, false));
    try testing.expectEqual(MutantVerdict.survived, classify_mutant_run(0, false));
    try testing.expectEqual(MutantVerdict.build_error, classify_mutant_run(1, true));
    try testing.expectEqual(MutantVerdict.build_error, classify_mutant_run(0, true));

    const items = [_]CalibrationItem{
        .{
            .site = .{
                .line = 12,
                .start_byte = 0,
                .end_byte = 1,
                .kind = .lt_to_le,
                .original = "<",
                .replacement = "<=",
            },
            .verdict = .killed,
        },
        .{
            .site = .{
                .line = 27,
                .start_byte = 0,
                .end_byte = 2,
                .kind = .eq_to_neq,
                .original = "==",
                .replacement = "!=",
            },
            .verdict = .survived,
        },
        .{
            .site = .{
                .line = 35,
                .start_byte = 0,
                .end_byte = 1,
                .kind = .gt_to_ge,
                .original = ">",
                .replacement = ">=",
            },
            .verdict = .build_error,
        },
    };

    const report = try format_calibration_report(arena, "server/src/widget.zig", &items);
    try testing.expectEqualStrings(
        "calibration: 1 killed, 1 survived, 1 build_error\n" ++
            "gap: server/src/widget.zig:27 survived (== -> !=) \xe2\x80\x94 " ++
            "add an assertion that fails when this condition flips\n",
        report,
    );
}
