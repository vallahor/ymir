//! Bounded lane report for parent escalation, built from git and the run row without a model.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const db_module = @import("db.zig");
const run_module = @import("run.zig");
const git_facts = @import("git_facts.zig");
const git = @import("risk_review.zig").git;
const Result = @import("../codemode/catalog.zig").Result;

const Run = run_module.Run;

pub const LANE_COMMITS_MAX: usize = 30;
pub const LANE_FILES_MAX: usize = 40;
pub const LANE_TESTS_MAX: usize = 40;
pub const LANE_TEXT_LINES_MAX: usize = 80;
pub const LANE_TEXT_BYTES_MAX: usize = 8192;

pub const Context = struct {
    db: db_module.Db,
    io: Io,
    run: *const Run,
    base: []const u8 = "",
};

pub const Check = struct {
    cmd: []const u8 = "",
    exit: i64 = 0,
};

pub const Commit = struct {
    hash: []const u8,
    subject: []const u8,
};

pub const FileStat = struct {
    path: []const u8,
    added: u32 = 0,
    deleted: u32 = 0,
    binary: bool = false,
};

pub const TextChange = struct {
    path: []const u8,
    lines: []const []const u8,
};

const StoredResult = struct {
    status: []const u8 = "",
    summary: []const u8 = "",
    checks: []const Check = &.{},
};

const GitSection = struct {
    available: bool = false,
    branch: []const u8 = "",
    base: []const u8 = "",
    tip: []const u8 = "",
    base_sha: []const u8 = "",
    merge_base: []const u8 = "",
    ahead: u32 = 0,
    behind: u32 = 0,
    merged_base: bool = false,
    in_base: bool = false,
    commits: []const Commit = &.{},
    commits_total: usize = 0,
    commits_omitted: usize = 0,
    files: []const FileStat = &.{},
    files_total: usize = 0,
    files_omitted: usize = 0,
    diff_add: u32 = 0,
    diff_del: u32 = 0,
};

const DiffScan = struct {
    tests: []const []const u8 = &.{},
    tests_total: usize = 0,
    tests_omitted: usize = 0,
    texts: []const TextChange = &.{},
    text_lines_omitted: usize = 0,
    text_bytes_omitted: usize = 0,
};

pub fn build(arena: Allocator, ctx: Context) Allocator.Error!Result {
    const run = ctx.run;
    const stored = read_stored_result(ctx.db, arena, run);
    const report_git = parse_report_git(arena, run.report_git);

    const base_name = if (ctx.base.len > 0) ctx.base else "main";
    const branch_name = if (run.wt_branch.len > 0)
        run.wt_branch
    else
        try std.fmt.allocPrint(arena, "ymir/{s}", .{run.id});
    const cwd = if (run.wt_path.len > 0) run.wt_path else run.cwd;

    var git_sec: GitSection = .{ .branch = branch_name, .base = base_name };
    var diff_scan: DiffScan = .{};

    if (cwd.len > 0) {
        if (try read_git_line(
            arena,
            ctx.io,
            cwd,
            &.{ "rev-parse", "--verify", branch_name },
        )) |tip| {
            git_sec.tip = tip;
            if (try read_git_line(
                arena,
                ctx.io,
                cwd,
                &.{ "rev-parse", "--verify", base_name },
            )) |bsha| {
                git_sec.available = true;
                git_sec.base_sha = bsha;
                if (try read_git_line(
                    arena,
                    ctx.io,
                    cwd,
                    &.{ "merge-base", base_name, branch_name },
                )) |mb| {
                    git_sec.merge_base = mb;
                }
                const range_three = try std.fmt.allocPrint(
                    arena,
                    "{s}...{s}",
                    .{ base_name, branch_name },
                );
                const range_two = try std.fmt.allocPrint(
                    arena,
                    "{s}..{s}",
                    .{ base_name, branch_name },
                );

                if (try read_git_line(
                    arena,
                    ctx.io,
                    cwd,
                    &.{ "rev-list", "--left-right", "--count", range_three },
                )) |counts| {
                    parse_counts(counts, &git_sec.behind, &git_sec.ahead);
                }
                git_sec.merged_base = (try git(
                    arena,
                    ctx.io,
                    cwd,
                    &.{ "merge-base", "--is-ancestor", base_name, branch_name },
                )) != null;
                git_sec.in_base = (try git(
                    arena,
                    ctx.io,
                    cwd,
                    &.{ "merge-base", "--is-ancestor", branch_name, base_name },
                )) != null;

                if (try git(
                    arena,
                    ctx.io,
                    cwd,
                    &.{ "log", "--format=%h%x09%s", range_two },
                )) |log_out| {
                    try parse_commits(arena, log_out, &git_sec);
                }
                if (try git(
                    arena,
                    ctx.io,
                    cwd,
                    &.{ "diff", "--numstat", range_three },
                )) |stat_out| {
                    try parse_numstat(arena, stat_out, &git_sec);
                }
                if (try git(
                    arena,
                    ctx.io,
                    cwd,
                    &.{ "diff", "--unified=0", range_three },
                )) |diff_out| {
                    diff_scan = try scan_diff(arena, diff_out);
                }
            }
        }
    }

    const next = next_step(run, git_sec);
    const text = try format_text(arena, run, stored, git_sec, diff_scan, next);
    const details_json = try encode_details(
        arena,
        run,
        stored,
        report_git,
        git_sec,
        diff_scan,
        next,
    );
    return .{ .text = text, .details_json = details_json };
}

fn read_stored_result(db: db_module.Db, arena: Allocator, run: *const Run) StoredResult {
    const raw = db_module.result_get(db, arena, run) catch return .{};
    const body = raw orelse return .{};
    return std.json.parseFromSliceLeaky(StoredResult, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch return .{};
}

fn parse_report_git(arena: Allocator, raw: []const u8) ?git_facts.GitFacts {
    if (raw.len == 0) return null;
    return std.json.parseFromSliceLeaky(git_facts.GitFacts, arena, raw, .{
        .ignore_unknown_fields = true,
    }) catch return null;
}

fn read_git_line(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    args: []const []const u8,
) Allocator.Error!?[]const u8 {
    const out = (try git(arena, io, cwd, args)) orelse return null;
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

fn parse_counts(line: []const u8, behind: *u32, ahead: *u32) void {
    var parts = std.mem.tokenizeAny(u8, line, " \t\r\n");
    if (parts.next()) |left| behind.* = std.fmt.parseInt(u32, left, 10) catch 0;
    if (parts.next()) |right| ahead.* = std.fmt.parseInt(u32, right, 10) catch 0;
}

fn parse_commits(arena: Allocator, raw: []const u8, sec: *GitSection) Allocator.Error!void {
    var list: std.ArrayList(Commit) = .empty;
    var lines = std.mem.tokenizeAny(u8, raw, "\r\n");
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        sec.commits_total += 1;
        if (list.items.len < LANE_COMMITS_MAX) {
            try list.append(arena, .{
                .hash = line[0..tab],
                .subject = line[tab + 1 ..],
            });
        }
    }
    sec.commits = list.items;
    sec.commits_omitted = sec.commits_total - sec.commits.len;
}

fn parse_numstat(arena: Allocator, raw: []const u8, sec: *GitSection) Allocator.Error!void {
    var list: std.ArrayList(FileStat) = .empty;
    var lines = std.mem.tokenizeAny(u8, raw, "\r\n");
    while (lines.next()) |line| {
        const tab1 = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const rest = line[tab1 + 1 ..];
        const tab2 = std.mem.indexOfScalar(u8, rest, '\t') orelse continue;
        const add_s = line[0..tab1];
        const del_s = rest[0..tab2];
        const path = rest[tab2 + 1 ..];
        const binary = (add_s.len == 1 and add_s[0] == '-') or
            (del_s.len == 1 and del_s[0] == '-');
        const added: u32 = if (binary) 0 else std.fmt.parseInt(u32, add_s, 10) catch 0;
        const deleted: u32 = if (binary) 0 else std.fmt.parseInt(u32, del_s, 10) catch 0;
        sec.files_total += 1;
        sec.diff_add +|= added;
        sec.diff_del +|= deleted;
        if (list.items.len < LANE_FILES_MAX) {
            try list.append(arena, .{
                .path = path,
                .added = added,
                .deleted = deleted,
                .binary = binary,
            });
        }
    }
    sec.files = list.items;
    sec.files_omitted = sec.files_total - sec.files.len;
}

const TextCollector = struct {
    arena: Allocator,
    entries: std.ArrayList(TextChange) = .empty,
    cur_path: []const u8 = "",
    cur_lines: std.ArrayList([]const u8) = .empty,
    used_lines: usize = 0,
    used_bytes: usize = 0,
    omitted_lines: usize = 0,
    omitted_bytes: usize = 0,

    fn flush(self: *TextCollector) Allocator.Error!void {
        if (self.cur_lines.items.len == 0) return;
        try self.entries.append(self.arena, .{
            .path = self.cur_path,
            .lines = self.cur_lines.items,
        });
        self.cur_lines = .empty;
    }

    fn add_line(self: *TextCollector, path: []const u8, line: []const u8) Allocator.Error!void {
        if (self.used_lines >= LANE_TEXT_LINES_MAX or
            self.used_bytes + line.len > LANE_TEXT_BYTES_MAX)
        {
            self.omitted_lines += 1;
            self.omitted_bytes += line.len;
            return;
        }
        if (!std.mem.eql(u8, self.cur_path, path)) {
            try self.flush();
            self.cur_path = path;
        }
        try self.cur_lines.append(self.arena, line);
        self.used_lines += 1;
        self.used_bytes += line.len;
    }
};

pub fn scan_diff(arena: Allocator, diff: []const u8) Allocator.Error!DiffScan {
    var tests_list: std.ArrayList([]const u8) = .empty;
    var seen_tests: std.StringHashMapUnmanaged(void) = .empty;
    var tests_total: usize = 0;

    var texts: TextCollector = .{ .arena = arena };
    var cur_path: []const u8 = "";
    var is_golden = false;
    var is_test_zig = false;
    var in_expect_del = false;
    var in_expect_add = false;

    var lines = std.mem.splitScalar(u8, diff, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            cur_path = path_from_diff_header(line);
            is_golden = is_golden_path(cur_path);
            is_test_zig = is_test_zig_path(cur_path);
            in_expect_del = false;
            in_expect_add = false;
            continue;
        }
        if (std.mem.startsWith(u8, line, "+++ b/")) {
            cur_path = line["+++ b/".len..];
            is_golden = is_golden_path(cur_path);
            is_test_zig = is_test_zig_path(cur_path);
            continue;
        }
        if (std.mem.startsWith(u8, line, "--- ") or std.mem.startsWith(u8, line, "+++ ")) {
            continue;
        }
        if (std.mem.startsWith(u8, line, "@@ ")) {
            in_expect_del = false;
            in_expect_add = false;
            if (extract_test_name(line)) |name| {
                try record_test(arena, &tests_list, &seen_tests, &tests_total, name);
            }
            continue;
        }
        if (line.len == 0) continue;
        const sign = line[0];
        if (sign != '+' and sign != '-') continue;
        const body = line[1..];

        if (sign == '+') {
            if (extract_test_name(body)) |name| {
                try record_test(arena, &tests_list, &seen_tests, &tests_total, name);
            }
        }

        if (is_golden) {
            try texts.add_line(cur_path, line);
        } else if (is_test_zig) {
            const flag = if (sign == '-') &in_expect_del else &in_expect_add;
            if (std.mem.indexOf(u8, body, "expectEqualStrings") != null) {
                flag.* = std.mem.indexOf(u8, body, ");") == null;
                if (std.mem.indexOfScalar(u8, body, '"') != null) {
                    try texts.add_line(cur_path, line);
                }
            } else if (flag.*) {
                if (std.mem.indexOfScalar(u8, body, '"') != null) {
                    try texts.add_line(cur_path, line);
                }
                if (std.mem.indexOf(u8, body, ");") != null) flag.* = false;
            }
        }
    }
    try texts.flush();

    return .{
        .tests = tests_list.items,
        .tests_total = tests_total,
        .tests_omitted = tests_total - tests_list.items.len,
        .texts = texts.entries.items,
        .text_lines_omitted = texts.omitted_lines,
        .text_bytes_omitted = texts.omitted_bytes,
    };
}

fn record_test(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    seen: *std.StringHashMapUnmanaged(void),
    total: *usize,
    name: []const u8,
) Allocator.Error!void {
    if (seen.contains(name)) return;
    try seen.put(arena, name, {});
    total.* += 1;
    if (list.items.len < LANE_TESTS_MAX) {
        try list.append(arena, name);
    }
}

fn path_from_diff_header(line: []const u8) []const u8 {
    const marker = " b/";
    const idx = std.mem.lastIndexOf(u8, line, marker) orelse return "";
    return line[idx + marker.len ..];
}

fn contains_ignore_case(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn is_golden_path(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.mem.indexOf(u8, path, "testdata/") != null) return true;
    return contains_ignore_case(path, "golden");
}

fn is_test_zig_path(path: []const u8) bool {
    if (!std.mem.endsWith(u8, path, ".zig")) return false;
    return contains_ignore_case(path, "test");
}

fn extract_test_name(line: []const u8) ?[]const u8 {
    const prefix = "test \"";
    const start = std.mem.indexOf(u8, line, prefix) orelse return null;
    if (start > 0) {
        const prev = line[start - 1];
        if (std.ascii.isAlphanumeric(prev) or prev == '_') return null;
    }
    const rest = line[start + prefix.len ..];
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '\\' and i + 1 < rest.len) {
            i += 1;
            continue;
        }
        if (rest[i] == '"') return if (i > 0) rest[0..i] else null;
    }
    return null;
}

fn next_step(run: *const Run, git_sec: GitSection) []const u8 {
    if (!git_sec.available) return "no worktree branch to inspect";
    if (git_sec.in_base) return "already in base: clean up";
    if (!git_sec.merged_base) return "merge base into the lane first";
    if (!run.state.terminal()) return "wait for the run to finish";
    if (run.report == .issues or run.report == .blocked) {
        return "review reported issues before merging";
    }
    if (git_sec.ahead == 0) return "no commits ahead of base: clean up";
    return "ready to review and merge into base";
}

fn format_text(
    arena: Allocator,
    run: *const Run,
    stored: StoredResult,
    git_sec: GitSection,
    diff: DiffScan,
    next: []const u8,
) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    w.print("run: {s}", .{run.id}) catch return error.OutOfMemory;
    if (run.name.len > 0) w.print(" ({s})", .{run.name}) catch return error.OutOfMemory;
    w.print(
        " state={s} end_cause={s} report={s} active_ms={d} " ++
            "tokens=in:{d}/out:{d}/cr:{d}/cw:{d}\n",
        .{
            @tagName(run.state),
            @tagName(run.cause),
            @tagName(run.report),
            run.active_ms,
            run.input,
            run.output,
            run.cache_read,
            run.cache_write,
        },
    ) catch return error.OutOfMemory;

    if (git_sec.available) {
        w.print(
            "git: branch={s} base={s} tip={s} merge_base={s} ahead={d} behind={d} " ++
                "merged_base: {} in_base: {}\n",
            .{
                git_sec.branch,
                git_sec.base,
                git_sec.tip,
                git_sec.merge_base,
                git_sec.ahead,
                git_sec.behind,
                git_sec.merged_base,
                git_sec.in_base,
            },
        ) catch return error.OutOfMemory;
    } else {
        w.print("git: unavailable (branch={s} base={s})\n", .{
            git_sec.branch,
            git_sec.base,
        }) catch return error.OutOfMemory;
    }

    if (git_sec.commits.len > 0) {
        w.print("commits ({d}):\n", .{git_sec.commits_total}) catch return error.OutOfMemory;
        for (git_sec.commits) |c| {
            w.print("  {s} {s}\n", .{ c.hash, c.subject }) catch return error.OutOfMemory;
        }
        if (git_sec.commits_omitted > 0) {
            w.print("  ... ({d} more commits omitted; cap {d})\n", .{
                git_sec.commits_omitted,
                LANE_COMMITS_MAX,
            }) catch return error.OutOfMemory;
        }
    }

    if (git_sec.files_total > 0) {
        w.print("diff: {d} files, +{d} -{d}\n", .{
            git_sec.files_total,
            git_sec.diff_add,
            git_sec.diff_del,
        }) catch return error.OutOfMemory;
        for (git_sec.files) |f| {
            if (f.binary) {
                w.print("  {s} (binary)\n", .{f.path}) catch return error.OutOfMemory;
            } else {
                w.print("  {s} +{d} -{d}\n", .{
                    f.path,
                    f.added,
                    f.deleted,
                }) catch return error.OutOfMemory;
            }
        }
        if (git_sec.files_omitted > 0) {
            w.print("  ... ({d} more files omitted; cap {d})\n", .{
                git_sec.files_omitted,
                LANE_FILES_MAX,
            }) catch return error.OutOfMemory;
        }
    }

    if (diff.tests_total > 0) {
        w.print("tests ({d}):\n", .{diff.tests_total}) catch return error.OutOfMemory;
        for (diff.tests) |name| {
            w.print("  {s}\n", .{name}) catch return error.OutOfMemory;
        }
        if (diff.tests_omitted > 0) {
            w.print("  ... ({d} more tests omitted; cap {d})\n", .{
                diff.tests_omitted,
                LANE_TESTS_MAX,
            }) catch return error.OutOfMemory;
        }
    }

    if (diff.texts.len > 0 or diff.text_lines_omitted > 0) {
        w.writeAll("texts:\n") catch return error.OutOfMemory;
        for (diff.texts) |entry| {
            w.print("  {s}:\n", .{entry.path}) catch return error.OutOfMemory;
            for (entry.lines) |line| {
                w.print("    {s}\n", .{line}) catch return error.OutOfMemory;
            }
        }
        if (diff.text_lines_omitted > 0) {
            w.print("  ... ({d} lines, {d} bytes omitted; cap {d} lines / {d} bytes)\n", .{
                diff.text_lines_omitted,
                diff.text_bytes_omitted,
                LANE_TEXT_LINES_MAX,
                LANE_TEXT_BYTES_MAX,
            }) catch return error.OutOfMemory;
        }
    }

    if (stored.checks.len > 0) {
        w.print("checks ({d}):\n", .{stored.checks.len}) catch return error.OutOfMemory;
        for (stored.checks) |chk| {
            w.print("  {s} (exit {d})\n", .{ chk.cmd, chk.exit }) catch return error.OutOfMemory;
        }
    }

    w.print("next: {s}", .{next}) catch return error.OutOfMemory;
    return out.written();
}

fn encode_details(
    arena: Allocator,
    run: *const Run,
    stored: StoredResult,
    report_git: ?git_facts.GitFacts,
    git_sec: GitSection,
    diff: DiffScan,
    next: []const u8,
) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, .{
        .run = .{
            .id = run.id,
            .name = run.name,
            .state = @tagName(run.state),
            .end_cause = @tagName(run.cause),
            .active_ms = run.active_ms,
            .tokens = .{
                .input = run.input,
                .output = run.output,
                .cache_read = run.cache_read,
                .cache_write = run.cache_write,
            },
            .report = @tagName(run.report),
            .report_git = report_git,
            .checks = stored.checks,
        },
        .git = .{
            .available = git_sec.available,
            .branch = git_sec.branch,
            .base = git_sec.base,
            .tip = git_sec.tip,
            .base_sha = git_sec.base_sha,
            .merge_base = git_sec.merge_base,
            .ahead = git_sec.ahead,
            .behind = git_sec.behind,
            .merged_base = git_sec.merged_base,
            .in_base = git_sec.in_base,
            .commits = git_sec.commits,
            .commits_total = git_sec.commits_total,
            .commits_omitted = git_sec.commits_omitted,
            .files = git_sec.files,
            .files_total = git_sec.files_total,
            .files_omitted = git_sec.files_omitted,
            .diff_add = git_sec.diff_add,
            .diff_del = git_sec.diff_del,
        },
        .tests = .{
            .items = diff.tests,
            .total = diff.tests_total,
            .omitted = diff.tests_omitted,
        },
        .texts = .{
            .items = diff.texts,
            .lines_omitted = diff.text_lines_omitted,
            .bytes_omitted = diff.text_bytes_omitted,
        },
        .next = next,
    }, .{});
}

test "lane_report scan_diff: extracts tests, golden hunks, expectEqualStrings, and enforces caps" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sample =
        \\diff --git a/testdata/out.golden b/testdata/out.golden
        \\--- a/testdata/out.golden
        \\+++ b/testdata/out.golden
        \\@@ -1 +1 @@
        \\-old golden
        \\+new golden
        \\diff --git a/src/foo_test.zig b/src/foo_test.zig
        \\--- a/src/foo_test.zig
        \\+++ b/src/foo_test.zig
        \\@@ -10,1 +10,1 @@ test "existing test" {
        \\-    try testing.expectEqualStrings("old expected", got);
        \\+    try testing.expectEqualStrings("new expected", got);
        \\@@ -20,0 +20,3 @@
        \\+test "brand new test" {
        \\+    try testing.expect(true);
        \\+}
        \\
    ;
    const scan = try scan_diff(arena, sample);
    try testing.expectEqual(@as(usize, 2), scan.tests.len);
    try testing.expectEqualStrings("existing test", scan.tests[0]);
    try testing.expectEqualStrings("brand new test", scan.tests[1]);
    try testing.expectEqual(@as(usize, 2), scan.texts.len);
    try testing.expectEqualStrings("testdata/out.golden", scan.texts[0].path);
    try testing.expectEqualStrings("-old golden", scan.texts[0].lines[0]);
    try testing.expectEqualStrings("+new golden", scan.texts[0].lines[1]);
    try testing.expectEqualStrings("src/foo_test.zig", scan.texts[1].path);
    try testing.expectEqual(@as(usize, 2), scan.texts[1].lines.len);

    // Cap enforcement on golden lines.
    var big: Io.Writer.Allocating = .init(arena);
    try big.writer.writeAll("diff --git a/testdata/big.txt b/testdata/big.txt\n");
    try big.writer.writeAll("+++ b/testdata/big.txt\n@@ -1,0 +1,100 @@\n");
    for (0..LANE_TEXT_LINES_MAX + 5) |i| {
        try big.writer.print("+line {d}\n", .{i});
    }
    const capped = try scan_diff(arena, big.written());
    try testing.expectEqual(@as(usize, 5), capped.text_lines_omitted);
    try testing.expect(capped.text_bytes_omitted > 0);
}
