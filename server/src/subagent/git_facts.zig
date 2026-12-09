//! The git facts of a subagent's checkout at done{}: its HEAD, its branch, the base (the branch
//! of the repository's main checkout), the commits ahead of and behind the base, and the count
//! of uncommitted files. They go with the result line and the run row. Each
//! read is one git command with the timeout and the output limit of `risk_review.git`; a fact
//! that git does not give stays unknown (null), and the done{} goes on without it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const risk_review = @import("risk_review.zig");

/// Bytes of a branch name kept; a longer name is not kept.
pub const NAME_MAX = 256;
/// Hex digits of a commit id in a line.
pub const SHORT_LEN = 8;
/// Maximum changed file paths kept in `GitFacts.files`.
pub const FILES_MAX = 64;

pub const GitFacts = struct {
    /// The HEAD commit of the checkout.
    head: []const u8 = "",
    /// The branch of the checkout; empty: a detached HEAD.
    branch: []const u8 = "",
    /// The branch of the main checkout; empty: unknown or detached.
    base: []const u8 = "",
    /// Commits on HEAD that are not on the base. Null: unknown, or the checkout is on the
    /// base branch (the main checkout itself).
    ahead: ?u32 = null,
    /// Commits on the base that are not on HEAD.
    behind: ?u32 = null,
    /// Files that `git status --porcelain` lists (untracked ones too). Null: unknown.
    dirty: ?u32 = null,
    /// Lines added across changed files against base (or working tree on base). Null: unknown.
    diff_add: ?u32 = null,
    /// Lines deleted across changed files against base (or working tree on base). Null: unknown.
    diff_del: ?u32 = null,
    /// Changed files counted by `git diff --numstat`. Null: unknown.
    diff_files: ?u32 = null,
    /// Bounded list of changed file paths.
    files: []const []const u8 = &.{},
    /// True when changed file paths exceeded `FILES_MAX` and were clipped.
    files_cut: bool = false,

    /// No commit since the base and no uncommitted file: a pass needs no checks.
    pub fn no_changes(facts: *const GitFacts) bool {
        const ahead = facts.ahead orelse return false;
        const dirty = facts.dirty orelse return false;
        return ahead == 0 and dirty == 0;
    }
};

/// The git facts of the checkout `cwd`, in `arena`; null when `cwd` is empty or git does not
/// read its HEAD.
pub fn read(arena: Allocator, io: Io, cwd: []const u8) error{OutOfMemory}!?GitFacts {
    return read_with_base(arena, io, cwd, "");
}

/// Like `read`, but when `base_commit` is non-empty compares `cwd` against that commit
/// (used for inline stages running on the main checkout).
pub fn read_with_base(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    base_commit: []const u8,
) error{OutOfMemory}!?GitFacts {
    if (cwd.len == 0) return null;
    // One command: the common git folder, the HEAD commit and the branch ("HEAD": detached).
    const own_args = [_][]const u8{
        "rev-parse", "--path-format=absolute", "--git-common-dir", "HEAD", "--abbrev-ref", "HEAD",
    };
    const own = (try risk_review.git(arena, io, cwd, &own_args)) orelse return null;
    var own_lines = std.mem.tokenizeAny(u8, own, "\r\n");
    const common = own_lines.next() orelse return null;
    const head = own_lines.next() orelse return null;
    var facts: GitFacts = .{ .head = head, .branch = name_of(own_lines.next()) };
    var diff_base: []const u8 = "";
    if (base_commit.len != 0) {
        facts.base = base_commit;
        diff_base = base_commit;
        if (std.mem.eql(u8, head, base_commit)) {
            facts.behind = 0;
            facts.ahead = 0;
        } else {
            const range = try arena.print("{s}...HEAD", .{base_commit});
            const count_args = [_][]const u8{ "rev-list", "--left-right", "--count", range };
            if (try risk_review.git(arena, io, cwd, &count_args)) |counts| {
                var fields = std.mem.tokenizeAny(u8, counts, " \t\r\n");
                facts.behind = count_of(fields.next());
                facts.ahead = count_of(fields.next());
                if (facts.behind == null or facts.ahead == null) {
                    facts.behind = null;
                    facts.ahead = null;
                }
            }
        }
    } else {
        const git_dir = try arena.print("--git-dir={s}", .{common});
        const main_args = [_][]const u8{ git_dir, "rev-parse", "HEAD", "--abbrev-ref", "HEAD" };
        if (try risk_review.git(arena, io, cwd, &main_args)) |main| {
            var main_lines = std.mem.tokenizeAny(u8, main, "\r\n");
            const base_head = main_lines.next() orelse "";
            facts.base = name_of(main_lines.next());
            const on_base = facts.branch.len != 0 and std.mem.eql(u8, facts.branch, facts.base);
            if (base_head.len != 0 and !on_base) {
                diff_base = base_head;
                const range = try arena.print("{s}...HEAD", .{base_head});
                const count_args = [_][]const u8{ "rev-list", "--left-right", "--count", range };
                if (try risk_review.git(arena, io, cwd, &count_args)) |counts| {
                    var fields = std.mem.tokenizeAny(u8, counts, " \t\r\n");
                    facts.behind = count_of(fields.next());
                    facts.ahead = count_of(fields.next());
                    if (facts.behind == null or facts.ahead == null) {
                        facts.behind = null;
                        facts.ahead = null;
                    }
                }
            }
        }
    }
    var untracked: std.ArrayList([]const u8) = .empty;
    if (try risk_review.git(arena, io, cwd, &.{ "status", "--porcelain" })) |status| {
        // The output is at most the git output limit: the count is bounded by it.
        var lines = std.mem.tokenizeAny(u8, status, "\r\n");
        var dirty: u32 = 0;
        while (lines.next()) |line| {
            dirty += 1;
            if (std.mem.startsWith(u8, line, "?? ")) {
                const path = std.mem.trim(u8, line[3..], " \t\r");
                if (path.len > 0) {
                    if (untracked.items.len < FILES_MAX) {
                        try untracked.append(arena, path);
                    } else {
                        facts.files_cut = true;
                    }
                }
            }
        }
        facts.dirty = dirty;
    }
    var file_list: std.ArrayList([]const u8) = .empty;
    const numstat = if (diff_base.len > 0)
        try risk_review.git(arena, io, cwd, &.{ "diff", "--numstat", diff_base })
    else
        try risk_review.git(arena, io, cwd, &.{ "diff", "--numstat" });
    if (numstat) |stats| {
        var add: u32 = 0;
        var del: u32 = 0;
        var files: u32 = 0;
        var lines = std.mem.tokenizeAny(u8, stats, "\r\n");
        while (lines.next()) |line| {
            var fields = std.mem.splitScalar(u8, line, '\t');
            const a = fields.next() orelse continue;
            const d = fields.next() orelse continue;
            const path = std.mem.trim(u8, fields.next() orelse continue, " \t\r");
            files +|= 1;
            if (path.len > 0) {
                if (file_list.items.len < FILES_MAX) {
                    try file_list.append(arena, path);
                } else {
                    facts.files_cut = true;
                }
            }
            if (!std.mem.eql(u8, a, "-")) add +|= std.fmt.parseInt(u32, a, 10) catch 0;
            if (!std.mem.eql(u8, d, "-")) del +|= std.fmt.parseInt(u32, d, 10) catch 0;
        }
        facts.diff_add = add;
        facts.diff_del = del;
        facts.diff_files = files;
    }
    for (untracked.items) |path| {
        if (file_list.items.len >= FILES_MAX) {
            facts.files_cut = true;
            break;
        }
        try file_list.append(arena, path);
    }
    facts.files = file_list.items;
    return facts;
}

/// A branch name of `rev-parse --abbrev-ref`; empty for a detached HEAD or a name too long.
fn name_of(line: ?[]const u8) []const u8 {
    const name = std.mem.trim(u8, line orelse return "", " \t");
    if (name.len > NAME_MAX or std.mem.eql(u8, name, "HEAD")) return "";
    return name;
}

fn count_of(field: ?[]const u8) ?u32 {
    return std.fmt.parseInt(u32, field orelse return null, 10) catch null;
}

pub const Commit = struct {
    sha: []const u8,
    at_ms: i64,
    subject: []const u8,
    branch: []const u8,
};

/// Reads up to `max` commits from `cwd`. When `base_ref` is non-empty and differs from
/// `branch`, lists `base_ref..HEAD`; otherwise lists `HEAD`. Returns empty when `cwd` is
/// empty, not a git repo, or has no commits.
pub fn commits_on(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    base_ref: []const u8,
    max: u32,
) error{OutOfMemory}![]const Commit {
    return commits_in_order(arena, io, cwd, base_ref, max, false);
}

/// Like `commits_on`, but returns up to `max` commits oldest-first (`git log --reverse`).
pub fn commits_oldest(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    base_ref: []const u8,
    max: u32,
) error{OutOfMemory}![]const Commit {
    return commits_in_order(arena, io, cwd, base_ref, max, true);
}

fn commits_in_order(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    base_ref: []const u8,
    max: u32,
    reverse: bool,
) error{OutOfMemory}![]const Commit {
    if (cwd.len == 0 or max == 0) return &.{};
    const branch_out = (try risk_review.git(
        arena,
        io,
        cwd,
        &.{ "rev-parse", "--abbrev-ref", "HEAD" },
    )) orelse return &.{};
    const branch = name_of(std.mem.trim(u8, branch_out, " \t\r\n"));
    var limit_buf: [24]u8 = undefined;
    const limit_arg = std.fmt.bufPrint(&limit_buf, "-n{d}", .{max}) catch unreachable;
    const use_range = base_ref.len > 0 and !std.mem.eql(u8, branch, base_ref);
    const range = if (use_range) try arena.print("{s}..HEAD", .{base_ref}) else "HEAD";
    const argv: []const []const u8 = if (reverse)
        &.{ "log", "--reverse", "--format=%H\x1f%ct\x1f%s", limit_arg, range }
    else
        &.{ "log", "--format=%H\x1f%ct\x1f%s", limit_arg, range };
    const out = (try risk_review.git(arena, io, cwd, argv)) orelse return &.{};
    var commits: std.ArrayList(Commit) = .empty;
    var lines = std.mem.tokenizeAny(u8, out, "\r\n");
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\x1f');
        const sha = fields.next() orelse continue;
        const ct_str = fields.next() orelse continue;
        const subject = std.mem.trim(u8, fields.rest(), " \t\r\n");
        if (sha.len == 0) continue;
        const ct = std.fmt.parseInt(i64, ct_str, 10) catch continue;
        try commits.append(arena, .{
            .sha = sha,
            .at_ms = ct *| 1000,
            .subject = subject,
            .branch = branch,
        });
    }
    return commits.items;
}

/// The first `SHORT_LEN` characters of the commit id `head`.
pub fn short(head: []const u8) []const u8 {
    return head[0..@min(head.len, SHORT_LEN)];
}

const testing = std.testing;

fn git_test(io: Io, cwd: []const u8, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    argv[0..7].* = .{ "git", "-C", cwd, "-c", "user.email=t@t", "-c", "user.name=t" };
    @memcpy(argv[7..][0..args.len], args);
    const result = try std.process.run(testing.allocator, io, .{ .argv = argv[0 .. 7 + args.len] });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!result.term.success()) return error.GitFailed;
}

/// A repository on `main` with one commit and a worktree on branch `ymir/w` with 2 commits
/// and one uncommitted file. Returns the worktree's path, in `arena`.
pub fn test_repo(arena: Allocator, io: Io, tmp: *testing.TmpDir) ![]const u8 {
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ base, "repo" });
    try tmp.dir.createDirPath(io, "repo");
    try git_test(io, root, &.{ "init", "-q", "-b", "main" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/readme.md", .data = "a\n" });
    try git_test(io, root, &.{ "add", "readme.md" });
    try git_test(io, root, &.{ "commit", "-q", "-m", "init" });
    const tree = try std.fs.path.join(arena, &.{ root, "wt" });
    try git_test(io, root, &.{ "worktree", "add", "-q", "-b", "ymir/w", tree, "HEAD" });
    for ([_][]const u8{ "one", "two" }) |name| {
        const path = try arena.print("repo/wt/{s}.txt", .{name});
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = name });
        try git_test(io, tree, &.{ "add", "." });
        try git_test(io, tree, &.{ "commit", "-q", "-m", name });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/wt/readme.md", .data = "b\n" });
    return tree;
}

test "git facts: a worktree with 2 commits and one uncommitted file; the main checkout; no repository" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tree = try test_repo(arena, io, &tmp);
    const facts = (try read(arena, io, tree)) orelse return error.NoFacts;
    try testing.expectEqual(40, facts.head.len);
    try testing.expectEqualStrings("ymir/w", facts.branch);
    try testing.expectEqualStrings("main", facts.base);
    try testing.expectEqual(2, facts.ahead.?);
    try testing.expectEqual(0, facts.behind.?);
    try testing.expectEqual(1, facts.dirty.?);
    try testing.expectEqual(3, facts.files.len);
    try testing.expect(!facts.files_cut);
    try testing.expect(!facts.no_changes());

    // The main checkout is on the base: ahead and behind are unknown, so it is never "no changes".
    const main = (try read(arena, io, std.fs.path.dirname(tree).?)) orelse return error.NoFacts;
    try testing.expectEqualStrings("main", main.branch);
    try testing.expectEqual(null, main.ahead);
    try testing.expectEqual(null, main.behind);
    try testing.expect(!main.no_changes());

    // A checkout with no commit since the base and nothing uncommitted.
    try git_test(io, tree, &.{ "checkout", "-q", "-f", "-B", "ymir/w", "main" });
    const clean = (try read(arena, io, tree)) orelse return error.NoFacts;
    try testing.expectEqual(0, clean.ahead.?);
    try testing.expectEqual(0, clean.dirty.?);
    try testing.expect(clean.no_changes());

    // More than FILES_MAX untracked files clips files and sets files_cut.
    for (0..FILES_MAX + 2) |i| {
        const sub = try arena.print("repo/wt/extra_{d:0>3}.txt", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "x\n" });
    }
    const capped = (try read(arena, io, tree)) orelse return error.NoFacts;
    try testing.expectEqual(FILES_MAX, capped.files.len);
    try testing.expect(capped.files_cut);

    // No checkout: no facts.
    try testing.expectEqual(null, try read(arena, io, ""));
    const missing = try std.fs.path.join(arena, &.{ tree, "missing" });
    try testing.expectEqual(null, try read(arena, io, missing));
}

test "git facts: commits_on lists branch commits ahead of base" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tree = try test_repo(arena, io, &tmp);

    const branch_commits = try commits_on(arena, io, tree, "main", 16);
    try testing.expectEqual(@as(usize, 2), branch_commits.len);
    try testing.expectEqualStrings("two", branch_commits[0].subject);
    try testing.expectEqualStrings("one", branch_commits[1].subject);
    try testing.expectEqualStrings("ymir/w", branch_commits[0].branch);
    try testing.expect(branch_commits[0].at_ms > 0);

    const empty = try commits_on(arena, io, "", "", 16);
    try testing.expectEqual(@as(usize, 0), empty.len);
}
