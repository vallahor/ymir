//! The git facts of a worker's checkout at done{}: its HEAD, its branch, the base (the branch
//! of the repository's main checkout), the commits ahead of and behind the base, and the count
//! of uncommitted files. They go with the result line, the run row and the end notice. Each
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
    const git_dir = try std.fmt.allocPrint(arena, "--git-dir={s}", .{common});
    const main_args = [_][]const u8{ git_dir, "rev-parse", "HEAD", "--abbrev-ref", "HEAD" };
    if (try risk_review.git(arena, io, cwd, &main_args)) |main| {
        var main_lines = std.mem.tokenizeAny(u8, main, "\r\n");
        const base_head = main_lines.next() orelse "";
        facts.base = name_of(main_lines.next());
        const on_base = facts.branch.len != 0 and std.mem.eql(u8, facts.branch, facts.base);
        if (base_head.len != 0 and !on_base) {
            const range = try std.fmt.allocPrint(arena, "{s}...HEAD", .{base_head});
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
    if (try risk_review.git(arena, io, cwd, &.{ "status", "--porcelain" })) |status| {
        // The output is at most the git output limit: the count is bounded by it.
        var lines = std.mem.tokenizeAny(u8, status, "\r\n");
        var dirty: u32 = 0;
        while (lines.next()) |_| dirty += 1;
        facts.dirty = dirty;
    }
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

/// The first `SHORT_LEN` characters of the commit id `head`.
pub fn short(head: []const u8) []const u8 {
    return head[0..@min(head.len, SHORT_LEN)];
}

/// The facts as one line of the end notice: "Git: branch ymir/w · head 1a2b3c4d · 2 ahead, 0
/// behind main · 1 uncommitted file".
pub fn write_line(w: *std.Io.Writer, facts: *const GitFacts) std.Io.Writer.Error!void {
    try w.writeAll("Git: ");
    if (facts.branch.len != 0) {
        try w.print("branch {s}", .{facts.branch});
    } else try w.writeAll("detached");
    try w.print(" · head {s}", .{short(facts.head)});
    if (facts.ahead) |ahead| {
        const base = if (facts.base.len != 0) facts.base else "the base";
        try w.print(" · {d} ahead, {d} behind {s}", .{ ahead, facts.behind.?, base });
    }
    if (facts.dirty) |dirty| {
        const plural = if (dirty == 1) "" else "s";
        if (dirty == 0) {
            try w.writeAll(" · clean");
        } else try w.print(" · {d} uncommitted file{s}", .{ dirty, plural });
    }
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
        const path = try std.fmt.allocPrint(arena, "repo/wt/{s}.txt", .{name});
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
    try testing.expect(!facts.no_changes());
    var out: std.Io.Writer.Allocating = .init(arena);
    try write_line(&out.writer, &facts);
    const line = "Git: branch ymir/w · head {s} · 2 ahead, 0 behind main · 1 uncommitted file";
    const want = try std.fmt.allocPrint(arena, line, .{facts.head[0..SHORT_LEN]});
    try testing.expectEqualStrings(want, out.written());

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

    // No checkout: no facts.
    try testing.expectEqual(null, try read(arena, io, ""));
    const missing = try std.fs.path.join(arena, &.{ tree, "missing" });
    try testing.expectEqual(null, try read(arena, io, missing));
}
