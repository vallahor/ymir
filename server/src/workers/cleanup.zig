//! The cleanup of what a run made: its worktree and its branch. One module for the rules,
//! the git work and the result (the readers use `next` too).
//!
//! Rules: a tree goes only after its run ended and its branch is in the base. A dirty tree or
//! a branch that is not merged waits: the parent is asked first, at most `CLEANUP_ASKS`
//! times; then only a person decides (`cleanup_why` starts with `needs you: `). An approval
//! of the parent or the person removes it. Git never forces: `git worktree remove` and `git branch -d`, never `--force`,
//! `-D` or a repository-wide prune. Removal is verified (the path and the git registry entry
//! are gone) before the run is saved `done`. The git work runs on a pool thread, like the
//! start's preparation.

const std = @import("std");
const Io = std.Io;
const run_module = @import("run.zig");

const Run = run_module.Run;
const Cleanup = run_module.Cleanup;
const Why = run_module.CleanupWhy;

pub const OUTPUT_MAX = 64 * 1024;
pub const ERROR_MAX = 300;

/// What git says about a run's tree.
pub const Facts = struct {
    /// The branch is an ancestor of the base.
    merged: bool,
    /// The tree has changes or files git does not ignore.
    dirty: bool,
};

/// The next cleanup step of a run: its state, its `cleanup_why`, and whether the parent is
/// asked now (the caller counts the ask in `cleanup_asks`).
pub const Next = struct {
    cleanup: Cleanup,
    why: []const u8,
    ask_parent: bool = false,
};

/// The next cleanup step of a run from its row and the facts (pure).
pub fn next(run: *const Run, facts: Facts) Next {
    const same: Next = .{ .cleanup = run.cleanup, .why = run.cleanup_why };
    if (!run.state.terminal() or run.wt_path.len == 0) return same;
    return switch (run.cleanup) {
        .done, .deleted, .none => same,
        .approved => .{ .cleanup = .approved, .why = Why.APPROVED },
        .waiting, .asked => if (!facts.dirty and facts.merged)
            .{ .cleanup = .approved, .why = Why.APPROVED }
        else if (run.cleanup_asks < run_module.CLEANUP_ASKS)
            .{ .cleanup = .waiting, .why = if (facts.dirty) Why.WAITS ++ "the worktree holds files" else Why.WAITS ++ "the branch is not merged", .ask_parent = true }
        else
            .{ .cleanup = .waiting, .why = if (facts.dirty) Why.NEEDS_YOU ++ "the worktree holds files" else Why.NEEDS_YOU ++ "the branch is not merged" },
    };
}

pub const Outcome = union(enum) {
    /// The path and the registry entry are gone.
    removed,
    /// Git refused or the removal is not verified; the text says why.
    refused: []const u8,
};

/// Runs `git` with `args` in `root`; true on exit 0. Output lives in `memory`.
fn git(io: Io, memory: []u8, root: []const u8, args: []const []const u8) !struct { ok: bool, stdout: []const u8, stderr: []const u8 } {
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    var argv: [12][]const u8 = undefined;
    argv[0] = "git";
    argv[1] = "-C";
    argv[2] = root;
    @memcpy(argv[3..][0..args.len], args);
    const result = try std.process.run(fixed.allocator(), io, .{
        .argv = argv[0 .. 3 + args.len],
        .stdout_limit = .limited(OUTPUT_MAX),
        .stderr_limit = .limited(OUTPUT_MAX),
    });
    return .{ .ok = result.term.success(), .stdout = result.stdout, .stderr = result.stderr };
}

/// Reads the facts of a tree (on a pool thread). `base` empty: HEAD of the root.
pub fn facts_of(io: Io, memory: []u8, root: []const u8, path: []const u8, branch: []const u8, base: []const u8) !Facts {
    const merged = if (branch.len == 0)
        true
    else
        (try git(io, memory, root, &.{ "merge-base", "--is-ancestor", branch, if (base.len == 0) "HEAD" else base })).ok;
    const status = try git(io, memory, path, &.{ "status", "--porcelain" });
    if (!status.ok) return error.GitFailed;
    return .{ .merged = merged, .dirty = std.mem.trim(u8, status.stdout, " \r\n").len != 0 };
}

/// Removes an approved tree and its branch, then verifies the removal (on a pool thread).
pub fn remove(io: Io, memory: []u8, error_buffer: []u8, root: []const u8, path: []const u8, branch: []const u8) !Outcome {
    const removed = try git(io, memory, root, &.{ "worktree", "remove", path });
    if (!removed.ok) return .{ .refused = first_line(error_buffer, "git worktree remove", removed.stderr) };
    if (branch.len != 0) {
        const deleted = try git(io, memory, root, &.{ "branch", "-d", branch });
        if (!deleted.ok) return .{ .refused = first_line(error_buffer, "git branch -d", deleted.stderr) };
    }
    // Verified, not assumed: no file at the path and no registry entry.
    if (Io.Dir.cwd().statFile(io, path, .{})) |_| {
        return .{ .refused = "the worktree path still exists" };
    } else |_| {}
    const list = try git(io, memory, root, &.{ "worktree", "list", "--porcelain" });
    var lines = std.mem.splitScalar(u8, list.stdout, '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        if (count > 4096) break;
        if (std.mem.startsWith(u8, line, "worktree ") and std.mem.eql(u8, line["worktree ".len..], path))
            return .{ .refused = "git still lists the worktree" };
    }
    return .removed;
}

fn first_line(buffer: []u8, what: []const u8, stderr: []const u8) []const u8 {
    const line = std.mem.sliceTo(std.mem.trim(u8, stderr, " \r\n"), '\n');
    return std.fmt.bufPrint(buffer, "{s} failed: {s}", .{ what, line[0..@min(line.len, ERROR_MAX / 2)] }) catch what;
}

const testing = std.testing;

test "workers cleanup: the next step waits for the end and the merge; the parent is asked, then a person" {
    const clean_merged: Facts = .{ .merged = true, .dirty = false };
    const clean_open: Facts = .{ .merged = false, .dirty = false };
    const dirty: Facts = .{ .merged = true, .dirty = true };
    var run: Run = .{ .state = .running, .wt_path = "/w/a", .cleanup = .waiting };
    try testing.expectEqual(Cleanup.waiting, next(&run, clean_merged).cleanup);
    run.state = .done;
    try testing.expectEqual(Cleanup.approved, next(&run, clean_merged).cleanup);
    try testing.expectEqualStrings("approved: cleaning up", next(&run, clean_merged).why);
    // Not merged: the parent is asked, CLEANUP_ASKS times; then the why says a person decides.
    const open = next(&run, clean_open);
    try testing.expectEqual(Cleanup.waiting, open.cleanup);
    try testing.expect(open.ask_parent);
    try testing.expectEqualStrings("cleanup waits for approval: the branch is not merged", open.why);
    run.cleanup_asks = run_module.CLEANUP_ASKS;
    const after = next(&run, clean_open);
    try testing.expect(!after.ask_parent);
    try testing.expectEqualStrings("needs you: the branch is not merged", after.why);
    try testing.expectEqualStrings("needs you: the worktree holds files", next(&run, dirty).why);
    // The legacy `asked` value is still read as a wait.
    run.cleanup = .asked;
    try testing.expectEqual(Cleanup.approved, next(&run, clean_merged).cleanup);
    run.cleanup = .approved;
    try testing.expectEqual(Cleanup.approved, next(&run, dirty).cleanup);
    run.cleanup = .done;
    try testing.expectEqual(Cleanup.done, next(&run, clean_merged).cleanup);
    run.wt_path = "";
    run.cleanup = .waiting;
    try testing.expectEqual(Cleanup.waiting, next(&run, clean_merged).cleanup);
}

test "workers cleanup: the state is JSON text in the run data; none is the empty text" {
    var run: Run = .{ .id = "yw_1", .cleanup = .waiting, .cleanup_why = "needs you: x", .cleanup_asks = 2 };
    const data = try run.encode(testing.allocator);
    defer testing.allocator.free(data);
    try testing.expect(std.mem.find(u8, data, "\"cleanup\":\"waiting\",\"cleanup_why\":\"needs you: x\",\"cleanup_asks\":2") != null);
    var back = try Run.decode(testing.allocator, data);
    defer back.deinit(testing.allocator);
    try testing.expectEqual(Cleanup.waiting, back.cleanup);
    try testing.expect(back.needs_you());
    run.cleanup = .none;
    const empty = try run.encode(testing.allocator);
    defer testing.allocator.free(empty);
    try testing.expect(std.mem.find(u8, empty, "\"cleanup\":\"\"") != null);
    var none = try Run.decode(testing.allocator, empty);
    defer none.deinit(testing.allocator);
    try testing.expectEqual(Cleanup.none, none.cleanup);
    try testing.expectError(error.BadRow, Run.decode(testing.allocator, "{\"cleanup\":\"needs_you\"}"));
}

test "workers cleanup: a merged clean tree is removed and verified; a dirty one is not forced" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const memory = try testing.allocator.alloc(u8, 4 * OUTPUT_MAX);
    defer testing.allocator.free(memory);
    var error_buffer: [ERROR_MAX]u8 = undefined;
    _ = try git(io, memory, root, &.{ "init", "-q" });
    try testing.expect((try git(io, memory, root, &.{ "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init" })).ok);

    var path_buffer: [1024]u8 = undefined;
    const merged_path = try std.fmt.bufPrint(&path_buffer, "{s}/wt_a", .{root});
    try testing.expect((try git(io, memory, root, &.{ "worktree", "add", "-q", "-b", "ymir/a", merged_path, "HEAD" })).ok);
    const facts = try facts_of(io, memory, root, merged_path, "ymir/a", "");
    try testing.expect(facts.merged and !facts.dirty);
    try testing.expectEqual(Outcome.removed, try remove(io, memory, &error_buffer, root, merged_path, "ymir/a"));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, merged_path, .{}));

    var dirty_buffer: [1024]u8 = undefined;
    const dirty_path = try std.fmt.bufPrint(&dirty_buffer, "{s}/wt_b", .{root});
    try testing.expect((try git(io, memory, root, &.{ "worktree", "add", "-q", "-b", "ymir/b", dirty_path, "HEAD" })).ok);
    try tmp.dir.writeFile(io, .{ .sub_path = "wt_b/new.txt", .data = "work" });
    const dirty_facts = try facts_of(io, memory, root, dirty_path, "ymir/b", "");
    try testing.expect(dirty_facts.dirty);
    const run: Run = .{ .state = .done, .wt_path = dirty_path, .cleanup = .waiting };
    try testing.expect(next(&run, dirty_facts).ask_parent);
    // Without --force git keeps the dirty tree.
    const outcome = try remove(io, memory, &error_buffer, root, dirty_path, "ymir/b");
    try testing.expect(outcome == .refused);
    try testing.expect(std.mem.startsWith(u8, outcome.refused, "git worktree remove failed"));
    _ = try Io.Dir.cwd().statFile(io, dirty_path, .{});
}
