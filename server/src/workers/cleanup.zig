//! The cleanup of what a run made: its worktree and its branch. One module for the rules,
//! the git work and the result (the readers use `next` too).
//!
//! Rules: a tree goes only after its run ended and its branch is in the base. A dirty tree or
//! a branch that is not merged waits for a person (`needs_you`), unless the parent approved
//! the removal. Git never forces: `git worktree remove` and `git branch -d`, never `--force`,
//! `-D` or a repository-wide prune. Removal is verified (the path and the git registry entry
//! are gone) before the run is saved `done`. The git work runs on a pool thread, like the
//! start's preparation.

const std = @import("std");
const Io = std.Io;
const run_module = @import("run.zig");

const Run = run_module.Run;
const Cleanup = run_module.Cleanup;

pub const OUTPUT_MAX = 64 * 1024;
pub const ERROR_MAX = 300;

/// What git says about a run's tree.
pub const Facts = struct {
    /// The branch is an ancestor of the base.
    merged: bool,
    /// The tree has changes or files git does not ignore.
    dirty: bool,
};

/// The next cleanup state of a run from its row and the facts (pure).
pub fn next(run: *const Run, facts: Facts) Cleanup {
    if (!run.state.terminal() or run.wt_path.len == 0) return run.cleanup;
    return switch (run.cleanup) {
        .done, .deleted, .none => run.cleanup,
        .approved => .approved,
        .waiting, .asked, .needs_you => if (facts.dirty)
            .needs_you
        else if (facts.merged)
            .approved
        else
            .waiting,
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

test "workers cleanup: the next state waits for the end and the merge; a dirty tree needs a person" {
    const clean_merged: Facts = .{ .merged = true, .dirty = false };
    const clean_open: Facts = .{ .merged = false, .dirty = false };
    const dirty: Facts = .{ .merged = true, .dirty = true };
    var run: Run = .{ .state = .running, .wt_path = "/w/a", .cleanup = .waiting };
    try testing.expectEqual(Cleanup.waiting, next(&run, clean_merged));
    run.state = .done;
    try testing.expectEqual(Cleanup.approved, next(&run, clean_merged));
    try testing.expectEqual(Cleanup.waiting, next(&run, clean_open));
    try testing.expectEqual(Cleanup.needs_you, next(&run, dirty));
    run.cleanup = .approved;
    try testing.expectEqual(Cleanup.approved, next(&run, dirty));
    run.cleanup = .done;
    try testing.expectEqual(Cleanup.done, next(&run, clean_merged));
    run.wt_path = "";
    run.cleanup = .waiting;
    try testing.expectEqual(Cleanup.waiting, next(&run, clean_merged));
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
    try testing.expectEqual(Cleanup.needs_you, next(&run, dirty_facts));
    // Without --force git keeps the dirty tree.
    const outcome = try remove(io, memory, &error_buffer, root, dirty_path, "ymir/b");
    try testing.expect(outcome == .refused);
    try testing.expect(std.mem.startsWith(u8, outcome.refused, "git worktree remove failed"));
    _ = try Io.Dir.cwd().statFile(io, dirty_path, .{});
}
