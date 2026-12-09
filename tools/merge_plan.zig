//! Merge planner for escalated lane branches:
//!   zig build merge_plan -- [--base main] [--repo PATH] [--json] BRANCH...
//!
//! Computes tip, ahead/behind, merged_base, changed files, verify_table areas/filters/contracts
//! and review routing, base/pairwise `git merge-tree --write-tree --name-only` conflicts, shared
//! files, a proposed merge order, held-aside branches, and per-step union of test filters.
const std = @import("std");
const verify_table = @import("verify_table.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const BRANCHES_MAX: usize = 32;
pub const FILES_MAX: usize = 4096;
pub const OUTPUT_BYTES_MAX: usize = 1 * 1024 * 1024;
const STDERR_BYTES_MAX: usize = 64 * 1024;
const GIT_TIMEOUT_SECONDS: u32 = 60;

pub const Format = enum {
    text,
    json,
};

const Flag = enum {
    @"--base",
    @"--repo",
    @"--json",
};

pub const Options = struct {
    base: []const u8 = "main",
    repo: []const u8 = ".",
    format: Format = .text,
    branches: []const []const u8 = &.{},
};

pub const HoldReason = enum {
    review_required,
    conflicts_with_base,
};

pub const BranchInfo = struct {
    name: []const u8,
    tip: []const u8,
    ahead: u32,
    behind: u32,
    merged_base: bool,
    changed_files: []const []const u8,
    base_conflict: bool,
    base_conflict_files: []const []const u8,
    areas: []const verify_table.JsonArea,
    filters: []const []const u8,
    contracts: []const []const u8,
    review: verify_table.ReviewSummary,
    extra_filters: []const verify_table.ExtraFilter,
};

pub const PairConflict = struct {
    a: []const u8,
    b: []const u8,
    conflict: bool,
    conflict_files: []const []const u8,
    shared_files: []const []const u8,
};

pub const PlanStep = struct {
    step: u32,
    branch: []const u8,
    filters: []const []const u8,
};

pub const HeldBranch = struct {
    branch: []const u8,
    reasons: []const HoldReason,
};

pub const MergePlan = struct {
    base: []const u8,
    base_tip: []const u8,
    branches: []const BranchInfo,
    pair_conflicts: []const PairConflict,
    order: []const PlanStep,
    held: []const HeldBranch,
};

const GitResult = struct {
    exit_code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

fn parse_args(arena: Allocator, args: []const []const u8) !?Options {
    var opts: Options = .{};
    var branches: std.ArrayList([]const u8) = .empty;
    var saw_json = false;
    var saw_base = false;
    var saw_repo = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0) return null;
        if (std.meta.stringToEnum(Flag, arg)) |flag| {
            switch (flag) {
                .@"--json" => {
                    if (saw_json) return null;
                    saw_json = true;
                    opts.format = .json;
                },
                .@"--base" => {
                    if (saw_base or i + 1 >= args.len) return null;
                    i += 1;
                    if (args[i].len == 0) return null;
                    saw_base = true;
                    opts.base = args[i];
                },
                .@"--repo" => {
                    if (saw_repo or i + 1 >= args.len) return null;
                    i += 1;
                    if (args[i].len == 0) return null;
                    saw_repo = true;
                    opts.repo = args[i];
                },
            }
            continue;
        }
        if (arg[0] == '-') return null;
        if (branches.items.len >= BRANCHES_MAX) return null;
        try branches.append(arena, arg);
    }
    if (branches.items.len == 0) return null;
    opts.branches = branches.items;
    return opts;
}

fn run_git(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    repo: []const u8,
    argv: []const []const u8,
) !GitResult {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = .{ .path = repo },
        .stdout_limit = .limited(OUTPUT_BYTES_MAX),
        .stderr_limit = .limited(STDERR_BYTES_MAX),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(GIT_TIMEOUT_SECONDS) } },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        else => return error.GitTerminated,
    };
    return .{
        .exit_code = code,
        .stdout = try arena.dupe(u8, res.stdout),
        .stderr = try arena.dupe(u8, res.stderr),
    };
}

fn git_ok(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    repo: []const u8,
    argv: []const []const u8,
) ![]const u8 {
    const res = try run_git(arena, io, gpa, repo, argv);
    if (res.exit_code != 0) {
        std.log.err("git {s}: {s}", .{ argv[1], std.mem.trimEnd(u8, res.stderr, "\r\n") });
        return error.GitFailed;
    }
    return res.stdout;
}

fn git_rev_parse(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    repo: []const u8,
    ref: []const u8,
) ![]const u8 {
    const out = try git_ok(arena, io, gpa, repo, &.{ "git", "rev-parse", "--verify", ref });
    return std.mem.trim(u8, out, " \t\r\n");
}

const AheadBehind = struct {
    ahead: u32,
    behind: u32,
};

fn git_ahead_behind(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    repo: []const u8,
    base: []const u8,
    branch: []const u8,
) !AheadBehind {
    const range = try std.fmt.allocPrint(arena, "{s}...{s}", .{ base, branch });
    const out = try git_ok(
        arena,
        io,
        gpa,
        repo,
        &.{ "git", "rev-list", "--left-right", "--count", range },
    );
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    const behind_str = it.next() orelse return error.BadRevListOutput;
    const ahead_str = it.next() orelse return error.BadRevListOutput;
    return .{
        .behind = try std.fmt.parseInt(u32, behind_str, 10),
        .ahead = try std.fmt.parseInt(u32, ahead_str, 10),
    };
}

fn git_is_ancestor(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    repo: []const u8,
    ancestor: []const u8,
    descendant: []const u8,
) !bool {
    const res = try run_git(
        arena,
        io,
        gpa,
        repo,
        &.{ "git", "merge-base", "--is-ancestor", ancestor, descendant },
    );
    if (res.exit_code == 0) return true;
    if (res.exit_code == 1) return false;
    std.log.err("git merge-base: {s}", .{std.mem.trimEnd(u8, res.stderr, "\r\n")});
    return error.GitFailed;
}

fn string_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn git_changed_files(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    repo: []const u8,
    base: []const u8,
    branch: []const u8,
) ![]const []const u8 {
    const range = try std.fmt.allocPrint(arena, "{s}...{s}", .{ base, branch });
    const out = try git_ok(
        arena,
        io,
        gpa,
        repo,
        &.{ "git", "diff", "--no-renames", "--name-only", "-z", range, "--" },
    );
    var files: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, out, 0);
    while (it.next()) |path| {
        if (files.items.len >= FILES_MAX) return error.TooManyFiles;
        try files.append(arena, path);
    }
    std.mem.sort([]const u8, files.items, {}, string_less);
    return files.items;
}

const MergeTreeResult = struct {
    conflict: bool,
    files: []const []const u8,
};

fn parse_merge_tree_conflicts(arena: Allocator, stdout: []const u8) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    // Line 1 is the merged tree OID.
    _ = lines.next();
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break;
        const gop = try seen.getOrPut(arena, line);
        if (gop.found_existing) continue;
        if (files.items.len >= FILES_MAX) return error.TooManyFiles;
        try files.append(arena, line);
    }
    std.mem.sort([]const u8, files.items, {}, string_less);
    return files.items;
}

fn git_merge_tree(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    repo: []const u8,
    ref_a: []const u8,
    ref_b: []const u8,
) !MergeTreeResult {
    const res = try run_git(
        arena,
        io,
        gpa,
        repo,
        &.{ "git", "merge-tree", "--write-tree", "--name-only", ref_a, ref_b },
    );
    if (res.exit_code == 0) {
        return .{ .conflict = false, .files = &.{} };
    }
    if (res.exit_code == 1) {
        return .{
            .conflict = true,
            .files = try parse_merge_tree_conflicts(arena, res.stdout),
        };
    }
    std.log.err("git merge-tree: {s}", .{std.mem.trimEnd(u8, res.stderr, "\r\n")});
    return error.GitFailed;
}

fn intersect_sorted(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        switch (std.mem.order(u8, a[i], b[j])) {
            .lt => i += 1,
            .gt => j += 1,
            .eq => {
                try out.append(arena, a[i]);
                i += 1;
                j += 1;
            },
        }
    }
    return out.items;
}

const OrderCandidate = struct {
    branch_idx: usize,
    name: []const u8,
    has_pair_conflict: bool,
    file_count: usize,

    fn before(_: void, a: OrderCandidate, b: OrderCandidate) bool {
        if (a.has_pair_conflict != b.has_pair_conflict) return !a.has_pair_conflict;
        if (a.file_count != b.file_count) return a.file_count < b.file_count;
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

fn held_before(_: void, a: HeldBranch, b: HeldBranch) bool {
    return std.mem.order(u8, a.branch, b.branch) == .lt;
}

fn union_filters(
    arena: Allocator,
    filters: []const []const u8,
    contracts: []const []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (filters) |item| {
        const gop = try seen.getOrPut(arena, item);
        if (!gop.found_existing) try out.append(arena, item);
    }
    for (contracts) |item| {
        const gop = try seen.getOrPut(arena, item);
        if (!gop.found_existing) try out.append(arena, item);
    }
    return out.items;
}

pub fn plan_branches(
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    repo: []const u8,
    base: []const u8,
    branch_names: []const []const u8,
) !MergePlan {
    if (branch_names.len == 0) return error.NoBranches;
    if (branch_names.len > BRANCHES_MAX) return error.TooManyBranches;

    const area_table = try verify_table.scan_table(arena, io, gpa, repo);
    const base_tip = try git_rev_parse(arena, io, gpa, repo, base);

    var branches: std.ArrayList(BranchInfo) = .empty;
    for (branch_names) |name| {
        const tip = try git_rev_parse(arena, io, gpa, repo, name);
        const ab = try git_ahead_behind(arena, io, gpa, repo, base, name);
        const merged_base = try git_is_ancestor(arena, io, gpa, repo, base_tip, tip);
        const changed = try git_changed_files(arena, io, gpa, repo, base, name);
        const base_mt = try git_merge_tree(arena, io, gpa, repo, base_tip, tip);
        const extra_filters = try verify_table.detect_extra_filters_range(
            arena,
            gpa,
            io,
            repo,
            base,
            tip,
        );
        const vt = try verify_table.plan_for_paths(
            arena,
            &area_table,
            base,
            changed,
            extra_filters,
        );
        try branches.append(arena, .{
            .name = name,
            .tip = tip,
            .ahead = ab.ahead,
            .behind = ab.behind,
            .merged_base = merged_base,
            .changed_files = changed,
            .base_conflict = base_mt.conflict,
            .base_conflict_files = base_mt.files,
            .areas = vt.areas,
            .filters = vt.filters,
            .contracts = vt.contracts,
            .review = vt.review,
            .extra_filters = vt.extra_filters,
        });
    }

    var pair_conflicts: std.ArrayList(PairConflict) = .empty;
    const has_pair_conflict = try arena.alloc(bool, branches.items.len);
    @memset(has_pair_conflict, false);

    for (branches.items, 0..) |a, i| {
        for (branches.items[i + 1 ..], i + 1..) |b, j| {
            const shared = try intersect_sorted(arena, a.changed_files, b.changed_files);
            const mt = try git_merge_tree(arena, io, gpa, repo, a.tip, b.tip);
            if (mt.conflict) {
                has_pair_conflict[i] = true;
                has_pair_conflict[j] = true;
            }
            if (mt.conflict or shared.len > 0) {
                try pair_conflicts.append(arena, .{
                    .a = a.name,
                    .b = b.name,
                    .conflict = mt.conflict,
                    .conflict_files = mt.files,
                    .shared_files = shared,
                });
            }
        }
    }

    var candidates: std.ArrayList(OrderCandidate) = .empty;
    var held: std.ArrayList(HeldBranch) = .empty;
    for (branches.items, 0..) |b, idx| {
        var reasons: std.ArrayList(HoldReason) = .empty;
        if (b.review.required) try reasons.append(arena, .review_required);
        if (b.base_conflict) try reasons.append(arena, .conflicts_with_base);
        if (reasons.items.len > 0) {
            try held.append(arena, .{
                .branch = b.name,
                .reasons = reasons.items,
            });
        } else {
            try candidates.append(arena, .{
                .branch_idx = idx,
                .name = b.name,
                .has_pair_conflict = has_pair_conflict[idx],
                .file_count = b.changed_files.len,
            });
        }
    }

    std.mem.sort(OrderCandidate, candidates.items, {}, OrderCandidate.before);
    std.mem.sort(HeldBranch, held.items, {}, held_before);

    var order: std.ArrayList(PlanStep) = .empty;
    for (candidates.items, 0..) |cand, idx| {
        const b = branches.items[cand.branch_idx];
        const step_filters = try union_filters(arena, b.filters, b.contracts);
        try order.append(arena, .{
            .step = @intCast(idx + 1),
            .branch = b.name,
            .filters = step_filters,
        });
    }

    return .{
        .base = base,
        .base_tip = base_tip,
        .branches = branches.items,
        .pair_conflicts = pair_conflicts.items,
        .order = order.items,
        .held = held.items,
    };
}

fn short_sha(sha: []const u8) []const u8 {
    return sha[0..@min(sha.len, 9)];
}

fn write_json(arena: Allocator, out: *Io.Writer, plan: MergePlan) !void {
    const encoded = try std.json.Stringify.valueAlloc(
        arena,
        plan,
        .{ .emit_null_optional_fields = false },
    );
    if (encoded.len + 1 > OUTPUT_BYTES_MAX) return error.OutputTooLarge;
    try out.writeAll(encoded);
    try out.writeByte('\n');
}

fn write_text(out: *Io.Writer, plan: MergePlan) !void {
    try out.print(
        "merge_plan: base {s} ({s}), {d} branches\n",
        .{ plan.base, short_sha(plan.base_tip), plan.branches.len },
    );
    try out.writeAll("\n## branches\n");
    for (plan.branches) |b| {
        try out.print(
            "- {s} @ {s} (+{d}/-{d}, merged_base={}, files={d}, base_conflict={}, review={})\n",
            .{
                b.name,
                short_sha(b.tip),
                b.ahead,
                b.behind,
                b.merged_base,
                b.changed_files.len,
                b.base_conflict,
                b.review.required,
            },
        );
    }
    if (plan.pair_conflicts.len > 0) {
        try out.writeAll("\n## pairwise\n");
        for (plan.pair_conflicts) |pair| {
            try out.print(
                "- {s} <-> {s}: conflict={}",
                .{ pair.a, pair.b, pair.conflict },
            );
            if (pair.conflict_files.len > 0) {
                try out.writeAll(" conflict_files=[");
                for (pair.conflict_files, 0..) |f, idx| {
                    if (idx > 0) try out.writeAll(", ");
                    try out.writeAll(f);
                }
                try out.writeByte(']');
            }
            if (pair.shared_files.len > 0) {
                try out.writeAll(" shared_files=[");
                for (pair.shared_files, 0..) |f, idx| {
                    if (idx > 0) try out.writeAll(", ");
                    try out.writeAll(f);
                }
                try out.writeByte(']');
            }
            try out.writeByte('\n');
        }
    }
    try out.writeAll("\n## order\n");
    if (plan.order.len == 0) {
        try out.writeAll("(none)\n");
    } else {
        for (plan.order) |step| {
            try out.print("{d}. {s}", .{ step.step, step.branch });
            if (step.filters.len > 0) {
                try out.writeAll(" (filters:");
                for (step.filters) |f| try out.print(" -Dfilter=\"{s}\"", .{f});
                try out.writeByte(')');
            }
            try out.writeByte('\n');
        }
    }
    if (plan.held.len > 0) {
        try out.writeAll("\n## held\n");
        for (plan.held) |h| {
            try out.print("- {s}: ", .{h.branch});
            for (h.reasons, 0..) |r, idx| {
                if (idx > 0) try out.writeAll(", ");
                try out.print("{t}", .{r});
            }
            try out.writeByte('\n');
        }
    }
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("merge_plan: {t}", .{err});
        return 2;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const opts = (try parse_args(arena, args)) orelse {
        std.log.err(
            "usage: merge_plan [--base main] [--repo PATH] [--json] BRANCH...",
            .{},
        );
        return 2;
    };
    const plan = try plan_branches(
        arena,
        init.io,
        init.gpa,
        opts.repo,
        opts.base,
        opts.branches,
    );
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    switch (opts.format) {
        .text => try write_text(out, plan),
        .json => try write_json(arena, out, plan),
    }
    try out.flush();
    return 0;
}

fn run_git_test(
    gpa: Allocator,
    io: Io,
    repo: []const u8,
    argv: []const []const u8,
) !void {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = .{ .path = repo },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(GIT_TIMEOUT_SECONDS) } },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        std.debug.print("git failed: {s}\n", .{res.stderr});
        return error.GitFailed;
    }
}

test "merge plan: parse_args accepts flags and branches and rejects invalid inputs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = (try parse_args(
        arena,
        &.{ "merge_plan", "--base", "main", "--json", "b1", "b2" },
    )).?;
    try std.testing.expectEqualStrings("main", parsed.base);
    try std.testing.expectEqual(Format.json, parsed.format);
    try std.testing.expectEqual(@as(usize, 2), parsed.branches.len);
    try std.testing.expectEqualStrings("b1", parsed.branches[0]);
    try std.testing.expectEqualStrings("b2", parsed.branches[1]);

    try std.testing.expectEqual(@as(?Options, null), try parse_args(arena, &.{"merge_plan"}));
    try std.testing.expectEqual(
        @as(?Options, null),
        try parse_args(arena, &.{ "merge_plan", "--bad", "b1" }),
    );
    try std.testing.expectEqual(
        @as(?Options, null),
        try parse_args(arena, &.{ "merge_plan", "--base" }),
    );
}

test "merge plan: fixture repo orders clean first, lists conflict and policy review" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ repo, "tools" }));
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ repo, "server", "src", "policy" }));

    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "init", "-b", "main" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "config", "user.name", "Test" });
    try run_git_test(
        std.testing.allocator,
        io,
        repo,
        &.{ "git", "config", "user.email", "test@example.com" },
    );

    const shared = try std.fs.path.join(arena, &.{ repo, "tools", "shared.zig" });
    const clean_file = try std.fs.path.join(arena, &.{ repo, "tools", "clean.zig" });
    const policy_file = try std.fs.path.join(arena, &.{
        repo, "server", "src", "policy", "rules.zig",
    });
    try cwd.writeFile(io, .{
        .sub_path = shared,
        .data = "pub const v: u32 = 1;\ntest \"tools shared: ok\" {}\n",
    });
    try cwd.writeFile(io, .{ .sub_path = clean_file, .data = "pub const c: u32 = 0;\n" });
    try cwd.writeFile(io, .{ .sub_path = policy_file, .data = "pub const p: u32 = 0;\n" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "base" });

    // Branch 1: clean (no conflict, no review)
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "checkout", "-b", "lane/clean" });
    try cwd.writeFile(io, .{ .sub_path = clean_file, .data = "pub const c: u32 = 1;\n" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "clean change" });

    // Branch 2: conflict-a (edits tools/shared.zig line 1)
    try run_git_test(
        std.testing.allocator,
        io,
        repo,
        &.{ "git", "checkout", "-b", "lane/conflict-a", "main" },
    );
    try cwd.writeFile(io, .{
        .sub_path = shared,
        .data = "pub const v: u32 = 2;\ntest \"tools shared: ok\" {}\n",
    });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "edit a" });

    // Branch 3: policy-conflict (edits tools/shared.zig line 1 AND server/src/policy/rules.zig)
    try run_git_test(
        std.testing.allocator,
        io,
        repo,
        &.{ "git", "checkout", "-b", "lane/policy-conflict", "main" },
    );
    try cwd.writeFile(io, .{
        .sub_path = shared,
        .data = "pub const v: u32 = 3;\ntest \"tools shared: ok\" {}\n",
    });
    try cwd.writeFile(io, .{ .sub_path = policy_file, .data = "pub const p: u32 = 1;\n" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "policy + b" });

    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "checkout", "main" });

    const plan = try plan_branches(
        arena,
        io,
        std.testing.allocator,
        repo,
        "main",
        &.{ "lane/policy-conflict", "lane/conflict-a", "lane/clean" },
    );
    try std.testing.expectEqual(@as(usize, 3), plan.branches.len);
    try std.testing.expectEqual(@as(usize, 2), plan.order.len);
    try std.testing.expectEqualStrings("lane/clean", plan.order[0].branch);
    try std.testing.expectEqualStrings("lane/conflict-a", plan.order[1].branch);
    try std.testing.expectEqual(@as(usize, 1), plan.order[0].filters.len);
    try std.testing.expectEqualStrings("tools shared", plan.order[0].filters[0]);

    try std.testing.expectEqual(@as(usize, 1), plan.held.len);
    try std.testing.expectEqualStrings("lane/policy-conflict", plan.held[0].branch);
    try std.testing.expectEqual(@as(usize, 1), plan.held[0].reasons.len);
    try std.testing.expectEqual(HoldReason.review_required, plan.held[0].reasons[0]);

    var saw_conflict = false;
    for (plan.pair_conflicts) |pair| {
        if (!pair.conflict) continue;
        saw_conflict = true;
        try std.testing.expectEqual(@as(usize, 1), pair.conflict_files.len);
        try std.testing.expectEqualStrings("tools/shared.zig", pair.conflict_files[0]);
        try std.testing.expectEqual(@as(usize, 1), pair.shared_files.len);
        try std.testing.expectEqualStrings("tools/shared.zig", pair.shared_files[0]);
    }
    try std.testing.expect(saw_conflict);

    // Verify JSON round-trip and text rendering.
    var json_buf: Io.Writer.Allocating = .init(arena);
    try write_json(arena, &json_buf.writer, plan);
    const parsed = try std.json.parseFromSliceLeaky(
        MergePlan,
        arena,
        std.mem.trimEnd(u8, json_buf.written(), "\n"),
        .{},
    );
    try std.testing.expectEqualStrings("lane/clean", parsed.order[0].branch);
    try std.testing.expectEqualStrings("lane/policy-conflict", parsed.held[0].branch);

    var text_buf: Io.Writer.Allocating = .init(arena);
    try write_text(&text_buf.writer, plan);
    try std.testing.expect(std.mem.find(u8, text_buf.written(), "1. lane/clean") != null);
    try std.testing.expect(
        std.mem.find(u8, text_buf.written(), "- lane/policy-conflict: review_required") != null,
    );
}

test "merge plan: holds branch conflicting with base and orders clean branches by file count" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ repo, "tools" }));

    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "init", "-b", "main" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "config", "user.name", "Test" });
    try run_git_test(
        std.testing.allocator,
        io,
        repo,
        &.{ "git", "config", "user.email", "test@example.com" },
    );

    const f_base = try std.fs.path.join(arena, &.{ repo, "tools", "base.zig" });
    const f_one = try std.fs.path.join(arena, &.{ repo, "tools", "one.zig" });
    const f_two = try std.fs.path.join(arena, &.{ repo, "tools", "two.zig" });
    const f_three = try std.fs.path.join(arena, &.{ repo, "tools", "three.zig" });
    try cwd.writeFile(io, .{ .sub_path = f_base, .data = "pub const x = 1;\n" });
    try cwd.writeFile(io, .{ .sub_path = f_one, .data = "pub const a = 1;\n" });
    try cwd.writeFile(io, .{ .sub_path = f_two, .data = "pub const b = 1;\n" });
    try cwd.writeFile(io, .{ .sub_path = f_three, .data = "pub const c = 1;\n" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "base" });

    // Branch conflicting with main after main advances.
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "checkout", "-b", "lane/stale" });
    try cwd.writeFile(io, .{ .sub_path = f_base, .data = "pub const x = 2;\n" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "stale edit" });

    // Advance main on f_base.
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "checkout", "main" });
    try cwd.writeFile(io, .{ .sub_path = f_base, .data = "pub const x = 99;\n" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "main edit" });

    // Clean branch with 2 files.
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "checkout", "-b", "lane/two" });
    try cwd.writeFile(io, .{ .sub_path = f_one, .data = "pub const a = 2;\n" });
    try cwd.writeFile(io, .{ .sub_path = f_two, .data = "pub const b = 2;\n" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "two files" });

    // Clean branch with 1 file.
    try run_git_test(
        std.testing.allocator,
        io,
        repo,
        &.{ "git", "checkout", "-b", "lane/one", "main" },
    );
    try cwd.writeFile(io, .{ .sub_path = f_three, .data = "pub const c = 2;\n" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "one file" });

    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "checkout", "main" });

    const plan = try plan_branches(
        arena,
        io,
        std.testing.allocator,
        repo,
        "main",
        &.{ "lane/two", "lane/stale", "lane/one" },
    );
    try std.testing.expectEqual(@as(usize, 2), plan.order.len);
    try std.testing.expectEqualStrings("lane/one", plan.order[0].branch);
    try std.testing.expectEqualStrings("lane/two", plan.order[1].branch);

    try std.testing.expectEqual(@as(usize, 1), plan.held.len);
    try std.testing.expectEqualStrings("lane/stale", plan.held[0].branch);
    try std.testing.expectEqual(HoldReason.conflicts_with_base, plan.held[0].reasons[0]);

    // Check stale branch metadata.
    for (plan.branches) |b| {
        if (std.mem.eql(u8, b.name, "lane/stale")) {
            try std.testing.expect(!b.merged_base);
            try std.testing.expectEqual(@as(u32, 1), b.ahead);
            try std.testing.expectEqual(@as(u32, 1), b.behind);
            try std.testing.expect(b.base_conflict);
            try std.testing.expectEqual(@as(usize, 1), b.base_conflict_files.len);
            try std.testing.expectEqualStrings("tools/base.zig", b.base_conflict_files[0]);
        }
    }
}

test "merge plan: step filters include DET-3 schema field-list and text-literal extra filters" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    const subagents_dir = try std.fs.path.join(arena, &.{ repo, "server", "src", "subagent" });
    const runner_dir = try std.fs.path.join(arena, &.{ repo, "server", "src", "runner" });
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, subagents_dir);
    try cwd.createDirPath(io, runner_dir);

    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "init", "-b", "main" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "config", "user.name", "Test" });
    try run_git_test(
        std.testing.allocator,
        io,
        repo,
        &.{ "git", "config", "user.email", "t@e.com" },
    );

    const tools_path = try std.fs.path.join(arena, &.{ subagents_dir, "tools.zig" });
    const runner_path = try std.fs.path.join(arena, &.{ runner_dir, "process.zig" });
    try cwd.writeFile(io, .{
        .sub_path = tools_path,
        .data =
        \\const SUBAGENT_SCHEMA =
        \\    "{\"properties\":{\"action\":{\"type\":\"string\"}," ++
        \\    "\"agent\":{\"type\":\"string\"}," ++
        \\    "\"discard\":{\"type\":\"boolean\"}," ++
        \\    "\"task\":{\"type\":\"string\"}}}";
        \\const ERR_TEXT = "start requires a valid task";
        \\
        ,
    });
    try cwd.writeFile(io, .{
        .sub_path = runner_path,
        .data =
        \\const std = @import("std");
        \\test "runner process: native subagent reports field errors" {
        \\    const fields = "fields: action, agent, discard, task";
        \\    try std.testing.expect(fields.len > 0);
        \\}
        \\test "runner errors: start refusal golden" {
        \\    const expected = "start requires a valid task";
        \\    try std.testing.expect(expected.len > 0);
        \\}
        \\
        ,
    });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "base" });

    try run_git_test(
        std.testing.allocator,
        io,
        repo,
        &.{ "git", "checkout", "-b", "lane/schema-text", "main" },
    );
    try cwd.writeFile(io, .{
        .sub_path = tools_path,
        .data =
        \\const SUBAGENT_SCHEMA =
        \\    "{\"properties\":{\"action\":{\"type\":\"string\"}," ++
        \\    "\"agent\":{\"type\":\"string\"}," ++
        \\    "\"base\":{\"type\":\"string\"}," ++
        \\    "\"discard\":{\"type\":\"boolean\"}," ++
        \\    "\"task\":{\"type\":\"string\"}}}";
        \\const ERR_TEXT = "start requires a nonempty task";
        \\
        ,
    });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "add", "." });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "commit", "-m", "schema+text" });
    try run_git_test(std.testing.allocator, io, repo, &.{ "git", "checkout", "main" });

    const plan = try plan_branches(
        arena,
        io,
        std.testing.allocator,
        repo,
        "main",
        &.{"lane/schema-text"},
    );
    try std.testing.expectEqual(@as(usize, 1), plan.order.len);
    var saw_schema = false;
    var saw_text = false;
    for (plan.order[0].filters) |f| {
        if (std.mem.eql(u8, f, "runner process")) saw_schema = true;
        if (std.mem.eql(u8, f, "runner errors")) saw_text = true;
    }
    try std.testing.expect(saw_schema);
    try std.testing.expect(saw_text);
    try std.testing.expect(plan.branches[0].extra_filters.len >= 2);
}
