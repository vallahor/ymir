//! The cleanup of what a run made: its worktree and its branch. One module for the rules,
//! the git work and the result (the readers use `next` too).
//!
//! Rules: a tree goes only after its run ended and its branch is in the base. Build outputs
//! never hold it (`cleanup_artifacts.zig`): git takes ignored files with the tree. A dirty tree or
//! a branch that is not merged waits: the parent is asked first, at most `CLEANUP_ASKS`
//! times; then only a person decides (`cleanup_why` starts with `needs you: `). An approval
//! of the parent or the person removes it. Git never forces worktree removal (`git worktree
//! remove`, never `--force` or a repository-wide prune) except on a person's discard (`--force`,
//! `-D`). Direct-ancestor branches delete with `git branch -d`; only a clean, non-live, non-held
//! run's own `ymir/<run_id>` branch proven patch-equivalent via `git cherry` (0 `+` commits)
//! deletes with `git branch -D`. Removal is
//! verified (the path and the git registry entry
//! are gone) before the run is saved `done`. The git work runs on a pool thread, like the
//! start's preparation.
//!
//! Each check of an ended run's tree first trims its build folders, merged or not
//! (`cleanup_artifacts.trim_build_folders`); so does the first sweep after the host start for
//! a tree that waits for a person. A tree that a live run uses is never trimmed. The sweeps
//! also watch the free disk and tell the session roots of the live runs once per fall to a
//! worse level (docs/resource-strategy.md section 3, user decision of 2026-12-03).

const std = @import("std");
const Io = std.Io;
const run_module = @import("run.zig");
const scheduler_module = @import("scheduler.zig");
const actor_module = @import("actor.zig");
const db_module = @import("db.zig");
const prep_module = @import("prep.zig");
const Token = @import("../loop/loop.zig").Token;
const retained = @import("retained_tree.zig");
const commitments = @import("commitments.zig");
const paths = @import("../platform/paths.zig");
const artifacts = @import("cleanup_artifacts.zig");
const build_gate = @import("../harness/build_gate.zig");
const branch_ledger = @import("branch_ledger.zig");
const created_paths = @import("created_paths.zig");
const sqlite = @import("../store/sqlite.zig");

const Run = run_module.Run;
const Cleanup = run_module.Cleanup;
const How = run_module.CleanupHow;
const Why = run_module.CleanupWhy;
const Scheduler = scheduler_module;

pub const OUTPUT_MAX = retained.OUTPUT_BYTES_MAX;
pub const ERROR_MAX = 300;
/// The sender of a person's decision (the app or the command line writes the request row).
pub const PERSON = "user";
/// Checks at once; more runs wait for the next sweep.
pub const CLEAN_MAX = 4;
/// The time between two sweeps of the runs that wait; `kick` starts one sooner.
pub const CHECK_MS: i64 = 30_000;
/// The memory of one check: git's argv, environment and captured output.
const JOB_MEMORY = 4 * OUTPUT_MAX;
const WHY_MAX = prep_module.PATH_MAX + artifacts.HELD_BYTES_MAX + 256;
/// Sessions that hear one disk notice.
const DISK_RECIPIENTS_MAX = 8;
/// The time between two disk samples. A kick starts a sweep sooner, not a disk sample: the
/// reference samples on a schedule too (src/gui/app_disk.odin:173-175 at a0301b53d).
pub const DISK_SAMPLE_MS: i64 = CHECK_MS;
/// Trees whose last status the cleaner keeps; past it the oldest entry goes.
const STATUS_CACHE_MAX = 32;

/// How a run's branch is merged into its base branch.
pub const MergeKind = enum {
    none,
    ancestor,
    patch_equivalent,
};

/// What git says about a run's tree.
pub const Facts = struct {
    /// The branch is merged into the base (direct ancestor or patch-equivalent).
    merged: bool,
    /// How the branch was classified as merged into the base.
    merge_kind: MergeKind = .none,
    /// The tree has changes, untracked files or ignored files that are not build outputs.
    dirty: bool,
    /// The paths that hold the tree (`cleanup_artifacts.tree_work`); "" when it is clean.
    held: []const u8 = "",
};

/// The next cleanup step of a run: its state and its `cleanup_why`. No mail goes to the
/// parent: the why tells what waits, in the run's status.
pub const Next = struct {
    cleanup: Cleanup,
    why: []const u8,
};

/// The next cleanup step of a run from its row and the facts (pure). `buffer` holds the
/// text of a held tree.
pub fn next(run: *const Run, facts: Facts, buffer: *[WHY_MAX]u8) Next {
    const same: Next = .{ .cleanup = run.cleanup, .why = run.cleanup_why };
    if (!run.state.terminal() or run.wt_path.len == 0) return same;
    return switch (run.cleanup) {
        .done, .deleted, .none => same,
        // Git never forces: a dirty tree stays even when approved, and a person decides.
        .approved => if (facts.dirty)
            .{
                .cleanup = .approved,
                .why = held_text(buffer, Why.NEEDS_YOU, run.wt_path, facts.held),
            }
        else
            .{ .cleanup = .approved, .why = Why.APPROVED },
        .waiting, .asked => if (!facts.dirty and facts.merged)
            .{ .cleanup = .approved, .why = Why.APPROVED }
        else if (run.cleanup_asks < run_module.CLEANUP_ASKS)
            .{ .cleanup = .waiting, .why = if (facts.dirty)
                held_text(buffer, "", run.wt_path, facts.held)
            else
                Why.WAITS ++ "the branch is not merged" }
        else
            .{ .cleanup = .waiting, .why = if (facts.dirty)
                held_text(buffer, Why.NEEDS_YOU, run.wt_path, facts.held)
            else
                Why.NEEDS_YOU ++ "the branch is not merged" },
    };
}

/// The hold of a tree with work in it. The prefix is empty while the parent decides.
/// reference: src/subagent_host/cleanup.odin:498 (the text) at a0301b53d.
fn held_text(
    buffer: *[WHY_MAX]u8,
    comptime prefix: []const u8,
    path: []const u8,
    held: []const u8,
) []const u8 {
    std.debug.assert(path.len <= prep_module.PATH_MAX);
    std.debug.assert(held.len <= artifacts.HELD_BYTES_MAX);
    return std.mem.print(buffer, prefix ++ "physical cleanup held: {s} has uncommitted, " ++
        "untracked or ignored files that are not build outputs ({s}); source acceptance " ++
        "is separate", .{ path, held }) catch unreachable;
}

/// Closed set of host-side reasons a cleanup route refuses to delete a run's tree/branch.
pub const CleanupRefusal = enum {
    not_merged_not_saved,
    dirty_tree,
    run_live,
    needs_person,
};

/// Inputs to the host-side merged-or-saved route guard (`check_route_delete`).
pub const RouteCleanupCheck = struct {
    run_id: []const u8,
    base: []const u8,
    live: bool,
    facts: Facts,
    has_verified_bundle: bool,
    person_approved: bool = false,
};

/// Evaluates whether a cleanup route may delete a run's worktree and branch.
/// Precedence: `run_live` > `dirty_tree` > `needs_person` > `not_merged_not_saved`.
pub fn check_route_delete(check: RouteCleanupCheck) ?CleanupRefusal {
    if (check.live) return .run_live;
    if (check.facts.dirty) return .dirty_tree;
    if (check.facts.held.len > 0 and !check.person_approved) return .needs_person;
    if (!check.facts.merged and !check.has_verified_bundle) return .not_merged_not_saved;
    return null;
}

/// Formats actionable model-visible refusal text for a `CleanupRefusal` variant.
pub fn cleanup_refusal_text(
    gpa: std.mem.Allocator,
    refusal: CleanupRefusal,
    run_id: []const u8,
    base: []const u8,
) ![]u8 {
    return switch (refusal) {
        .not_merged_not_saved => std.fmt.allocPrint(
            gpa,
            "subagent.cleanup: {s} branch is not in {s} and has no verified bundle; " ++
                "subagent.handoff{{id=\"{s}\", save=true}} or merge it first.",
            .{ run_id, base, run_id },
        ),
        .dirty_tree => std.fmt.allocPrint(
            gpa,
            "subagent.cleanup: {s} has uncommitted changes; " ++
                "commit, stash, or inspect before deleting.",
            .{run_id},
        ),
        .run_live => std.fmt.allocPrint(
            gpa,
            "subagent.cleanup: {s} is still running; " ++
                "subagent.wait{{ids={{\"{s}\"}}}} or subagent.cancel{{id=\"{s}\"}} first.",
            .{ run_id, run_id, run_id },
        ),
        .needs_person => std.fmt.allocPrint(
            gpa,
            "subagent.cleanup: {s} is held and requires person approval before deleting.",
            .{run_id},
        ),
    };
}

/// Reports whether `run_id` has a recorded bundle in `branch_ledger` at `bundle_path_for`
/// that exists on disk as a non-empty regular file and passes `git bundle verify`.
/// Propagates database, unexpected stat, and unexpected verify errors.
pub fn has_verified_bundle_for_run(
    db: *sqlite.Db,
    gpa: std.mem.Allocator,
    io: Io,
    repo_root: []const u8,
    run_id: []const u8,
) !bool {
    if (run_id.len == 0 or repo_root.len == 0) return false;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const row = (try branch_ledger.get(db.*, arena.allocator(), run_id)) orelse return false;
    if (row.bundle.len == 0) return false;
    var expected_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const expected_path = branch_ledger.bundle_path_for(&expected_buf, repo_root, run_id) orelse
        return false;
    if (!std.mem.eql(u8, row.bundle, expected_path)) return false;
    const stat = Io.Dir.cwd().statFile(io, row.bundle, .{ .follow_symlinks = false }) catch |err| {
        return switch (err) {
            error.FileNotFound, error.NotDir => false,
            else => err,
        };
    };
    if (stat.kind != .file or stat.size == 0) return false;
    const memory = try arena.allocator().alloc(u8, 64 * 1024);
    branch_ledger.verify_bundle(io, memory, repo_root, row.bundle) catch |err| {
        return switch (err) {
            error.BundleVerifyFailed, error.BundleFailed => false,
            else => err,
        };
    };
    return true;
}

/// Why a sender may not decide a cleanup.
pub const Refusal = error{ NotWaiting, PersonOnly, NotDecider, AsksSpent };

/// The text of a refusal, as the request reply and the request row give it.
pub fn refusal_text(refusal: Refusal) []const u8 {
    return switch (refusal) {
        error.NotWaiting => "the run does not wait for its cleanup",
        error.PersonOnly => "only a person keeps or retries a cleanup",
        error.NotDecider => "only the run's parent or a person decides its cleanup",
        error.AsksSpent => "the asks are spent: a person decides now",
    };
}

/// Fails when `sender` may not decide `how` on `run`. The parent approves while the asks
/// last; a person decides at any time; keep and retry are a person's only.
pub fn may_decide(run: *const Run, sender: []const u8, how: How) Refusal!void {
    if (!run.state.terminal() or run.wt_path.len == 0) return error.NotWaiting;
    switch (run.cleanup) {
        .waiting, .asked, .approved => {},
        .none, .done, .deleted => return error.NotWaiting,
    }
    const person = std.mem.eql(u8, sender, PERSON);
    if (person) return;
    if (how != .approve) return error.PersonOnly;
    if (!std.mem.eql(u8, sender, run.parent)) return error.NotDecider;
    if (run.needs_you()) return error.AsksSpent;
}

/// Why a removal did not happen.
pub const Refused = union(enum) {
    /// `git worktree remove` failed: the first line of its stderr.
    git: []const u8,
    /// The path is still there after git removed the tree.
    path_exists,
    /// Git still lists the tree after it removed it.
    still_listed,
    /// Moving `.ymir/local/runs/<id>/` to the project runs folder failed.
    evidence_move: []const u8,
    /// No verified git bundle was written before deleting the branch.
    no_bundle,
    /// `git bundle verify` failed for the written bundle.
    bundle_verify_failed,
    /// The git bundle exceeded `branch_ledger.BUNDLE_BYTES_MAX`; the commits of the branch
    /// whose patch is not in the base.
    bundle_too_large: u32,

    /// The text of the refusal; `buffer` holds a git line.
    pub fn text(refused: Refused, buffer: []u8) []const u8 {
        return switch (refused) {
            .git => |line| std.mem.print(
                buffer,
                "git worktree remove failed: {s}",
                .{line[0..@min(line.len, ERROR_MAX / 2)]},
            ) catch "git worktree remove",
            .path_exists => "the worktree path still exists",
            .still_listed => "git still lists the worktree",
            .evidence_move => |reason| std.mem.print(
                buffer,
                "evidence move failed: {s}",
                .{reason[0..@min(reason.len, ERROR_MAX / 2)]},
            ) catch "evidence move failed",
            .no_bundle => branch_ledger.bundle_refusal_text(buffer, error.BundleFailed, 0),
            .bundle_verify_failed => branch_ledger.bundle_refusal_text(
                buffer,
                error.BundleVerifyFailed,
                0,
            ),
            .bundle_too_large => |count| branch_ledger.bundle_refusal_text(
                buffer,
                error.BundleTooLarge,
                count,
            ),
        };
    }
};

pub const Outcome = union(enum) {
    /// The path and the registry entry are gone; true: the branch is deleted too (a branch
    /// that is not merged stays: `git branch -d` keeps it).
    removed: bool,
    /// Git refused or the removal is not verified.
    refused: Refused,
};

const git = retained.git;

/// Reads the facts of a tree (on a pool thread). `base` empty: HEAD of the root.
/// `held_buffer` holds the paths that hold the tree. `ended`: the run ended, so the
/// regenerable folders of a merged tree are deleted before the check (user decision:
/// docs/resource-strategy.md 4.2 step 3).
pub fn facts_of(
    io: Io,
    memory: []u8,
    root: []const u8,
    path: []const u8,
    branch: []const u8,
    base: []const u8,
    held_buffer: *[artifacts.HELD_BYTES_MAX]u8,
    ended: bool,
) !Facts {
    const merge_kind = try merge_kind_of(io, memory, root, branch, base);
    var worktrees_buffer: [prep_module.PATH_MAX + 32]u8 = undefined;
    const worktrees = worktrees_of(&worktrees_buffer, root) orelse return error.PathTooLong;
    return facts_read(io, memory, worktrees, path, "", merge_kind, held_buffer, ended);
}

/// The folder of the run trees of the repository at `root`. Null: the path does not fit.
pub fn worktrees_of(buffer: *[prep_module.PATH_MAX + 32]u8, root: []const u8) ?[]const u8 {
    const sep = std.fs.path.sep;
    return std.mem.print(buffer, "{s}{c}.ymir{c}local{c}worktrees", .{ root, sep, sep, sep }) catch
        null;
}

/// Parses bounded `git cherry` stdout. Returns `.patch_equivalent` only when stdout is
/// non-empty, not truncated, ends with `'\n'`, has at least one commit line, and every line is
/// `"- <full-hex-oid>"` (zero `"+ "` unmerged commits and no malformed lines).
pub fn parse_git_cherry(stdout: []const u8) MergeKind {
    if (stdout.len == 0 or stdout.len >= OUTPUT_MAX) return .none;
    if (stdout[stdout.len - 1] != '\n') return .none;
    const body = stdout[0 .. stdout.len - 1];
    var lines = std.mem.splitScalar(u8, body, '\n');
    var matched_commits: usize = 0;
    while (lines.next()) |raw_line| {
        const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
            raw_line[0 .. raw_line.len - 1]
        else
            raw_line;
        const oid = std.mem.cutPrefix(u8, line, "- ") orelse return .none;
        if (oid.len != 40 and oid.len != 64) return .none;
        for (oid) |ch| {
            if (!std.ascii.isHex(ch)) return .none;
        }
        matched_commits += 1;
    }
    return if (matched_commits > 0) .patch_equivalent else .none;
}

/// Classifies how `branch` is merged into `base` (no branch: `.ancestor`).
/// Falls back to `git cherry -- <base> <branch>` only when `merge-base --is-ancestor` fails.
pub fn merge_kind_of(
    io: Io,
    memory: []u8,
    root: []const u8,
    branch: []const u8,
    base: []const u8,
) !MergeKind {
    if (branch.len == 0) return .ancestor;
    const base_ref = if (base.len == 0) "HEAD" else base;
    if (branch[0] == '-' or base_ref[0] == '-') return .none;
    if ((try git(io, memory, root, &.{ "merge-base", "--is-ancestor", branch, base_ref })) ==
        .succeeded)
    {
        return .ancestor;
    }
    const cherry = git(
        io,
        memory,
        root,
        &.{ "cherry", "--", base_ref, branch },
    ) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .none,
    };
    return switch (cherry) {
        .succeeded => |stdout| parse_git_cherry(stdout),
        .failed => .none,
    };
}

/// True when `branch` is merged into `base` (direct ancestor or patch-equivalent; no branch: true).
pub fn merged_of(
    io: Io,
    memory: []u8,
    root: []const u8,
    branch: []const u8,
    base: []const u8,
) !bool {
    return (try merge_kind_of(io, memory, root, branch, base)) != .none;
}

/// True only when `branch` is the exact managed branch `ymir/<run_id>` for a non-empty `run_id`.
fn is_run_branch(branch: []const u8, run_id: []const u8) bool {
    if (run_id.len == 0) return false;
    const suffix = std.mem.cutPrefix(u8, branch, "ymir/") orelse return false;
    return std.mem.eql(u8, suffix, run_id);
}

/// The facts of a tree whose merge state is known: git status, after the deletion of the
/// regenerable folders of a merged ended tree in `worktrees`.
fn facts_read(
    io: Io,
    memory: []u8,
    worktrees: []const u8,
    path: []const u8,
    run_id: []const u8,
    merge_kind: MergeKind,
    held_buffer: *[artifacts.HELD_BYTES_MAX]u8,
    ended: bool,
) !Facts {
    const merged = merge_kind != .none;
    if (ended and merged) _ = try artifacts.delete_regenerable(io, memory, worktrees, path);
    const held = (try artifacts.tree_work_for_run(io, memory, path, run_id, held_buffer)) orelse
        return error.GitFailed;
    return .{
        .merged = merged,
        .merge_kind = merge_kind,
        .dirty = held.len != 0,
        .held = held,
    };
}

/// Removes an approved tree and its branch, then verifies the removal (on a pool thread).
/// Writes and verifies any needed bounded bundle BEFORE removing the worktree or branch.
/// `force`: a person's discard (`--force`, `-D`).
pub fn remove(
    io: Io,
    memory: []u8,
    root: []const u8,
    path: []const u8,
    branch: []const u8,
    bundle_path: []const u8,
    options: branch_ledger.BundleOptions,
    force: bool,
) !Outcome {
    return remove_for_run(io, memory, root, path, branch, bundle_path, options, "", force, null);
}

pub fn remove_for_run(
    io: Io,
    memory: []u8,
    root: []const u8,
    path: []const u8,
    branch: []const u8,
    bundle_path: []const u8,
    options: branch_ledger.BundleOptions,
    run_id: []const u8,
    force: bool,
    evidence_out: ?*EvidenceMoved,
) !Outcome {
    const moved = move_run_evidence(io, root, path, run_id) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .{ .refused = .{ .evidence_move = @errorName(err) } },
    };
    if (evidence_out) |dst| dst.* = moved;
    const patch_equivalent_own_branch = !force and
        is_run_branch(branch, run_id) and
        (try merge_kind_of(io, memory, root, branch, options.base)) == .patch_equivalent;
    var prepared: ?branch_ledger.PreparedBundle = null;
    if (branch.len != 0 and !patch_equivalent_own_branch) {
        var diagnostics: branch_ledger.BundleDiagnostics = .{};
        var bundle_options = options;
        bundle_options.diagnostics = &diagnostics;
        prepared = branch_ledger.prepare_bundle(
            io,
            memory,
            root,
            branch,
            bundle_path,
            bundle_options,
        ) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.BundleVerifyFailed => return .{ .refused = .bundle_verify_failed },
            error.BundleTooLarge => return .{
                .refused = .{ .bundle_too_large = diagnostics.unmerged_commits },
            },
            else => return .{ .refused = .no_bundle },
        };
    }
    const removed = if (force)
        try git(io, memory, root, &.{ "worktree", "remove", "--force", path })
    else
        try git(io, memory, root, &.{ "worktree", "remove", path });
    switch (removed) {
        .succeeded => {},
        .failed => |stderr| {
            if (prepared) |p| {
                if (p.outcome == .written) branch_ledger.delete_file_quiet(io, p.path);
            }
            return .{ .refused = .{ .git = std.mem.sliceTo(
                std.mem.trim(u8, stderr, " \r\n"),
                '\n',
            ) } };
        },
    }
    var branch_deleted = false;
    if (branch.len != 0) {
        if (patch_equivalent_own_branch) {
            const kind = try merge_kind_of(io, memory, root, branch, options.base);
            branch_deleted = switch (kind) {
                .patch_equivalent => (try git(
                    io,
                    memory,
                    root,
                    &.{ "branch", "-D", "--", branch },
                )) == .succeeded,
                .ancestor => (try git(
                    io,
                    memory,
                    root,
                    &.{ "branch", "-d", "--", branch },
                )) == .succeeded,
                .none => false,
            };
        } else {
            branch_deleted = true;
            branch_ledger.delete_branch_prepared(
                io,
                memory,
                root,
                branch,
                prepared.?,
                force,
            ) catch |err| switch (err) {
                error.BranchDeleteFailed => branch_deleted = false,
                error.Canceled => return error.Canceled,
                else => return .{ .refused = .no_bundle },
            };
        }
    }
    // Verified, not assumed: no file at the path and no registry entry.
    if (Io.Dir.cwd().statFile(io, path, .{})) |_| {
        return .{ .refused = .path_exists };
    } else |_| {}
    // A failed list gives no entries.
    const list = switch (try git(io, memory, root, &.{ "worktree", "list", "--porcelain" })) {
        .succeeded => |stdout| stdout,
        .failed => "",
    };
    var lines = std.mem.splitScalar(u8, list, '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) {
        if (count > 4096) break;
        if (std.mem.startsWith(u8, line, "worktree ") and
            std.mem.eql(u8, line["worktree ".len..], path))
            return .{ .refused = .still_listed };
    }
    return .{ .removed = branch_deleted };
}

/// One check of a run's tree on a pool thread; the run's fields are copied in.
const Job = struct {
    /// `trim`: only the build folders of a tree that waits for a person.
    const Phase = enum { check, remove, trim };

    used: bool = false,
    io: Io = undefined,
    index: u32 = 0,
    memory: []u8 = &.{},
    root: []const u8 = "",
    phase: Phase = .check,
    before: Run = .{},
    before_buffer: [8 * prep_module.PATH_MAX]u8 = undefined,
    source: retained.Generation = .{},
    retained: bool = false,
    worktree_removed: bool = false,
    branch_removed: bool = false,
    recorded_wt_removed: bool = false,
    recorded_branch_removed: bool = false,
    /// Worktree and branch were verified absent from disk and Git during a startup trim.
    already_gone: bool = false,
    evidence_moved: EvidenceMoved = .{},
    merged: bool = false,
    merge_kind: MergeKind = .none,
    bundle_path_buffer: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined,
    bundle_path: []const u8 = "",
    /// The run as the check began.
    from: Cleanup = .none,
    state: run_module.State = .done,
    asks: u32 = 0,
    /// A person's discard: remove with force, no facts needed.
    force: bool = false,
    /// No live run uses the tree: its build folders may go.
    trim: bool = false,
    /// Set when a resume arrives while this job is in flight so build folders are kept.
    skip_trim: std.atomic.Value(bool) = .init(false),
    path_buffer: [prep_module.PATH_MAX]u8 = undefined,
    path: []const u8 = "",
    branch_buffer: [prep_module.PATH_MAX]u8 = undefined,
    branch: []const u8 = "",
    base_buffer: [prep_module.PATH_MAX]u8 = undefined,
    base: []const u8 = "",
    error_buffer: [ERROR_MAX]u8 = undefined,
    why_buffer: [WHY_MAX]u8 = undefined,
    held_buffer: [artifacts.HELD_BYTES_MAX]u8 = undefined,
    /// The stamp of the clean status that the last check of the tree read (null: none, or a
    /// kick asks for git). A dirty status never serves: the user can delete the files that
    /// hold the tree without a change of the stamp.
    cached: ?artifacts.Stamp = null,
    /// The stamp of a status that this check read from git (null: the cache served it).
    stamp: ?artifacts.Stamp = null,
    /// The status that this check read holds the tree: the cache drops the tree's entry.
    dirty: bool = false,
    /// The result.
    cleanup: Cleanup = .none,
    why: []const u8 = "",
    /// The host's stop cancelled git: the job has no result.
    canceled: bool = false,
};

/// Checks the runs whose cleanup waits, off the scheduler's thread, and removes an approved
/// tree. Each result goes back to the scheduler as `cleaned`.
pub const Cleaner = struct {
    gpa: std.mem.Allocator,
    io: Io,
    executor: prep_module.Executor,
    /// The project root: the repository of the trees.
    root: []const u8,
    /// Tokens `token_base + slot` come back from the executor.
    token_base: Token,
    jobs: [CLEAN_MAX]Job = @splat(.{}),
    memory: []u8,
    /// The next sweep; 0: at the next call.
    check_at_ms: i64 = 0,
    /// Where the sweeps read the free disk for the disk notices.
    disk: Disk = .none,
    /// The disk level that the session roots heard last.
    disk_level: build_gate.Level = .ok,
    /// The first sweeps after the host starts trim trees that wait for a person and
    /// reconcile any whose worktree and branch are already absent.
    trim_start: bool = true,
    /// Next entry index for the startup `.trim` pass so more than `CLEAN_MAX` `needs_you`
    /// runs are each visited once without starving later entries.
    trim_cursor: usize = 0,
    /// Round-robin start index for `.check` runs so persistent waiting runs cannot starve
    /// later entries past `CLEAN_MAX`.
    check_cursor: usize = 0,
    disk_at_ms: i64 = 0,
    /// A kick came: the next sweep reads each tree's status from git, not from `statuses`.
    refresh: bool = false,
    /// The stamp of the last clean status of each tree.
    statuses: []Status,
    /// The entry that a new tree takes when all are used.
    status_next: u32 = 0,

    pub fn init(
        gpa: std.mem.Allocator,
        io: Io,
        executor: prep_module.Executor,
        root: []const u8,
        token_base: Token,
    ) error{OutOfMemory}!Cleaner {
        const memory = try gpa.alloc(u8, CLEAN_MAX * JOB_MEMORY);
        errdefer gpa.free(memory);
        const statuses = try gpa.alloc(Status, STATUS_CACHE_MAX);
        @memset(statuses, .{});
        return .{
            .gpa = gpa,
            .io = io,
            .executor = executor,
            .root = root,
            .token_base = token_base,
            .memory = memory,
            .statuses = statuses,
        };
    }

    /// Call it after the executor has no job of this Cleaner left.
    pub fn deinit(cleaner: *Cleaner) void {
        cleaner.gpa.free(cleaner.statuses);
        cleaner.gpa.free(cleaner.memory);
        cleaner.* = undefined;
    }

    /// The next `sweep` checks at once (a run ended, a decision came) and reads each tree's
    /// status from git again.
    pub fn kick(cleaner: *Cleaner) void {
        cleaner.check_at_ms = 0;
        cleaner.refresh = true;
    }

    fn status_of(cleaner: *const Cleaner, path: []const u8) ?*const Status {
        for (cleaner.statuses) |*status| {
            if (status.path_size != 0 and std.mem.eql(u8, status.path(), path)) return status;
        }
        return null;
    }

    /// Keeps the stamp of a clean status that a check read from git, in the tree's entry or a
    /// new one. Null (a dirty status): the tree's entry goes, so the next check reads git.
    fn status_put(cleaner: *Cleaner, path: []const u8, clean: ?artifacts.Stamp) void {
        std.debug.assert(path.len <= prep_module.PATH_MAX);
        if (path.len == 0) return;
        const found: ?*Status = for (cleaner.statuses) |*status| {
            if (status.path_size != 0 and std.mem.eql(u8, status.path(), path)) break status;
        } else null;
        const stamp = clean orelse {
            if (found) |status| status.path_size = 0;
            return;
        };
        const status: *Status = if (found) |status| status else for (cleaner.statuses) |*status| {
            if (status.path_size == 0) break status;
        } else taken: {
            const status = &cleaner.statuses[cleaner.status_next];
            cleaner.status_next = (cleaner.status_next + 1) % STATUS_CACHE_MAX;
            break :taken status;
        };
        @memcpy(status.path_buffer[0..path.len], path);
        status.path_size = @intCast(path.len);
        status.stamp = stamp;
    }

    pub fn busy(cleaner: *const Cleaner) bool {
        for (cleaner.jobs) |job| if (job.used) return true;
        return false;
    }

    pub fn reserves(cleaner: *const Cleaner, index: u32) bool {
        for (cleaner.jobs) |job| if (job.used and job.index == index) return true;
        return false;
    }

    /// A job of the run that a cleanup decision must wait for. A trim decides nothing, and
    /// deletes only build folders: a person's decision does not wait for it.
    pub fn decides(cleaner: *const Cleaner, index: u32) bool {
        for (cleaner.jobs) |job| {
            if (job.used and job.index == index and job.phase != .trim) return true;
        }
        return false;
    }

    /// Check artifacts too: an orphan or a second run can name the same tree or branch.
    pub fn reserves_artifacts(cleaner: *const Cleaner, path: []const u8, branch: []const u8) bool {
        for (cleaner.jobs) |job| {
            if (!job.used) continue;
            if (path.len != 0 and std.mem.eql(u8, job.path, path)) return true;
            if (branch.len != 0 and std.mem.eql(u8, job.branch, branch)) return true;
        }
        return false;
    }

    /// Prevents any in-flight cleanup job for `index` or `wt_path` from deleting build folders
    /// when a resume arrives (for example `subagent.handoff{restart=true}`).
    pub fn suppress_trim(cleaner: *Cleaner, index: u32, wt_path: []const u8) void {
        for (&cleaner.jobs) |*job| {
            if (!job.used) continue;
            const same_path = wt_path.len != 0 and std.mem.eql(u8, job.path, wt_path);
            if (job.index == index or same_path) {
                job.skip_trim.store(true, .release);
            }
        }
    }

    pub fn owns(cleaner: *const Cleaner, token: Token) bool {
        return token >= cleaner.token_base and token < cleaner.token_base + CLEAN_MAX;
    }

    /// Starts a check for each run whose cleanup waits for git (not for a person), while
    /// jobs are free. Runs at most once per `CHECK_MS` unless kicked.
    pub fn sweep(cleaner: *Cleaner, scheduler: *Scheduler, now_ms: i64) void {
        if (now_ms < cleaner.check_at_ms) return;
        cleaner.check_at_ms = now_ms + CHECK_MS;
        // statvfs runs on this thread: at most once per DISK_SAMPLE_MS, a kick or not. The
        // level of the last sample stays in `disk_level` until the next one.
        if (cleaner.disk != .none and now_ms >= cleaner.disk_at_ms) {
            cleaner.disk_at_ms = now_ms + DISK_SAMPLE_MS;
            const disk_free: ?u64 = switch (cleaner.disk) {
                .none => null,
                .folder => |folder| build_gate.free_bytes(folder),
                .fixed => |free| free,
            };
            if (disk_free) |free| {
                cleaner.watch_disk(scheduler, free) catch |err| std.log.warn(
                    "subagents: the disk notice was not sent: {t}",
                    .{err},
                );
            }
        }
        const entries = scheduler.actor.entries.items;
        if (cleaner.trim_start) {
            var i = cleaner.trim_cursor;
            while (i < entries.len) : (i += 1) {
                const run = &entries[i].run;
                if (!run.state.terminal() or run.wt_path.len == 0) continue;
                if (run.retry_at != 0 or run.wt_restoring) continue;
                switch (run.cleanup) {
                    .waiting, .asked, .approved => {},
                    .none, .done, .deleted => continue,
                }
                if (!run.needs_you()) continue;
                if (tree_live(scheduler, run.wt_path)) continue;
                const index: u32 = @intCast(i);
                if (cleaner.reserves(index)) continue;
                if (cleaner.reserves_artifacts(run.wt_path, run.wt_branch)) continue;
                // All jobs busy: `trim_start` and `trim_cursor` stay for the next sweep.
                const slot = for (cleaner.jobs, 0..) |job, s| {
                    if (!job.used) break s;
                } else return;
                if (cleaner.begin(@intCast(slot), index, run, .trim, true)) {
                    cleaner.trim_cursor = i + 1;
                }
            }
            cleaner.trim_start = false;
            cleaner.trim_cursor = 0;
        }
        if (entries.len > 0) {
            const start = cleaner.check_cursor % entries.len;
            for (0..entries.len) |offset| {
                const i = (start + offset) % entries.len;
                const run = &entries[i].run;
                if (!run.state.terminal() or run.wt_path.len == 0) continue;
                if (run.retry_at != 0 or run.wt_restoring) continue;
                switch (run.cleanup) {
                    .waiting, .asked, .approved => {},
                    .none, .done, .deleted => continue,
                }
                if (run.needs_you()) continue;
                const index: u32 = @intCast(i);
                if (cleaner.reserves(index)) continue;
                if (cleaner.reserves_artifacts(run.wt_path, run.wt_branch)) continue;
                // All jobs busy: resume `.check` scanning from `i` on the next sweep.
                const slot = for (cleaner.jobs, 0..) |job, s| {
                    if (!job.used) break s;
                } else {
                    cleaner.check_cursor = i;
                    return;
                };
                const live = tree_live(scheduler, run.wt_path);
                if (cleaner.begin(@intCast(slot), index, run, .check, !live)) {
                    cleaner.check_cursor = (i + 1) % entries.len;
                }
            }
        } else {
            cleaner.check_cursor = 0;
        }
        cleaner.refresh = false;
    }

    /// Tells the session roots of the live runs when the disk falls to a worse level: one
    /// notice per fall, never per sample (resource-strategy.md section 3); a rise sends none.
    /// With no live run nobody hears it, and the level waits for the next sample.
    pub fn watch_disk(cleaner: *Cleaner, scheduler: *Scheduler, free: u64) Scheduler.Error!void {
        const floor = build_gate.FLOOR_BYTES_DEFAULT;
        const level = build_gate.level_of(cleaner.disk_level, free, floor);
        if (!build_gate.worse(level, cleaner.disk_level)) {
            cleaner.disk_level = level;
            return;
        }
        var arena_state: std.heap.ArenaAllocator = .init(cleaner.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const text = (try build_gate.level_notice(arena, level, free, floor)).?;
        var recipients: [DISK_RECIPIENTS_MAX][]const u8 = undefined;
        var count: u32 = 0;
        for (scheduler.actor.entries.items, 0..) |*entry, i| {
            if (entry.run.state.terminal()) continue;
            const session = scheduler.actor.session_of(@intCast(i));
            if (session.len == 0) continue;
            const recipient = try arena.print("{s}{s}", .{ actor_module.SESSION_PREFIX, session });
            const known = for (recipients[0..count]) |seen| {
                if (std.mem.eql(u8, seen, recipient)) break true;
            } else false;
            if (known) continue;
            // More sessions than the limit: the first ones hear it.
            if (count == DISK_RECIPIENTS_MAX) break;
            recipients[count] = recipient;
            count += 1;
        }
        if (count == 0) return;
        const critical = level == .critical;
        for (recipients[0..count]) |recipient| {
            _ = try db_module.mail_send(scheduler.db, .{
                .event_kind = if (critical) .urgent else .notice,
                .priority = if (critical) .interrupt else .first,
                .sender = db_module.SENDER_YMIR,
                .recipient = recipient,
                .text = text,
                .urgent = critical,
            }, scheduler.clock.wall_ms());
            if (scheduler.options.ring) |ring| ring.ring_fn(ring.context, recipient);
        }
        cleaner.disk_level = level;
    }

    fn begin(
        cleaner: *Cleaner,
        slot: u32,
        index: u32,
        run: *const Run,
        phase: Job.Phase,
        trim: bool,
    ) bool {
        const job = &cleaner.jobs[slot];
        if (run.wt_path.len > prep_module.PATH_MAX or run.wt_branch.len > prep_module.PATH_MAX or
            run.wt_base.len > prep_module.PATH_MAX) return false;
        job.* = .{
            .used = true,
            .io = cleaner.io,
            .index = index,
            .root = cleaner.root,
            .phase = phase,
            .from = run.cleanup,
            .state = run.state,
            .asks = run.cleanup_asks,
            .force = std.mem.eql(u8, run.cleanup_why, Why.DISCARDING),
            .trim = trim,
            .memory = cleaner.memory[slot * JOB_MEMORY ..][0..JOB_MEMORY],
        };
        job.path = copy(&job.path_buffer, run.wt_path);
        job.branch = copy(&job.branch_buffer, run.wt_branch);
        job.base = copy(&job.base_buffer, run.wt_base);
        if (!cleaner.refresh) {
            if (cleaner.status_of(run.wt_path)) |status| job.cached = status.stamp;
        }
        var fixed: std.heap.FixedBufferAllocator = .init(&job.before_buffer);
        job.before = .{
            .wt_path = job.path,
            .wt_branch = job.branch,
            .wt_base = job.base,
            .state = run.state,
            .cleanup = run.cleanup,
            .attempts = run.attempts,
            .cleanup_asks = run.cleanup_asks,
        };
        inline for (.{ "id", "parent", "cleanup_why", "wt_ref", "wt_tip", "wt_repo", "wt_saved_path", "wt_identity", "wt_admin_identity" }) |field| {
            @field(job.before, field) = fixed.allocator().dupe(u8, @field(run, field)) catch {
                job.* = .{};
                return false;
            };
        }
        // A full or stopping executor frees the job: the next sweep tries again.
        cleaner.executor.submit(.{
            .run = run_job,
            .context = job,
            .token = cleaner.token_base + slot,
        }) catch |err| switch (err) {
            error.QueueFull, error.Stopping => {
                job.* = .{};
                return false;
            },
        };
        return true;
    }

    /// The same reservation spans the check, the owner-side commit and the removal job.
    pub fn finish(cleaner: *Cleaner, scheduler: *Scheduler, token: Token) Scheduler.Error!void {
        const job = &cleaner.jobs[@intCast(token - cleaner.token_base)];
        std.debug.assert(job.used);
        var submitted = false;
        const index = job.index;
        defer if (!submitted) {
            job.* = .{};
            // A resume that came while the check held the run goes now.
            scheduler.resume_release(index);
        };
        if (job.index >= scheduler.actor.entries.items.len or job.canceled) return;
        // A fact about the tree, whoever owns the run now.
        if (job.stamp) |stamp| {
            cleaner.status_put(job.path, if (job.dirty) null else stamp);
            job.stamp = null;
        }
        // Continue the startup `.trim` pass without waiting a full `CHECK_MS` per batch.
        if (job.phase == .trim and cleaner.trim_start) cleaner.check_at_ms = 0;
        // A trim decides nothing unless the worktree and branch were verified absent.
        if (job.phase == .trim and !job.already_gone) return;
        const run = scheduler.actor.get(job.index);
        if (!same_owner(run, &job.before)) {
            cleaner.kick();
            return;
        }
        if (job.phase == .check and job.retained) {
            const refusal = cleaner.confirm(scheduler, job) catch |err| switch (err) {
                error.Canceled => return,
                else => retained.Refusal.save_failed,
            };
            if (refusal) |why| {
                job.why = why.cleanup_text();
            } else {
                job.phase = .remove;
                cleaner.executor.submit(.{
                    .run = run_job,
                    .context = job,
                    .token = token,
                }) catch return;
                submitted = true;
                return;
            }
        }
        const now = scheduler.clock.wall_ms();
        if (job.merged or job.branch_removed) {
            _ = branch_ledger.mark_merged(
                scheduler.db,
                cleaner.io,
                run.id,
                now,
            ) catch |err| {
                std.log.warn("subagents: branch ledger merged update for {s} failed: {t}", .{
                    run.id,
                    err,
                });
            };
        }
        if (job.merged) {
            const root = if (job.root.len > 0) job.root else scheduler.options.project_root;
            var merge_arena: std.heap.ArenaAllocator = .init(cleaner.gpa);
            defer merge_arena.deinit();
            const unowned = commitments.on_lane_merge_from_roots(
                scheduler.db,
                merge_arena.allocator(),
                cleaner.io,
                scheduler.options.state_root,
                root,
                "",
                run.id,
                run.wt_tip,
                now,
            );
            if (unowned.len > 0) {
                job.why = append_why(&job.why_buffer, job.why, unowned);
            }
        }
        if (job.evidence_moved.created_run_folder) {
            var dst_buf: [prep_module.PATH_MAX + 128]u8 = undefined;
            if (std.mem.print(&dst_buf, "{s}/.ymir/local/runs/{s}", .{ job.root, run.id })) |p| {
                created_paths.record(scheduler.db, run.id, .run_folder, p, now) catch |err| {
                    std.log.warn("subagents: created_paths run_folder for {s} failed: {t}", .{
                        run.id,
                        err,
                    });
                };
            } else |_| {}
        }
        if (job.evidence_moved.created_run_out) {
            var out_buf: [prep_module.PATH_MAX + 128]u8 = undefined;
            if (std.mem.print(&out_buf, "{s}/.ymir/local/runs/{s}/out", .{
                job.root,
                run.id,
            })) |p| {
                created_paths.record(scheduler.db, run.id, .run_out, p, now) catch |err| {
                    std.log.warn("subagents: created_paths run_out for {s} failed: {t}", .{
                        run.id,
                        err,
                    });
                };
            } else |_| {}
        }
        if (job.evidence_moved.removed_src and job.path.len != 0) {
            var src_buf: [prep_module.PATH_MAX + 128]u8 = undefined;
            if (std.mem.print(&src_buf, "{s}/.ymir/local/runs/{s}", .{ job.path, run.id })) |p| {
                _ = created_paths.mark_removed(
                    scheduler.db,
                    run.id,
                    .run_folder,
                    p,
                    now,
                ) catch |err| {
                    std.log.warn("subagents: created_paths evidence removal for {s} failed: {t}", .{
                        run.id,
                        err,
                    });
                };
            } else |_| {}
        }
        if (job.bundle_path.len != 0) {
            _ = branch_ledger.set_bundle(scheduler.db, run.id, job.bundle_path) catch |err| {
                std.log.warn("subagents: branch ledger bundle update for {s} failed: {t}", .{
                    run.id,
                    err,
                });
            };
            created_paths.record(scheduler.db, run.id, .bundle, job.bundle_path, now) catch |err| {
                std.log.warn("subagents: created_paths bundle for {s} failed: {t}", .{
                    run.id,
                    err,
                });
            };
        }
        if (job.worktree_removed or job.recorded_wt_removed) {
            _ = created_paths.mark_removed(
                scheduler.db,
                run.id,
                .worktree,
                job.path,
                now,
            ) catch |err| {
                std.log.warn("subagents: created_paths worktree removal for {s} failed: {t}", .{
                    run.id,
                    err,
                });
            };
        }
        if ((job.branch_removed or job.recorded_branch_removed) and job.branch.len != 0) {
            _ = created_paths.mark_removed(
                scheduler.db,
                run.id,
                .branch,
                job.branch,
                now,
            ) catch |err| {
                std.log.warn("subagents: created_paths branch removal for {s} failed: {t}", .{
                    run.id,
                    err,
                });
            };
        }
        if (job.worktree_removed or job.already_gone) {
            try run.set(scheduler.actor.gpa, "wt_path", "");
            if (job.branch_removed or job.already_gone) {
                try run.set(scheduler.actor.gpa, "wt_branch", "");
            }
        }
        try scheduler.send(.{ .cleaned = .{
            .run = job.index,
            .from = job.from,
            .cleanup = job.cleanup,
            .why = job.why,
        } });
    }

    fn confirm(cleaner: *Cleaner, scheduler: *Scheduler, job: *const Job) !?retained.Refusal {
        const source = job.source.fields(job.branch);
        if (!try save_source(scheduler, job, &source)) return .owner_changed;
        var scratch: std.heap.ArenaAllocator = .init(cleaner.gpa);
        defer scratch.deinit();
        const rows = db_module.run_cleanup_owners(scheduler.db, scratch.allocator()) catch
            return .owner_changed;
        if (rows.len > db_module.ROWS_MAX) return .owner_changed;
        var found = false;
        for (rows) |*row| {
            if (std.mem.eql(u8, row.id, job.before.id)) {
                if (!same_owner(row, &job.before) or !same_source(row, &source)) return .owner_changed;
                found = true;
            } else if (try blocks_source(cleaner.io, row, &job.before, source.wt_saved_path)) {
                return .owner_changed;
            }
        }
        if (!found) return .owner_changed;
        for (scheduler.actor.entries.items) |*entry| {
            if (try blocks_source(cleaner.io, &entry.run, &job.before, source.wt_saved_path))
                return .owner_changed;
        }
        var buffer: [prep_module.PATH_MAX]u8 = undefined;
        const cwd_size = std.process.currentPath(cleaner.io, &buffer) catch return .owner_changed;
        if (paths.is_inside(.native, buffer[0..cwd_size], source.wt_saved_path)) return .owner_changed;
        if (try uses_path(cleaner.io, cleaner.root, source.wt_saved_path, true)) return .owner_changed;
        return null;
    }
};

/// The stamp of the last clean status of one tree (`path_size` 0: unused).
const Status = struct {
    path_buffer: [prep_module.PATH_MAX]u8 = undefined,
    path_size: u16 = 0,
    stamp: artifacts.Stamp = .{},

    fn path(status: *const Status) []const u8 {
        return status.path_buffer[0..status.path_size];
    }
};

/// Where a cleaner reads the free disk.
pub const Disk = union(enum) {
    /// No disk notices.
    none,
    /// The volume of this folder.
    folder: []const u8,
    /// A fixed reading in bytes (a test host).
    fixed: u64,
};

/// A live run works in `path`: nothing in it may be deleted.
fn tree_live(scheduler: *Scheduler, path: []const u8) bool {
    if (path.len == 0) return false;
    for (scheduler.actor.entries.items, 0..) |*entry, i| {
        const live_or_resuming = !entry.run.state.terminal() or
            entry.run.retry_at != 0 or
            scheduler.resume_waits(@intCast(i));
        if (live_or_resuming and std.mem.eql(u8, entry.run.wt_path, path)) return true;
    }
    var statement = scheduler.db.prepare(
        "SELECT 1 FROM run WHERE " ++
            "(state IN ('queued', 'running', 'sleeping') OR " ++
            "coalesce(json_extract(data, '$.retry_at'), 0) > 0) " ++
            "AND json_extract(data, '$.wt_path') = ?1 LIMIT 1",
    ) catch return true;
    defer statement.finalize();
    statement.bind_text(1, path) catch return true;
    return statement.step() catch true;
}

fn same_owner(current: *const Run, before: *const Run) bool {
    if (current.state != before.state or current.cleanup != before.cleanup or
        current.cleanup_asks != before.cleanup_asks or current.attempts != before.attempts or
        current.retry_at != 0 or current.wt_restoring) return false;
    inline for (.{ "id", "parent", "wt_path", "wt_branch", "wt_base", "cleanup_why" }) |field| {
        if (!std.mem.eql(u8, @field(current, field), @field(before, field))) return false;
    }
    return true;
}

const SOURCE_FIELDS = .{ "wt_ref", "wt_tip", "wt_repo", "wt_saved_path", "wt_identity", "wt_admin_identity" };

fn same_source(current: *const Run, saved: *const Run) bool {
    inline for (SOURCE_FIELDS) |field| {
        if (!std.mem.eql(u8, @field(current, field), @field(saved, field))) return false;
    }
    return true;
}

/// Save against the durable original row, not a stale pool snapshot. Publish the owned
/// strings to the actor only after SQLite confirms the transaction; keep the existing answer.
fn save_source(scheduler: *Scheduler, job: *const Job, source: *const Run) db_module.Error!bool {
    const gpa = scheduler.actor.gpa;
    const run = scheduler.actor.get(job.index);
    if (!same_source(run, &job.before)) return false;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var staged = try run.clone(gpa);
    defer staged.deinit(gpa);
    inline for (SOURCE_FIELDS) |field| try staged.set(gpa, field, @field(source, field));
    const db = scheduler.db;
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    const rows = try db_module.run_cleanup_owners(db, scratch.allocator());
    if (rows.len > db_module.ROWS_MAX) return false;
    for (rows) |*row| {
        if (std.mem.eql(u8, row.id, run.id)) {
            if (!same_owner(row, &job.before) or !same_source(row, &job.before)) return false;
            break;
        }
    } else return false;
    try db_module.run_put(db, gpa, &staged, scheduler.actor.session_of(job.index), null);
    try db.commit();
    committed = true;
    inline for (SOURCE_FIELDS) |field| std.mem.swap([]const u8, &@field(run, field), &@field(staged, field));
    return true;
}

fn uses_path(io: Io, path: []const u8, tree: []const u8, hold_if_unknown: bool) retained.Error!bool {
    if (path.len == 0) return false;
    var buffer: [prep_module.PATH_MAX]u8 = undefined;
    const resolved = (try retained.canonical(io, path, &buffer)) orelse return hold_if_unknown;
    return paths.is_inside(.native, resolved, tree);
}

fn blocks_source(io: Io, run: *const Run, owner: *const Run, tree: []const u8) retained.Error!bool {
    if (std.mem.eql(u8, run.id, owner.id)) return false;
    const live = !run.state.terminal();
    if (live and (std.mem.eql(u8, run.id, owner.parent) or std.mem.eql(u8, run.of, owner.id)))
        return true;
    if (live and try uses_path(io, run.cwd, tree, true)) return true;
    if (live and run.wt_branch.len != 0 and std.mem.eql(u8, run.wt_branch, owner.wt_branch))
        return true;
    if (!live and std.mem.eql(u8, run.of, owner.id)) return false;
    return uses_path(io, run.wt_path, tree, live);
}

fn append_why(buffer: *[WHY_MAX]u8, current: []const u8, extra: []const u8) []const u8 {
    if (extra.len == 0) return current;
    var saved: [WHY_MAX]u8 = undefined;
    const base_len = @min(current.len, saved.len);
    @memcpy(saved[0..base_len], current[0..base_len]);
    const base = saved[0..base_len];
    if (base.len == 0) {
        return std.mem.print(buffer, "{s}", .{extra}) catch current;
    }
    return std.mem.print(buffer, "{s}; {s}", .{ base, extra }) catch current;
}

fn copy(buffer: []u8, text: []const u8) []const u8 {
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

/// Runs on a pool thread: touches only the job, git and the files.
fn run_job(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    switch (job.phase) {
        .remove => return remove_retained(job),
        .trim => return trim_or_reconcile(job),
        .check => {},
    }
    job.cleanup = job.from;
    if (job.force) {
        const bpath = branch_ledger.bundle_path_for(
            &job.bundle_path_buffer,
            job.root,
            job.before.id,
        ) orelse "";
        const outcome = remove_for_run(
            job.io,
            job.memory,
            job.root,
            job.path,
            job.branch,
            bpath,
            .{ .base = job.base },
            job.before.id,
            true,
            &job.evidence_moved,
        ) catch |err| switch (err) {
            error.Canceled => {
                job.canceled = true;
                return;
            },
            else => {
                job.why = std.mem.print(
                    &job.why_buffer,
                    Why.PENDING ++ "git did not run: {t}",
                    .{err},
                ) catch (Why.PENDING ++ "git did not run");
                return;
            },
        };
        switch (outcome) {
            .removed => |branch_deleted| {
                job.recorded_wt_removed = true;
                job.recorded_branch_removed = branch_deleted;
                if (branch_deleted and bpath.len != 0) {
                    if (Io.Dir.cwd().statFile(job.io, bpath, .{})) |_| {
                        job.bundle_path = bpath;
                    } else |_| {}
                }
                job.cleanup = .done;
                job.why = Why.DISCARDED;
            },
            .refused => |refused| job.why = std.mem.print(&job.why_buffer, Why.NEEDS_YOU ++
                "{s}", .{refused.text(&job.error_buffer)}) catch (Why.NEEDS_YOU ++ "git refused"),
        }
        return;
    }
    const facts = check_facts(job) catch |err| switch (err) {
        error.Canceled => {
            job.canceled = true;
            return;
        },
        else => {
            if (job.from == .approved) {
                var buffer: [prep_module.PATH_MAX]u8 = undefined;
                const decision = retained.repository(job.io, job.memory, job.path, &buffer) catch {
                    job.canceled = true;
                    return;
                };
                if (decision) |why| {
                    job.why = why.cleanup_text();
                    return;
                }
            }
            job.why = std.mem.print(
                &job.why_buffer,
                Why.PENDING ++ "git status failed in {s}: {t}",
                .{ job.path, err },
            ) catch (Why.PENDING ++ "git status failed");
            return;
        },
    };
    const run: Run = .{
        .state = job.state,
        .wt_path = job.path,
        .cleanup = job.from,
        .cleanup_asks = job.asks,
    };
    job.merged = facts.merged;
    job.merge_kind = facts.merge_kind;
    const step = next(&run, facts, &job.why_buffer);
    job.cleanup = step.cleanup;
    job.why = step.why;
    if (step.cleanup != .approved or facts.dirty) return;
    const refused = retained.retain(job.io, job.memory, job.root, &job.before, &job.source) catch {
        job.canceled = true;
        return;
    };
    if (refused) |why| {
        job.why = why.cleanup_text();
    } else {
        job.retained = true;
    }
}

/// The facts of the job's tree. A clean status of the last check serves while the tree's
/// index, HEAD and merge state are as that check left them; else the build folders are trimmed
/// and git reads the status again. A dirty status is read again at each check, so files that
/// the user deleted free the tree and the held paths stay current.
fn check_facts(job: *Job) !Facts {
    var stamp = (try artifacts.stamp_of(job.io, job.path)) orelse return error.NotWorktree;
    const merge_kind = try merge_kind_of(job.io, job.memory, job.root, job.branch, job.base);
    stamp.merged = merge_kind != .none;
    if (job.cached) |cached| {
        if (std.meta.eql(cached, stamp)) return .{
            .merged = stamp.merged,
            .merge_kind = merge_kind,
            .dirty = false,
        };
    }
    trim_tree(job);
    if (job.canceled) return error.Canceled;
    var worktrees_buffer: [prep_module.PATH_MAX + 32]u8 = undefined;
    const worktrees = worktrees_of(&worktrees_buffer, job.root) orelse return error.PathTooLong;
    const facts = try facts_read(
        job.io,
        job.memory,
        worktrees,
        job.path,
        job.before.id,
        merge_kind,
        &job.held_buffer,
        job.state.terminal(),
    );
    // git status can write the index: the next check meets the stamp after the read.
    var after = (try artifacts.stamp_of(job.io, job.path)) orelse return facts;
    after.merged = stamp.merged;
    job.stamp = after;
    job.dirty = facts.dirty;
    return facts;
}

/// Deletes the build folders of the job's tree when no live run uses it. A refusal of the
/// policy deletes nothing, and the check goes on as before.
fn trim_tree(job: *Job) void {
    if (!job.trim or job.skip_trim.load(.acquire)) return;
    var buffer: [prep_module.PATH_MAX + 32]u8 = undefined;
    const worktrees = worktrees_of(&buffer, job.root) orelse return;
    _ = artifacts.trim_build_folders(
        job.io,
        job.memory,
        worktrees,
        job.path,
        job.state.terminal(),
    ) catch |err| switch (err) {
        error.Canceled => job.canceled = true,
    };
}

/// Trims build folders for a `needs_you` run whose worktree still exists, or marks the run
/// reconciled when both its worktree (filesystem and Git registry) and branch are verified absent.
/// Any uncertain filesystem or Git error fails closed and leaves the run untouched.
fn trim_or_reconcile(job: *Job) void {
    var joined_buf: [prep_module.PATH_MAX]u8 = undefined;
    const full = if (std.fs.path.isAbsolute(job.path))
        job.path
    else
        std.mem.print(&joined_buf, "{s}/{s}", .{ job.root, job.path }) catch {
            trim_tree(job);
            return;
        };
    if (Io.Dir.cwd().statFile(job.io, full, .{ .follow_symlinks = false })) |_| {
        trim_tree(job);
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.Canceled => {
            job.canceled = true;
            return;
        },
        else => {
            trim_tree(job);
            return;
        },
    }
    if (verify_absent(job, full)) {
        job.already_gone = true;
        job.recorded_wt_removed = true;
        job.recorded_branch_removed = job.branch.len != 0;
        job.cleanup = .done;
        job.why = Why.ALREADY_GONE;
    }
}
/// Canonicalizes `full` even when the final component does not exist on disk by resolving its
/// parent directory when present. Returns `null` on non-absolute paths or unexpected I/O errors.
fn canonical_absent_path(
    io: Io,
    full: []const u8,
    buf: *[prep_module.PATH_MAX]u8,
) retained.Error!?[]const u8 {
    if (!std.fs.path.isAbsolute(full)) return null;
    const parent = std.fs.path.dirname(full) orelse return full;
    const base = std.fs.path.basename(full);
    if (Io.Dir.cwd().statFile(io, parent, .{ .follow_symlinks = false })) |_| {
        var parent_buf: [prep_module.PATH_MAX]u8 = undefined;
        const real_parent = (try retained.canonical(io, parent, &parent_buf)) orelse return null;
        return std.mem.print(buf, "{s}/{s}", .{ real_parent, base }) catch null;
    } else |err| switch (err) {
        error.FileNotFound => return full,
        error.Canceled => return error.Canceled,
        else => return null,
    }
}

/// Checks that `check_path` is absent from Git's worktree registry without failing closed on
/// unrelated prunable worktrees whose directories are missing on disk.
fn worktree_registry_absent(
    io: Io,
    memory: []u8,
    repo: []const u8,
    check_path: []const u8,
) retained.Error!bool {
    if (!std.fs.path.isAbsolute(check_path)) return false;
    if (Io.Dir.cwd().statFile(io, check_path, .{ .follow_symlinks = false })) |_| {
        return false;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.Canceled => return error.Canceled,
        else => return false,
    }
    const res = git(io, memory, repo, &.{
        "worktree", "list", "--porcelain", "-z",
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    const bytes = switch (res) {
        .succeeded => |stdout| stdout,
        .failed => return false,
    };
    if (!std.mem.startsWith(u8, bytes, "worktree ") or !std.mem.endsWith(u8, bytes, "\x00\x00")) {
        return false;
    }
    var records = std.mem.splitScalar(u8, bytes, 0);
    while (records.next()) |record| {
        const path = std.mem.cutPrefix(u8, record, "worktree ") orelse continue;
        if (std.mem.eql(u8, path, check_path)) return false;
        if (!std.fs.path.isAbsolute(path)) return false;
        var path_buf: [prep_module.PATH_MAX]u8 = undefined;
        const resolved = if (try retained.canonical(io, path, &path_buf)) |real|
            real
        else blk: {
            if (Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |_| {
                return false;
            } else |err| switch (err) {
                error.FileNotFound => {},
                error.Canceled => return error.Canceled,
                else => return false,
            }
            break :blk (try canonical_absent_path(io, path, &path_buf)) orelse return false;
        };
        if (std.mem.eql(u8, resolved, check_path)) return false;
    }
    return true;
}

/// Verifies that `full` is absent from the filesystem and Git worktree registry, and that
/// `job.branch` (if any) no longer exists under `refs/heads/`. Fails closed on any error.
fn verify_absent(job: *Job, full: []const u8) bool {
    var canonical_buf: [prep_module.PATH_MAX]u8 = undefined;
    const check_path = (canonical_absent_path(job.io, full, &canonical_buf) catch {
        job.canceled = true;
        return false;
    }) orelse return false;
    var repo_buf: [prep_module.PATH_MAX]u8 = undefined;
    const repo_refusal = retained.repository(job.io, job.memory, job.root, &repo_buf) catch {
        job.canceled = true;
        return false;
    };
    if (repo_refusal != null) return false;
    const repo = std.mem.sliceTo(&repo_buf, 0);
    const wt_absent = worktree_registry_absent(job.io, job.memory, repo, check_path) catch {
        job.canceled = true;
        return false;
    };
    if (!wt_absent) return false;
    if (job.branch.len != 0 and !std.mem.eql(u8, job.branch, "HEAD")) {
        var ref_buf: [prep_module.PATH_MAX + 32]u8 = undefined;
        const ref = std.mem.print(&ref_buf, "refs/heads/{s}", .{job.branch}) catch return false;
        const res = git(job.io, job.memory, repo, &.{
            "for-each-ref", "--format=%(refname)", "--", ref,
        }) catch |err| switch (err) {
            error.Canceled => {
                job.canceled = true;
                return false;
            },
            else => return false,
        };
        switch (res) {
            .succeeded => |stdout| {
                var lines = std.mem.splitScalar(u8, stdout, '\n');
                while (lines.next()) |line| {
                    const trimmed = std.mem.trim(u8, line, " \r");
                    if (std.mem.eql(u8, trimmed, ref)) return false;
                }
            },
            .failed => return false,
        }
    }
    return true;
}

fn remove_retained(job: *Job) void {
    const saved = job.source.fields(job.branch);
    const refused = retained.ready_to_remove(job.io, job.memory, &saved, job.before.id) catch {
        job.canceled = true;
        return;
    };
    if (refused) |why| {
        job.why = why.cleanup_text();
        return;
    }
    job.evidence_moved = move_run_evidence(
        job.io,
        job.root,
        saved.wt_saved_path,
        job.before.id,
    ) catch |err| {
        if (err == error.Canceled) {
            job.canceled = true;
            return;
        }
        job.why = std.mem.print(
            &job.why_buffer,
            Why.NEEDS_YOU ++ "evidence move failed: {t}",
            .{err},
        ) catch (Why.NEEDS_YOU ++ "evidence move failed");
        return;
    };
    const outcome = git(job.io, job.memory, saved.wt_repo, &.{
        "worktree", "remove", "--", saved.wt_saved_path,
    }) catch |err| switch (err) {
        error.Canceled => {
            job.canceled = true;
            return;
        },
        else => {
            job.why = Why.PENDING ++ "git did not run";
            return;
        },
    };
    if (outcome == .failed) {
        const refusal: Refused = .{ .git = std.mem.sliceTo(outcome.failed, '\n') };
        job.why = std.mem.print(&job.why_buffer, Why.PENDING ++ "{s}", .{
            refusal.text(&job.error_buffer),
        }) catch (Why.PENDING ++ "git refused");
        return;
    }
    const absent = retained.registry_absent(job.io, job.memory, saved.wt_repo, saved.wt_saved_path) catch {
        job.canceled = true;
        return;
    };
    if (!absent) {
        job.why = Why.PENDING ++ "removal not verified in filesystem and Git registry";
        return;
    }
    job.worktree_removed = true;
    const bpath = branch_ledger.bundle_path_for(
        &job.bundle_path_buffer,
        job.root,
        job.before.id,
    ) orelse "";
    job.branch_removed = if (job.merge_kind == .patch_equivalent)
        remove_patch_equivalent_branch(
            job.io,
            job.memory,
            &saved,
            job.before.id,
            job.base,
        ) catch false
    else
        retained.remove_merged_branch(
            job.io,
            job.memory,
            &saved,
            job.before.id,
            job.base,
            bpath,
        ) catch false;
    if (job.branch_removed and bpath.len != 0) {
        if (Io.Dir.cwd().statFile(job.io, bpath, .{})) |_| {
            job.bundle_path = bpath;
        } else |_| {}
    }
    job.cleanup = .done;
    job.why = if (job.branch_removed)
        std.mem.print(&job.why_buffer, "removed: {s} and the branch {s}", .{ job.path, job.branch }) catch "removed"
    else
        std.mem.print(&job.why_buffer, "removed: {s}; the branch {s} stays", .{ job.path, job.branch }) catch "removed";
}

/// Deletes a patch-equivalent managed run branch (`ymir/<id>`) using `git branch -D` only
/// after re-verifying the branch name, saved tip, patch equivalence (0 `+` commits via
/// `git cherry`), and that no worktree still has it checked out.
fn remove_patch_equivalent_branch(
    io: Io,
    memory: []u8,
    saved: *const Run,
    id: []const u8,
    base: []const u8,
) !bool {
    if (base.len == 0 or std.mem.eql(u8, base, "HEAD")) return false;
    if (!is_run_branch(saved.wt_branch, id)) return false;
    if (saved.wt_tip.len == 0) return false;
    var ref_buf: [prep_module.PATH_MAX + 32]u8 = undefined;
    const ref = std.mem.print(&ref_buf, "refs/heads/ymir/{s}", .{id}) catch return false;
    const current_tip = switch (try git(io, memory, saved.wt_repo, &.{
        "rev-parse", "--verify", "--quiet", ref,
    })) {
        .succeeded => |stdout| std.mem.trim(u8, stdout, " \r\n"),
        .failed => return false,
    };
    if (!std.mem.eql(u8, current_tip, saved.wt_tip)) return false;
    const kind = try merge_kind_of(io, memory, saved.wt_repo, saved.wt_branch, base);
    if (kind == .none) return false;
    const registry = switch (try git(io, memory, saved.wt_repo, &.{
        "worktree", "list", "--porcelain", "-z",
    })) {
        .succeeded => |stdout| stdout,
        .failed => return false,
    };
    if (!std.mem.startsWith(u8, registry, "worktree ") or
        !std.mem.endsWith(u8, registry, "\x00\x00")) return false;
    var entries = std.mem.splitScalar(u8, registry, 0);
    while (entries.next()) |entry| {
        const checked_out = std.mem.cutPrefix(u8, entry, "branch ") orelse continue;
        if (std.mem.eql(u8, checked_out, ref)) return false;
    }
    const flag: []const u8 = if (kind == .patch_equivalent) "-D" else "-d";
    return (try git(io, memory, saved.wt_repo, &.{ "branch", flag, "--", saved.wt_branch })) ==
        .succeeded;
}

const EVIDENCE_DEPTH_MAX: u32 = 32;
const EVIDENCE_ENTRIES_MAX: u32 = 4096;

/// Moves `<worktree>/.ymir/local/runs/<run_id>/` into
/// `<project_root>/.ymir/local/runs/<run_id>/out/` before the worktree is removed.
/// Never follows symlinks and never overwrites an existing file.
const EvidenceMoveError = error{
    BadName,
    NameTooLong,
    NotDir,
    TooDeep,
    TooManyEntries,
    NotSupported,
    PathAlreadyExists,
    Canceled,
} || Io.Dir.StatFileError || Io.Dir.OpenError || Io.Dir.CreateDirPathError ||
    Io.Dir.CreateDirError || Io.Dir.DeleteDirError || Io.Dir.DeleteFileError ||
    Io.Dir.Iterator.Error || Io.Dir.RenameError || Io.File.OpenError ||
    Io.File.Reader.Error || Io.File.Writer.Error || Io.Reader.Error || Io.Writer.Error;

pub const EvidenceMoved = struct {
    removed_src: bool = false,
    created_run_folder: bool = false,
    created_run_out: bool = false,
};

fn move_run_evidence(
    io: Io,
    project_root: []const u8,
    worktree_path: []const u8,
    run_id: []const u8,
) EvidenceMoveError!EvidenceMoved {
    var result: EvidenceMoved = .{};
    if (run_id.len == 0 or project_root.len == 0 or worktree_path.len == 0) return result;
    if (std.mem.eql(u8, run_id, ".") or std.mem.eql(u8, run_id, "..")) return error.BadName;
    for (run_id) |c| {
        if (std.fs.path.isSep(c) or c == '\\' or c == 0) return error.BadName;
    }
    if (std.mem.eql(u8, project_root, worktree_path)) return result;
    var src_buf: [prep_module.PATH_MAX + 128]u8 = undefined;
    var run_dst_buf: [prep_module.PATH_MAX + 128]u8 = undefined;
    const src = std.mem.print(&src_buf, "{s}/.ymir/local/runs/{s}", .{
        worktree_path, run_id,
    }) catch return error.NameTooLong;
    const run_dst = std.mem.print(&run_dst_buf, "{s}/.ymir/local/runs/{s}", .{
        project_root, run_id,
    }) catch return error.NameTooLong;
    const no_follow: Io.Dir.StatFileOptions = .{ .follow_symlinks = false };
    const stat = Io.Dir.cwd().statFile(io, src, no_follow) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    if (stat.kind != .directory) return error.NotDir;
    var src_dir = try Io.Dir.cwd().openDir(io, src, .{ .iterate = true, .follow_symlinks = false });
    defer src_dir.close(io);
    const dst_existed = if (Io.Dir.cwd().statFile(io, run_dst, no_follow)) |_| true else |_| false;
    try Io.Dir.cwd().createDirPath(io, run_dst);
    result.created_run_folder = !dst_existed;
    const run_dst_stat = try Io.Dir.cwd().statFile(io, run_dst, no_follow);
    if (run_dst_stat.kind != .directory) return error.NotDir;
    const dst_open: Io.Dir.OpenOptions = .{ .iterate = false, .follow_symlinks = false };
    var run_dst_dir = try Io.Dir.cwd().openDir(io, run_dst, dst_open);
    defer run_dst_dir.close(io);
    var created_out = true;
    run_dst_dir.createDir(io, "out", .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => created_out = false,
        else => return err,
    };
    result.created_run_out = created_out;
    const out_stat = try run_dst_dir.statFile(io, "out", no_follow);
    if (out_stat.kind != .directory) return error.NotDir;
    var dst_dir = try run_dst_dir.openDir(io, "out", dst_open);
    defer dst_dir.close(io);
    try move_dir_entries(io, src_dir, dst_dir, 0);
    // Remove the now-empty source folder and empty `.ymir/local/runs`, `.ymir/local`, `.ymir`.
    Io.Dir.cwd().deleteDir(io, src) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    result.removed_src = true;
    for ([_][]const u8{ ".ymir/local/runs", ".ymir/local", ".ymir" }) |rel| {
        var dir_buf: [prep_module.PATH_MAX + 32]u8 = undefined;
        const dir_path = std.mem.print(&dir_buf, "{s}/{s}", .{ worktree_path, rel }) catch break;
        Io.Dir.cwd().deleteDir(io, dir_path) catch |err| switch (err) {
            error.DirNotEmpty, error.FileNotFound => break,
            else => return err,
        };
    }
    return result;
}

fn move_dir_entries(
    io: Io,
    src_dir: Io.Dir,
    dst_dir: Io.Dir,
    depth: u32,
) EvidenceMoveError!void {
    if (depth >= EVIDENCE_DEPTH_MAX) return error.TooDeep;
    var moved: u32 = 0;
    while (moved < EVIDENCE_ENTRIES_MAX) {
        var it = src_dir.iterate();
        const entry = (try it.next(io)) orelse return;
        moved += 1;
        var name_buf: [std.fs.max_name_bytes]u8 = undefined;
        if (entry.name.len > name_buf.len) return error.NameTooLong;
        @memcpy(name_buf[0..entry.name.len], entry.name);
        const name = name_buf[0..entry.name.len];
        const st = try src_dir.statFile(io, name, .{ .follow_symlinks = false });
        switch (st.kind) {
            .directory => {
                dst_dir.createDir(io, name, .default_dir) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
                const dst_st = try dst_dir.statFile(io, name, .{ .follow_symlinks = false });
                if (dst_st.kind != .directory) return error.NotDir;
                var child_src = try src_dir.openDir(io, name, .{
                    .iterate = true,
                    .follow_symlinks = false,
                });
                defer child_src.close(io);
                var child_dst = try dst_dir.openDir(io, name, .{
                    .iterate = false,
                    .follow_symlinks = false,
                });
                defer child_dst.close(io);
                try move_dir_entries(io, child_src, child_dst, depth + 1);
                try src_dir.deleteDir(io, name);
            },
            .file => {
                if (dst_dir.statFile(io, name, .{ .follow_symlinks = false })) |_| {
                    return error.PathAlreadyExists;
                } else |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                }
                Io.Dir.rename(src_dir, name, dst_dir, name, io) catch |err| switch (err) {
                    error.CrossDevice => {
                        try copy_file_exclusive(io, src_dir, dst_dir, name);
                        try src_dir.deleteFile(io, name);
                    },
                    else => return err,
                };
            },
            else => return error.NotSupported,
        }
    }
    return error.TooManyEntries;
}

fn copy_file_exclusive(
    io: Io,
    src_dir: Io.Dir,
    dst_dir: Io.Dir,
    name: []const u8,
) EvidenceMoveError!void {
    var src_file = try src_dir.openFile(io, name, .{
        .mode = .read_only,
        .follow_symlinks = false,
    });
    defer src_file.close(io);
    var dst_file = try dst_dir.createFile(io, name, .{ .exclusive = true });
    errdefer dst_dir.deleteFile(io, name) catch |del_err| {
        std.log.warn(
            "cleanup: failed to remove partial evidence copy {s}: {t}",
            .{ name, del_err },
        );
    };
    defer dst_file.close(io);
    var buf: [8192]u8 = undefined;
    var reader = src_file.reader(io, &buf);
    var write_buf: [8192]u8 = undefined;
    var writer = dst_file.writer(io, &write_buf);
    while (true) {
        const chunk = reader.interface.take(buf.len) catch |err| switch (err) {
            error.EndOfStream => {
                const rem = reader.interface.buffered();
                if (rem.len > 0) try writer.interface.writeAll(rem);
                break;
            },
            else => return err,
        };
        try writer.interface.writeAll(chunk);
    }
    try writer.interface.flush();
}

const testing = std.testing;
const clock_module = @import("../clock.zig");
const requests = @import("requests.zig");
const Pool = @import("../loop/pool.zig");

/// The refusal text of a decision; empty: it may decide.
fn refused_text(run: *const Run, sender: []const u8, how: How) []const u8 {
    may_decide(run, sender, how) catch |err| return refusal_text(err);
    return "";
}

test "subagents cleanup: the parent approves while the asks last; keep and retry are a person's" {
    var run: Run = .{
        .id = "yw_c",
        .parent = "yw_p",
        .state = .done,
        .wt_path = "/w/c",
        .cleanup = .waiting,
        .cleanup_why = "cleanup waits for approval: x",
    };
    try may_decide(&run, "yw_p", .approve);
    try testing.expectEqualStrings(
        "only the run's parent or a person decides its cleanup",
        refused_text(&run, "yw_x", .approve),
    );
    try testing.expectEqualStrings(
        "only a person keeps or retries a cleanup",
        refused_text(&run, "yw_p", .keep),
    );
    try may_decide(&run, PERSON, .keep);
    try may_decide(&run, PERSON, .retry);
    run.cleanup_why = "needs you: the branch is not merged";
    try testing.expectEqualStrings(
        "the asks are spent: a person decides now",
        refused_text(&run, "yw_p", .approve),
    );
    try may_decide(&run, PERSON, .approve);
    run.cleanup = .done;
    try testing.expectEqualStrings(
        "the run does not wait for its cleanup",
        refused_text(&run, PERSON, .keep),
    );
    run.cleanup = .waiting;
    run.state = .running;
    try testing.expectEqualStrings(
        "the run does not wait for its cleanup",
        refused_text(&run, PERSON, .keep),
    );
}

/// Runs each job at once and keeps its token for the test to finish.
const InlineExecutor = struct {
    tokens: [8]Token = undefined,
    count: usize = 0,

    fn executor(inline_executor: *InlineExecutor) prep_module.Executor {
        return .{ .context = inline_executor, .submit_fn = submit };
    }

    fn submit(context: *anyopaque, job: Pool.Job) error{ QueueFull, Stopping }!void {
        const self: *InlineExecutor = @ptrCast(@alignCast(context));
        job.run(job.context);
        self.tokens[self.count] = job.token;
        self.count += 1;
    }
};

const NoRunners = struct {
    fn spawn(_: *anyopaque, _: *const Run) void {}
    fn kill(_: *anyopaque, _: *const Run) void {}
    fn begin(_: *anyopaque, _: u32, _: *const Run) void {}
};

test "subagents cleanup: unmerged tree stays until parent approves; then branch stays" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    const who = [_][]const u8{ "-c", "user.email=t@t", "-c", "user.name=t" };
    _ = try git(io, memory, root, &.{ "init", "-q" });
    try testing.expect((try git(io, memory, root, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "init" }))) == .succeeded);
    var path_buffer: [1024]u8 = undefined;
    const tree = try std.mem.print(&path_buffer, "{s}/wt_c", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_c", tree, "HEAD" },
    )) == .succeeded);
    try testing.expect((try git(io, memory, tree, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "work" }))) == .succeeded);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    const run: Run = .{ .id = "yw_c", .parent = "sup:s1", .task = "t" };
    const index = try s.start(try run.clone(gpa));
    try s.actor.get(index).set(gpa, "wt_path", tree);
    try s.actor.get(index).set(gpa, "wt_branch", "ymir/yw_c");
    s.actor.get(index).report = .pass;
    try s.send(.{ .turn_ended = .{ .run = index, .end = .{ .done = "ok" } } });

    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[0]);
    // Not merged: the why says it waits for approval; the tree stays. The parent gets no
    // mail about it: its mail is the end notice only.
    try testing.expectEqual(Cleanup.waiting, s.actor.get(index).cleanup);
    try testing.expectEqual(@as(u32, 0), s.actor.get(index).cleanup_asks);
    try testing.expectEqualStrings(
        "cleanup waits for approval: the branch is not merged",
        s.actor.get(index).cleanup_why,
    );
    const mails = try db_module.mail_take(t.db, gpa, "sup:s1", 8);
    defer db_module.Mail.free_all(gpa, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(std.mem.startsWith(u8, mails[0].text, "[ymir_subagent completed]"));
    _ = try Io.Dir.cwd().statFile(io, tree, .{});
    // No second sweep before CHECK_MS.
    cleaner.sweep(&s, 11);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);

    // Only its parent approves.
    const stranger = try requests.send(
        t.db,
        gpa,
        "yw_x",
        .{ .kind = .cleanup, .id = "yw_c", .how = .approve },
        20,
    );
    const parent = try requests.send(
        t.db,
        gpa,
        "sup:s1",
        .{ .kind = .cleanup, .id = "yw_c", .how = .approve },
        21,
    );
    try testing.expectEqual(@as(u32, 2), try requests.serve(&s));
    var refused = (try db_module.reply_take(t.db, gpa, stranger)).?;
    defer refused.deinit(gpa);
    try testing.expect(std.mem.find(u8, refused.text, "only the run's parent or a person") != null);
    var approved = (try db_module.reply_take(t.db, gpa, parent)).?;
    defer approved.deinit(gpa);
    try testing.expect(std.mem.find(u8, approved.text, "\"ok\":true") != null);
    try testing.expectEqual(Cleanup.approved, s.actor.get(index).cleanup);

    cleaner.kick();
    cleaner.sweep(&s, 12);
    try testing.expectEqual(@as(usize, 2), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[1]);
    try testing.expectEqual(@as(usize, 3), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[2]);
    try testing.expectEqual(Cleanup.done, s.actor.get(index).cleanup);
    try testing.expectEqual(run_module.State.done, s.actor.get(index).state);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, tree, .{}));
    try testing.expect(std.mem.endsWith(
        u8,
        s.actor.get(index).cleanup_why,
        "; the branch ymir/yw_c stays",
    ));
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "rev-parse", "--verify", "-q", "ymir/yw_c" },
    )) == .succeeded);
    // Done: no more checks.
    cleaner.kick();
    cleaner.sweep(&s, 13);
    try testing.expectEqual(@as(usize, 3), inline_executor.count);
}

test "subagents cleanup: a resume during the check waits for it; a second one is refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    const who = [_][]const u8{ "-c", "user.email=t@t", "-c", "user.name=t" };
    _ = try git(io, memory, root, &.{ "init", "-q" });
    try testing.expect((try git(io, memory, root, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "init" }))) == .succeeded);
    var path_buffer: [1024]u8 = undefined;
    const tree = try std.mem.print(&path_buffer, "{s}/wt_c", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_c", tree, "HEAD" },
    )) == .succeeded);
    // A commit of its own: the check ends at "waits for approval" and submits no removal.
    try testing.expect((try git(io, memory, tree, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "work" }))) == .succeeded);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    const run: Run = .{ .id = "yw_c", .parent = "sup:s1", .task = "t" };
    const index = try s.start(try run.clone(gpa));
    try s.actor.get(index).set(gpa, "wt_path", tree);
    try s.actor.get(index).set(gpa, "wt_branch", "ymir/yw_c");
    s.actor.get(index).report = .pass;
    try s.send(.{ .turn_ended = .{ .run = index, .end = .{ .done = "ok" } } });

    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();
    s.options.cleaner = &cleaner;
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);
    try testing.expect(cleaner.reserves(index));
    // The check holds the run: the resume is kept, not refused, and the run stays ended.
    try s.send(.{ .@"resume" = .{ .run = index, .text = "go on" } });
    try testing.expectEqual(run_module.State.done, s.actor.get(index).state);
    try testing.expectEqualStrings("", s.actor.get(index).resume_text);
    try testing.expectError(
        error.CleanupBusy,
        s.send(.{ .@"resume" = .{ .run = index, .text = "again" } }),
    );
    // The check ends: the kept resume goes, with its own text.
    try cleaner.finish(&s, inline_executor.tokens[0]);
    try testing.expect(!cleaner.reserves(index));
    try testing.expect(s.actor.get(index).state.live());
    try testing.expectEqualStrings("go on", s.actor.get(index).resume_text);
    try testing.expectEqual(@as(usize, 0), s.resumes_held.items.len);
}

test "subagents cleanup: person cleanup_resolve request keeps/discards; reply row answers" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    const who = [_][]const u8{ "-c", "user.email=t@t", "-c", "user.name=t" };
    _ = try git(io, memory, root, &.{ "init", "-q" });
    try testing.expect((try git(io, memory, root, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "init" }))) == .succeeded);
    var keep_buffer: [1024]u8 = undefined;
    const keep_tree = try std.mem.print(&keep_buffer, "{s}/wt_k", .{root});
    var discard_buffer: [1024]u8 = undefined;
    const discard_tree = try std.mem.print(&discard_buffer, "{s}/wt_d", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_k", keep_tree, "HEAD" },
    )) == .succeeded);
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_d", discard_tree, "HEAD" },
    )) == .succeeded);
    try testing.expect((try git(io, memory, keep_tree, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "work" }))) == .succeeded);
    try testing.expect((try git(io, memory, discard_tree, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "work" }))) == .succeeded);
    try tmp.dir.writeFile(io, .{ .sub_path = "wt_d/new.txt", .data = "work" });

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();
    var indices: [2]u32 = undefined;
    for ([_][]const u8{ "yw_k", "yw_d" }, [_][]const u8{ keep_tree, discard_tree }, [_][]const u8{
        "ymir/yw_k",
        "ymir/yw_d",
    }, 0..) |id, tree, branch, i| {
        const run: Run = .{ .id = id, .parent = "sup:s1", .task = "t" };
        indices[i] = try s.start(try run.clone(gpa));
        try s.actor.get(indices[i]).set(gpa, "wt_path", tree);
        try s.actor.get(indices[i]).set(gpa, "wt_branch", branch);
        s.actor.get(indices[i]).report = .pass;
        try s.send(.{ .turn_ended = .{ .run = indices[i], .end = .{ .done = "ok" } } });
    }
    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();
    cleaner.sweep(&s, 10);
    try cleaner.finish(&s, inline_executor.tokens[0]);
    try cleaner.finish(&s, inline_executor.tokens[1]);
    try testing.expectEqual(Cleanup.waiting, s.actor.get(indices[1]).cleanup);

    const rows = [_]db_module.RequestRow{
        .{
            .seq = 0,
            .op = "cleanup_resolve",
            .sender = PERSON,
            .run = "yw_k",
            .body = "keep",
            .reply = "k1",
        },
        .{
            .seq = 0,
            .op = "cleanup_resolve",
            .sender = "sup:s1",
            .run = "yw_d",
            .body = "discard",
            .reply = "p1",
        },
        .{
            .seq = 0,
            .op = "cleanup_resolve",
            .sender = PERSON,
            .run = "yw_d",
            .body = "erase",
            .reply = "b1",
        },
        .{
            .seq = 0,
            .op = "cleanup_resolve",
            .sender = PERSON,
            .run = "yw_none",
            .body = "keep",
            .reply = "n1",
        },
        .{
            .seq = 0,
            .op = "cleanup_resolve",
            .sender = PERSON,
            .run = "yw_d",
            .body = "discard",
            .reply = "d1",
        },
    };
    for (rows) |row| try db_module.request_row_post(t.db, row, 20);
    try testing.expectEqual(@as(u32, 5), try requests.serve(&s));
    // A row is served once.
    try testing.expectEqual(@as(u32, 0), try requests.serve(&s));
    const answers = [_]struct { []const u8, []const u8 }{
        .{ "k1", "ok" },
        .{ "p1", "only a person keeps or retries a cleanup" },
        .{ "b1", "unknown \"erase\": keep, discard or retry" },
        .{ "n1", "no subagent \"yw_none\"" },
        .{ "d1", "ok" },
    };
    for (answers) |answer| {
        const body = (try db_module.reply_row_take(t.db, gpa, answer[0])).?;
        defer gpa.free(body);
        try testing.expectEqualStrings(answer[1], body);
    }
    // Keep: done at once, the tree stays.
    try testing.expectEqual(Cleanup.done, s.actor.get(indices[0]).cleanup);
    try testing.expectEqualStrings(
        "kept by you: its worktrees and branches stay",
        s.actor.get(indices[0]).cleanup_why,
    );
    _ = try Io.Dir.cwd().statFile(io, keep_tree, .{});
    // Discard: the next check removes the dirty, unmerged tree and its branch with force.
    cleaner.kick();
    cleaner.sweep(&s, 12);
    try testing.expectEqual(@as(usize, 3), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[2]);
    try testing.expectEqual(Cleanup.done, s.actor.get(indices[1]).cleanup);
    try testing.expectEqualStrings("discarded by you", s.actor.get(indices[1]).cleanup_why);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, discard_tree, .{}));
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "rev-parse", "--verify", "-q", "ymir/yw_d" },
    )) == .failed);
}

// reference: src/subagent_host/cleanup.odin:498 (hold text; "needs you: " once person decides)
test "subagents cleanup: next step waits for end and merge; parent asked, then person" {
    const clean_merged: Facts = .{ .merged = true, .dirty = false };
    const clean_open: Facts = .{ .merged = false, .dirty = false };
    const dirty: Facts = .{ .merged = true, .dirty = true, .held = "a.txt" };
    var buffer: [WHY_MAX]u8 = undefined;
    var run: Run = .{ .state = .running, .wt_path = "/w/a", .cleanup = .waiting };
    try testing.expectEqual(Cleanup.waiting, next(&run, clean_merged, &buffer).cleanup);
    run.state = .done;
    try testing.expectEqual(Cleanup.approved, next(&run, clean_merged, &buffer).cleanup);
    try testing.expectEqualStrings("approved: cleaning up", next(&run, clean_merged, &buffer).why);
    // Not merged: it waits for approval; once a retry spent the asks, a person decides.
    const open = next(&run, clean_open, &buffer);
    try testing.expectEqual(Cleanup.waiting, open.cleanup);
    try testing.expectEqualStrings(
        "cleanup waits for approval: the branch is not merged",
        open.why,
    );
    run.cleanup_asks = run_module.CLEANUP_ASKS;
    const after = next(&run, clean_open, &buffer);
    try testing.expectEqualStrings("needs you: the branch is not merged", after.why);
    try testing.expectEqualStrings("needs you: physical cleanup held: /w/a has uncommitted, " ++
        "untracked or ignored files that are not build outputs (a.txt); source acceptance " ++
        "is separate", next(&run, dirty, &buffer).why);
    // The legacy `asked` value is still read as a wait.
    run.cleanup = .asked;
    try testing.expectEqual(Cleanup.approved, next(&run, clean_merged, &buffer).cleanup);
    run.cleanup = .approved;
    try testing.expectEqual(Cleanup.approved, next(&run, dirty, &buffer).cleanup);
    run.cleanup = .done;
    try testing.expectEqual(Cleanup.done, next(&run, clean_merged, &buffer).cleanup);
    run.wt_path = "";
    run.cleanup = .waiting;
    try testing.expectEqual(Cleanup.waiting, next(&run, clean_merged, &buffer).cleanup);
}

test "subagents cleanup: the state is JSON text in the run data; none is the empty text" {
    var run: Run = .{
        .id = "yw_1",
        .cleanup = .waiting,
        .cleanup_why = "needs you: x",
        .cleanup_asks = 2,
    };
    const data = try run.encode(testing.allocator);
    defer testing.allocator.free(data);
    try testing.expect(std.mem.find(
        u8,
        data,
        "\"cleanup\":\"waiting\",\"cleanup_why\":\"needs you: x\",\"cleanup_asks\":2",
    ) != null);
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
    try testing.expectError(error.BadRow, Run.decode(
        testing.allocator,
        "{\"cleanup\":\"needs_you\"}",
    ));
}

// reference: src/subagent_host/cleanup.odin:498 (the hold text of a dirty tree)
test "subagents cleanup: a merged clean tree is removed and verified; a dirty one is not forced" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const memory = try testing.allocator.alloc(u8, 4 * OUTPUT_MAX);
    defer testing.allocator.free(memory);
    var error_buffer: [ERROR_MAX]u8 = undefined;
    _ = try git(io, memory, root, &.{ "init", "-q" });
    try testing.expect((try git(io, memory, root, &.{
        "-c",
        "user.email=t@t",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "--allow-empty",
        "-m",
        "init",
    })) == .succeeded);

    var path_buffer: [1024]u8 = undefined;
    const merged_path = try std.mem.print(&path_buffer, "{s}/wt_a", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/a", merged_path, "HEAD" },
    )) == .succeeded);
    var held_buffer: [artifacts.HELD_BYTES_MAX]u8 = undefined;
    const facts = try facts_of(io, memory, root, merged_path, "ymir/a", "", &held_buffer, true);
    try testing.expect(facts.merged and !facts.dirty);
    var bundle_a: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_a_path = branch_ledger.bundle_path_for(&bundle_a, root, "yw_a").?;
    try testing.expectEqual(
        Outcome{ .removed = true },
        try remove(io, memory, root, merged_path, "ymir/a", bundle_a_path, .{}, false),
    );
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, merged_path, .{}));

    var dirty_buffer: [1024]u8 = undefined;
    const dirty_path = try std.mem.print(&dirty_buffer, "{s}/wt_b", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/b", dirty_path, "HEAD" },
    )) == .succeeded);
    try tmp.dir.writeFile(io, .{ .sub_path = "wt_b/new.txt", .data = "work" });
    const dirty_facts =
        try facts_of(io, memory, root, dirty_path, "ymir/b", "", &held_buffer, true);
    try testing.expect(dirty_facts.dirty);
    const run: Run = .{ .state = .done, .wt_path = dirty_path, .cleanup = .waiting };
    var why_buffer: [WHY_MAX]u8 = undefined;
    var expected_buffer: [WHY_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        try std.mem.print(&expected_buffer, "physical cleanup held: {s} has uncommitted, " ++
            "untracked or ignored files that are not build outputs (new.txt); source " ++
            "acceptance is separate", .{dirty_path}),
        next(&run, dirty_facts, &why_buffer).why,
    );
    // Without --force git keeps the dirty tree.
    var bundle_b: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_b_path = branch_ledger.bundle_path_for(&bundle_b, root, "yw_b").?;
    const outcome = try remove(io, memory, root, dirty_path, "ymir/b", bundle_b_path, .{}, false);
    try testing.expect(outcome == .refused);
    try testing.expect(std.mem.startsWith(
        u8,
        outcome.refused.text(&error_buffer),
        "git worktree remove failed",
    ));
    _ = try Io.Dir.cwd().statFile(io, dirty_path, .{});
}

/// One merged subagent tree with files put in it and in the main checkout (reference fixture:
/// a repository, a worktree on the branch `subagent`, an empty commit merged with --ff-only).
const DataCase = struct {
    name: []const u8,
    /// Tree-relative path, then its bytes ("<elf>" and the like: `test_object`).
    files: []const []const u8,
    /// The same in the main checkout.
    main: []const []const u8 = &.{},
    exclude: []const u8 = "",
    /// "" = the tree goes; else a path that must stay and be named in the reason.
    held: []const u8 = "",
    /// Stage the files (a tracked change).
    stage: bool = false,
    /// Committed on the branch before the merge (a marker file).
    tracked: []const []const u8 = &.{},
    /// A tree-relative path that the cleanup deleted although the tree is held.
    gone: []const u8 = "",
};

fn data_put(io: Io, root: Io.Dir, files: []const []const u8) !void {
    var index: usize = 0;
    while (index + 1 < files.len) : (index += 2) {
        if (std.fs.path.dirname(files[index])) |parent| try root.createDirPath(io, parent);
        var object: [artifacts.TEST_OBJECT_BYTES]u8 = undefined;
        const value = files[index + 1];
        const data = if (std.mem.startsWith(u8, value, "<"))
            artifacts.test_object(std.mem.trim(u8, value, "<>"), &object)
        else
            value;
        try root.writeFile(io, .{ .sub_path = files[index], .data = data });
    }
}

fn data_case(io: Io, memory: []u8, case: DataCase) !void {
    const who = [_][]const u8{ "-c", "user.email=t@t", "-c", "user.name=t" };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var repo_buffer: [1024]u8 = undefined;
    const repo = try std.mem.print(&repo_buffer, "{s}/repo", .{root});
    // In the worktrees folder: only there do the regenerable folders go.
    var tree_buffer: [1024]u8 = undefined;
    const tree = try std.mem.print(&tree_buffer, "{s}/{s}/tree", .{ repo, prep_module.TREES_DIR });
    try tmp.dir.createDirPath(io, "repo");
    _ = try git(io, memory, repo, &.{ "init", "-q" });
    try testing.expect((try git(io, memory, repo, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "init" }))) == .succeeded);
    try testing.expect((try git(io, memory, repo, &.{
        "worktree", "add", "-q", "-b", "subagent", tree, "HEAD",
    })) == .succeeded);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/info/exclude", .data = case.exclude });
    var tree_dir = try Io.Dir.cwd().openDir(io, tree, .{});
    defer tree_dir.close(io);
    var repo_dir = try tmp.dir.openDir(io, "repo", .{});
    defer repo_dir.close(io);
    try data_put(io, tree_dir, case.tracked);
    try testing.expect((try git(io, memory, tree, &.{ "add", "-A" })) == .succeeded);
    try testing.expect((try git(io, memory, tree, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "work" }))) == .succeeded);
    try testing.expect((try git(io, memory, repo, &.{ "merge", "--ff-only", "-q", "subagent" })) ==
        .succeeded);
    try data_put(io, tree_dir, case.files);
    try data_put(io, repo_dir, case.main);
    if (case.stage)
        try testing.expect((try git(io, memory, tree, &.{ "add", "-A" })) == .succeeded);

    var held_buffer: [artifacts.HELD_BYTES_MAX]u8 = undefined;
    const facts = try facts_of(io, memory, repo, tree, "subagent", "", &held_buffer, true);
    const run: Run = .{
        .state = .done,
        .wt_path = tree,
        .cleanup = .waiting,
        .cleanup_asks = run_module.CLEANUP_ASKS,
    };
    var why_buffer: [WHY_MAX]u8 = undefined;
    const step = next(&run, facts, &why_buffer);
    errdefer std.debug.print("{s}: {t} {s}\n", .{ case.name, step.cleanup, step.why });
    if (case.held.len == 0) {
        try testing.expectEqual(Cleanup.approved, step.cleanup);
        var bundle_w: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
        const bundle_w_path = branch_ledger.bundle_path_for(&bundle_w, repo, "yw_subagent").?;
        try testing.expectEqual(
            Outcome{ .removed = true },
            try remove(io, memory, repo, tree, "subagent", bundle_w_path, .{}, false),
        );
        try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, tree, .{}));
    } else {
        try testing.expectEqual(Cleanup.waiting, step.cleanup);
        _ = try tree_dir.statFile(io, case.held, .{});
        try testing.expect(std.mem.find(u8, step.why, case.held) != null);
        if (case.gone.len != 0)
            try testing.expectError(error.FileNotFound, tree_dir.statFile(io, case.gone, .{}));
    }
}

// reference: src/subagent_host/cleanup_data_test.odin:85
test "subagents cleanup: build outputs and copies go with a merged tree; other data holds it" {
    const io = testing.io;
    const memory = try testing.allocator.alloc(u8, JOB_MEMORY);
    defer testing.allocator.free(memory);
    // 192 KiB: several chunks.
    const big = try testing.allocator.alloc(u8, 16 * 12 * 1024);
    defer testing.allocator.free(big);
    for (0..12 * 1024) |index| @memcpy(big[index * 16 ..][0..16], "0123456789abcdef");
    const big_changed = try testing.allocator.dupe(u8, big);
    defer testing.allocator.free(big_changed);
    big_changed[big_changed.len - 1] = 'X';
    const big_files = [_][]const u8{ "data/big", big };
    const big_changed_files = [_][]const u8{ "data/big", big_changed };
    const cases = [_]DataCase{
        // F1: an ignored folder is read file by file.
        .{
            .name = "ignored-data",
            .files = &.{ "data/sub/f", "user notes" },
            .exclude = "data/\n",
            .held = "data/sub/f",
        },
        .{
            .name = "ignored-copy",
            .files = &.{ "data/sub/f", "same" },
            .main = &.{ "data/sub/f", "same" },
            .exclude = "data/\n",
        },
        .{
            .name = "ignored-outputs",
            .files = &.{
                "build/obj/a.o", "<elf>", "build/lib.a", "<ar>", "build/app.exe", "<pe>",
            },
            .exclude = "build/\n",
        },
        .{
            .name = "ignored-mixed",
            .files = &.{ "build/a.o", "<elf>", "build/run.log", "log" },
            .exclude = "build/\n",
            .held = "build/run.log",
        },
        // build outputs known by name: the linker's debug-symbol bundle (its plist and DWARF
        // are not objects) and the fake agent's source key; another plist outside a .dSYM
        // still holds
        .{
            .name = "ignored-dsym",
            .files = &.{
                "build/ymir.dSYM/Contents/Info.plist",           "<plist/>",
                "build/ymir.dSYM/Contents/Resources/DWARF/ymir", "dwarf",
                "build/testkit-fake.key",                        "abc",
            },
            .exclude = "build/\n",
        },
        .{
            .name = "ignored-plist",
            .files = &.{
                "build/ymir.dSYM/Contents/Info.plist", "<plist/>",
                "build/Info.plist",                    "<plist/>",
            },
            .exclude = "build/\n",
            .held = "build/Info.plist",
        },
        // F2: ignored, "MZ" alone is not a PE.
        .{
            .name = "ignored-mz",
            .files = &.{ "mz.txt", "MZ hello" },
            .exclude = "mz.txt\n",
            .held = "mz.txt",
        },
        // F3: copies are compared in chunks; one changed byte holds.
        .{ .name = "big-copy", .files = &big_files, .main = &big_files, .exclude = "data/\n" },
        .{
            .name = "big-changed",
            .files = &big_changed_files,
            .main = &big_files,
            .exclude = "data/\n",
            .held = "data/big",
        },
        // F2 and F4: untracked files hold, binaries too.
        .{ .name = "untracked-mz", .files = &.{ "mz.txt", "MZ hello" }, .held = "mz.txt" },
        .{ .name = "untracked-lib", .files = &.{ "vendor/lib.a", "<ar>" }, .held = "vendor/lib.a" },
    };
    for (cases) |case| try data_case(io, memory, case);
}

// reference: src/subagent_host/cleanup_lifecycle_test.odin:107
test "subagents cleanup: a staged change holds a merged tree" {
    const io = testing.io;
    const memory = try testing.allocator.alloc(u8, JOB_MEMORY);
    defer testing.allocator.free(memory);
    try data_case(io, memory, .{
        .name = "staged",
        .files = &.{ "feature", "unique unfinished feature" },
        .held = "feature",
        .stage = true,
    });
}

// reference: src/subagent_host/cleanup.odin:498
test "subagents cleanup: an unknown ignored file holds a merged tree with the reference text" {
    const run: Run = .{
        .state = .done,
        .wt_path = "/r/tree",
        .cleanup = .waiting,
        .cleanup_asks = run_module.CLEANUP_ASKS,
    };
    var why_buffer: [WHY_MAX]u8 = undefined;
    try testing.expectEqualStrings("needs you: physical cleanup held: /r/tree has uncommitted, " ++
        "untracked or ignored files that are not build outputs (data/sub/f); source " ++
        "acceptance is separate", next(&run, .{
        .merged = true,
        .dirty = true,
        .held = "data/sub/f",
    }, &why_buffer).why);
}

fn test_scheduler(
    gpa: std.mem.Allocator,
    t: *db_module.TestDb,
    fake: *clock_module.FakeClock,
) Scheduler {
    const context = struct {
        var byte: u8 = 0;
    };
    return .init(gpa, t.db, fake.clock(), .{
        .runners = .{ .context = &context.byte, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context.byte, .begin_fn = NoRunners.begin },
    });
}

/// Starts run `id` of session `sup:s1` in `tree` ("": none) and ends it done.
fn test_ended_run(s: *Scheduler, id: []const u8, tree: []const u8) !u32 {
    const gpa = s.gpa;
    const run: Run = .{ .id = id, .parent = "sup:s1", .task = "t" };
    const index = try s.start(try run.clone(gpa));
    if (tree.len != 0) {
        var branch_buffer: [64]u8 = undefined;
        try s.actor.get(index).set(gpa, "wt_path", tree);
        const branch = try std.mem.print(&branch_buffer, "ymir/{s}", .{id});
        try s.actor.get(index).set(gpa, "wt_branch", branch);
    }
    s.actor.get(index).report = .pass;
    try s.send(.{ .turn_ended = .{ .run = index, .end = .{ .done = "ok" } } });
    return index;
}

fn test_folders_gone(io: Io, tree: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    for (artifacts.BUILD_FOLDERS) |folder| {
        const path = try std.mem.print(&buffer, "{s}/{s}", .{ tree, folder });
        try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, path, .{}));
    }
}

// no reference test: user decision docs/resource-strategy.md 4.2 (lesson
// resource-strategy-approved-disk-guard-and-build-slots-wait-f); the reference has no trim.
test "subagents cleanup: an unmerged ended tree loses its build folders; a live one keeps them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    try artifacts.test_build_repo(io, memory, root);
    var ended_buffer: [1024]u8 = undefined;
    const trees = prep_module.TREES_DIR;
    const ended = try artifacts.test_build_tree(io, memory, root, trees, "yw_e", &ended_buffer);
    var shared_buffer: [1024]u8 = undefined;
    const shared = try artifacts.test_build_tree(io, memory, root, trees, "yw_s", &shared_buffer);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const ended_index = try test_ended_run(&s, "yw_e", ended);
    _ = try test_ended_run(&s, "yw_s", shared);
    // A live run works in the tree of the second ended run.
    const live: Run = .{ .id = "yw_l", .parent = "sup:s1", .task = "t" };
    const live_index = try s.start(try live.clone(gpa));
    try s.actor.get(live_index).set(gpa, "wt_path", shared);
    try testing.expect(!s.actor.get(live_index).state.terminal());

    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, 2), inline_executor.count);
    for (inline_executor.tokens[0..2]) |token| try cleaner.finish(&s, token);
    try test_folders_gone(io, ended);
    var buffer: [1024]u8 = undefined;
    for (artifacts.BUILD_FOLDERS) |folder| {
        const path = try std.mem.print(&buffer, "{s}/{s}", .{ shared, folder });
        _ = try Io.Dir.cwd().statFile(io, path, .{});
    }
    // The tree stays and waits for its approval as before.
    _ = try Io.Dir.cwd().statFile(io, ended, .{});
    try testing.expectEqual(Cleanup.waiting, s.actor.get(ended_index).cleanup);
    try testing.expectEqualStrings(
        "cleanup waits for approval: the branch is not merged",
        s.actor.get(ended_index).cleanup_why,
    );
}

// no reference test: user decision docs/resource-strategy.md 4.2; the reference has no trim.
test "subagents cleanup: at the host start a tree that waits for a person loses its build folders" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    try artifacts.test_build_repo(io, memory, root);
    var tree_buffer: [1024]u8 = undefined;
    const trees = prep_module.TREES_DIR;
    const tree = try artifacts.test_build_tree(io, memory, root, trees, "yw_p", &tree_buffer);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const index = try test_ended_run(&s, "yw_p", tree);
    const why = Why.NEEDS_YOU ++ "the branch is not merged";
    s.actor.get(index).cleanup_asks = run_module.CLEANUP_ASKS;
    try s.actor.get(index).set(gpa, "cleanup_why", why);
    try testing.expect(s.actor.get(index).needs_you());

    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[0]);
    try test_folders_gone(io, tree);
    try testing.expect(!cleaner.reserves(index));
    // The trim decides nothing: the run still waits for a person.
    try testing.expectEqual(Cleanup.waiting, s.actor.get(index).cleanup);
    try testing.expectEqualStrings(why, s.actor.get(index).cleanup_why);
    // Later sweeps leave it alone.
    cleaner.kick();
    cleaner.sweep(&s, 20);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);
}

// no reference test: user decision docs/resource-strategy.md 4.2; the reference has no trim.
// The host gui ops test keeps such a run while the host start trims it.
test "subagents cleanup: a person decides while a trim holds the tree; a resume still waits" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    try artifacts.test_build_repo(io, memory, root);
    var tree_buffer: [1024]u8 = undefined;
    const trees = prep_module.TREES_DIR;
    const tree = try artifacts.test_build_tree(io, memory, root, trees, "yw_k", &tree_buffer);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const index = try test_ended_run(&s, "yw_k", tree);
    s.actor.get(index).cleanup_asks = run_module.CLEANUP_ASKS;
    try s.actor.get(index).set(gpa, "cleanup_why", Why.NEEDS_YOU ++ "uncommitted changes");

    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();
    s.options.cleaner = &cleaner;
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);
    try testing.expect(cleaner.reserves(index));
    try testing.expect(!cleaner.decides(index));
    try s.send(.{ .cleanup_decide = .{ .run = index, .how = .keep } });
    try testing.expect(s.actor.get(index).cleanup != .waiting);
    try cleaner.finish(&s, inline_executor.tokens[0]);
    try testing.expect(!cleaner.reserves(index));
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none);
// a host test sets a fixed reading, so the real disk never sends it a notice.
test "subagents cleanup: a sweep reads the disk the cleaner names; a fixed low reading tells" {
    const gpa = testing.allocator;
    const io = testing.io;
    const GIB = build_gate.GIB;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const live: Run = .{ .id = "yw_a", .parent = "sup:s1", .task = "t" };
    _ = try s.start(try live.clone(gpa));
    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), "/unused", 100);
    defer cleaner.deinit();
    // No disk named: nothing is read and nothing is sent.
    cleaner.sweep(&s, 10);
    try test_disk_mails(&t, "sup:s1", false, "");
    // Plenty free: no notice.
    cleaner.disk = .{ .fixed = 1024 * GIB };
    cleaner.kick();
    cleaner.sweep(&s, 20);
    try test_disk_mails(&t, "sup:s1", false, "");
    cleaner.disk = .{ .fixed = 14 * GIB };
    cleaner.kick();
    cleaner.sweep(&s, 20 + CHECK_MS);
    try test_disk_mails(
        &t,
        "sup:s1",
        false,
        "[ymir disk] The disk has 14.0 GiB free, below the warn level of 16.0 GiB. " ++
            "Builds are refused below 8.0 GiB. Free disk space: delete the build folders of " ++
            "ended work (.zig-cache, zig-out, zig-pkg).",
    );
}

// no reference test: git grep -n -E "statvfs|disk_free" a0301b53d -- src has no test; the
// reference samples the disk on a schedule and keeps the value (src/gui/app_disk.odin:173-175).
// A kick starts a sweep sooner; the disk sample keeps its own time.
test "subagents cleanup: a kick does not read the disk again before the next sample time" {
    const gpa = testing.allocator;
    const io = testing.io;
    const GIB = build_gate.GIB;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const live: Run = .{ .id = "yw_a", .parent = "sup:s1", .task = "t" };
    _ = try s.start(try live.clone(gpa));
    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), "/unused", 100);
    defer cleaner.deinit();
    cleaner.disk = .{ .fixed = 1024 * GIB };
    cleaner.sweep(&s, 10);
    cleaner.disk = .{ .fixed = 14 * GIB };
    cleaner.kick();
    cleaner.sweep(&s, 20);
    try test_disk_mails(&t, "sup:s1", false, "");
    cleaner.sweep(&s, 20 + CHECK_MS);
    try test_disk_mails(
        &t,
        "sup:s1",
        false,
        "[ymir disk] The disk has 14.0 GiB free, below the warn level of 16.0 GiB. " ++
            "Builds are refused below 8.0 GiB. Free disk space: delete the build folders of " ++
            "ended work (.zig-cache, zig-out, zig-pkg).",
    );
}

// Lesson 159: the cache keyed by the index, HEAD and merge state is better behavior, and it
// stays. Review note N1: only a clean status serves, so deleted files free the tree at once.
// no reference test: git grep -n -E "status --ignored" a0301b53d -- src finds
// src/subagent_host/cleanup_artifacts.odin:51, read again at each check.
test "subagents cleanup: a clean status serves while index, HEAD and merge stay; a dirty one not" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    try artifacts.test_build_repo(io, memory, root);
    var tree_buffer: [1024]u8 = undefined;
    const trees = prep_module.TREES_DIR;
    const tree = try artifacts.test_build_tree(io, memory, root, trees, "yw_c", &tree_buffer);
    var tree_dir = try Io.Dir.cwd().openDir(io, tree, .{});
    defer tree_dir.close(io);
    try tree_dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "work" });

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const index = try test_ended_run(&s, "yw_c", tree);
    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[0]);
    const held = "(notes.txt)";
    try testing.expect(std.mem.find(u8, s.actor.get(index).cleanup_why, held) != null);
    // An untracked file goes: the index and HEAD stay, but a dirty status does not serve,
    // so the next check reads git and the tree is free.
    try tree_dir.deleteFile(io, "notes.txt");
    cleaner.sweep(&s, 10 + CHECK_MS);
    try testing.expectEqual(@as(usize, 2), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[1]);
    const unmerged = "cleanup waits for approval: the branch is not merged";
    try testing.expectEqualStrings(unmerged, s.actor.get(index).cleanup_why);
    // A clean status serves: a new untracked file alone does not show before a kick.
    try tree_dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "work" });
    cleaner.sweep(&s, 10 + 2 * CHECK_MS);
    try testing.expectEqual(@as(usize, 3), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[2]);
    try testing.expectEqualStrings(unmerged, s.actor.get(index).cleanup_why);
    // A kick reads git again.
    cleaner.kick();
    cleaner.sweep(&s, 20 + 2 * CHECK_MS);
    try testing.expectEqual(@as(usize, 4), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[3]);
    try testing.expect(std.mem.find(u8, s.actor.get(index).cleanup_why, held) != null);
}

// reference: src/subagent_host/retained_tree.odin:47 (the recheck after the save) at a0301b53d.
// The file holds the tree; the refusal does not name it.
test "subagents cleanup: files that come before the removal hold the tree" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    const who = [_][]const u8{ "-c", "user.email=t@t", "-c", "user.name=t" };
    _ = try git(io, memory, root, &.{ "init", "-q" });
    try testing.expect((try git(io, memory, root, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "init" }))) == .succeeded);
    var path_buffer: [1024]u8 = undefined;
    const tree = try std.mem.print(&path_buffer, "{s}/wt_m", .{root});
    try testing.expect((try git(io, memory, root, &.{
        "worktree", "add", "-q", "-b", "ymir/yw_m", tree, "HEAD",
    })) == .succeeded);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const index = try test_ended_run(&s, "yw_m", tree);
    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);
    // The check found the tree clean and merged; a file comes before the removal.
    try tmp.dir.writeFile(io, .{ .sub_path = "wt_m/notes.txt", .data = "work" });
    try cleaner.finish(&s, inline_executor.tokens[0]);
    try testing.expectEqual(@as(usize, 2), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[1]);
    try testing.expectEqualStrings(
        "cleanup pending: source changed before removal",
        s.actor.get(index).cleanup_why,
    );
    _ = try Io.Dir.cwd().statFile(io, tree, .{});
}

fn test_disk_mails(
    t: *db_module.TestDb,
    recipient: []const u8,
    urgent: bool,
    text: []const u8,
) !void {
    const mails = try db_module.mail_take(t.db, testing.allocator, recipient, 8);
    defer db_module.Mail.free_all(testing.allocator, mails);
    if (text.len == 0) return testing.expectEqual(@as(usize, 0), mails.len);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(text, mails[0].text);
    try testing.expectEqualStrings(db_module.SENDER_YMIR, mails[0].sender);
    try testing.expectEqual(urgent, mails[0].urgent);
}

// no reference test: git grep -i -E "disk|statfs|free_bytes" a0301b53d -- src (none);
// resource-strategy.md section 3: one mail to the session root per level change.
test "subagents cleanup: a disk notice goes once per fall to the session root of the live runs" {
    const gpa = testing.allocator;
    const io = testing.io;
    const GIB = build_gate.GIB;
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), "/unused", 100);
    defer cleaner.deinit();
    // No live run hears it: the level waits for a listener.
    try cleaner.watch_disk(&s, 14 * GIB);
    try testing.expectEqual(build_gate.Level.ok, cleaner.disk_level);
    // A live run of session s1 with a child; an ended run of session s1.
    _ = try test_ended_run(&s, "yw_c", "");
    db_module.Mail.free_all(gpa, try db_module.mail_take(t.db, gpa, "sup:s1", 8));
    const live: Run = .{ .id = "yw_a", .parent = "sup:s1", .task = "t" };
    _ = try s.start(try live.clone(gpa));
    const child: Run = .{ .id = "yw_b", .parent = "yw_a", .task = "t" };
    _ = try s.start(try child.clone(gpa));
    const warn = "[ymir disk] The disk has 14.0 GiB free, below the warn level of 16.0 GiB. " ++
        "Builds are refused below 8.0 GiB. Free disk space: delete the build folders of " ++
        "ended work (.zig-cache, zig-out, zig-pkg).";
    const critical = "[ymir disk] The disk has 7.0 GiB free, below the build floor of 8.0 GiB. " ++
        "New builds are refused; running builds go on. Free disk space now: delete the build " ++
        "folders of ended work (.zig-cache, zig-out, zig-pkg), or report the block.";
    try cleaner.watch_disk(&s, 20 * GIB);
    try test_disk_mails(&t, "sup:s1", false, "");
    try cleaner.watch_disk(&s, 14 * GIB);
    try test_disk_mails(&t, "sup:s1", false, warn);
    try test_disk_mails(&t, "yw_a", false, "");
    // The same level sends nothing, at any sample.
    for (0..10) |_| try cleaner.watch_disk(&s, 13 * GIB);
    try test_disk_mails(&t, "sup:s1", false, "");
    try cleaner.watch_disk(&s, 7 * GIB);
    try test_disk_mails(&t, "sup:s1", true, critical);
    // A rise sends nothing; a new fall sends again.
    try cleaner.watch_disk(&s, 10 * GIB);
    try cleaner.watch_disk(&s, 13 * GIB);
    try test_disk_mails(&t, "sup:s1", false, "");
    try cleaner.watch_disk(&s, 7 * GIB);
    try test_disk_mails(&t, "sup:s1", true, critical);
}

const ZIG_OUTPUTS = [_][]const u8{
    ".zig-cache/h/abc.txt",    "manifest",
    "zig-out/bin/notes.txt",   "text",
    "zig-pkg/p/build.zig.zon", ".{}",
};
const ZIG_EXCLUDE = ".zig-cache/\nzig-out/\nzig-pkg/\n";

// no reference test: user decision docs/resource-strategy.md 4.1-4.2
// (lesson resource-strategy-approved-disk-guard-and-build-slots-wait-f)
test "subagents cleanup: the regenerable folders of a merged tree go with a marker at the root" {
    const io = testing.io;
    const memory = try testing.allocator.alloc(u8, JOB_MEMORY);
    defer testing.allocator.free(memory);
    const cases = [_]DataCase{
        .{
            .name = "zig-marker",
            .tracked = &.{ "build.zig", "// build" },
            .files = &ZIG_OUTPUTS,
            .exclude = ZIG_EXCLUDE,
        },
        .{
            .name = "zig-no-marker",
            .files = &ZIG_OUTPUTS,
            .exclude = ZIG_EXCLUDE,
            .held = ".zig-cache/h/abc.txt",
        },
        .{
            .name = "zig-marker-unknown",
            .tracked = &.{ "build.zig", "// build" },
            .files = &(ZIG_OUTPUTS ++ [_][]const u8{ "notes/todo.txt", "user notes" }),
            .exclude = ZIG_EXCLUDE ++ "notes/\n",
            .held = "notes/todo.txt",
            .gone = ".zig-cache",
        },
    };
    for (cases) |case| try data_case(io, memory, case);
}

test "subagents cleanup: moving run evidence keeps runs/<id>/out/red.log after removal" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const memory = try testing.allocator.alloc(u8, JOB_MEMORY);
    defer testing.allocator.free(memory);
    _ = try git(io, memory, root, &.{ "init", "-q" });
    try testing.expect((try git(io, memory, root, &.{
        "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init",
    })) == .succeeded);

    var path_buffer: [prep_module.PATH_MAX]u8 = undefined;
    const wt_path = try std.mem.print(&path_buffer, "{s}/.ymir/local/worktrees/yw_ev1", .{root});
    try tmp.dir.createDirPath(io, ".ymir/local/worktrees");
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_ev1", wt_path, "HEAD" },
    )) == .succeeded);
    try tmp.dir.createDirPath(io, ".ymir/local/worktrees/yw_ev1/.ymir/local/runs/yw_ev1");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/local/worktrees/yw_ev1/.ymir/local/runs/yw_ev1/red.log",
        .data = "red-before-fix\n",
    });

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var clock: clock_module.FakeClock = .{};
    var scheduler = test_scheduler(testing.allocator, &t, &clock);
    defer scheduler.deinit();
    var exec: InlineExecutor = .{};
    var cleaner = try Cleaner.init(testing.allocator, io, exec.executor(), root, 100);
    defer cleaner.deinit();
    const run = try test_ended_run(&scheduler, "yw_ev1", wt_path);
    cleaner.sweep(&scheduler, 1000);
    try testing.expectEqual(@as(usize, 1), exec.count);
    try cleaner.finish(&scheduler, exec.tokens[0]);
    if (exec.count > 1) try cleaner.finish(&scheduler, exec.tokens[1]);
    try testing.expectEqual(Cleanup.done, scheduler.actor.get(run).cleanup);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, wt_path, .{}));
    const moved = try tmp.dir.readFileAlloc(
        io,
        ".ymir/local/runs/yw_ev1/out/red.log",
        testing.allocator,
        .limited(1024),
    );
    defer testing.allocator.free(moved);
    try testing.expectEqualStrings("red-before-fix\n", moved);
}

test "subagents cleanup: evidence move failure keeps the worktree and reports it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const memory = try testing.allocator.alloc(u8, JOB_MEMORY);
    defer testing.allocator.free(memory);
    _ = try git(io, memory, root, &.{ "init", "-q" });
    try testing.expect((try git(io, memory, root, &.{
        "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init",
    })) == .succeeded);

    var path_buffer: [prep_module.PATH_MAX]u8 = undefined;
    const wt_path = try std.mem.print(&path_buffer, "{s}/.ymir/local/worktrees/yw_ev2", .{root});
    try tmp.dir.createDirPath(io, ".ymir/local/worktrees");
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_ev2", wt_path, "HEAD" },
    )) == .succeeded);
    try tmp.dir.createDirPath(io, ".ymir/local/worktrees/yw_ev2/.ymir/local/runs/yw_ev2");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/local/worktrees/yw_ev2/.ymir/local/runs/yw_ev2/red.log",
        .data = "must-not-be-lost\n",
    });
    // Block the project run folder path with a regular file so the move fails.
    try tmp.dir.createDirPath(io, ".ymir/local/runs");
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/runs/yw_ev2", .data = "blocker" });

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var clock: clock_module.FakeClock = .{};
    var scheduler = test_scheduler(testing.allocator, &t, &clock);
    defer scheduler.deinit();
    var exec: InlineExecutor = .{};
    var cleaner = try Cleaner.init(testing.allocator, io, exec.executor(), root, 100);
    defer cleaner.deinit();
    const run = try test_ended_run(&scheduler, "yw_ev2", wt_path);
    cleaner.sweep(&scheduler, 1000);
    try testing.expectEqual(@as(usize, 1), exec.count);
    try cleaner.finish(&scheduler, exec.tokens[0]);
    if (exec.count > 1) try cleaner.finish(&scheduler, exec.tokens[1]);
    try testing.expect(scheduler.actor.get(run).cleanup != .done);
    const why = scheduler.actor.get(run).cleanup_why;
    try testing.expect(std.mem.find(u8, why, "evidence move failed") != null);
    // Worktree and evidence file are preserved.
    _ = try Io.Dir.cwd().statFile(io, wt_path, .{});
    const kept = try tmp.dir.readFileAlloc(
        io,
        ".ymir/local/worktrees/yw_ev2/.ymir/local/runs/yw_ev2/red.log",
        testing.allocator,
        .limited(1024),
    );
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("must-not-be-lost\n", kept);
}

test "subagents cleanup: evidence move lands under out/ and never populates top-level host files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const memory = try testing.allocator.alloc(u8, JOB_MEMORY);
    defer testing.allocator.free(memory);
    _ = try git(io, memory, root, &.{ "init", "-q" });
    try testing.expect((try git(io, memory, root, &.{
        "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init",
    })) == .succeeded);

    var path_buffer: [prep_module.PATH_MAX]u8 = undefined;
    const wt_path = try std.mem.print(&path_buffer, "{s}/.ymir/local/worktrees/yw_ev3", .{root});
    try tmp.dir.createDirPath(io, ".ymir/local/worktrees");
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_ev3", wt_path, "HEAD" },
    )) == .succeeded);
    try tmp.dir.createDirPath(io, ".ymir/local/worktrees/yw_ev3/.ymir/local/runs/yw_ev3");
    const planted = [_]struct { name: []const u8, body: []const u8 }{
        .{ .name = "settings.json", .body = "{\"security\":\"open\"}\n" },
        .{ .name = "Settings.json", .body = "{\"security\":\"open\"}\n" },
        .{ .name = "claude-settings.json", .body = "{}\n" },
        .{ .name = "session.db-wal", .body = "forged-wal\n" },
        .{ .name = "red.log", .body = "red-before-fix\n" },
    };
    for (planted) |f| {
        var rel_buf: [256]u8 = undefined;
        const rel = try std.mem.print(
            &rel_buf,
            ".ymir/local/worktrees/yw_ev3/.ymir/local/runs/yw_ev3/{s}",
            .{f.name},
        );
        try tmp.dir.writeFile(io, .{ .sub_path = rel, .data = f.body });
    }

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var clock: clock_module.FakeClock = .{};
    var scheduler = test_scheduler(testing.allocator, &t, &clock);
    defer scheduler.deinit();
    var exec: InlineExecutor = .{};
    var cleaner = try Cleaner.init(testing.allocator, io, exec.executor(), root, 100);
    defer cleaner.deinit();
    const run = try test_ended_run(&scheduler, "yw_ev3", wt_path);
    cleaner.sweep(&scheduler, 1000);
    try testing.expectEqual(@as(usize, 1), exec.count);
    try cleaner.finish(&scheduler, exec.tokens[0]);
    if (exec.count > 1) try cleaner.finish(&scheduler, exec.tokens[1]);
    try testing.expectEqual(Cleanup.done, scheduler.actor.get(run).cleanup);

    // None of the planted host-owned names may exist at the top level of runs/<id>/.
    for ([_][]const u8{
        ".ymir/local/runs/yw_ev3/settings.json",
        ".ymir/local/runs/yw_ev3/Settings.json",
        ".ymir/local/runs/yw_ev3/claude-settings.json",
        ".ymir/local/runs/yw_ev3/session.db-wal",
    }) |top_path| {
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.statFile(io, top_path, .{ .follow_symlinks = false }),
        );
    }

    // Evidence is preserved under out/.
    const moved = try tmp.dir.readFileAlloc(
        io,
        ".ymir/local/runs/yw_ev3/out/red.log",
        testing.allocator,
        .limited(1024),
    );
    defer testing.allocator.free(moved);
    try testing.expectEqualStrings("red-before-fix\n", moved);
}

test "subagents cleanup: C25 check_route_delete refuses variants with precedence" {
    // Each variant individually.
    try testing.expectEqual(
        @as(?CleanupRefusal, .run_live),
        check_route_delete(.{
            .run_id = "yw_1",
            .base = "main",
            .live = true,
            .facts = .{ .merged = true, .dirty = false },
            .has_verified_bundle = true,
        }),
    );
    try testing.expectEqual(
        @as(?CleanupRefusal, .dirty_tree),
        check_route_delete(.{
            .run_id = "yw_1",
            .base = "main",
            .live = false,
            .facts = .{ .merged = true, .dirty = true },
            .has_verified_bundle = true,
        }),
    );
    try testing.expectEqual(
        @as(?CleanupRefusal, .needs_person),
        check_route_delete(.{
            .run_id = "yw_1",
            .base = "main",
            .live = false,
            .facts = .{ .merged = true, .dirty = false, .held = "notes.txt" },
            .has_verified_bundle = true,
            .person_approved = false,
        }),
    );
    try testing.expectEqual(
        @as(?CleanupRefusal, .not_merged_not_saved),
        check_route_delete(.{
            .run_id = "yw_1",
            .base = "main",
            .live = false,
            .facts = .{ .merged = false, .dirty = false },
            .has_verified_bundle = false,
        }),
    );

    // Precedence: run_live > dirty_tree > needs_person > not_merged_not_saved.
    try testing.expectEqual(
        @as(?CleanupRefusal, .run_live),
        check_route_delete(.{
            .run_id = "yw_1",
            .base = "main",
            .live = true,
            .facts = .{ .merged = false, .dirty = true, .held = "a.txt" },
            .has_verified_bundle = false,
            .person_approved = false,
        }),
    );
    try testing.expectEqual(
        @as(?CleanupRefusal, .dirty_tree),
        check_route_delete(.{
            .run_id = "yw_1",
            .base = "main",
            .live = false,
            .facts = .{ .merged = false, .dirty = true, .held = "a.txt" },
            .has_verified_bundle = false,
            .person_approved = false,
        }),
    );
    try testing.expectEqual(
        @as(?CleanupRefusal, .needs_person),
        check_route_delete(.{
            .run_id = "yw_1",
            .base = "main",
            .live = false,
            .facts = .{ .merged = false, .dirty = false, .held = "a.txt" },
            .has_verified_bundle = false,
            .person_approved = false,
        }),
    );
}

test "subagents cleanup: C25 check_route_delete allows merged, saved, or approved" {
    // Clean and merged.
    try testing.expectEqual(
        @as(?CleanupRefusal, null),
        check_route_delete(.{
            .run_id = "yw_2",
            .base = "main",
            .live = false,
            .facts = .{ .merged = true, .dirty = false },
            .has_verified_bundle = false,
        }),
    );
    // Unmerged, but saved in a verified bundle.
    try testing.expectEqual(
        @as(?CleanupRefusal, null),
        check_route_delete(.{
            .run_id = "yw_2",
            .base = "main",
            .live = false,
            .facts = .{ .merged = false, .dirty = false },
            .has_verified_bundle = true,
        }),
    );
    // Held, but person approved and merged.
    try testing.expectEqual(
        @as(?CleanupRefusal, null),
        check_route_delete(.{
            .run_id = "yw_2",
            .base = "main",
            .live = false,
            .facts = .{ .merged = true, .dirty = false, .held = "notes.txt" },
            .has_verified_bundle = false,
            .person_approved = true,
        }),
    );
    // Held and person approved, but still unmerged with no verified bundle -> refused.
    try testing.expectEqual(
        @as(?CleanupRefusal, .not_merged_not_saved),
        check_route_delete(.{
            .run_id = "yw_2",
            .base = "main",
            .live = false,
            .facts = .{ .merged = false, .dirty = false, .held = "notes.txt" },
            .has_verified_bundle = false,
            .person_approved = true,
        }),
    );
}

test "subagents cleanup: C25 cleanup_refusal_text formats every variant" {
    const t_unmerged = try cleanup_refusal_text(
        testing.allocator,
        .not_merged_not_saved,
        "yw_abc",
        "main",
    );
    defer testing.allocator.free(t_unmerged);
    try testing.expectEqualStrings(
        "subagent.cleanup: yw_abc branch is not in main and has no verified bundle; " ++
            "subagent.handoff{id=\"yw_abc\", save=true} or merge it first.",
        t_unmerged,
    );

    const t_dirty = try cleanup_refusal_text(
        testing.allocator,
        .dirty_tree,
        "yw_abc",
        "main",
    );
    defer testing.allocator.free(t_dirty);
    try testing.expectEqualStrings(
        "subagent.cleanup: yw_abc has uncommitted changes; " ++
            "commit, stash, or inspect before deleting.",
        t_dirty,
    );

    const t_live = try cleanup_refusal_text(
        testing.allocator,
        .run_live,
        "yw_abc",
        "main",
    );
    defer testing.allocator.free(t_live);
    try testing.expectEqualStrings(
        "subagent.cleanup: yw_abc is still running; " ++
            "subagent.wait{ids={\"yw_abc\"}} or subagent.cancel{id=\"yw_abc\"} first.",
        t_live,
    );

    const t_person = try cleanup_refusal_text(
        testing.allocator,
        .needs_person,
        "yw_abc",
        "main",
    );
    defer testing.allocator.free(t_person);
    try testing.expectEqualStrings(
        "subagent.cleanup: yw_abc is held and requires person approval before deleting.",
        t_person,
    );
}

test "subagents cleanup: C25 has_verified_bundle_for_run verifies path, bundle, and tip" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [512]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..root_len];

    const memory = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(memory);

    // Initialize a real git repo with a subagent branch one commit ahead of base.
    try testing.expect((try git(io, memory, root, &.{ "init", "-q" })) == .succeeded);
    try testing.expect((try git(io, memory, root, &.{
        "-c",        "user.email=t@t", "-c",            "user.name=t",
        "commit",    "-q",             "--allow-empty", "-m",
        "base init",
    })) == .succeeded);
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "checkout", "-q", "-b", "ymir/yw_ok" },
    )) == .succeeded);
    try tmp.dir.writeFile(io, .{ .sub_path = "work.txt", .data = "bundle payload\n" });
    try testing.expect((try git(io, memory, root, &.{ "add", "work.txt" })) == .succeeded);
    try testing.expect((try git(io, memory, root, &.{
        "-c",     "user.email=t@t", "-c", "user.name=t",
        "commit", "-q",             "-m", "subagent commit",
    })) == .succeeded);
    try testing.expect((try git(io, memory, root, &.{ "checkout", "-q", "-" })) == .succeeded);

    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();

    // Missing branch table -> false.
    try testing.expect(!try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_none",
    ));

    try branch_ledger.ensure(db);

    // Empty run_id, empty repo_root, and missing row -> false.
    try testing.expect(!try has_verified_bundle_for_run(&db, testing.allocator, io, root, ""));
    try testing.expect(!try has_verified_bundle_for_run(&db, testing.allocator, io, "", "yw_ok"));
    try testing.expect(!try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_missing",
    ));

    // Row without a bundle path -> false.
    try branch_ledger.record_run_end(db, "yw_nobundle", "ymir/yw_nobundle", "deadbeef", 1, 100);
    try testing.expect(!try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_nobundle",
    ));

    // Row pointing to a missing file at expected bundle_path_for -> false.
    var bbuf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const missing_path = branch_ledger.bundle_path_for(&bbuf, root, "yw_gone").?;
    try branch_ledger.record_run_end(db, "yw_gone", "ymir/yw_gone", "deadbeef", 1, 100);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_gone", missing_path));
    try testing.expect(!try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_gone",
    ));

    // Row pointing to an empty (0-byte) file at expected bundle_path_for -> false.
    const empty_path = branch_ledger.bundle_path_for(&bbuf, root, "yw_empty").?;
    try tmp.dir.createDirPath(io, ".ymir/local/runs/yw_empty");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/local/runs/yw_empty/branch.bundle",
        .data = "",
    });
    try branch_ledger.record_run_end(db, "yw_empty", "ymir/yw_empty", "deadbeef", 1, 100);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_empty", empty_path));
    try testing.expect(!try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_empty",
    ));

    // Row pointing to a directory at expected bundle_path_for -> false.
    const dir_path = branch_ledger.bundle_path_for(&bbuf, root, "yw_dir").?;
    try tmp.dir.createDirPath(io, ".ymir/local/runs/yw_dir/branch.bundle");
    try branch_ledger.record_run_end(db, "yw_dir", "ymir/yw_dir", "deadbeef", 1, 100);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_dir", dir_path));
    try testing.expect(!try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_dir",
    ));

    // Header-only fake bundle (0 refs) at expected bundle_path_for -> false.
    const fake_path = branch_ledger.bundle_path_for(&bbuf, root, "yw_fake").?;
    try tmp.dir.createDirPath(io, ".ymir/local/runs/yw_fake");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/local/runs/yw_fake/branch.bundle",
        .data = "# v2 git bundle\n",
    });
    try branch_ledger.record_run_end(db, "yw_fake", "ymir/yw_fake", "deadbeef", 1, 100);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_fake", fake_path));
    try testing.expect(!try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_fake",
    ));

    // Corrupted non-bundle payload at expected bundle_path_for -> false.
    const corrupt_path = branch_ledger.bundle_path_for(&bbuf, root, "yw_corrupt").?;
    try tmp.dir.createDirPath(io, ".ymir/local/runs/yw_corrupt");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/local/runs/yw_corrupt/branch.bundle",
        .data = "not a git bundle\n",
    });
    try branch_ledger.record_run_end(db, "yw_corrupt", "ymir/yw_corrupt", "deadbeef", 1, 100);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_corrupt", corrupt_path));
    try testing.expect(!try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_corrupt",
    ));

    // Real git bundle stored at a forged/outside path (not bundle_path_for) -> false.
    const outside_path = try std.fmt.allocPrint(testing.allocator, "{s}/outside.bundle", .{root});
    defer testing.allocator.free(outside_path);
    try testing.expectEqual(
        branch_ledger.BundleOutcome.written,
        try branch_ledger.create_bundle(io, memory, root, "ymir/yw_ok", outside_path, .{}),
    );
    try branch_ledger.record_run_end(db, "yw_forged", "ymir/yw_ok", "deadbeef", 1, 100);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_forged", outside_path));
    try testing.expect(!try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_forged",
    ));

    // Real git bundle created via branch_ledger.create_bundle at bundle_path_for -> true.
    const ok_path = branch_ledger.bundle_path_for(&bbuf, root, "yw_ok").?;
    try testing.expectEqual(
        branch_ledger.BundleOutcome.written,
        try branch_ledger.create_bundle(io, memory, root, "ymir/yw_ok", ok_path, .{}),
    );
    try branch_ledger.record_run_end(db, "yw_ok", "ymir/yw_ok", "aaa111", 1, 100);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_ok", ok_path));
    try testing.expect(try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_ok",
    ));

    // record_run_end with unchanged tip keeps the recorded bundle.
    try branch_ledger.record_run_end(db, "yw_ok", "ymir/yw_ok", "aaa111", 1, 200);
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const row = (try branch_ledger.get(db, arena.allocator(), "yw_ok")).?;
        try testing.expectEqualStrings(ok_path, row.bundle);
    }
    try testing.expect(try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_ok",
    ));

    // record_run_end with a new tip clears the stale bundle path.
    try branch_ledger.record_run_end(db, "yw_ok", "ymir/yw_ok", "bbb222", 2, 300);
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const row = (try branch_ledger.get(db, arena.allocator(), "yw_ok")).?;
        try testing.expectEqualStrings("", row.bundle);
    }
    try testing.expect(!try has_verified_bundle_for_run(
        &db,
        testing.allocator,
        io,
        root,
        "yw_ok",
    ));
}

fn test_git_ok(io: Io, memory: []u8, dir: []const u8, args: []const []const u8) !void {
    try testing.expect((try git(io, memory, dir, args)) == .succeeded);
}

fn test_init_main_repo(io: Io, memory: []u8, root: []const u8) !void {
    try test_git_ok(io, memory, root, &.{ "init", "-q", "-b", "main" });
    try test_git_ok(io, memory, root, &.{ "config", "user.email", "t@t" });
    try test_git_ok(io, memory, root, &.{ "config", "user.name", "t" });
    try test_commit_file(io, memory, root, "base.txt", "base\n", "init");
}

fn test_commit_file(
    io: Io,
    memory: []u8,
    dir: []const u8,
    name: []const u8,
    body: []const u8,
    message: []const u8,
) !void {
    var path_buf: [1024]u8 = undefined;
    const file_path = try std.mem.print(&path_buf, "{s}/{s}", .{ dir, name });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = body });
    try test_git_ok(io, memory, dir, &.{ "add", "--", name });
    try test_git_ok(io, memory, dir, &.{ "commit", "-q", "-m", message });
}

fn test_rev_parse(io: Io, memory: []u8, dir: []const u8, rev: []const u8, out: []u8) ![]const u8 {
    const res = try git(io, memory, dir, &.{ "rev-parse", "--verify", "--quiet", rev });
    try testing.expect(res == .succeeded);
    const trimmed = std.mem.trim(u8, res.succeeded, " \r\n");
    return copy(out, trimmed);
}

fn test_branch_exists(io: Io, memory: []u8, root: []const u8, branch: []const u8) !bool {
    var ref_buf: [prep_module.PATH_MAX + 32]u8 = undefined;
    const ref = try std.mem.print(&ref_buf, "refs/heads/{s}", .{branch});
    return (try git(io, memory, root, &.{ "rev-parse", "--verify", "--quiet", ref })) == .succeeded;
}

fn test_run_cleaner_to_idle(
    cleaner: *Cleaner,
    scheduler: *Scheduler,
    exec: *InlineExecutor,
    now_ms: i64,
) !void {
    cleaner.sweep(scheduler, now_ms);
    var processed: usize = 0;
    var guard: usize = 0;
    while (processed < exec.count and guard < 16) : (guard += 1) {
        const tok = exec.tokens[processed];
        processed += 1;
        try cleaner.finish(scheduler, tok);
    }
    try testing.expectEqual(exec.count, processed);
}

fn test_ended_run_on_base(
    s: *Scheduler,
    id: []const u8,
    tree: []const u8,
    branch: []const u8,
    base: []const u8,
) !u32 {
    const gpa = s.gpa;
    const run: Run = .{ .id = id, .parent = "sup:s1", .task = "t" };
    const index = try s.start(try run.clone(gpa));
    try s.actor.get(index).set(gpa, "wt_path", tree);
    try s.actor.get(index).set(gpa, "wt_branch", branch);
    try s.actor.get(index).set(gpa, "wt_base", base);
    s.actor.get(index).report = .pass;
    try s.send(.{ .turn_ended = .{ .run = index, .end = .{ .done = "ok" } } });
    return index;
}

test "subagents cleanup: direct ancestor merge classifies .ancestor and cleans up" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, JOB_MEMORY);
    defer gpa.free(memory);

    try test_init_main_repo(io, memory, root);
    var wt_buf: [1024]u8 = undefined;
    const wt = try std.mem.print(&wt_buf, "{s}/wt_anc", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_anc", wt, "main" },
    )) == .succeeded);
    try test_commit_file(io, memory, wt, "anc.txt", "ancestor work\n", "ancestor commit");
    try test_git_ok(io, memory, root, &.{ "merge", "--ff-only", "-q", "ymir/yw_anc" });

    var held_buf: [artifacts.HELD_BYTES_MAX]u8 = undefined;
    const facts = try facts_of(io, memory, root, wt, "ymir/yw_anc", "main", &held_buf, true);
    try testing.expectEqual(MergeKind.ancestor, facts.merge_kind);
    try testing.expect(facts.merged);
    try testing.expect(!facts.dirty);
    try testing.expectEqual(@as(?CleanupRefusal, null), check_route_delete(.{
        .run_id = "yw_anc",
        .base = "main",
        .live = false,
        .facts = facts,
        .has_verified_bundle = false,
    }));

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 100 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const idx = try test_ended_run_on_base(&s, "yw_anc", wt, "ymir/yw_anc", "main");

    var exec: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, exec.executor(), root, 100);
    defer cleaner.deinit();
    try test_run_cleaner_to_idle(&cleaner, &s, &exec, 100);

    try testing.expectEqual(Cleanup.done, s.actor.get(idx).cleanup);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, wt, .{}));
    try testing.expect(!try test_branch_exists(io, memory, root, "ymir/yw_anc"));
}

test "subagents cleanup: cherry-pick commits classify .patch_equivalent and delete branch" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, JOB_MEMORY);
    defer gpa.free(memory);

    try test_init_main_repo(io, memory, root);

    // 1. Single-commit cherry-pick onto an advanced main, cleaned via Cleaner.
    var wt1_buf: [1024]u8 = undefined;
    const wt1 = try std.mem.print(&wt1_buf, "{s}/wt_cp1", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_cp1", wt1, "main" },
    )) == .succeeded);
    try test_commit_file(io, memory, wt1, "cp1.txt", "single cherry\n", "cp1");
    var c1_buf: [64]u8 = undefined;
    const c1 = try test_rev_parse(io, memory, wt1, "HEAD", &c1_buf);
    try test_commit_file(io, memory, root, "main1.txt", "main moved\n", "main advance");
    try testing.expect((try git(io, memory, root, &.{ "cherry-pick", c1 })) == .succeeded);

    var held_buf: [artifacts.HELD_BYTES_MAX]u8 = undefined;
    const facts1 = try facts_of(io, memory, root, wt1, "ymir/yw_cp1", "main", &held_buf, true);
    try testing.expectEqual(MergeKind.patch_equivalent, facts1.merge_kind);
    try testing.expect(facts1.merged);
    try testing.expect(!facts1.dirty);
    try testing.expectEqual(@as(?CleanupRefusal, null), check_route_delete(.{
        .run_id = "yw_cp1",
        .base = "main",
        .live = false,
        .facts = facts1,
        .has_verified_bundle = false,
    }));

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 200 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const idx1 = try test_ended_run_on_base(&s, "yw_cp1", wt1, "ymir/yw_cp1", "main");

    var exec: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, exec.executor(), root, 100);
    defer cleaner.deinit();
    try test_run_cleaner_to_idle(&cleaner, &s, &exec, 200);

    try testing.expectEqual(Cleanup.done, s.actor.get(idx1).cleanup);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, wt1, .{}));
    try testing.expect(!try test_branch_exists(io, memory, root, "ymir/yw_cp1"));

    // 2. Multi-commit cherry-pick onto main, cleaned via remove_for_run for ymir/<run_id>.
    var wt2_buf: [1024]u8 = undefined;
    const wt2 = try std.mem.print(&wt2_buf, "{s}/wt_cp2", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_cp2", wt2, "main" },
    )) == .succeeded);
    try test_commit_file(io, memory, wt2, "cp2_a.txt", "first\n", "cp2 a");
    var c2a_buf: [64]u8 = undefined;
    const c2a = try test_rev_parse(io, memory, wt2, "HEAD", &c2a_buf);
    try test_commit_file(io, memory, wt2, "cp2_b.txt", "second\n", "cp2 b");
    var c2b_buf: [64]u8 = undefined;
    const c2b = try test_rev_parse(io, memory, wt2, "HEAD", &c2b_buf);
    try test_commit_file(io, memory, root, "main2.txt", "main moved again\n", "main advance 2");
    try testing.expect((try git(io, memory, root, &.{ "cherry-pick", c2a, c2b })) == .succeeded);

    const facts2 = try facts_of(io, memory, root, wt2, "ymir/yw_cp2", "main", &held_buf, true);
    try testing.expectEqual(MergeKind.patch_equivalent, facts2.merge_kind);
    try testing.expect(facts2.merged);
    try testing.expect(!facts2.dirty);

    var b2_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const b2_path = branch_ledger.bundle_path_for(&b2_buf, root, "yw_cp2").?;
    try testing.expectEqual(
        Outcome{ .removed = true },
        try remove_for_run(
            io,
            memory,
            root,
            wt2,
            "ymir/yw_cp2",
            b2_path,
            .{ .base = "main" },
            "yw_cp2",
            false,
            null,
        ),
    );
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, wt2, .{}));
    try testing.expect(!try test_branch_exists(io, memory, root, "ymir/yw_cp2"));

    // 3. Non-run branch (not ymir/<run_id>) must NOT be force-deleted with -D
    // even when patch-equivalent.
    var wt3_buf: [1024]u8 = undefined;
    const wt3 = try std.mem.print(&wt3_buf, "{s}/wt_other", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "feature/other", wt3, "main" },
    )) == .succeeded);
    try test_commit_file(io, memory, wt3, "other.txt", "other\n", "other commit");
    var c3_buf: [64]u8 = undefined;
    const c3 = try test_rev_parse(io, memory, wt3, "HEAD", &c3_buf);
    try test_commit_file(io, memory, root, "main3.txt", "main moved 3\n", "main advance 3");
    try testing.expect((try git(io, memory, root, &.{ "cherry-pick", c3 })) == .succeeded);

    var b3_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const b3_path = branch_ledger.bundle_path_for(&b3_buf, root, "yw_cp3").?;
    try testing.expectEqual(
        Outcome{ .removed = false },
        try remove_for_run(
            io,
            memory,
            root,
            wt3,
            "feature/other",
            b3_path,
            .{ .base = "main" },
            "yw_cp3",
            false,
            null,
        ),
    );
    try testing.expect(try test_branch_exists(io, memory, root, "feature/other"));
}

test "subagents cleanup: rebased commits onto main classify .patch_equivalent and clean up" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, JOB_MEMORY);
    defer gpa.free(memory);

    try test_init_main_repo(io, memory, root);
    var wt_buf: [1024]u8 = undefined;
    const wt = try std.mem.print(&wt_buf, "{s}/wt_reb", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_reb", wt, "main" },
    )) == .succeeded);
    try test_commit_file(io, memory, wt, "reb1.txt", "rebase one\n", "reb 1");
    try test_commit_file(io, memory, wt, "reb2.txt", "rebase two\n", "reb 2");

    // Advance main, then rebase a copy of ymir/yw_reb onto main and fast-forward main.
    // ymir/yw_reb still points to the pre-rebase SHAs (not an ancestor of main).
    try test_commit_file(io, memory, root, "main_ahead.txt", "ahead\n", "main ahead");
    try test_git_ok(io, memory, root, &.{ "checkout", "-q", "-b", "rebased_tmp", "ymir/yw_reb" });
    try test_git_ok(io, memory, root, &.{ "rebase", "-q", "main" });
    try test_git_ok(io, memory, root, &.{ "checkout", "-q", "main" });
    try test_git_ok(io, memory, root, &.{ "merge", "--ff-only", "-q", "rebased_tmp" });
    try test_git_ok(io, memory, root, &.{ "branch", "-d", "rebased_tmp" });

    var held_buf: [artifacts.HELD_BYTES_MAX]u8 = undefined;
    const facts = try facts_of(io, memory, root, wt, "ymir/yw_reb", "main", &held_buf, true);
    try testing.expectEqual(MergeKind.patch_equivalent, facts.merge_kind);
    try testing.expect(facts.merged);
    try testing.expect(!facts.dirty);
    try testing.expectEqual(@as(?CleanupRefusal, null), check_route_delete(.{
        .run_id = "yw_reb",
        .base = "main",
        .live = false,
        .facts = facts,
        .has_verified_bundle = false,
    }));

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 300 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const idx = try test_ended_run_on_base(&s, "yw_reb", wt, "ymir/yw_reb", "main");

    var exec: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, exec.executor(), root, 100);
    defer cleaner.deinit();
    try test_run_cleaner_to_idle(&cleaner, &s, &exec, 300);

    try testing.expectEqual(Cleanup.done, s.actor.get(idx).cleanup);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, wt, .{}));
    try testing.expect(!try test_branch_exists(io, memory, root, "ymir/yw_reb"));
}

test "subagents cleanup: partial cherry-pick stays .none and refuses cleanup" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, JOB_MEMORY);
    defer gpa.free(memory);

    try test_init_main_repo(io, memory, root);
    var wt_buf: [1024]u8 = undefined;
    const wt = try std.mem.print(&wt_buf, "{s}/wt_part", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_part", wt, "main" },
    )) == .succeeded);
    try test_commit_file(io, memory, wt, "picked.txt", "picked\n", "picked commit");
    var picked_buf: [64]u8 = undefined;
    const picked_sha = try test_rev_parse(io, memory, wt, "HEAD", &picked_buf);
    try test_commit_file(io, memory, wt, "unpicked.txt", "still unmerged\n", "unpicked commit");

    // Pick only the first commit onto main; the second commit remains unmerged.
    try test_commit_file(io, memory, root, "main_step.txt", "step\n", "main step");
    try testing.expect((try git(io, memory, root, &.{ "cherry-pick", picked_sha })) == .succeeded);

    var held_buf: [artifacts.HELD_BYTES_MAX]u8 = undefined;
    const facts = try facts_of(io, memory, root, wt, "ymir/yw_part", "main", &held_buf, true);
    try testing.expectEqual(MergeKind.none, facts.merge_kind);
    try testing.expect(!facts.merged);
    try testing.expect(!facts.dirty);
    try testing.expectEqual(
        @as(?CleanupRefusal, .not_merged_not_saved),
        check_route_delete(.{
            .run_id = "yw_part",
            .base = "main",
            .live = false,
            .facts = facts,
            .has_verified_bundle = false,
        }),
    );

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 400 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const idx = try test_ended_run_on_base(&s, "yw_part", wt, "ymir/yw_part", "main");

    var exec: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, exec.executor(), root, 100);
    defer cleaner.deinit();
    try test_run_cleaner_to_idle(&cleaner, &s, &exec, 400);

    try testing.expectEqual(Cleanup.waiting, s.actor.get(idx).cleanup);
    try testing.expectEqualStrings(
        "cleanup waits for approval: the branch is not merged",
        s.actor.get(idx).cleanup_why,
    );
    _ = try Io.Dir.cwd().statFile(io, wt, .{});
    try testing.expect(try test_branch_exists(io, memory, root, "ymir/yw_part"));
}

test "subagents cleanup: dirty worktree after cherry-pick is still refused" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, JOB_MEMORY);
    defer gpa.free(memory);

    try test_init_main_repo(io, memory, root);
    var wt_buf: [1024]u8 = undefined;
    const wt = try std.mem.print(&wt_buf, "{s}/wt_dirty", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_dirty", wt, "main" },
    )) == .succeeded);
    try test_commit_file(io, memory, wt, "cp.txt", "cherry work\n", "cherry work");
    var sha_buf: [64]u8 = undefined;
    const sha = try test_rev_parse(io, memory, wt, "HEAD", &sha_buf);
    try test_commit_file(io, memory, root, "main_d.txt", "main\n", "main move");
    try testing.expect((try git(io, memory, root, &.{ "cherry-pick", sha })) == .succeeded);

    // Leave uncommitted work in the worktree after cherry-pick.
    var dirty_file_buf: [1024]u8 = undefined;
    const dirty_file = try std.mem.print(&dirty_file_buf, "{s}/uncommitted.txt", .{wt});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dirty_file, .data = "wip\n" });

    var held_buf: [artifacts.HELD_BYTES_MAX]u8 = undefined;
    const facts = try facts_of(io, memory, root, wt, "ymir/yw_dirty", "main", &held_buf, true);
    try testing.expectEqual(MergeKind.patch_equivalent, facts.merge_kind);
    try testing.expect(facts.merged);
    try testing.expect(facts.dirty);
    try testing.expectEqual(
        @as(?CleanupRefusal, .dirty_tree),
        check_route_delete(.{
            .run_id = "yw_dirty",
            .base = "main",
            .live = false,
            .facts = facts,
            .has_verified_bundle = false,
        }),
    );

    // remove_for_run without force refuses dirty worktree and preserves both worktree and branch.
    var b_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const b_path = branch_ledger.bundle_path_for(&b_buf, root, "yw_dirty").?;
    const outcome = try remove_for_run(
        io,
        memory,
        root,
        wt,
        "ymir/yw_dirty",
        b_path,
        .{ .base = "main" },
        "yw_dirty",
        false,
        null,
    );
    try testing.expect(outcome == .refused);
    _ = try Io.Dir.cwd().statFile(io, wt, .{});
    try testing.expect(try test_branch_exists(io, memory, root, "ymir/yw_dirty"));

    // Cleaner also holds the dirty worktree and never removes it or its branch.
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 500 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();
    const idx = try test_ended_run_on_base(&s, "yw_dirty", wt, "ymir/yw_dirty", "main");

    var exec: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, exec.executor(), root, 100);
    defer cleaner.deinit();
    try test_run_cleaner_to_idle(&cleaner, &s, &exec, 500);

    try testing.expectEqual(Cleanup.waiting, s.actor.get(idx).cleanup);
    try testing.expect(std.mem.find(u8, s.actor.get(idx).cleanup_why, "uncommitted.txt") != null);
    _ = try Io.Dir.cwd().statFile(io, wt, .{});
    try testing.expect(try test_branch_exists(io, memory, root, "ymir/yw_dirty"));
}

test "subagents cleanup: parse_git_cherry edge cases" {
    const sha1_a = "0123456789abcdef0123456789abcdef01234567";
    const sha1_b = "fedcba9876543210fedcba9876543210fedcba98";
    const sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    // Empty or blank-only output -> .none (must have at least one commit).
    try testing.expectEqual(MergeKind.none, parse_git_cherry(""));
    try testing.expectEqual(MergeKind.none, parse_git_cherry("\n"));
    try testing.expectEqual(MergeKind.none, parse_git_cherry("\r\n"));

    // Only "- " lines with valid full SHA-1 / SHA-256 -> .patch_equivalent.
    try testing.expectEqual(MergeKind.patch_equivalent, parse_git_cherry("- " ++ sha1_a ++ "\n"));
    try testing.expectEqual(
        MergeKind.patch_equivalent,
        parse_git_cherry("- " ++ sha1_a ++ "\n- " ++ sha1_b ++ "\n"),
    );
    try testing.expectEqual(MergeKind.patch_equivalent, parse_git_cherry("- " ++ sha1_a ++ "\r\n"));
    try testing.expectEqual(MergeKind.patch_equivalent, parse_git_cherry("- " ++ sha256 ++ "\n"));

    // Any "+ " unmerged commit -> .none.
    try testing.expectEqual(MergeKind.none, parse_git_cherry("+ " ++ sha1_a ++ "\n"));
    try testing.expectEqual(
        MergeKind.none,
        parse_git_cherry("- " ++ sha1_a ++ "\n+ " ++ sha1_b ++ "\n"),
    );
    try testing.expectEqual(
        MergeKind.none,
        parse_git_cherry("+ " ++ sha1_a ++ "\n- " ++ sha1_b ++ "\n"),
    );

    // Malformed lines -> .none.
    try testing.expectEqual(MergeKind.none, parse_git_cherry("fatal: bad revision\n"));
    try testing.expectEqual(MergeKind.none, parse_git_cherry("-" ++ sha1_a ++ "\n"));
    try testing.expectEqual(
        MergeKind.none,
        parse_git_cherry("- 0123456789abcdef0123456789abcdef0123456z\n"),
    );
    try testing.expectEqual(
        MergeKind.none,
        parse_git_cherry("- " ++ sha1_a ++ " subject\n"),
    );
    try testing.expectEqual(
        MergeKind.none,
        parse_git_cherry("- " ++ sha1_a ++ "\n\n- " ++ sha1_b ++ "\n"),
    );
    try testing.expectEqual(MergeKind.none, parse_git_cherry("- 0123456789abcdef\n"));

    // Truncated output (missing trailing newline or hitting OUTPUT_MAX ceiling) -> .none.
    try testing.expectEqual(MergeKind.none, parse_git_cherry("- " ++ sha1_a));
    try testing.expectEqual(MergeKind.none, parse_git_cherry("- " ++ sha1_a ++ "\n- 012345"));

    const oversized = try testing.allocator.alloc(u8, OUTPUT_MAX);
    defer testing.allocator.free(oversized);
    const line = "- " ++ sha1_a ++ "\n";
    var pos: usize = 0;
    while (pos + line.len <= oversized.len) : (pos += line.len) {
        @memcpy(oversized[pos..][0..line.len], line);
    }
    @memset(oversized[pos..], 'a');
    if (oversized.len > 0) oversized[oversized.len - 1] = '\n';
    try testing.expectEqual(MergeKind.none, parse_git_cherry(oversized));

    // Safe arg rejection: option-like refs return .none without failing.
    const memory = try testing.allocator.alloc(u8, JOB_MEMORY);
    defer testing.allocator.free(memory);
    try testing.expectEqual(
        MergeKind.none,
        try merge_kind_of(testing.io, memory, ".", "--version", "HEAD"),
    );
    try testing.expectEqual(
        MergeKind.none,
        try merge_kind_of(testing.io, memory, ".", "HEAD", "--version"),
    );
}

test "subagents cleanup: merged finish lists unowned commitments or keeps text" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    const who = [_][]const u8{ "-c", "user.email=t@t", "-c", "user.name=t" };
    _ = try git(io, memory, root, &.{ "init", "-q", "-b", "main" });
    try testing.expect((try git(io, memory, root, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "init" }))) == .succeeded);

    var path_buf1: [1024]u8 = undefined;
    const tree1 = try std.mem.print(&path_buf1, "{s}/wt_c1", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_c1", tree1, "HEAD" },
    )) == .succeeded);
    try testing.expect((try git(io, memory, tree1, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "c1" }))) == .succeeded);
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "merge", "-q", "--ff-only", "ymir/yw_c1" },
    )) == .succeeded);

    var path_buf2: [1024]u8 = undefined;
    const tree2 = try std.mem.print(&path_buf2, "{s}/wt_c2", .{root});
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "worktree", "add", "-q", "-b", "ymir/yw_c2", tree2, "HEAD" },
    )) == .succeeded);
    try testing.expect((try git(io, memory, tree2, &(who ++
        [_][]const u8{ "commit", "-q", "--allow-empty", "-m", "c2" }))) == .succeeded);
    try testing.expect((try git(
        io,
        memory,
        root,
        &.{ "merge", "-q", "--ff-only", "ymir/yw_c2" },
    )) == .succeeded);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var context: u8 = 0;
    var s: Scheduler = .init(gpa, t.db, fake.clock(), .{
        .project_root = root,
        .runners = .{ .context = &context, .vtable = &.{
            .spawn = NoRunners.spawn,
            .kill = NoRunners.kill,
        } },
        .preparer = .{ .context = &context, .begin_fn = NoRunners.begin },
    });
    defer s.deinit();

    // Case 1: no unowned open commitments -> cleanup_why is unchanged.
    const r1: Run = .{ .id = "yw_c1", .parent = "sup:s1", .task = "t1" };
    const idx1 = try s.start(try r1.clone(gpa));
    try s.actor.get(idx1).set(gpa, "wt_path", tree1);
    try s.actor.get(idx1).set(gpa, "wt_branch", "ymir/yw_c1");
    try s.actor.get(idx1).set(gpa, "wt_base", "main");
    s.actor.get(idx1).report = .pass;
    try s.send(.{ .turn_ended = .{ .run = idx1, .end = .{ .done = "ok" } } });

    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, 1), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[0]);
    try testing.expectEqual(@as(usize, 2), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[1]);
    try testing.expectEqual(Cleanup.done, s.actor.get(idx1).cleanup);
    var exp1_buf: [1200]u8 = undefined;
    const exp1 = try std.mem.print(&exp1_buf, "removed: {s} and the branch ymir/yw_c1", .{tree1});
    try testing.expectEqualStrings(exp1, s.actor.get(idx1).cleanup_why);

    // Case 2: 2 unowned open + 1 owned by yw_c2 -> closes yw_c2's and names the 2 unowned.
    _ = try commitments.add(t.db, .{
        .text = "Fix crash on exit",
        .kind = .fix,
        .source = .{ .decision = "queue.md" },
    }, 11);
    _ = try commitments.add(t.db, .{
        .text = "Add bench suite",
        .kind = .bench,
        .source = .{ .decision = "queue.md" },
    }, 12);
    _ = try commitments.add(t.db, .{
        .text = "Lane c2 item",
        .kind = .feature,
        .source = .{ .decision = "queue.md" },
        .run = "yw_c2",
    }, 13);

    const r2: Run = .{ .id = "yw_c2", .parent = "sup:s1", .task = "t2" };
    const idx2 = try s.start(try r2.clone(gpa));
    try s.actor.get(idx2).set(gpa, "wt_path", tree2);
    try s.actor.get(idx2).set(gpa, "wt_branch", "ymir/yw_c2");
    try s.actor.get(idx2).set(gpa, "wt_base", "main");
    s.actor.get(idx2).report = .pass;
    try s.send(.{ .turn_ended = .{ .run = idx2, .end = .{ .done = "ok" } } });

    cleaner.sweep(&s, 10 + CHECK_MS + 1);
    try testing.expectEqual(@as(usize, 3), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[2]);
    try testing.expectEqual(@as(usize, 4), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[3]);
    try testing.expectEqual(Cleanup.done, s.actor.get(idx2).cleanup);
    var exp2_buf: [1400]u8 = undefined;
    const exp2 = try std.mem.print(
        &exp2_buf,
        "removed: {s} and the branch ymir/yw_c2; " ++
            "open unowned commitments (2): #1 Fix crash on exit, #2 Add bench suite",
        .{tree2},
    );
    try testing.expectEqualStrings(exp2, s.actor.get(idx2).cleanup_why);
}

test "subagents cleanup: startup reconciles absent needs_you and fails closed otherwise" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    try artifacts.test_build_repo(io, memory, root);

    // 1. Run whose worktree and branch are both absent.
    var gone_buf: [prep_module.PATH_MAX]u8 = undefined;
    const gone_path = try std.mem.print(
        &gone_buf,
        "{s}/{s}/yw_gone",
        .{ root, prep_module.TREES_DIR },
    );

    // 2. Run whose worktree is absent, but branch still exists in Git.
    var alive_buf: [prep_module.PATH_MAX]u8 = undefined;
    const alive_path = try std.mem.print(
        &alive_buf,
        "{s}/{s}/yw_branch_alive",
        .{ root, prep_module.TREES_DIR },
    );
    const mk_br = try git(io, memory, root, &.{ "branch", "ymir/yw_branch_alive" });
    try testing.expect(mk_br == .succeeded);

    // 3. Run whose worktree directory was deleted on disk, but stays prunable in Git registry.
    var prunable_buf: [1024]u8 = undefined;
    const prunable_path = try artifacts.test_build_tree(
        io,
        memory,
        root,
        prep_module.TREES_DIR,
        "yw_prunable",
        &prunable_buf,
    );
    try Io.Dir.cwd().deleteTree(io, prunable_path);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();

    const why = Why.NEEDS_YOU ++ "cleanup pending: legacy";
    const i_gone = try test_ended_run(&s, "yw_gone", gone_path);
    try s.actor.get(i_gone).set(gpa, "cleanup_why", why);
    const i_alive = try test_ended_run(&s, "yw_branch_alive", alive_path);
    try s.actor.get(i_alive).set(gpa, "cleanup_why", why);
    const i_prunable = try test_ended_run(&s, "yw_prunable", prunable_path);
    try s.actor.get(i_prunable).set(gpa, "wt_branch", "");
    try s.actor.get(i_prunable).set(gpa, "cleanup_why", why);

    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, 3), inline_executor.count);
    for (0..inline_executor.count) |k| try cleaner.finish(&s, inline_executor.tokens[k]);

    try testing.expectEqual(Cleanup.done, s.actor.get(i_gone).cleanup);
    try testing.expect(!s.actor.get(i_gone).needs_you());
    try testing.expectEqualStrings(Why.ALREADY_GONE, s.actor.get(i_gone).cleanup_why);
    try testing.expectEqualStrings("", s.actor.get(i_gone).wt_path);
    try testing.expectEqualStrings("", s.actor.get(i_gone).wt_branch);

    try testing.expectEqual(Cleanup.waiting, s.actor.get(i_alive).cleanup);
    try testing.expect(s.actor.get(i_alive).needs_you());
    try testing.expectEqualStrings(why, s.actor.get(i_alive).cleanup_why);

    try testing.expectEqual(Cleanup.waiting, s.actor.get(i_prunable).cleanup);
    try testing.expect(s.actor.get(i_prunable).needs_you());
    try testing.expectEqualStrings(why, s.actor.get(i_prunable).cleanup_why);
}

test "subagents cleanup: startup trim_cursor reconciles needs_you past CLEAN_MAX without starving" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    try artifacts.test_build_repo(io, memory, root);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();

    const why = Why.NEEDS_YOU ++ "the branch is not merged";
    var tree_bufs: [CLEAN_MAX][1024]u8 = undefined;
    inline for (0..CLEAN_MAX) |k| {
        const id = std.fmt.comptimePrint("yw_real_{d}", .{k});
        const tree = try artifacts.test_build_tree(
            io,
            memory,
            root,
            prep_module.TREES_DIR,
            id,
            &tree_bufs[k],
        );
        const idx = try test_ended_run(&s, id, tree);
        try s.actor.get(idx).set(gpa, "cleanup_why", why);
    }
    var gone_buf: [prep_module.PATH_MAX]u8 = undefined;
    const gone_path = try std.mem.print(
        &gone_buf,
        "{s}/{s}/yw_fifth",
        .{ root, prep_module.TREES_DIR },
    );
    const i_fifth = try test_ended_run(&s, "yw_fifth", gone_path);
    try s.actor.get(i_fifth).set(gpa, "cleanup_why", why);

    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();

    // First sweep fills all CLEAN_MAX slots with the first 4 runs.
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, CLEAN_MAX), inline_executor.count);
    for (0..CLEAN_MAX) |k| try cleaner.finish(&s, inline_executor.tokens[k]);

    // Second sweep advances past CLEAN_MAX and reconciles the 5th absent run.
    cleaner.kick();
    cleaner.sweep(&s, 20);
    try testing.expectEqual(@as(usize, CLEAN_MAX + 1), inline_executor.count);
    try cleaner.finish(&s, inline_executor.tokens[CLEAN_MAX]);
    try testing.expectEqual(Cleanup.done, s.actor.get(i_fifth).cleanup);
    try testing.expect(!s.actor.get(i_fifth).needs_you());

    // Third sweep schedules no further trim jobs.
    cleaner.kick();
    cleaner.sweep(&s, 30);
    try testing.expectEqual(@as(usize, CLEAN_MAX + 1), inline_executor.count);
}

test "subagents cleanup: startup trim_cursor is not starved by CLEAN_MAX waiting check runs" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const memory = try gpa.alloc(u8, 4 * OUTPUT_MAX);
    defer gpa.free(memory);
    try artifacts.test_build_repo(io, memory, root);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var fake: clock_module.FakeClock = .{ .wall = 5 };
    var s = test_scheduler(gpa, &t, &fake);
    defer s.deinit();

    // Seed CLEAN_MAX + 1 persistent unmerged `.check` runs ahead of `needs_you` runs.
    var tree_bufs: [CLEAN_MAX + 1][1024]u8 = undefined;
    inline for (0..CLEAN_MAX + 1) |k| {
        const id = std.fmt.comptimePrint("yw_chk_{d}", .{k});
        const tree = try artifacts.test_build_tree(
            io,
            memory,
            root,
            prep_module.TREES_DIR,
            id,
            &tree_bufs[k],
        );
        _ = try test_ended_run(&s, id, tree);
    }

    // Seed CLEAN_MAX + 1 absent `needs_you` runs after all `.check` runs.
    const why = Why.NEEDS_YOU ++ "the branch is not merged";
    var ny_indices: [CLEAN_MAX + 1]u32 = undefined;
    var gone_bufs: [CLEAN_MAX + 1][prep_module.PATH_MAX]u8 = undefined;
    inline for (0..CLEAN_MAX + 1) |k| {
        const id = std.fmt.comptimePrint("yw_ny_{d}", .{k});
        const gone_path = try std.mem.print(
            &gone_bufs[k],
            "{s}/{s}/{s}",
            .{ root, prep_module.TREES_DIR, id },
        );
        const idx = try test_ended_run(&s, id, gone_path);
        try s.actor.get(idx).set(gpa, "cleanup_why", why);
        ny_indices[k] = idx;
    }

    var inline_executor: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_executor.executor(), root, 100);
    defer cleaner.deinit();

    // Sweep 1 prioritizes startup `.trim` over the `.check` runs ahead of them.
    cleaner.sweep(&s, 10);
    try testing.expectEqual(@as(usize, CLEAN_MAX), inline_executor.count);
    for (0..CLEAN_MAX) |k| try cleaner.finish(&s, inline_executor.tokens[k]);
    for (0..CLEAN_MAX) |k| {
        try testing.expectEqual(Cleanup.done, s.actor.get(ny_indices[k]).cleanup);
        try testing.expect(!s.actor.get(ny_indices[k]).needs_you());
    }
    inline_executor.count = 0;

    // Finish reset `check_at_ms = 0`, so sweep 2 runs immediately without `kick()` or `CHECK_MS`.
    cleaner.sweep(&s, 11);
    try testing.expectEqual(@as(usize, CLEAN_MAX), inline_executor.count);
    for (0..CLEAN_MAX) |k| try cleaner.finish(&s, inline_executor.tokens[k]);
    try testing.expectEqual(Cleanup.done, s.actor.get(ny_indices[CLEAN_MAX]).cleanup);
    try testing.expect(!s.actor.get(ny_indices[CLEAN_MAX]).needs_you());
    try testing.expect(!cleaner.trim_start);
    inline_executor.count = 0;

    // Sweep 2 already checked CLEAN_MAX - 1 of the `.check` runs; sweep 3 round-robins to
    // cover the remaining `.check` runs without starving index CLEAN_MAX.
    cleaner.sweep(&s, 11 + CHECK_MS);
    try testing.expectEqual(@as(usize, CLEAN_MAX), inline_executor.count);
    for (0..CLEAN_MAX) |k| try cleaner.finish(&s, inline_executor.tokens[k]);
    const last_check = s.actor.get(CLEAN_MAX);
    try testing.expectEqualStrings(
        Why.WAITS ++ "the branch is not merged",
        last_check.cleanup_why,
    );
}

test "subagents cleanup: tree_live honors live project.db rows and suppress_trim keeps cache" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var t = try db_module.TestDb.init();
    defer t.deinit();
    var clock: clock_module.FakeClock = .{};
    var s = test_scheduler(gpa, &t, &clock);
    defer s.deinit();

    var path_buf: [prep_module.PATH_MAX]u8 = undefined;
    const wt_path = try std.mem.print(&path_buf, "{s}/{s}/yw_live_db", .{
        root,
        prep_module.TREES_DIR,
    });
    // Another host holds a live run using `wt_path` in project.db; this scheduler has no entry.
    try db_module.run_put(t.db, gpa, &.{
        .id = "yw_live_db",
        .parent = "sup:s_other",
        .state = .running,
        .wt_path = wt_path,
    }, "s_other", null);
    try testing.expect(tree_live(&s, wt_path));

    // An in-flight job whose trim is suppressed by an arriving resume keeps `.zig-cache`.
    try tmp.dir.createDirPath(io, ".ymir/local/worktrees/yw_live_db/.zig-cache/h");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/local/worktrees/yw_live_db/build.zig",
        .data = "// build\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/local/worktrees/yw_live_db/.zig-cache/h/manifest",
        .data = "cached",
    });

    var inline_exec: InlineExecutor = .{};
    var cleaner = try Cleaner.init(gpa, io, inline_exec.executor(), root, 100);
    defer cleaner.deinit();
    cleaner.jobs[0] = .{
        .used = true,
        .io = io,
        .index = 7,
        .root = root,
        .state = .done,
        .trim = true,
        .memory = cleaner.memory[0..JOB_MEMORY],
    };
    cleaner.jobs[0].path = copy(&cleaner.jobs[0].path_buffer, wt_path);
    cleaner.suppress_trim(7, wt_path);
    trim_tree(&cleaner.jobs[0]);
    try tmp.dir.access(io, ".ymir/local/worktrees/yw_live_db/.zig-cache/h/manifest", .{});
    cleaner.jobs[0] = .{};
}
