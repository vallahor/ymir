//! Workflow `cleanup{run=}` verb and bundle-based worktree rebuild (design section 6b).
//!
//! Removes only paths recorded in `created_path` for a terminal child run of the calling workflow
//! whose branch is merged into its base/main or whose branch ledger disposition is auto-prunable.
//! Evidence and any needed bounded git bundle are saved before the worktree and branch are removed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sqlite = @import("../store/sqlite.zig");
const subagents_db = @import("../subagent/db.zig");
const run_module = @import("../subagent/run.zig");
const run_summary = @import("../subagent/run_summary.zig");
const Scheduler = @import("../subagent/scheduler.zig");
const cleanup_module = @import("../subagent/cleanup.zig");
const artifacts = @import("../subagent/cleanup_artifacts.zig");
const branch_ledger = @import("../subagent/branch_ledger.zig");
const commitments = @import("../subagent/commitments.zig");
const created_paths = @import("../subagent/created_paths.zig");
const prep_module = @import("../subagent/prep.zig");
const paths = @import("../platform/paths.zig");
const journal = @import("journal.zig");
const runtime = @import("runtime.zig");

const Run = run_module.Run;
const CallbackError = runtime.CallbackError;

pub const REFUSE_MISSING_RUN = "cleanup refused: run id is required";
pub const REFUSE_NOT_CHILD = "cleanup refused: run is not a child of this workflow";
pub const REFUSE_LIVE = "cleanup refused: child run is still live";
pub const REFUSE_RETRY_PENDING = "cleanup refused: child run has a retry pending";
pub const REFUSE_KEPT = "cleanup refused: child run was kept by user";
pub const REFUSE_CLEANUP_PENDING =
    "cleanup refused: child cleanup is already pending or waiting";
pub const REFUSE_HELD = "cleanup refused: child branch is held for user";
pub const REFUSE_UNMERGED =
    "cleanup refused: child branch is not merged and not auto-prunable";
pub const REFUSE_BAD_BUNDLE_PATH = "cleanup refused: bundle path is too long";
pub const REFUSE_GIT = "cleanup refused: git check failed";
pub const REFUSE_NO_IO = "cleanup refused: io unavailable";

pub const Context = struct {
    scheduler: *Scheduler,
    owner: []const u8,
    project_root: []const u8,
};

const CleanupResponse = struct {
    ok: bool,
    removed: []const []const u8,
    kept: []const []const u8,
    reason: []const u8,
    text: ?[]const u8 = null,
};

fn encode_response(
    arena: Allocator,
    ok: bool,
    removed: []const []const u8,
    kept: []const []const u8,
    reason: []const u8,
    text: ?[]const u8,
) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, CleanupResponse{
        .ok = ok,
        .removed = removed,
        .kept = kept,
        .reason = reason,
        .text = text,
    }, .{ .emit_null_optional_fields = false });
}

fn refuse_outcome(arena: Allocator, reason: []const u8) Allocator.Error!journal.Outcome {
    const json = try encode_response(arena, false, &.{}, &.{}, reason, null);
    return .{ .failed = .{ .cause = .refused, .result = json } };
}

fn parse_run_arg(arena: Allocator, input_json: []const u8) Allocator.Error!?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, input_json, .{}) catch
        return null;
    if (parsed.value != .object) return null;
    const val = parsed.value.object.get("run") orelse return null;
    if (val != .string or val.string.len == 0) return null;
    return val.string;
}

fn path_exists(io: Io, path: []const u8) bool {
    if (path.len == 0) return false;
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// True when `candidate` resolves lexically inside `root_dir` (or equals it when `allow_equal`).
fn is_under_root(
    arena: Allocator,
    candidate: []const u8,
    root_dir: []const u8,
    allow_equal: bool,
) Allocator.Error!bool {
    if (candidate.len == 0 or root_dir.len == 0) return false;
    const c = try std.fs.path.resolve(arena, &.{candidate});
    const r = try std.fs.path.resolve(arena, &.{root_dir});
    if (allow_equal and std.mem.eql(u8, c, r)) return true;
    return c.len > r.len and std.mem.startsWith(u8, c, r) and c[r.len] == std.fs.path.sep;
}

fn list_has(items: []const []const u8, target: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, target)) return true;
    }
    return false;
}

fn append_unique(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    value: []const u8,
) Allocator.Error!void {
    if (value.len == 0 or list_has(list.items, value)) return;
    try list.append(arena, try arena.dupe(u8, value));
}

fn is_parent_approvable_cleanup(run: *const Run) bool {
    if (run.cleanup != .waiting and run.cleanup != .asked) return false;
    if (run.needs_you()) return false;
    return std.mem.eql(u8, run.cleanup_why, run_module.CleanupWhy.PHYSICAL) or
        std.mem.startsWith(u8, run.cleanup_why, run_module.CleanupWhy.WAITS);
}

fn load_target_run(
    scheduler: *Scheduler,
    gpa: Allocator,
    run_id: []const u8,
    owned_out: *?Run,
) CallbackError!?*const Run {
    if (scheduler.actor.find(run_id)) |idx| {
        return scheduler.actor.get(idx);
    }
    const loaded = subagents_db.run_get(scheduler.db, gpa, run_id) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    };
    if (loaded) |r| {
        owned_out.* = r;
        return &owned_out.*.?;
    }
    return null;
}

fn update_cleaned_run(
    scheduler: *Scheduler,
    run_id: []const u8,
    worktree_removed: bool,
    branch_removed: bool,
) void {
    const gpa = scheduler.gpa;
    if (scheduler.actor.find(run_id)) |idx| {
        const run = scheduler.actor.get(idx);
        if (worktree_removed) {
            run.set(gpa, "wt_path", "") catch |err| {
                std.log.warn("workflow cleanup: clear wt_path for {s} failed: {t}", .{
                    run_id, err,
                });
            };
            run.cleanup = .deleted;
        }
        if (branch_removed) {
            run.set(gpa, "wt_branch", "") catch |err| {
                std.log.warn("workflow cleanup: clear wt_branch for {s} failed: {t}", .{
                    run_id, err,
                });
            };
        }
        scheduler.persist(idx) catch |err| {
            std.log.warn("workflow cleanup: persist {s} failed: {t}", .{ run_id, err });
        };
        return;
    }
    var loaded = (subagents_db.run_get(scheduler.db, gpa, run_id) catch return) orelse return;
    defer loaded.deinit(gpa);
    if (worktree_removed) {
        loaded.set(gpa, "wt_path", "") catch |err| {
            std.log.warn("workflow cleanup: clear db wt_path for {s} failed: {t}", .{
                run_id, err,
            });
        };
        loaded.cleanup = .deleted;
    }
    if (branch_removed) {
        loaded.set(gpa, "wt_branch", "") catch |err| {
            std.log.warn("workflow cleanup: clear db wt_branch for {s} failed: {t}", .{
                run_id, err,
            });
        };
    }
    const data = loaded.encode(gpa) catch |err| {
        std.log.warn("workflow cleanup: encode {s} failed: {t}", .{ run_id, err });
        return;
    };
    defer gpa.free(data);
    var stmt = scheduler.db.prepare("UPDATE run SET data = ?2 WHERE id = ?1") catch |err| {
        std.log.warn("workflow cleanup: prepare update {s} failed: {t}", .{ run_id, err });
        return;
    };
    defer stmt.finalize();
    stmt.bind_text(1, run_id) catch |err| {
        std.log.warn("workflow cleanup: bind id {s} failed: {t}", .{ run_id, err });
        return;
    };
    stmt.bind_text(2, data) catch |err| {
        std.log.warn("workflow cleanup: bind data {s} failed: {t}", .{ run_id, err });
        return;
    };
    _ = stmt.step() catch |err| {
        std.log.warn("workflow cleanup: update data {s} failed: {t}", .{ run_id, err });
    };
}

/// Executes the journaled `cleanup{run=}` verb for a workflow run.
pub fn run_cleanup(
    ctx: Context,
    arena: Allocator,
    input_json: []const u8,
) CallbackError!journal.Outcome {
    const run_id = (try parse_run_arg(arena, input_json)) orelse {
        return refuse_outcome(arena, REFUSE_MISSING_RUN);
    };

    const scheduler = ctx.scheduler;
    const db = scheduler.db;
    const io = scheduler.options.io orelse return refuse_outcome(arena, REFUSE_NO_IO);
    const now_ms = scheduler.clock.wall_ms();

    var owned_run: ?Run = null;
    defer if (owned_run) |*r| r.deinit(scheduler.gpa);

    const target = (try load_target_run(scheduler, scheduler.gpa, run_id, &owned_run)) orelse {
        return refuse_outcome(arena, REFUSE_NOT_CHILD);
    };
    if (!std.mem.eql(u8, target.parent, ctx.owner)) {
        return refuse_outcome(arena, REFUSE_NOT_CHILD);
    }
    if (!target.state.terminal()) {
        return refuse_outcome(arena, REFUSE_LIVE);
    }
    if (target.retry_at != 0) {
        return refuse_outcome(arena, REFUSE_RETRY_PENDING);
    }
    if (std.mem.startsWith(u8, target.cleanup_why, run_module.CleanupWhy.KEPT)) {
        return refuse_outcome(arena, REFUSE_KEPT);
    }
    const parent_approvable = is_parent_approvable_cleanup(target);
    if (target.cleanup == .approved or
        ((target.cleanup == .waiting or target.cleanup == .asked) and !parent_approvable))
    {
        return refuse_outcome(arena, REFUSE_CLEANUP_PENDING);
    }
    const target_actor_idx = scheduler.actor.find(run_id);
    if (scheduler.options.cleaner) |cleaner| {
        if (target_actor_idx) |idx| {
            if (cleaner.reserves(idx)) return refuse_outcome(arena, REFUSE_CLEANUP_PENDING);
        }
        if (cleaner.reserves_artifacts(target.wt_path, target.wt_branch)) {
            return refuse_outcome(arena, REFUSE_CLEANUP_PENDING);
        }
    }
    if (parent_approvable and target.wt_path.len > 0) {
        cleanup_module.may_decide(target, ctx.owner, .approve) catch {
            return refuse_outcome(arena, REFUSE_CLEANUP_PENDING);
        };
    }

    const project_root = if (ctx.project_root.len > 0) ctx.project_root else target.cwd;
    const open = created_paths.list_open(db, arena, run_id) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    };

    var wt_row: ?created_paths.Row = null;
    var br_row: ?created_paths.Row = null;
    for (open) |row| {
        switch (row.kind) {
            .worktree => if (wt_row == null) {
                wt_row = row;
            },
            .branch => if (br_row == null) {
                br_row = row;
            },
            else => {},
        }
    }

    const ledger = branch_ledger.get(db, arena, run_id) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
    };
    const branch_for_check = if (br_row) |b| b.path else target.wt_branch;
    const base_ref = if (target.worktree_base.len > 0) target.worktree_base else "HEAD";

    const mem = try arena.alloc(u8, 64 * 1024);

    // Eligibility: merged into main/base OR branch ledger disposition is auto-prunable/abandoned.
    // A workflow never passes `--force` to `git worktree remove`: dirty trees always refuse.
    var is_auto_prunable = false;
    var is_merged = false;
    if (ledger) |row| {
        if (row.disposition == .held_for_user) {
            return refuse_outcome(arena, REFUSE_HELD);
        } else if (row.disposition == .merged) {
            is_merged = true;
        } else if (row.disposition.auto_prunable()) {
            is_auto_prunable = true;
        } else if (branch_for_check.len > 0) {
            const merged = cleanup_module.merged_of(
                io,
                mem,
                project_root,
                branch_for_check,
                base_ref,
            ) catch return refuse_outcome(arena, REFUSE_GIT);
            if (!merged) return refuse_outcome(arena, REFUSE_UNMERGED);
            is_merged = true;
        }
    } else if (branch_for_check.len > 0) {
        const merged = cleanup_module.merged_of(
            io,
            mem,
            project_root,
            branch_for_check,
            base_ref,
        ) catch return refuse_outcome(arena, REFUSE_GIT);
        if (!merged) return refuse_outcome(arena, REFUSE_UNMERGED);
        is_merged = true;
    }

    var removed: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList([]const u8) = .empty;

    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, project_root, run_id) orelse {
        return refuse_outcome(arena, REFUSE_BAD_BUNDLE_PATH);
    };
    const bundle_opts: branch_ledger.BundleOptions = .{ .base = base_ref };

    var worktree_src_run_dir: []const u8 = "";
    var did_remove_wt = false;
    var did_remove_br = false;

    if (wt_row) |wt| {
        // Delete regenerable build folders inside the recorded worktree before worktree remove.
        var wt_dir_buf: [prep_module.PATH_MAX + 32]u8 = undefined;
        if (cleanup_module.worktrees_of(&wt_dir_buf, project_root)) |worktrees_dir| {
            _ = artifacts.delete_regenerable(io, mem, worktrees_dir, wt.path) catch |err| {
                std.log.warn("workflow cleanup: delete_regenerable for {s} failed: {t}", .{
                    run_id, err,
                });
            };
        }

        const br_name = if (br_row) |b| b.path else "";
        var ev_moved: cleanup_module.EvidenceMoved = .{};
        const out = cleanup_module.remove_for_run(
            io,
            mem,
            project_root,
            wt.path,
            br_name,
            bundle_path,
            bundle_opts,
            run_id,
            false,
            &ev_moved,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(arena, "cleanup refused: {t}", .{err});
            return refuse_outcome(arena, msg);
        };
        switch (out) {
            .refused => |why| {
                var why_buf: [cleanup_module.ERROR_MAX]u8 = undefined;
                return refuse_outcome(arena, why.text(&why_buf));
            },
            .removed => |branch_deleted| {
                did_remove_wt = true;
                did_remove_br = branch_deleted and br_row != null;
                if (!did_remove_br and is_auto_prunable and br_row != null) {
                    // Clean worktree was already removed without --force; delete the unmerged
                    // auto-prunable branch ref after ensuring its verified bundle is on disk.
                    if (branch_ledger.delete_branch_with_bundle(
                        io,
                        mem,
                        project_root,
                        br_name,
                        bundle_path,
                        bundle_opts,
                        true,
                    )) |_| {
                        did_remove_br = true;
                    } else |err| {
                        std.log.warn("workflow cleanup: delete unmerged branch {s} failed: {t}", .{
                            br_name, err,
                        });
                    }
                }

                if (ev_moved.created_run_folder) {
                    const dst = try std.fmt.allocPrint(
                        arena,
                        "{s}/.ymir/local/runs/{s}",
                        .{ project_root, run_id },
                    );
                    created_paths.record(db, run_id, .run_folder, dst, now_ms) catch |err| {
                        std.log.warn("workflow cleanup: record run_folder failed: {t}", .{err});
                    };
                    try append_unique(arena, &kept, dst);
                }
                if (ev_moved.created_run_out) {
                    const dst_out = try std.fmt.allocPrint(
                        arena,
                        "{s}/.ymir/local/runs/{s}/out",
                        .{ project_root, run_id },
                    );
                    created_paths.record(db, run_id, .run_out, dst_out, now_ms) catch |err| {
                        std.log.warn("workflow cleanup: record run_out failed: {t}", .{err});
                    };
                    try append_unique(arena, &kept, dst_out);
                }
                if (ev_moved.removed_src) {
                    worktree_src_run_dir = try std.fmt.allocPrint(
                        arena,
                        "{s}/.ymir/local/runs/{s}",
                        .{ wt.path, run_id },
                    );
                    _ = created_paths.mark_removed(
                        db,
                        run_id,
                        .run_folder,
                        worktree_src_run_dir,
                        now_ms,
                    ) catch |err| {
                        std.log.warn("workflow cleanup: mark src run_folder failed: {t}", .{err});
                    };
                    try append_unique(arena, &removed, worktree_src_run_dir);
                }
                if (path_exists(io, bundle_path)) {
                    _ = branch_ledger.set_bundle(db, run_id, bundle_path) catch |err| {
                        std.log.warn("workflow cleanup: set_bundle failed: {t}", .{err});
                    };
                    created_paths.record(db, run_id, .bundle, bundle_path, now_ms) catch |err| {
                        std.log.warn("workflow cleanup: record bundle failed: {t}", .{err});
                    };
                    try append_unique(arena, &kept, bundle_path);
                }
                _ = created_paths.mark_removed(db, run_id, .worktree, wt.path, now_ms) catch |err| {
                    std.log.warn("workflow cleanup: mark worktree failed: {t}", .{err});
                };
                try append_unique(arena, &removed, wt.path);

                if (did_remove_br) {
                    _ = created_paths.mark_removed(
                        db,
                        run_id,
                        .branch,
                        br_name,
                        now_ms,
                    ) catch |err| {
                        std.log.warn("workflow cleanup: mark branch failed: {t}", .{err});
                    };
                    try append_unique(arena, &removed, br_name);
                } else if (br_row) |b| {
                    try append_unique(arena, &kept, b.path);
                }
                if (is_merged) {
                    _ = branch_ledger.mark_merged(db, io, run_id, now_ms) catch |err| {
                        std.log.warn("workflow cleanup: mark_merged failed: {t}", .{err});
                    };
                }
            },
        }
    } else if (br_row) |br| {
        var diagnostics: branch_ledger.BundleDiagnostics = .{};
        var delete_opts = bundle_opts;
        delete_opts.diagnostics = &diagnostics;
        const bundle_out = branch_ledger.delete_branch_with_bundle(
            io,
            mem,
            project_root,
            br.path,
            bundle_path,
            delete_opts,
            is_auto_prunable,
        ) catch |err| {
            var text_buf: [cleanup_module.ERROR_MAX]u8 = undefined;
            return refuse_outcome(arena, branch_ledger.bundle_refusal_text(
                &text_buf,
                err,
                diagnostics.unmerged_commits,
            ));
        };
        did_remove_br = true;
        if (bundle_out == .written) {
            _ = branch_ledger.set_bundle(db, run_id, bundle_path) catch |err| {
                std.log.warn("workflow cleanup: set_bundle failed: {t}", .{err});
            };
            created_paths.record(db, run_id, .bundle, bundle_path, now_ms) catch |err| {
                std.log.warn("workflow cleanup: record bundle failed: {t}", .{err});
            };
            try append_unique(arena, &kept, bundle_path);
        }
        _ = created_paths.mark_removed(db, run_id, .branch, br.path, now_ms) catch |err| {
            std.log.warn("workflow cleanup: mark branch failed: {t}", .{err});
        };
        try append_unique(arena, &removed, br.path);
    }
    var unowned_notice: []const u8 = "";
    if (is_merged) {
        unowned_notice = commitments.on_lane_merge_from_roots(
            db,
            arena,
            io,
            scheduler.options.state_root,
            project_root,
            "",
            run_id,
            target.wt_tip,
            now_ms,
        );
    }

    if (parent_approvable) {
        if (scheduler.actor.find(run_id)) |idx| {
            scheduler.send(.{ .cleanup_decide = .{ .run = idx, .how = .approve } }) catch |err|
                switch (err) {
                    error.CleanupBusy => return refuse_outcome(arena, REFUSE_CLEANUP_PENDING),
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.Failed,
                };
        }
    }
    if (did_remove_wt or did_remove_br) {
        update_cleaned_run(scheduler, run_id, did_remove_wt, did_remove_br);
    }

    // Handle remaining recorded open paths (never touch anything not in created_path).
    for (open) |row| {
        switch (row.kind) {
            .worktree, .branch => {},
            .bundle, .run_out => try append_unique(arena, &kept, row.path),
            .run_folder => {
                if (worktree_src_run_dir.len > 0 and
                    std.mem.eql(u8, row.path, worktree_src_run_dir))
                {
                    continue;
                }
                try append_unique(arena, &kept, row.path);
            },
            .scratch => {
                const run_scratch = paths.run_file(
                    arena,
                    .native,
                    project_root,
                    .scratch,
                    run_id,
                ) catch "";
                if (run_scratch.len == 0 or
                    !(try is_under_root(arena, row.path, run_scratch, true)))
                {
                    try append_unique(arena, &kept, row.path);
                    continue;
                }
                Io.Dir.cwd().deleteTree(io, row.path) catch |err| {
                    std.log.warn("workflow cleanup: deleteTree scratch {s} failed: {t}", .{
                        row.path, err,
                    });
                    try append_unique(arena, &kept, row.path);
                    continue;
                };
                _ = created_paths.mark_removed(
                    db,
                    run_id,
                    .scratch,
                    row.path,
                    now_ms,
                ) catch |err| {
                    std.log.warn("workflow cleanup: mark scratch failed: {t}", .{err});
                };
                try append_unique(arena, &removed, row.path);
            },
        }
    }

    const notice: ?[]const u8 = if (unowned_notice.len > 0) unowned_notice else null;
    const json = try encode_response(arena, true, removed.items, kept.items, "", notice);
    return .{ .done = json };
}

/// Outcome of `cleanup_merged_lane`.
pub const MergedLaneOutcome = enum {
    cleaned,
    kept_unmerged,
    refused,
};

pub const MergedLaneCleanupOptions = struct {
    db: sqlite.Db,
    io: Io,
    project_root: []const u8,
    project_id: []const u8 = "",
    run_id: []const u8,
    /// Optional explicit archive root; empty uses `<project_root>/.ymir/local/archive/runs`.
    archive_root: []const u8 = "",
    /// Optional `planner.db` handle to close request rows owned by the merged lane.
    planner_db: ?sqlite.Db = null,
    /// Optional merge commit SHA; empty falls back to `target.wt_tip` or `run_id`.
    commit: []const u8 = "",
    now_ms: i64 = 0,
    stats: run_summary.StrategyStats = .{},
};

pub const MergedLaneCleanupResult = struct {
    outcome: MergedLaneOutcome,
    summary_written: bool = false,
    archive_path: []const u8 = "",
    archived_files: u32 = 0,
    worktree_removed: bool = false,
    branch_removed: bool = false,
    run_row_removed: bool = false,
    reason: []const u8 = "",
    unowned_commitments_text: []const u8 = "",
};

pub const MergedLaneCleanupError = Allocator.Error || subagents_db.Error ||
    run_summary.ArchiveError || run_summary.DeleteError;

/// S7 post-merge lane cleanup:
/// 1. Verifies the run is terminal and its branch is merged into its base; an unmerged branch
///    keeps its worktree and `run` row untouched (`.kept_unmerged`).
/// 2. Writes the typed `run_summary` stats row FIRST.
/// 3. Archives a durable copy of the run folder BEFORE removing ephemeral artifacts.
/// 4. Removes regenerable build outputs, the worktree, and the merged branch without `--force`.
/// 5. Deletes the ephemeral `run` row ONLY after summary, archive, and worktree removal succeed.
pub fn cleanup_merged_lane(
    arena: Allocator,
    opts: MergedLaneCleanupOptions,
) MergedLaneCleanupError!MergedLaneCleanupResult {
    var target = (try subagents_db.run_get(opts.db, arena, opts.run_id)) orelse {
        return .{ .outcome = .refused, .reason = REFUSE_NOT_CHILD };
    };
    defer target.deinit(arena);
    if (!target.state.terminal()) {
        return .{ .outcome = .refused, .reason = REFUSE_LIVE };
    }
    if (target.retry_at != 0) {
        return .{ .outcome = .refused, .reason = REFUSE_RETRY_PENDING };
    }

    const project_root = if (opts.project_root.len > 0) opts.project_root else target.cwd;
    const open = created_paths.list_open(opts.db, arena, opts.run_id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .outcome = .refused,
            .reason = "cleanup refused: created_path read failed",
        },
    };

    var wt_row: ?created_paths.Row = null;
    var br_row: ?created_paths.Row = null;
    for (open) |row| {
        switch (row.kind) {
            .worktree => if (wt_row == null) {
                wt_row = row;
            },
            .branch => if (br_row == null) {
                br_row = row;
            },
            else => {},
        }
    }

    const wt_path = if (wt_row) |w| w.path else target.wt_path;
    const br_name = if (br_row) |b| b.path else target.wt_branch;
    const has_explicit_base = target.wt_base.len > 0 or target.worktree_base.len > 0;
    const base_ref = if (target.wt_base.len > 0)
        target.wt_base
    else if (target.worktree_base.len > 0)
        target.worktree_base
    else
        "HEAD";

    const mem = try arena.alloc(u8, 64 * 1024);

    // Step 1: check merged status. Fail closed on ledger read errors and detached/unmerged trees.
    const ledger = branch_ledger.get(opts.db, arena, opts.run_id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .outcome = .refused,
            .reason = "cleanup refused: branch ledger read failed",
        },
    };
    if (ledger) |row| {
        if (row.disposition == .held_for_user) {
            return .{ .outcome = .kept_unmerged, .reason = REFUSE_HELD };
        }
    }
    const merged_by_ledger = if (ledger) |row| row.disposition == .merged else false;
    if (!merged_by_ledger) {
        if (br_name.len > 0) {
            const merged = cleanup_module.merged_of(
                opts.io,
                mem,
                project_root,
                br_name,
                base_ref,
            ) catch return .{ .outcome = .refused, .reason = REFUSE_GIT };
            if (!merged) {
                return .{ .outcome = .kept_unmerged, .reason = REFUSE_UNMERGED };
            }
        } else if (wt_path.len > 0) {
            if (!has_explicit_base) {
                return .{ .outcome = .kept_unmerged, .reason = REFUSE_UNMERGED };
            }
            const merged = cleanup_module.merged_of(
                opts.io,
                mem,
                wt_path,
                "HEAD",
                base_ref,
            ) catch return .{ .outcome = .refused, .reason = REFUSE_GIT };
            if (!merged) {
                return .{ .outcome = .kept_unmerged, .reason = REFUSE_UNMERGED };
            }
        }
    }

    // Step 2: write the durable `run_summary` stats row BEFORE removing any ephemeral state.
    var stats = opts.stats;
    if (stats.cleanup_outcome.len == 0) stats.cleanup_outcome = "merged_cleaned";
    var summary = try run_summary.RunSummaryRecord.from_run(
        arena,
        &target,
        opts.project_id,
        stats,
    );
    {
        var sup_stmt = try opts.db.prepare("SELECT session FROM run WHERE id = ?1 LIMIT 1");
        defer sup_stmt.finalize();
        try sup_stmt.bind_text(1, opts.run_id);
        if (try sup_stmt.step()) {
            const sup = sup_stmt.column_text(0);
            if (sup.len > 0) summary.parent_session = try arena.dupe(u8, sup);
        }
    }
    try run_summary.record(opts.db, summary);

    // Step 3: archive/copy the run folder BEFORE removing the worktree and run row.
    const archived = try run_summary.archive_run_folder(
        opts.io,
        arena,
        project_root,
        wt_path,
        opts.run_id,
        opts.archive_root,
    );

    // Step 4: remove worktree and merged branch (never `--force`).
    var did_remove_wt = false;
    var did_remove_br = false;
    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, project_root, opts.run_id) orelse
        return .{
            .outcome = .refused,
            .summary_written = true,
            .archive_path = archived.archive_path,
            .archived_files = archived.files_copied,
            .reason = REFUSE_BAD_BUNDLE_PATH,
        };
    const bundle_opts: branch_ledger.BundleOptions = .{ .base = base_ref };

    if (wt_path.len > 0) {
        var wt_dir_buf: [prep_module.PATH_MAX + 32]u8 = undefined;
        if (cleanup_module.worktrees_of(&wt_dir_buf, project_root)) |worktrees_dir| {
            _ = artifacts.delete_regenerable(opts.io, mem, worktrees_dir, wt_path) catch |err| {
                std.log.warn("merged lane cleanup: delete_regenerable for {s} failed: {t}", .{
                    opts.run_id, err,
                });
            };
        }
        var ev_moved: cleanup_module.EvidenceMoved = .{};
        const out = cleanup_module.remove_for_run(
            opts.io,
            mem,
            project_root,
            wt_path,
            br_name,
            bundle_path,
            bundle_opts,
            opts.run_id,
            false,
            &ev_moved,
        ) catch |err| {
            const msg = try std.fmt.allocPrint(arena, "cleanup refused: {t}", .{err});
            return .{
                .outcome = .refused,
                .summary_written = true,
                .archive_path = archived.archive_path,
                .archived_files = archived.files_copied,
                .reason = msg,
            };
        };
        switch (out) {
            .refused => |why| {
                var why_buf: [cleanup_module.ERROR_MAX]u8 = undefined;
                return .{
                    .outcome = .refused,
                    .summary_written = true,
                    .archive_path = archived.archive_path,
                    .archived_files = archived.files_copied,
                    .reason = try arena.dupe(u8, why.text(&why_buf)),
                };
            },
            .removed => |branch_deleted| {
                did_remove_wt = true;
                did_remove_br = branch_deleted and br_name.len > 0;
                _ = created_paths.mark_removed(
                    opts.db,
                    opts.run_id,
                    .worktree,
                    wt_path,
                    opts.now_ms,
                ) catch |err| {
                    std.log.warn("merged lane cleanup: mark worktree removed failed: {t}", .{err});
                };
                if (did_remove_br) {
                    _ = created_paths.mark_removed(
                        opts.db,
                        opts.run_id,
                        .branch,
                        br_name,
                        opts.now_ms,
                    ) catch |err| {
                        std.log.warn(
                            "merged lane cleanup: mark branch removed failed: {t}",
                            .{err},
                        );
                    };
                }
                _ = branch_ledger.mark_merged(
                    opts.db,
                    opts.io,
                    opts.run_id,
                    opts.now_ms,
                ) catch |err| {
                    std.log.warn("merged lane cleanup: mark_merged failed: {t}", .{err});
                };
            },
        }
    } else if (br_name.len > 0) {
        var diagnostics: branch_ledger.BundleDiagnostics = .{};
        var delete_opts = bundle_opts;
        delete_opts.diagnostics = &diagnostics;
        _ = branch_ledger.delete_branch_with_bundle(
            opts.io,
            mem,
            project_root,
            br_name,
            bundle_path,
            delete_opts,
            false,
        ) catch |err| {
            var text_buf: [cleanup_module.ERROR_MAX]u8 = undefined;
            return .{
                .outcome = .refused,
                .summary_written = true,
                .archive_path = archived.archive_path,
                .archived_files = archived.files_copied,
                .reason = try arena.dupe(u8, branch_ledger.bundle_refusal_text(
                    &text_buf,
                    err,
                    diagnostics.unmerged_commits,
                )),
            };
        };
        did_remove_br = true;
        _ = created_paths.mark_removed(
            opts.db,
            opts.run_id,
            .branch,
            br_name,
            opts.now_ms,
        ) catch |err| {
            std.log.warn("merged lane cleanup: mark branch removed failed: {t}", .{err});
        };
    }

    const merge_project = if (opts.project_id.len > 0) opts.project_id else project_root;
    const merge_commit = if (opts.commit.len > 0) opts.commit else target.wt_tip;
    var unowned_text: []const u8 = "";
    if (commitments.on_lane_merge(
        opts.db,
        opts.planner_db,
        arena,
        merge_project,
        opts.run_id,
        merge_commit,
        opts.now_ms,
    )) |rep| {
        unowned_text = try commitments.format_unowned_open_summary(arena, rep.unowned_open);
    } else |err| {
        std.log.warn("merged lane cleanup: commitment close failed for {s}: {t}", .{
            opts.run_id,
            err,
        });
    }

    // Step 5: delete the ephemeral `run` row ONLY after stats, archive, and worktree removal.
    const removed_row = try run_summary.delete_ephemeral_run(opts.db, opts.run_id);

    return .{
        .outcome = .cleaned,
        .summary_written = true,
        .archive_path = archived.archive_path,
        .archived_files = archived.files_copied,
        .worktree_removed = did_remove_wt,
        .branch_removed = did_remove_br,
        .run_row_removed = removed_row,
        .unowned_commitments_text = unowned_text,
    };
}

pub const RebuildError = error{
    OutOfMemory,
    NoSource,
    GitFailed,
    DirCreateFailed,
    TargetExists,
    InvalidTarget,
};

fn run_git_cmd(
    io: Io,
    gpa: Allocator,
    cwd: []const u8,
    args: []const []const u8,
) RebuildError!bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.appendSlice(gpa, args);
    const out = std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
    }) catch return error.GitFailed;
    defer gpa.free(out.stdout);
    defer gpa.free(out.stderr);
    return out.term == .exited and out.term.exited == 0;
}

/// Rebuilds a cleaned child run's worktree from its surviving git branch or stored git bundle,
/// and records the recreated branch/worktree in `created_path`.
pub fn rebuild_worktree(
    db: sqlite.Db,
    io: Io,
    arena: Allocator,
    project_root: []const u8,
    run_id: []const u8,
    target_path: []const u8,
    now_ms: i64,
) RebuildError!void {
    var wt_dir_buf: [prep_module.PATH_MAX + 32]u8 = undefined;
    const worktrees_dir = cleanup_module.worktrees_of(&wt_dir_buf, project_root) orelse
        return error.InvalidTarget;
    if (!(try is_under_root(arena, target_path, worktrees_dir, false))) {
        return error.InvalidTarget;
    }
    if (path_exists(io, target_path)) return error.TargetExists;

    const ledger = (branch_ledger.get(db, arena, run_id) catch return error.NoSource) orelse
        return error.NoSource;
    if (ledger.branch.len == 0) return error.NoSource;

    const ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{ledger.branch});
    const has_branch = try run_git_cmd(
        io,
        arena,
        project_root,
        &.{ "rev-parse", "--verify", "--quiet", ref },
    );
    if (!has_branch) {
        var bbuf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
        const bundle_path = if (ledger.bundle.len > 0)
            ledger.bundle
        else
            branch_ledger.bundle_path_for(&bbuf, project_root, run_id) orelse
                return error.NoSource;
        if (!path_exists(io, bundle_path)) return error.NoSource;
        const refspec = try std.fmt.allocPrint(arena, "{s}:{s}", .{ ref, ref });
        const fetched = try run_git_cmd(
            io,
            arena,
            project_root,
            &.{ "fetch", bundle_path, refspec },
        );
        if (!fetched) return error.GitFailed;
        created_paths.record(db, run_id, .branch, ledger.branch, now_ms) catch |err| {
            std.log.warn("workflow rebuild: record branch failed: {t}", .{err});
        };
    }

    if (std.fs.path.dirname(target_path)) |parent| {
        Io.Dir.cwd().createDirPath(io, parent) catch return error.DirCreateFailed;
    }
    const added = try run_git_cmd(
        io,
        arena,
        project_root,
        &.{ "worktree", "add", target_path, ledger.branch },
    );
    if (!added) return error.GitFailed;
    created_paths.record(db, run_id, .worktree, target_path, now_ms) catch |err| {
        std.log.warn("workflow rebuild: record worktree failed: {t}", .{err});
    };
}
