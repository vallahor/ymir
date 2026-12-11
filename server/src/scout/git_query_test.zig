const std = @import("std");
const testing = std.testing;
const git_run = @import("../git/run.zig");
const git_query = @import("git_query.zig");

fn write_file(io: std.Io, dir: std.Io.Dir, rel: []const u8, content: []const u8) !void {
    if (std.mem.lastIndexOfScalar(u8, rel, '/')) |slash| {
        try dir.createDirPath(io, rel[0..slash]);
    }
    try dir.writeFile(io, .{ .sub_path = rel, .data = content });
}

fn run_git(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    repo_dir: []const u8,
    args: []const []const u8,
) ![]const u8 {
    const res = try git_run.run(arena, io, env, repo_dir, args, 1024 * 1024);
    if (!res.success) {
        const err_out = try git_run.run_with_errors(arena, io, env, repo_dir, args, 1024);
        std.debug.print("git failed ({d}): {s}\n", .{ res.code, err_out });
        return error.GitCommandFailed;
    }
    return res.output;
}

fn make_git_env(
    arena: std.mem.Allocator,
    author: []const u8,
    email: []const u8,
    epoch_str: []const u8,
) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(arena);
    try env.put("GIT_OPTIONAL_LOCKS", "0");
    try env.put("LC_ALL", "C");
    try env.put("GIT_AUTHOR_NAME", author);
    try env.put("GIT_AUTHOR_EMAIL", email);
    try env.put("GIT_COMMITTER_NAME", author);
    try env.put("GIT_COMMITTER_EMAIL", email);
    try env.put("GIT_AUTHOR_DATE", epoch_str);
    try env.put("GIT_COMMITTER_DATE", epoch_str);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    return env;
}

fn parse_json(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

fn row_str(row: git_query.Row, col: []const u8) []const u8 {
    const v = row.get(col) orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

fn row_int(row: git_query.Row, col: []const u8) i64 {
    const v = row.get(col) orelse return 0;
    return switch (v) {
        .int => |i| i,
        else => 0,
    };
}

fn row_bool(row: git_query.Row, col: []const u8) bool {
    const v = row.get(col) orelse return false;
    return switch (v) {
        .boolean => |b| b,
        else => false,
    };
}

fn row_float(row: git_query.Row, col: []const u8) f64 {
    const v = row.get(col) orelse return 0;
    return switch (v) {
        .float => |f| f,
        else => 0,
    };
}

const Fixture = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    env: std.process.Environ.Map,
    first_sha: []const u8,
    second_sha: []const u8,
    third_sha: []const u8,

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }
};

fn build_fixture(arena: std.mem.Allocator, io: std.Io) !Fixture {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var env_alice = try make_git_env(arena, "Alice", "alice@example.org", "1700000100 +0000");
    _ = try run_git(arena, io, &env_alice, root, &.{ "init", "-q", "-b", "main" });

    // Commit 1: initial alpha + beta + solo
    try write_file(io, tmp.dir, "src/alpha.zig",
        \\const std = @import("std");
        \\
        \\pub fn compute_score(x: i32) i32 {
        \\    return x + 1;
        \\}
        \\
        \\pub fn legacy_helper() i32 {
        \\    return 7;
        \\}
        \\
    );
    try write_file(io, tmp.dir, "src/beta.zig",
        \\pub const FACTOR: i32 = 2;
        \\
    );
    try write_file(io, tmp.dir, "src/solo.zig",
        \\pub const SOLO: i32 = 1;
        \\
    );
    _ = try run_git(arena, io, &env_alice, root, &.{ "add", "-A" });
    _ = try run_git(arena, io, &env_alice, root, &.{ "commit", "-qm", "Initial commit" });
    const first_sha = std.mem.trimEnd(
        u8,
        try run_git(arena, io, &env_alice, root, &.{ "rev-parse", "HEAD" }),
        "\r\n",
    );

    // Commit 2: Bob modifies alpha (compute_score) + beta together (co-change #2)
    var env_bob = try make_git_env(arena, "Bob", "bob@example.org", "1700000200 +0000");
    try write_file(io, tmp.dir, "src/alpha.zig",
        \\const std = @import("std");
        \\
        \\pub fn compute_score(x: i32) i32 {
        \\    return x * 2 + 1;
        \\}
        \\
        \\pub fn legacy_helper() i32 {
        \\    return 7;
        \\}
        \\
    );
    try write_file(io, tmp.dir, "src/beta.zig",
        \\pub const FACTOR: i32 = 3;
        \\pub const OFFSET: i32 = 1;
        \\
    );
    _ = try run_git(arena, io, &env_bob, root, &.{ "add", "-A" });
    _ = try run_git(arena, io, &env_bob, root, &.{ "commit", "-qm", "Update score and factor" });
    const second_sha = std.mem.trimEnd(
        u8,
        try run_git(arena, io, &env_bob, root, &.{ "rev-parse", "HEAD" }),
        "\r\n",
    );

    // Commit 3: Alice updates alpha (removes legacy_helper) + beta again (co-change #3)
    var env_alice2 = try make_git_env(arena, "Alice", "alice@example.org", "1700000300 +0000");
    try write_file(io, tmp.dir, "src/alpha.zig",
        \\const std = @import("std");
        \\
        \\pub fn compute_score(x: i32) i32 {
        \\    return x * 3 + 2;
        \\}
        \\
    );
    try write_file(io, tmp.dir, "src/beta.zig",
        \\pub const FACTOR: i32 = 4;
        \\pub const OFFSET: i32 = 2;
        \\pub const LIMIT: i32 = 10;
        \\
    );
    _ = try run_git(arena, io, &env_alice2, root, &.{ "add", "-A" });
    _ = try run_git(
        arena,
        io,
        &env_alice2,
        root,
        &.{ "commit", "-qm", "Tune score and drop legacy_helper" },
    );
    const third_sha = std.mem.trimEnd(
        u8,
        try run_git(arena, io, &env_alice2, root, &.{ "rev-parse", "HEAD" }),
        "\r\n",
    );

    // Create a secondary branch at HEAD
    _ = try run_git(arena, io, &env_alice2, root, &.{ "branch", "feature/metrics" });

    // Working tree changes: modify src/solo.zig (unstaged), add src/staged.zig (staged),
    // and create src/untracked.zig (untracked).
    try write_file(io, tmp.dir, "src/solo.zig",
        \\pub const SOLO: i32 = 99;
        \\pub const EXTRA: i32 = 42;
        \\
    );
    try write_file(io, tmp.dir, "src/staged.zig", "pub const STAGED = true;\n");
    _ = try run_git(arena, io, &env_alice2, root, &.{ "add", "src/staged.zig" });
    try write_file(io, tmp.dir, "src/untracked.zig", "pub const UNTRACKED = true;\n");

    return .{
        .tmp = tmp,
        .root = root,
        .env = env_alice2,
        .first_sha = first_sha,
        .second_sha = second_sha,
        .third_sha = third_sha,
    };
}

test "git_query: is_git_table recognizes closed set" {
    for (git_query.GitTable.ALL_NAMES) |name| {
        try testing.expect(git_query.is_git_table(name));
    }
    try testing.expect(!git_query.is_git_table("symbols"));
    try testing.expect(!git_query.is_git_table("json"));
    try testing.expect(!git_query.is_git_table("unknown_git_table"));
}

test "git_query: commits, diff, hunks, blame, status, branches" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try build_fixture(arena, io);
    defer fx.deinit();

    // 1. commits
    const commits = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .commits,
    }, .{});
    try testing.expect(!commits.failed);
    try testing.expectEqual(@as(usize, 3), commits.total);
    try testing.expectEqualStrings(fx.third_sha, row_str(commits.rows[0], "hash"));
    try testing.expectEqualStrings("Alice", row_str(commits.rows[0], "author"));
    try testing.expectEqualStrings("alice@example.org", row_str(commits.rows[0], "email"));
    try testing.expectEqual(@as(i64, 1700000300), row_int(commits.rows[0], "date"));
    try testing.expectEqual(
        @as(i64, 2),
        row_int(commits.rows[0], "files_count"),
    );
    try testing.expect(row_int(commits.rows[0], "insertions") > 0);
    try testing.expect(row_int(commits.rows[0], "deletions") > 0);
    try testing.expect(std.mem.find(u8, commits.text, "summary: 3 commits rows") != null);

    // 2. diff (working tree vs HEAD: solo.zig M, staged.zig A)
    const wt_diff = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .diff,
    }, .{});
    try testing.expect(!wt_diff.failed);
    try testing.expectEqual(@as(usize, 2), wt_diff.total);
    var saw_solo_mod = false;
    var saw_staged_add = false;
    for (wt_diff.rows) |row| {
        const p = row_str(row, "path");
        if (std.mem.eql(u8, p, "src/solo.zig")) {
            try testing.expectEqualStrings("M", row_str(row, "status"));
            try testing.expectEqual(@as(i64, 2), row_int(row, "add"));
            try testing.expectEqual(@as(i64, 1), row_int(row, "del"));
            saw_solo_mod = true;
        } else if (std.mem.eql(u8, p, "src/staged.zig")) {
            try testing.expectEqualStrings("A", row_str(row, "status"));
            try testing.expectEqual(@as(i64, 1), row_int(row, "add"));
            saw_staged_add = true;
        }
    }
    try testing.expect(saw_solo_mod and saw_staged_add);

    // 3. hunks (working tree vs HEAD for src/solo.zig)
    const hunks = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .hunks,
        .path = "src/solo.zig",
    }, .{});
    try testing.expect(!hunks.failed);
    try testing.expectEqual(@as(usize, 1), hunks.total);
    try testing.expectEqualStrings("src/solo.zig", row_str(hunks.rows[0], "path"));
    try testing.expectEqual(@as(i64, 1), row_int(hunks.rows[0], "old_start"));
    try testing.expectEqual(@as(i64, 1), row_int(hunks.rows[0], "old_lines"));
    try testing.expectEqual(@as(i64, 1), row_int(hunks.rows[0], "new_start"));
    try testing.expectEqual(@as(i64, 2), row_int(hunks.rows[0], "new_lines"));
    const hunk_snip = row_str(hunks.rows[0], "snippet");
    try testing.expect(std.mem.find(u8, hunk_snip, "+pub const EXTRA") != null);

    // 4. blame (with from_line / to_line)
    const blame = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .blame,
        .path = "src/alpha.zig",
        .from_line = 3,
        .to_line = 5,
    }, .{});
    try testing.expect(!blame.failed);
    try testing.expectEqual(@as(usize, 3), blame.total);
    try testing.expectEqual(@as(i64, 3), row_int(blame.rows[0], "line"));
    try testing.expectEqual(@as(i64, 4), row_int(blame.rows[1], "line"));
    try testing.expectEqualStrings("Alice", row_str(blame.rows[1], "author"));
    try testing.expect(std.mem.find(u8, row_str(blame.rows[1], "text"), "x * 3 + 2") != null);

    // 5. status
    const st = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .status,
    }, .{});
    try testing.expect(!st.failed);
    try testing.expectEqual(@as(usize, 3), st.total);
    var saw_untracked = false;
    var saw_staged = false;
    var saw_unstaged = false;
    for (st.rows) |row| {
        const p = row_str(row, "path");
        if (std.mem.eql(u8, p, "src/untracked.zig")) {
            try testing.expect(row_bool(row, "untracked"));
            try testing.expect(!row_bool(row, "staged"));
            try testing.expectEqualStrings("??", row_str(row, "code"));
            saw_untracked = true;
        } else if (std.mem.eql(u8, p, "src/staged.zig")) {
            try testing.expect(row_bool(row, "staged"));
            try testing.expect(!row_bool(row, "untracked"));
            try testing.expectEqualStrings("A", row_str(row, "index_status"));
            saw_staged = true;
        } else if (std.mem.eql(u8, p, "src/solo.zig")) {
            try testing.expect(!row_bool(row, "staged"));
            try testing.expect(!row_bool(row, "untracked"));
            try testing.expectEqualStrings("M", row_str(row, "worktree_status"));
            saw_unstaged = true;
        }
    }
    try testing.expect(saw_untracked and saw_staged and saw_unstaged);

    // 6. branches
    const branches = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .branches,
    }, .{});
    try testing.expect(!branches.failed);
    try testing.expectEqual(@as(usize, 2), branches.total);
    var saw_main = false;
    var saw_feature = false;
    for (branches.rows) |row| {
        const name = row_str(row, "name");
        if (std.mem.eql(u8, name, "main")) {
            try testing.expect(row_bool(row, "current"));
            try testing.expectEqualStrings(fx.third_sha, row_str(row, "hash"));
            saw_main = true;
        } else if (std.mem.eql(u8, name, "feature/metrics")) {
            try testing.expect(!row_bool(row, "current"));
            saw_feature = true;
        }
    }
    try testing.expect(saw_main and saw_feature);
}

test "git_query: architecture tables (git_coupled, git_churn, symbol_history)" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try build_fixture(arena, io);
    defer fx.deinit();

    // 7. git_coupled: alpha.zig & beta.zig co-changed in all 3 commits
    const coupled = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .git_coupled,
        .path = "src/alpha.zig",
    }, .{});
    try testing.expect(!coupled.failed);
    try testing.expect(coupled.total >= 1);
    try testing.expectEqualStrings("src/alpha.zig", row_str(coupled.rows[0], "file_a"));
    try testing.expectEqualStrings("src/beta.zig", row_str(coupled.rows[0], "file_b"));
    try testing.expectEqual(@as(i64, 3), row_int(coupled.rows[0], "co_changes"));
    try testing.expectEqual(@as(i64, 3), row_int(coupled.rows[0], "commits_a"));
    try testing.expectEqual(@as(i64, 3), row_int(coupled.rows[0], "commits_b"));
    try testing.expectApproxEqAbs(@as(f64, 1.0), row_float(coupled.rows[0], "coupling"), 0.001);

    // 8. git_churn: ordered by churn desc, alpha & beta have 3 commits, solo has 1
    const churn = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .git_churn,
    }, .{});
    try testing.expect(!churn.failed);
    try testing.expectEqual(@as(usize, 3), churn.total);
    try testing.expect(row_int(churn.rows[0], "churn") >= row_int(churn.rows[1], "churn"));
    try testing.expect(row_int(churn.rows[1], "churn") >= row_int(churn.rows[2], "churn"));
    try testing.expectEqualStrings("src/solo.zig", row_str(churn.rows[2], "path"));
    try testing.expectEqual(@as(i64, 1), row_int(churn.rows[2], "commits"));
    try testing.expectEqual(@as(i64, 1700000100), row_int(churn.rows[2], "last_commit_at"));

    // 9a. symbol_history: tracked definition `compute_score` via -L
    const sym_hist = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .symbol_history,
        .path = "src/alpha.zig",
        .symbol = "compute_score",
    }, .{});
    try testing.expect(!sym_hist.failed);
    try testing.expectEqual(@as(usize, 3), sym_hist.total);
    try testing.expectEqualStrings("src/alpha.zig", row_str(sym_hist.rows[0], "path"));
    try testing.expect(row_str(sym_hist.rows[0], "snippet").len > 0);

    // 9b. symbol_history: deleted symbol `legacy_helper` falls back to pickaxe -S
    const deleted_hist = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .symbol_history,
        .path = "src/alpha.zig",
        .symbol = "legacy_helper",
    }, .{});
    try testing.expect(!deleted_hist.failed);
    try testing.expectEqual(@as(usize, 2), deleted_hist.total);
}

test "git_query: execute_json pipeline (where, group, agg, order, limit) and TOON output" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try build_fixture(arena, io);
    defer fx.deinit();

    // Group commits by author, count + sum insertions, order by count desc, limit 1
    const grouped_req = try parse_json(arena,
        \\{
        \\  "from": "commits",
        \\  "group": ["author"],
        \\  "agg": {"n": {"count": "*"}, "ins": {"sum": "insertions"}},
        \\  "order": ["-n"],
        \\  "limit": 1
        \\}
    );
    const grouped = try git_query.execute_json(io, arena, &fx.env, fx.root, grouped_req, .{});
    try testing.expect(!grouped.failed);
    try testing.expectEqual(@as(usize, 1), grouped.shown);
    try testing.expectEqualStrings("Alice", row_str(grouped.rows[0], "author"));
    try testing.expectEqual(@as(i64, 2), row_int(grouped.rows[0], "n"));
    try testing.expect(row_int(grouped.rows[0], "ins") > 0);
    try testing.expect(std.mem.find(u8, grouped.text, "Alice") != null);

    // Filter commits with `where` + `select`
    const filtered_req = try parse_json(arena,
        \\{
        \\  "from": "commits",
        \\  "where": {"author": "Bob"},
        \\  "select": ["author", "subject"]
        \\}
    );
    const filtered = try git_query.execute_json(io, arena, &fx.env, fx.root, filtered_req, .{});
    try testing.expect(!filtered.failed);
    try testing.expectEqual(@as(usize, 1), filtered.total);
    try testing.expectEqualStrings("Bob", row_str(filtered.rows[0], "author"));
    try testing.expectEqualStrings("Update score and factor", row_str(filtered.rows[0], "subject"));
}

test "git_query: security validation and error-as-prompt" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try build_fixture(arena, io);
    defer fx.deinit();

    // Flag injection on rev
    const bad_rev = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .commits,
        .rev = "--exec=evil",
    }, .{});
    try testing.expect(bad_rev.failed);
    try testing.expect(std.mem.find(u8, bad_rev.error_text, "Error:") != null);
    try testing.expect(std.mem.find(u8, bad_rev.error_text, "Next step:") != null);

    // Flag injection on base
    const bad_base = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .diff,
        .base = "--all",
    }, .{});
    try testing.expect(bad_base.failed);
    try testing.expect(std.mem.find(u8, bad_base.error_text, "Error:") != null);

    // Path traversal (..)
    const bad_parent = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .blame,
        .path = "../outside.zig",
    }, .{});
    try testing.expect(bad_parent.failed);
    try testing.expect(std.mem.find(u8, bad_parent.error_text, "Error:") != null);

    // Absolute path
    const bad_abs = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .diff,
        .path = "/etc/passwd",
    }, .{});
    try testing.expect(bad_abs.failed);
    try testing.expect(std.mem.find(u8, bad_abs.error_text, "Error:") != null);

    // Missing required arg: blame without path
    const missing_blame_path = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .blame,
    }, .{});
    try testing.expect(missing_blame_path.failed);
    try testing.expect(std.mem.find(u8, missing_blame_path.error_text, "Error:") != null);
    try testing.expect(std.mem.find(u8, missing_blame_path.error_text, "Next step:") != null);

    // Missing required arg: symbol_history without symbol
    const missing_sym = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .symbol_history,
        .path = "src/alpha.zig",
    }, .{});
    try testing.expect(missing_sym.failed);
    try testing.expect(std.mem.find(u8, missing_sym.error_text, "Error:") != null);
    try testing.expect(std.mem.find(u8, missing_sym.error_text, "Next step:") != null);

    // Unknown table via execute_json
    const bad_table_req = try parse_json(arena, "{\"from\": \"not_a_table\"}");
    const bad_table = try git_query.execute_json(io, arena, &fx.env, fx.root, bad_table_req, .{});
    try testing.expect(bad_table.failed);
    try testing.expect(std.mem.find(u8, bad_table.error_text, "Error:") != null);
    try testing.expect(std.mem.find(u8, bad_table.error_text, "Next step:") != null);
}

test "git_query: hunks preserve in-hunk diff header lines and honor noprefix config" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try build_fixture(arena, io);
    defer fx.deinit();

    // Enable diff.noprefix to verify --src-prefix=a/ and --dst-prefix=b/ override repo config.
    _ = try run_git(arena, io, &fx.env, fx.root, &.{ "config", "diff.noprefix", "true" });

    try write_file(io, fx.tmp.dir, "src/patch_doc.txt",
        \\header
        \\-- a/fake_old.zig
        \\footer
        \\
    );
    _ = try run_git(arena, io, &fx.env, fx.root, &.{ "add", "src/patch_doc.txt" });
    _ = try run_git(arena, io, &fx.env, fx.root, &.{ "commit", "-q", "-m", "Add patch doc" });

    // Working tree deletes `-- a/fake_old.zig` (hunk line `--- a/fake_old.zig`) and adds
    // `++ b/fake_new.zig` and `++ /dev/null` (hunk lines `+++ b/fake_new.zig`, `+++ /dev/null`).
    try write_file(io, fx.tmp.dir, "src/patch_doc.txt",
        \\header
        \\++ b/fake_new.zig
        \\++ /dev/null
        \\footer
        \\
    );

    const wt_hunks = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .hunks,
        .path = "src/patch_doc.txt",
    }, .{});
    try testing.expect(!wt_hunks.failed);
    try testing.expectEqual(@as(usize, 1), wt_hunks.total);
    try testing.expectEqualStrings("src/patch_doc.txt", row_str(wt_hunks.rows[0], "path"));
    const wt_snip = row_str(wt_hunks.rows[0], "snippet");
    try testing.expect(std.mem.find(u8, wt_snip, "--- a/fake_old.zig") != null);
    try testing.expect(std.mem.find(u8, wt_snip, "+++ b/fake_new.zig") != null);
    try testing.expect(std.mem.find(u8, wt_snip, "+++ /dev/null") != null);

    // Also verify `show` path (`rev = "HEAD"`) with diff.noprefix enabled.
    _ = try run_git(arena, io, &fx.env, fx.root, &.{ "add", "src/patch_doc.txt" });
    _ = try run_git(arena, io, &fx.env, fx.root, &.{ "commit", "-q", "-m", "Update patch doc" });
    const rev_hunks = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .hunks,
        .rev = "HEAD",
        .path = "src/patch_doc.txt",
    }, .{});
    try testing.expect(!rev_hunks.failed);
    try testing.expectEqual(@as(usize, 1), rev_hunks.total);
    try testing.expectEqualStrings("src/patch_doc.txt", row_str(rev_hunks.rows[0], "path"));
    const rev_snip = row_str(rev_hunks.rows[0], "snippet");
    try testing.expect(std.mem.find(u8, rev_snip, "--- a/fake_old.zig") != null);
    try testing.expect(std.mem.find(u8, rev_snip, "+++ b/fake_new.zig") != null);
}

test "git_query: blame rejects to_line == 0 when from_line is null" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try build_fixture(arena, io);
    defer fx.deinit();

    const direct = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .blame,
        .path = "src/alpha.zig",
        .to_line = 0,
    }, .{});
    try testing.expect(direct.failed);
    try testing.expect(std.mem.find(u8, direct.error_text, "Error:") != null);
    try testing.expect(std.mem.find(u8, direct.error_text, "to_line") != null);
    try testing.expect(std.mem.find(u8, direct.error_text, "Next step:") != null);

    const neg_json_req = try parse_json(arena,
        \\{"from": "blame", "path": "src/alpha.zig", "to_line": -3}
    );
    const from_json = try git_query.execute_json(io, arena, &fx.env, fx.root, neg_json_req, .{});
    try testing.expect(from_json.failed);
    try testing.expect(std.mem.find(u8, from_json.error_text, "Error:") != null);
    try testing.expect(std.mem.find(u8, from_json.error_text, "to_line") != null);
    try testing.expect(std.mem.find(u8, from_json.error_text, "Next step:") != null);
}

test "git_query: git_coupled caps pairs at COUPLED_PAIRS_MAX without UB" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var env = try make_git_env(arena, "Alice", "alice@example.org", "1700000100 +0000");
    _ = try run_git(arena, io, &env, root, &.{ "init", "-q", "-b", "main" });

    // Two oldest commits repeat the same overflow pair; `git log` reads them AFTER the 9 newer
    // batches fill COUPLED_PAIRS_MAX (10,000), exercising repeated overflow hits without UB.
    try write_file(io, tmp.dir, "overflow/a.zig", "pub const v = 1;\n");
    try write_file(io, tmp.dir, "overflow/b.zig", "pub const v = 1;\n");
    _ = try run_git(arena, io, &env, root, &.{ "add", "overflow/a.zig", "overflow/b.zig" });
    _ = try run_git(arena, io, &env, root, &.{ "commit", "-q", "-m", "Overflow pair 1" });

    try write_file(io, tmp.dir, "overflow/a.zig", "pub const v = 2;\n");
    try write_file(io, tmp.dir, "overflow/b.zig", "pub const v = 2;\n");
    _ = try run_git(arena, io, &env, root, &.{ "add", "overflow/a.zig", "overflow/b.zig" });
    _ = try run_git(arena, io, &env, root, &.{ "commit", "-q", "-m", "Overflow pair 2" });

    // 9 disjoint batches of 50 files each produce 9 * (50 * 49 / 2) = 11,025 > 10,000 pairs.
    var batch: usize = 0;
    while (batch < 9) : (batch += 1) {
        var idx: usize = 0;
        while (idx < 50) : (idx += 1) {
            const rel = try std.fmt.allocPrint(arena, "b{d}/f{d:0>2}.zig", .{ batch, idx });
            try write_file(io, tmp.dir, rel, "pub const v = 1;\n");
        }
        _ = try run_git(arena, io, &env, root, &.{ "add", "." });
        const msg = try std.fmt.allocPrint(arena, "Batch {d}", .{batch});
        _ = try run_git(arena, io, &env, root, &.{ "commit", "-q", "-m", msg });
    }

    // Re-touch one pair from the newest batch (tracked before cap) to verify accurate counting.
    try write_file(io, tmp.dir, "b8/f00.zig", "pub const v = 2;\n");
    try write_file(io, tmp.dir, "b8/f01.zig", "pub const v = 2;\n");
    _ = try run_git(arena, io, &env, root, &.{ "add", "b8/f00.zig", "b8/f01.zig" });
    _ = try run_git(arena, io, &env, root, &.{ "commit", "-q", "-m", "Repeat tracked pair" });

    const coupled = try git_query.execute(io, arena, &env, root, .{
        .table = .git_coupled,
        .limit = 5,
    }, .{});
    try testing.expect(!coupled.failed);
    try testing.expect(coupled.truncated);
    try testing.expect(coupled.total >= 1);
    try testing.expectEqualStrings("b8/f00.zig", row_str(coupled.rows[0], "file_a"));
    try testing.expectEqualStrings("b8/f01.zig", row_str(coupled.rows[0], "file_b"));
    try testing.expectEqual(@as(i64, 2), row_int(coupled.rows[0], "co_changes"));
}

test "git_query: empty paths still pass -- separator to disambiguate refs from worktree files" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try build_fixture(arena, io);
    defer fx.deinit();

    // Create a worktree file with the exact name of the `main` branch. Without `--`, Git fails
    // with "ambiguous argument 'main': both revision and filename".
    try write_file(io, fx.tmp.dir, "main", "worktree file colliding with branch name\n");

    const commits = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .commits,
        .rev = "main",
    }, .{});
    try testing.expect(!commits.failed);
    try testing.expectEqual(@as(usize, 3), commits.total);

    const diff = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .diff,
        .base = "main",
    }, .{});
    try testing.expect(!diff.failed);

    const coupled = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .git_coupled,
        .rev = "main",
    }, .{});
    try testing.expect(!coupled.failed);
    try testing.expect(coupled.total >= 1);
}

test "git_query: staged diff and hunks return index-only changes and reject invalid combinations" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fx = try build_fixture(arena, io);
    defer fx.deinit();

    // Fixture already has src/staged.zig (staged), src/solo.zig (unstaged), and src/untracked.zig.
    const diff_json = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"from\":\"diff\",\"staged\":true}",
        .{},
    );
    const staged_diff = try git_query.execute_json(io, arena, &fx.env, fx.root, diff_json, .{});
    try testing.expect(!staged_diff.failed);
    try testing.expectEqual(@as(usize, 1), staged_diff.total);
    try testing.expectEqualStrings("src/staged.zig", row_str(staged_diff.rows[0], "path"));
    try testing.expectEqualStrings("A", row_str(staged_diff.rows[0], "status"));

    const hunks_json = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"from\":\"hunks\",\"staged\":true,\"paths\":[\"src/staged.zig\"]}",
        .{},
    );
    const staged_hunks = try git_query.execute_json(io, arena, &fx.env, fx.root, hunks_json, .{});
    try testing.expect(!staged_hunks.failed);
    try testing.expectEqual(@as(usize, 1), staged_hunks.total);
    try testing.expectEqualStrings("src/staged.zig", row_str(staged_hunks.rows[0], "path"));
    const snippet = row_str(staged_hunks.rows[0], "snippet");
    try testing.expect(std.mem.find(u8, snippet, "+pub const STAGED = true;") != null);

    // Negative: staged on unsupported table and staged combined with rev.
    const bad_tbl = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .commits,
        .staged = true,
    }, .{});
    try testing.expect(bad_tbl.failed);
    try testing.expect(std.mem.find(u8, bad_tbl.text, "Error:") != null);
    try testing.expect(std.mem.find(u8, bad_tbl.text, "Next step:") != null);

    const bad_combo = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .diff,
        .staged = true,
        .rev = "HEAD",
    }, .{});
    try testing.expect(bad_combo.failed);
    try testing.expect(std.mem.find(u8, bad_combo.text, "Error:") != null);
}

/// A repository of one "needle" commit with `newer_count` empty commits after it.
fn build_history(arena: std.mem.Allocator, io: std.Io, newer_count: u32) !Fixture {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const env = try make_git_env(arena, "Alice", "alice@example.org", "1700000100 +0000");
    _ = try run_git(arena, io, &env, root, &.{ "init", "-q", "-b", "main" });
    const commit = [_][]const u8{ "commit", "-q", "--allow-empty", "-m" };
    _ = try run_git(arena, io, &env, root, &(commit ++ .{"Add the needle marker"}));
    const first_sha = std.mem.trim(
        u8,
        try run_git(arena, io, &env, root, &.{ "rev-parse", "HEAD" }),
        "\r\n",
    );
    for (0..newer_count) |index| {
        const subject = try std.fmt.allocPrint(arena, "Fill {d}", .{index});
        _ = try run_git(arena, io, &env, root, &(commit ++ .{subject}));
    }
    return .{
        .tmp = tmp,
        .root = root,
        .env = env,
        .first_sha = first_sha,
        .second_sha = "",
        .third_sha = "",
    };
}

test "git_query: a where on commits reads past the default window" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The needle commit is commit 51 from HEAD: one past the default window of 50.
    var fx = try build_history(arena, io, 50);
    defer fx.deinit();

    const hit = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .commits,
        .where = try parse_json(arena, "{\"subject\":{\"contains\":\"needle\"}}"),
    }, .{});
    try testing.expect(!hit.failed);
    try testing.expectEqual(1, hit.total);
    try testing.expectEqualStrings(fx.first_sha, row_str(hit.rows[0], "hash"));
}

test "git_query: commits name the window when the history has older commits" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 6 commits; the needle commit is the oldest.
    var fx = try build_history(arena, io, 5);
    defer fx.deinit();
    const window_note = "of the newest 3 commits " ++
        "(older commits not read; window=200 is the maximum)";

    // A limit above the window does not read more commits: the summary names the window.
    const cut = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .commits,
        .window = 3,
        .limit = 500,
        .select = &.{"subject"},
    }, .{});
    try testing.expectEqualStrings("summary: 3 commits rows " ++ window_note ++ "\n" ++
        "shown: all\n" ++
        "rows[3]{subject:raw}:\n" ++
        "  Fill 4\n" ++
        "  Fill 3\n" ++
        "  Fill 2\n", cut.text);

    // A where with no match in the window says which commits it read.
    const miss = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .commits,
        .window = 3,
        .where = try parse_json(arena, "{\"subject\":{\"contains\":\"needle\"}}"),
    }, .{});
    try testing.expectEqual(0, miss.total);
    try testing.expectEqualStrings(
        "summary: 0 commits rows " ++ window_note ++ "\nshown: all\n",
        miss.text,
    );

    // A window that holds the whole history has no note.
    const whole = try git_query.execute(io, arena, &fx.env, fx.root, .{
        .table = .commits,
        .window = 6,
        .where = try parse_json(arena, "{\"subject\":{\"contains\":\"needle\"}}"),
        .select = &.{"subject"},
    }, .{});
    try testing.expectEqualStrings("summary: 1 commits rows\n" ++
        "shown: all\n" ++
        "rows[1]{subject:raw}:\n" ++
        "  Add the needle marker\n", whole.text);
}
