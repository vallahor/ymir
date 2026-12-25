//! Host-level GUI operations: session trash/untrash, persisted open sessions, quit/cleanup
//! summary, and Git worktree lifecycle management.

const std = @import("std");
const host = @import("host.zig");
const Host = host.Host;
const Ref = host.Ref;
const runners = @import("runners.zig");
const work = @import("work.zig");
const protocol = @import("../wire/protocol.zig");
const codec = @import("../wire/codec.zig");
const paths = @import("../platform/paths.zig");
const store = @import("../store/store.zig");
const session_module = @import("../session/session.zig");
const subagent_info = @import("../subagent/info.zig");
const run_module = @import("../subagent/run.zig");

const OPEN_SESSIONS_FILE = "open_sessions.json";
const OPEN_SESSIONS_MAX = 128;
const OPEN_SESSIONS_BYTES_MAX = 256 * 1024;
const WALK_DEPTH_MAX = 16;
const WALK_ENTRIES_MAX = 4096;
const WORKTREE_BRANCH_MAX = 200;
const WORKTREE_REF_MAX = 256;
const WORKTREE_LIST_MAX = 64;
const WORKTREE_BRANCHES_MAX = 256;
const WORKTREE_PATH_BYTES_MAX = 4096;
const TRASH_LOCK_ATTEMPTS_MAX: u32 = 100;
const TRASH_LOCK_WAIT_MS: i64 = 5;
/// `x-ymir/session/trash`: stops the session's host runner (or conflicts when busy without
/// `force`), checks the writer lock, moves the session folder into `<root>/.ymir/local/trash/<id>`,
/// and removes its index row.
pub fn serve_session_trash(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
    known: ?u32,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XSessionTrashParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "expected session");
    };
    if (!valid_session_id(params.session)) {
        return host.reply_error(h, ref, id, .invalid_params, "session: expected a session id");
    }
    const project_index = resolve_session_project(h, params.session, params.project, known) orelse {
        return host.reply_error(h, ref, id, .not_found, "no such session");
    };
    const root = h.projects.items[project_index].root;

    var ended = false;
    if (runners.runner_of(h, params.session)) |slot| {
        if (runners.busy(h, ref, slot)) |why| {
            if (!params.force) {
                return host.reply_error(h, ref, id, .conflict, why.text());
            }
        }
        host.end_session(h, slot, "the session was trashed");
        ended = true;
    }

    const session_dir = paths.run_file(arena, .native, root, .session, params.session) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    std.Io.Dir.cwd().access(h.io, session_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return host.reply_error(h, ref, id, .not_found, "no such session"),
        else => return host.reply_error(h, ref, id, .internal, "cannot access session folder"),
    };

    const db_file = session_module.db_path(arena, root, params.session) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const lock_attempts: u32 = if (ended) TRASH_LOCK_ATTEMPTS_MAX else 1;
    var lock: ?session_module.lock.WriterLock = null;
    for (0..lock_attempts) |attempt| {
        if (session_module.lock.WriterLock.acquire(arena, h.io, db_file)) |acquired| {
            lock = acquired;
            break;
        } else |err| switch (err) {
            error.Busy => {
                if (attempt + 1 < lock_attempts) {
                    h.io.sleep(.fromMilliseconds(TRASH_LOCK_WAIT_MS), .awake) catch |sleep_err|
                        switch (sleep_err) {
                            error.Canceled => break,
                        };
                }
            },
            error.OutOfMemory => {
                return host.reply_error(h, ref, id, .internal, "out of memory");
            },
        }
    }
    if (lock) |*acquired| {
        acquired.release();
    } else {
        return reply_json(protocol.XSessionTrashResult, h, ref, id, .{
            .trashed = false,
            .ended = ended,
            .held = true,
            .held_outside = true,
            .lock = .held_outside,
        });
    }

    const local_dir = paths.project_file(arena, .native, root, .state) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const trash_root = paths.join(arena, .native, &.{ local_dir, "trash" }) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    std.Io.Dir.cwd().createDirPath(h.io, trash_root) catch {
        return host.reply_error(h, ref, id, .internal, "cannot create trash folder");
    };
    const trash_path = paths.join(arena, .native, &.{ trash_root, params.session }) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    // Remove any stale trashed copy with the same id before moving the current folder in.
    std.Io.Dir.cwd().deleteTree(h.io, trash_path) catch {
        return host.reply_error(h, ref, id, .internal, "cannot replace trashed session");
    };
    std.Io.Dir.rename(std.Io.Dir.cwd(), session_dir, std.Io.Dir.cwd(), trash_path, h.io) catch {
        return host.reply_error(h, ref, id, .internal, "cannot move session to trash");
    };
    work.snapshot_invalidate(h, params.session, null);
    remove_session_row(arena, root, params.session);
    _ = reclaim_database_space(h.io, arena, .project, root, h.config.state_root, .{});

    reply_json(protocol.XSessionTrashResult, h, ref, id, .{
        .trashed = true,
        .trash_path = trash_path,
        .ended = ended,
        .lock = .free,
    });
}

/// `x-ymir/session/untrash`: restores a trashed session folder back into
/// `<root>/.ymir/local/sessions/<id>`.
pub fn serve_session_untrash(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
    known: ?u32,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XSessionUntrashParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "expected session");
    };
    if (!valid_session_id(params.session)) {
        return host.reply_error(h, ref, id, .invalid_params, "session: expected a session id");
    }
    const project_index = resolve_trash_project(h, params.session, params.project, known) orelse {
        return host.reply_error(h, ref, id, .not_found, "no such trashed session");
    };
    const root = h.projects.items[project_index].root;
    const local_dir = paths.project_file(arena, .native, root, .state) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const trash_path = paths.join(arena, .native, &.{ local_dir, "trash", params.session }) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const session_dir = paths.run_file(arena, .native, root, .session, params.session) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    if (dir_exists(h.io, session_dir)) {
        return host.reply_error(h, ref, id, .conflict, "session already exists");
    }
    const sessions_parent = paths.join(arena, .native, &.{ local_dir, "sessions" }) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    std.Io.Dir.cwd().createDirPath(h.io, sessions_parent) catch {
        return host.reply_error(h, ref, id, .internal, "cannot create sessions folder");
    };
    std.Io.Dir.rename(std.Io.Dir.cwd(), trash_path, std.Io.Dir.cwd(), session_dir, h.io) catch {
        return host.reply_error(h, ref, id, .internal, "cannot restore session from trash");
    };
    reply_json(protocol.XSessionUntrashResult, h, ref, id, .{ .restored = true });
}

/// `x-ymir/sessions/open`: gets or atomically persists the GUI's open session tabs under the
/// host's state directory.
pub fn serve_open_sessions(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XOpenSessionsParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "expected op");
    };
    const dir = if (h.config.state_root.len > 0) h.config.state_root else h.config.listen_dir;
    if (dir.len == 0) {
        return host.reply_error(h, ref, id, .internal, "state directory unavailable");
    }
    switch (params.op) {
        .get => {
            const entries = read_open_sessions(arena, h.io, dir) catch |err| switch (err) {
                error.OutOfMemory => {
                    return host.reply_error(h, ref, id, .internal, "out of memory");
                },
                else => &.{},
            };
            reply_json(protocol.XOpenSessionsResult, h, ref, id, .{ .sessions = entries });
        },
        .set => {
            if (params.sessions.len > OPEN_SESSIONS_MAX) {
                return host.reply_error(h, ref, id, .invalid_params, "sessions: at most 128");
            }
            for (params.sessions) |entry| {
                if (!valid_session_id(entry.session)) {
                    return host.reply_error(
                        h,
                        ref,
                        id,
                        .invalid_params,
                        "sessions: invalid session id",
                    );
                }
            }
            write_open_sessions(arena, h.io, dir, params.sessions) catch {
                return host.reply_error(h, ref, id, .internal, "cannot save open sessions");
            };
            reply_json(
                protocol.XOpenSessionsResult,
                h,
                ref,
                id,
                .{ .sessions = params.sessions },
            );
        },
    }
}

/// `x-ymir/host/summary`: reports active subagents, cleanup-waiting subagents, dirty worktrees,
/// and reclaimable trash/worktree bytes for one project or all registered projects.
pub fn serve_host_summary(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
    known: ?u32,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XHostSummaryParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "invalid summary params");
    };
    var selected: ?u32 = known;
    if (selected == null) {
        if (params.project) |proj_id| {
            selected = host.project_of_id(h, proj_id) orelse {
                return host.reply_error(h, ref, id, .not_found, "no such project");
            };
        }
    }

    var active_subagents: std.ArrayList(protocol.SubagentInfo) = .empty;
    var cleanup_subagents: std.ArrayList(protocol.SubagentInfo) = .empty;
    var dirty_worktrees: std.ArrayList(protocol.XDirtyWorktree) = .empty;
    var caches: std.ArrayList(protocol.XCacheSummary) = .empty;
    var reclaimable: i64 = 0;

    const planner_path: ?[:0]const u8 = if (h.config.state_root.len > 0) blk: {
        const pf = paths.join(
            arena,
            .native,
            &.{ h.config.state_root, "planner.db" },
        ) catch break :blk null;
        break :blk arena.dupeSentinel(u8, pf, 0) catch null;
    } else null;

    for (h.projects.items, 0..) |proj, idx| {
        if (selected) |want| if (want != @as(u32, @intCast(idx))) continue;
        summarize_project(
            h.io,
            arena,
            proj.root,
            planner_path,
            &active_subagents,
            &cleanup_subagents,
            &dirty_worktrees,
            &caches,
            &reclaimable,
        ) catch continue;
    }

    reply_json(protocol.XHostSummaryResult, h, ref, id, .{
        .active_subagents = active_subagents.items,
        .cleanup_subagents = cleanup_subagents.items,
        .dirty_worktrees = dirty_worktrees.items,
        .caches = caches.items,
        .reclaimable_bytes = reclaimable,
    });
}

/// `x-ymir/worktree/create`: creates a sibling Git worktree beside the repository's main
/// checkout using `<parent(main_top)>/<base(main_top)>-<branch with '/' as '-'>`.
pub fn serve_worktree_create(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
    known: ?u32,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XWorktreeCreateParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "expected branch");
    };
    if (!valid_branch_name(params.branch)) {
        return host.reply_error(h, ref, id, .invalid_params, "branch: invalid Git branch name");
    }
    const base_ref: ?[]const u8 = if (params.base_ref) |raw_ref|
        if (raw_ref.len > 0) raw_ref else null
    else
        null;
    if (base_ref) |br| {
        if (!valid_base_ref(br)) {
            return host.reply_error(h, ref, id, .invalid_params, "base_ref: invalid Git ref");
        }
    }
    const root = resolve_project_root(h, params.project, known) orelse {
        return host.reply_error(h, ref, id, .not_found, "no such project");
    };

    const list_out = run_git(arena, h.io, root, &.{ "worktree", "list", "--porcelain" }) catch {
        return host.reply_error(h, ref, id, .internal, "git worktree list failed");
    };
    if (!list_out.ok) {
        return host.reply_error(h, ref, id, .unsupported, "Not a git repository");
    }
    const main_top = first_worktree_path(list_out.stdout) orelse {
        return host.reply_error(h, ref, id, .unsupported, "Not a git repository");
    };
    const wt_path = worktree_path(arena, main_top, params.branch) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };

    const ref_name = std.fmt.allocPrint(arena, "refs/heads/{s}", .{params.branch}) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const rev_argv = [_][]const u8{ "rev-parse", "--verify", "-q", ref_name };
    const check_branch = run_git(arena, h.io, root, &rev_argv) catch {
        return host.reply_error(h, ref, id, .internal, "git rev-parse failed");
    };
    const created_branch = !check_branch.ok;
    if (created_branch) {
        if (base_ref) |br| {
            const commit_ref = std.fmt.allocPrint(arena, "{s}^{{commit}}", .{br}) catch {
                return host.reply_error(h, ref, id, .internal, "out of memory");
            };
            const check_base = run_git(
                arena,
                h.io,
                root,
                &.{ "rev-parse", "--verify", "-q", commit_ref },
            ) catch {
                return host.reply_error(h, ref, id, .internal, "git rev-parse failed");
            };
            if (!check_base.ok) {
                return host.reply_error(h, ref, id, .not_found, "base_ref: unknown Git ref");
            }
        }
    }
    const add_out = if (check_branch.ok)
        run_git(arena, h.io, root, &.{ "worktree", "add", wt_path, params.branch }) catch {
            return host.reply_error(h, ref, id, .internal, "git worktree add failed");
        }
    else if (base_ref) |br|
        run_git(
            arena,
            h.io,
            root,
            &.{ "worktree", "add", "-b", params.branch, wt_path, br },
        ) catch {
            return host.reply_error(h, ref, id, .internal, "git worktree add failed");
        }
    else
        run_git(arena, h.io, root, &.{ "worktree", "add", "-b", params.branch, wt_path }) catch {
            return host.reply_error(h, ref, id, .internal, "git worktree add failed");
        };
    if (!add_out.ok) {
        const msg = git_error_text(add_out, "git worktree add failed");
        return host.reply_error(h, ref, id, .conflict, msg);
    }

    reply_json(protocol.XWorktreeCreateResult, h, ref, id, .{
        .path = wt_path,
        .branch = params.branch,
        .created_branch = created_branch,
    });
}

/// `x-ymir/worktree/list`: lists the repository's Git worktrees with dirty and ahead/behind counts.
pub fn serve_worktree_list(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
    known: ?u32,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XWorktreeListParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "invalid worktree/list params");
    };
    const root = resolve_project_root(h, params.project, known) orelse {
        return host.reply_error(h, ref, id, .not_found, "no such project");
    };
    const list_out = run_git(arena, h.io, root, &.{ "worktree", "list", "--porcelain" }) catch {
        return host.reply_error(h, ref, id, .internal, "git worktree list failed");
    };
    if (!list_out.ok) {
        return host.reply_error(h, ref, id, .unsupported, "Not a git repository");
    }
    const parsed = parse_worktree_porcelain(arena, list_out.stdout) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    var main_branch: []const u8 = "";
    for (parsed) |entry| {
        if (entry.is_main and !entry.detached) {
            main_branch = entry.branch;
            break;
        }
    }
    var entries: std.ArrayList(protocol.XWorktreeEntry) = .empty;
    for (parsed) |wt| {
        if (wt.bare) continue;
        var st: WorktreeStatus = .{};
        if (dir_exists(h.io, wt.path)) {
            const st_out = run_git(
                arena,
                h.io,
                wt.path,
                &.{ "status", "--porcelain=v2", "--branch" },
            ) catch null;
            if (st_out) |out| {
                if (out.ok) st = parse_status_porcelain_v2(out.stdout);
            }
            if (!st.has_ab and !wt.is_main and main_branch.len > 0) {
                const range = std.fmt.allocPrint(arena, "{s}...HEAD", .{main_branch}) catch null;
                if (range) |rev_range| {
                    const ab_out = run_git(
                        arena,
                        h.io,
                        wt.path,
                        &.{ "rev-list", "--left-right", "--count", rev_range },
                    ) catch null;
                    if (ab_out) |out| {
                        if (out.ok) {
                            if (parse_left_right_count(out.stdout)) |counts| {
                                st.behind = counts.behind;
                                st.ahead = counts.ahead;
                            }
                        }
                    }
                }
            }
        }
        entries.append(arena, .{
            .path = wt.path,
            .branch = wt.branch,
            .head = wt.head,
            .is_main = wt.is_main,
            .dirty = st.dirty,
            .ahead = st.ahead,
            .behind = st.behind,
            .detached = wt.detached,
        }) catch {
            return host.reply_error(h, ref, id, .internal, "out of memory");
        };
    }
    reply_json(protocol.XWorktreeListResult, h, ref, id, .{
        .worktrees = entries.items,
    });
}

/// `x-ymir/worktree/branches`: lists bounded local and remote branches for base-ref picking.
pub fn serve_worktree_branches(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
    known: ?u32,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XWorktreeBranchesParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "invalid worktree/branches params");
    };
    const root = resolve_project_root(h, params.project, known) orelse {
        return host.reply_error(h, ref, id, .not_found, "no such project");
    };
    const repo_check = run_git(arena, h.io, root, &.{ "rev-parse", "--git-dir" }) catch {
        return host.reply_error(h, ref, id, .internal, "git rev-parse failed");
    };
    if (!repo_check.ok) {
        return host.reply_error(h, ref, id, .unsupported, "Not a git repository");
    }
    const sym_out = run_git(arena, h.io, root, &.{ "symbolic-ref", "--short", "HEAD" }) catch null;
    const current: []const u8 = if (sym_out) |out|
        if (out.ok) std.mem.trim(u8, out.stdout, " \t\r\n") else ""
    else
        "";
    const refs_out = run_git(arena, h.io, root, &.{
        "for-each-ref",
        "--sort=-committerdate",
        "--count=256",
        "--format=%(refname)%09%(refname:short)%09%(HEAD)",
        "refs/heads",
        "refs/remotes",
    }) catch {
        return host.reply_error(h, ref, id, .internal, "git for-each-ref failed");
    };
    if (!refs_out.ok) {
        const msg = git_error_text(refs_out, "git for-each-ref failed");
        return host.reply_error(h, ref, id, .internal, msg);
    }
    const branches = parse_branches_output(arena, refs_out.stdout) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    reply_json(protocol.XWorktreeBranchesResult, h, ref, id, .{
        .current = current,
        .branches = branches,
    });
}

/// `x-ymir/worktree/remove`: removes a non-main worktree, refusing dirty trees unless `force`.
pub fn serve_worktree_remove(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
    known: ?u32,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XWorktreeRemoveParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "expected worktree path");
    };
    if (params.path.len == 0 or params.path.len > WORKTREE_PATH_BYTES_MAX) {
        return host.reply_error(h, ref, id, .invalid_params, "path: invalid worktree path");
    }
    const root = resolve_project_root(h, params.project, known) orelse {
        return host.reply_error(h, ref, id, .not_found, "no such project");
    };
    const list_out = run_git(arena, h.io, root, &.{ "worktree", "list", "--porcelain" }) catch {
        return host.reply_error(h, ref, id, .internal, "git worktree list failed");
    };
    if (!list_out.ok) {
        return host.reply_error(h, ref, id, .unsupported, "Not a git repository");
    }
    const parsed = parse_worktree_porcelain(arena, list_out.stdout) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const main_top = first_worktree_path(list_out.stdout) orelse {
        return host.reply_error(h, ref, id, .unsupported, "Not a git repository");
    };
    var matched: ?ParsedWorktree = null;
    for (parsed) |entry| {
        if (same_worktree_path(arena, h.io, entry.path, params.path)) {
            matched = entry;
            break;
        }
    }
    const target_wt = matched orelse {
        return host.reply_error(h, ref, id, .not_found, "Worktree not found");
    };
    if (target_wt.is_main) {
        return host.reply_error(h, ref, id, .invalid_params, "Cannot remove the main worktree");
    }
    if (!params.force and dir_exists(h.io, target_wt.path)) {
        const st_out = run_git(arena, h.io, target_wt.path, &.{ "status", "--porcelain" }) catch {
            return host.reply_error(h, ref, id, .internal, "git status failed");
        };
        if (st_out.ok and std.mem.trim(u8, st_out.stdout, " \t\r\n").len > 0) {
            return host.reply_error(
                h,
                ref,
                id,
                .conflict,
                "Worktree has uncommitted changes; pass force to remove",
            );
        }
    }
    const rm_out = if (params.force)
        run_git(
            arena,
            h.io,
            main_top,
            &.{ "worktree", "remove", "--force", target_wt.path },
        ) catch {
            return host.reply_error(h, ref, id, .internal, "git worktree remove failed");
        }
    else
        run_git(arena, h.io, main_top, &.{ "worktree", "remove", target_wt.path }) catch {
            return host.reply_error(h, ref, id, .internal, "git worktree remove failed");
        };
    if (!rm_out.ok) {
        const msg = git_error_text(rm_out, "git worktree remove failed");
        return host.reply_error(h, ref, id, .conflict, msg);
    }
    reply_json(protocol.XWorktreeRemoveResult, h, ref, id, .{
        .removed = true,
        .path = target_wt.path,
    });
}

/// `x-ymir/worktree/merge`: merges a worktree branch into the target or main branch with
/// dirty-tree guardrails and optional `remove_after` worktree cleanup.
pub fn serve_worktree_merge(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
    known: ?u32,
) void {
    const arena = h.arena.allocator();
    const params = codec.decode(protocol.XWorktreeMergeParams, arena, raw_params, null) catch {
        return host.reply_error(h, ref, id, .invalid_params, "expected branch");
    };
    if (!valid_branch_name(params.branch)) {
        return host.reply_error(h, ref, id, .invalid_params, "branch: invalid Git branch name");
    }
    const explicit_target: ?[]const u8 = if (params.target) |t|
        if (t.len > 0) t else null
    else
        null;
    if (explicit_target) |t| {
        if (!valid_branch_name(t)) {
            return host.reply_error(h, ref, id, .invalid_params, "target: invalid Git branch name");
        }
    }
    const root = resolve_project_root(h, params.project, known) orelse {
        return host.reply_error(h, ref, id, .not_found, "no such project");
    };
    const list_out = run_git(arena, h.io, root, &.{ "worktree", "list", "--porcelain" }) catch {
        return host.reply_error(h, ref, id, .internal, "git worktree list failed");
    };
    if (!list_out.ok) {
        return host.reply_error(h, ref, id, .unsupported, "Not a git repository");
    }
    const parsed = parse_worktree_porcelain(arena, list_out.stdout) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    var main_entry: ?ParsedWorktree = null;
    for (parsed) |entry| {
        if (entry.is_main and !entry.bare) {
            main_entry = entry;
            break;
        }
    }
    const main_wt = main_entry orelse {
        return host.reply_error(h, ref, id, .unsupported, "Not a git repository");
    };
    const target_branch = explicit_target orelse main_wt.branch;
    if (target_branch.len == 0) {
        return host.reply_error(
            h,
            ref,
            id,
            .conflict,
            "Main worktree is detached; specify target branch",
        );
    }
    if (std.mem.eql(u8, params.branch, target_branch)) {
        return host.reply_error(
            h,
            ref,
            id,
            .invalid_params,
            "Cannot merge a branch into itself",
        );
    }
    const src_ref = std.fmt.allocPrint(arena, "refs/heads/{s}", .{params.branch}) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const check_src = run_git(
        arena,
        h.io,
        main_wt.path,
        &.{ "rev-parse", "--verify", "-q", src_ref },
    ) catch {
        return host.reply_error(h, ref, id, .internal, "git rev-parse failed");
    };
    if (!check_src.ok) {
        return host.reply_error(h, ref, id, .not_found, "Source branch not found");
    }
    var src_wt: ?ParsedWorktree = null;
    for (parsed) |entry| {
        if (entry.is_main or entry.bare) continue;
        if (params.path) |p| {
            if (p.len > 0 and same_worktree_path(arena, h.io, entry.path, p)) {
                src_wt = entry;
                break;
            }
        } else if (std.mem.eql(u8, entry.branch, params.branch)) {
            src_wt = entry;
            break;
        }
    }
    if (is_worktree_dirty(arena, h.io, main_wt.path)) {
        return host.reply_error(
            h,
            ref,
            id,
            .conflict,
            "Target worktree has uncommitted changes; commit or stash first",
        );
    }
    if (src_wt) |wt| {
        if (dir_exists(h.io, wt.path) and is_worktree_dirty(arena, h.io, wt.path)) {
            return host.reply_error(
                h,
                ref,
                id,
                .conflict,
                "Source worktree has uncommitted changes; commit or stash first",
            );
        }
    }
    if (!std.mem.eql(u8, main_wt.branch, target_branch)) {
        const co_out = run_git(arena, h.io, main_wt.path, &.{ "checkout", target_branch }) catch {
            return host.reply_error(h, ref, id, .internal, "git checkout failed");
        };
        if (!co_out.ok) {
            const msg = git_error_text(co_out, "git checkout failed");
            return host.reply_error(h, ref, id, .conflict, msg);
        }
    }
    const merge_out = run_git(
        arena,
        h.io,
        main_wt.path,
        &.{ "merge", "--no-edit", params.branch },
    ) catch {
        return host.reply_error(h, ref, id, .internal, "git merge failed");
    };
    if (!merge_out.ok) {
        _ = run_git(arena, h.io, main_wt.path, &.{ "merge", "--abort" }) catch null;
        const msg = git_error_text(merge_out, "git merge failed");
        return host.reply_error(h, ref, id, .conflict, msg);
    }
    var removed = false;
    if (params.remove_after) {
        if (src_wt) |wt| {
            const rm_out = run_git(
                arena,
                h.io,
                main_wt.path,
                &.{ "worktree", "remove", wt.path },
            ) catch null;
            if (rm_out) |out| {
                if (out.ok) removed = true;
            }
        }
    }
    reply_json(protocol.XWorktreeMergeResult, h, ref, id, .{
        .merged = true,
        .branch = params.branch,
        .target = target_branch,
        .removed = removed,
    });
}

pub fn resolve_project_root(h: *Host, project_id: ?[]const u8, known: ?u32) ?[]const u8 {
    const from_id = if (project_id) |pid| host.project_of_id(h, pid) else null;
    const project_index = known orelse from_id orelse return null;
    return h.projects.items[project_index].root;
}

fn is_worktree_dirty(arena: std.mem.Allocator, io: std.Io, wt_path: []const u8) bool {
    const st_out = run_git(arena, io, wt_path, &.{ "status", "--porcelain" }) catch return false;
    return st_out.ok and std.mem.trim(u8, st_out.stdout, " \t\r\n").len > 0;
}

fn git_error_text(out: GitOut, fallback: []const u8) []const u8 {
    const raw_msg = if (out.stderr.len > 0) out.stderr else out.stdout;
    const msg = std.mem.trim(u8, raw_msg, " \t\r\n");
    return if (msg.len > 0) msg else fallback;
}

fn same_worktree_path(
    arena: std.mem.Allocator,
    io: std.Io,
    a: []const u8,
    b: []const u8,
) bool {
    if (std.mem.eql(u8, a, b)) return true;
    const real_a = paths.real_path(arena, io, a) catch return false;
    const real_b = paths.real_path(arena, io, b) catch return false;
    return std.mem.eql(u8, real_a, real_b);
}

const PorcelainFlag = enum { detached, bare };
const ParsedWorktree = struct {
    path: []const u8,
    head: []const u8 = "",
    branch: []const u8 = "",
    is_main: bool = false,
    detached: bool = false,
    bare: bool = false,
};
fn parse_worktree_porcelain(
    arena: std.mem.Allocator,
    porcelain: []const u8,
) error{OutOfMemory}![]ParsedWorktree {
    var list: std.ArrayList(ParsedWorktree) = .empty;
    var cur: ?ParsedWorktree = null;
    var lines = std.mem.splitScalar(u8, porcelain, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) {
            if (cur) |entry| {
                if (list.items.len < WORKTREE_LIST_MAX) try list.append(arena, entry);
                cur = null;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "worktree ")) {
            if (cur) |entry| {
                if (list.items.len < WORKTREE_LIST_MAX) try list.append(arena, entry);
            }
            cur = .{
                .path = line["worktree ".len..],
                .is_main = list.items.len == 0,
            };
        } else if (cur) |*entry| {
            if (std.mem.startsWith(u8, line, "HEAD ")) {
                entry.head = line["HEAD ".len..];
            } else if (std.mem.startsWith(u8, line, "branch ")) {
                const raw_ref = line["branch ".len..];
                const prefix = "refs/heads/";
                entry.branch = if (std.mem.startsWith(u8, raw_ref, prefix))
                    raw_ref[prefix.len..]
                else
                    raw_ref;
                entry.detached = false;
            } else if (std.meta.stringToEnum(PorcelainFlag, line)) |flag| {
                switch (flag) {
                    .detached => entry.detached = true,
                    .bare => entry.bare = true,
                }
            }
        }
    }
    if (cur) |entry| {
        if (list.items.len < WORKTREE_LIST_MAX) try list.append(arena, entry);
    }
    return list.items;
}

const WorktreeStatus = struct {
    dirty: bool = false,
    ahead: i64 = 0,
    behind: i64 = 0,
    has_ab: bool = false,
};

fn parse_status_porcelain_v2(text: []const u8) WorktreeStatus {
    var result: WorktreeStatus = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "# branch.ab ")) {
            var it = std.mem.splitScalar(u8, line["# branch.ab ".len..], ' ');
            const ahead_s = it.next() orelse continue;
            const behind_s = it.next() orelse continue;
            const ahead_trim = std.mem.trimStart(u8, ahead_s, "+");
            const behind_trim = std.mem.trimStart(u8, behind_s, "-");
            const a = std.fmt.parseInt(i64, ahead_trim, 10) catch continue;
            const b = std.fmt.parseInt(i64, behind_trim, 10) catch continue;
            result.ahead = @max(0, a);
            result.behind = @max(0, b);
            result.has_ab = true;
            continue;
        }
        if (line[0] == '#') continue;
        result.dirty = true;
    }
    return result;
}

fn parse_left_right_count(text: []const u8) ?struct { behind: i64, ahead: i64 } {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return null;
    const sep = std.mem.findAny(u8, trimmed, "\t ") orelse return null;
    const left = std.mem.trim(u8, trimmed[0..sep], " \t");
    const right = std.mem.trim(u8, trimmed[sep + 1 ..], " \t");
    const behind = std.fmt.parseInt(i64, left, 10) catch return null;
    const ahead = std.fmt.parseInt(i64, right, 10) catch return null;
    return .{ .behind = @max(0, behind), .ahead = @max(0, ahead) };
}

fn parse_branches_output(
    arena: std.mem.Allocator,
    output: []const u8,
) error{OutOfMemory}![]protocol.XWorktreeBranchEntry {
    var list: std.ArrayList(protocol.XWorktreeBranchEntry) = .empty;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        if (list.items.len >= WORKTREE_BRANCHES_MAX) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        var parts = std.mem.splitScalar(u8, line, '\t');
        const full_ref = parts.next() orelse continue;
        const short_name = parts.next() orelse continue;
        const head_mark = parts.next() orelse "";
        if (short_name.len == 0) continue;
        if (std.mem.endsWith(u8, full_ref, "/HEAD")) continue;
        const is_remote = std.mem.startsWith(u8, full_ref, "refs/remotes/");
        const trimmed_mark = std.mem.trim(u8, head_mark, " ");
        const is_current = trimmed_mark.len == 1 and trimmed_mark[0] == '*';
        try list.append(arena, .{
            .name = short_name,
            .remote = is_remote,
            .current = is_current,
        });
    }
    return list.items;
}

/// Computes the sibling worktree path for `branch`: `<parent(main_top)>/<base(main_top)>-<branch>`,
/// replacing `/` in `branch` with `-`.
pub fn worktree_path(
    arena: std.mem.Allocator,
    main_top: []const u8,
    branch: []const u8,
) error{OutOfMemory}![]u8 {
    const base = std.fs.path.basename(main_top);
    const parent = std.fs.path.dirname(main_top) orelse ".";
    const name = try arena.alloc(u8, base.len + 1 + branch.len);
    @memcpy(name[0..base.len], base);
    name[base.len] = '-';
    for (branch, 0..) |ch, i| {
        name[base.len + 1 + i] = if (ch == '/') '-' else ch;
    }
    return std.fs.path.join(arena, &.{ parent, name });
}

/// Validates a Git branch name for worktree creation.
pub fn valid_branch_name(branch: []const u8) bool {
    if (branch.len == 0 or branch.len > WORKTREE_BRANCH_MAX) return false;
    if (branch[0] == '-' or branch[0] == '/' or branch[0] == '.') return false;
    if (branch[branch.len - 1] == '/' or branch[branch.len - 1] == '.') return false;
    if (std.mem.find(u8, branch, "..") != null) return false;
    if (std.mem.find(u8, branch, "//") != null) return false;
    if (std.mem.find(u8, branch, "@{") != null) return false;
    if (std.mem.endsWith(u8, branch, ".lock")) return false;
    for (branch) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return false;
        if (std.mem.findScalar(u8, "~^:?*[\\", ch) != null) return false;
    }
    return true;
}

/// Validates an optional `base_ref` for worktree creation: rejects leading `-`, control
/// characters, NUL, whitespace, and unsafe ref patterns.
pub fn valid_base_ref(base_ref: []const u8) bool {
    if (base_ref.len == 0 or base_ref.len > WORKTREE_REF_MAX) return false;
    if (base_ref[0] == '-' or base_ref[0] == '/' or base_ref[0] == '.') return false;
    if (base_ref[base_ref.len - 1] == '/' or base_ref[base_ref.len - 1] == '.') return false;
    if (std.mem.find(u8, base_ref, "..") != null) return false;
    if (std.mem.find(u8, base_ref, "//") != null) return false;
    if (std.mem.find(u8, base_ref, "@{") != null) return false;
    if (std.mem.endsWith(u8, base_ref, ".lock")) return false;
    for (base_ref) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return false;
        if (std.mem.findScalar(u8, ":?*[\\", ch) != null) return false;
    }
    return true;
}
fn valid_session_id(session_id: []const u8) bool {
    if (session_id.len == 0 or session_id.len > host.SESSION_ID_MAX) return false;
    if (std.mem.eql(u8, session_id, ".") or std.mem.eql(u8, session_id, "..")) return false;
    return std.mem.findAny(u8, session_id, "/\\\x00") == null;
}

fn resolve_session_project(
    h: *Host,
    session_id: []const u8,
    project_id: ?[]const u8,
    known: ?u32,
) ?u32 {
    if (known) |idx| return idx;
    if (project_id) |pid| {
        if (host.project_of_id(h, pid)) |idx| return idx;
    }
    const arena = h.arena.allocator();
    for (h.projects.items, 0..) |proj, idx| {
        const dir = paths.run_file(arena, .native, proj.root, .session, session_id) catch continue;
        if (dir_exists(h.io, dir)) return @intCast(idx);
    }
    return null;
}

fn resolve_trash_project(
    h: *Host,
    session_id: []const u8,
    project_id: ?[]const u8,
    known: ?u32,
) ?u32 {
    if (known) |idx| return idx;
    if (project_id) |pid| {
        if (host.project_of_id(h, pid)) |idx| return idx;
    }
    const arena = h.arena.allocator();
    for (h.projects.items, 0..) |proj, idx| {
        const local_dir = paths.project_file(arena, .native, proj.root, .state) catch continue;
        const trash_path = paths.join(
            arena,
            .native,
            &.{ local_dir, "trash", session_id },
        ) catch continue;
        if (dir_exists(h.io, trash_path)) return @intCast(idx);
    }
    return null;
}

fn dir_exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn remove_session_row(arena: std.mem.Allocator, root: []const u8, session_id: []const u8) void {
    const file = paths.project_file(arena, .native, root, .project_db) catch return;
    const path = arena.dupeSentinel(u8, file, 0) catch return;
    var refusal: store.Refusal = .{};
    var db = store.open(.project, path, .read_write, &refusal) catch return;
    defer db.close();
    var stmt = db.prepare("DELETE FROM session WHERE id = ?1") catch return;
    defer stmt.finalize();
    stmt.bind_text(1, session_id) catch return;
    _ = stmt.step() catch return;
}

fn read_open_sessions(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
) ![]const protocol.XOpenSessionEntry {
    var folder = std.Io.Dir.cwd().openDir(io, dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer folder.close(io);
    const limit: std.Io.Limit = .limited(OPEN_SESSIONS_BYTES_MAX);
    const bytes = folder.readFileAlloc(io, OPEN_SESSIONS_FILE, arena, limit) catch |err| {
        return switch (err) {
            error.FileNotFound => &.{},
            else => err,
        };
    };
    const parsed = codec.decode(protocol.XOpenSessionsResult, arena, bytes, null) catch return &.{};
    return parsed.sessions;
}

fn write_open_sessions(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    sessions: []const protocol.XOpenSessionEntry,
) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    var folder = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer folder.close(io);
    var out: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&out.writer, protocol.XOpenSessionsResult{ .sessions = sessions });
    var atomic = try folder.createFileAtomic(io, OPEN_SESSIONS_FILE, .{ .replace = true });
    defer atomic.deinit(io);
    var buf: [4096]u8 = undefined;
    var writer = atomic.file.writer(io, &buf);
    try writer.interface.writeAll(out.written());
    try writer.interface.flush();
    try atomic.replace(io);
}

fn summarize_project(
    io: std.Io,
    arena: std.mem.Allocator,
    root: []const u8,
    planner_path: ?[:0]const u8,
    active_subagents: *std.ArrayList(protocol.SubagentInfo),
    cleanup_subagents: *std.ArrayList(protocol.SubagentInfo),
    dirty_worktrees: *std.ArrayList(protocol.XDirtyWorktree),
    caches: *std.ArrayList(protocol.XCacheSummary),
    reclaimable: *i64,
) !void {
    const file = try paths.project_file(arena, .native, root, .project_db);
    const path = try arena.dupeSentinel(u8, file, 0);
    const subagents = subagent_info.read_subagents_db(arena, path, planner_path, null) catch &.{};

    for (subagents) |w| {
        const state = std.meta.stringToEnum(run_module.State, w.state) orelse continue;
        if (!state.terminal() and !w.paused) {
            try active_subagents.append(arena, w);
        }
        if (w.needs_you) {
            try cleanup_subagents.append(arena, w);
        }
        const has_wt = w.worktree.len > 0 and !std.mem.eql(u8, w.worktree, root);
        if (has_wt and dir_exists(io, w.worktree)) {
            if (state.terminal() or w.needs_you) {
                try dirty_worktrees.append(arena, .{
                    .run_id = w.session,
                    .path = w.worktree,
                    .branch = w.base,
                    .why = w.held_reason,
                    .needs_you = w.needs_you,
                });
                const wt_bytes = dir_bytes_bounded(io, arena, w.worktree);
                if (wt_bytes > 0) {
                    try caches.append(arena, .{
                        .path = w.worktree,
                        .kind = .worktree,
                        .bytes = wt_bytes,
                    });
                    reclaimable.* +|= wt_bytes;
                }
            }
        }
    }

    const local_dir = try paths.project_file(arena, .native, root, .state);
    const trash_dir = try paths.join(arena, .native, &.{ local_dir, "trash" });
    if (dir_exists(io, trash_dir)) {
        const trash_bytes = dir_bytes_bounded(io, arena, trash_dir);
        if (trash_bytes > 0) {
            try caches.append(arena, .{
                .path = trash_dir,
                .kind = .trash,
                .bytes = trash_bytes,
            });
            reclaimable.* +|= trash_bytes;
        }
    }
    const db_bytes = store.db_disk_bytes(io, arena, file);
    if (db_bytes.wal > 0) {
        const wal_i64: i64 = @intCast(@min(db_bytes.wal, @as(u64, std.math.maxInt(i64))));
        const wal_path = try std.fmt.allocPrint(arena, "{s}-wal", .{file});
        try caches.append(arena, .{
            .path = wal_path,
            .kind = .cache,
            .bytes = wal_i64,
        });
        reclaimable.* +|= wal_i64;
    }
}

/// Summary of SQLite storage reclamation across project and host databases.
pub const StorageCleanupResult = struct {
    reclaimed_bytes: i64 = 0,
    wal_reclaimed_bytes: i64 = 0,
    databases_compacted: u32 = 0,
    vacuumed: u32 = 0,
    /// Session and run databases that keep their WAL: a live writer, another reader, a failed
    /// checkpoint, or a round that reached its limit first.
    databases_live: u32 = 0,
    databases_busy: u32 = 0,
    databases_failed: u32 = 0,
    databases_left: u32 = 0,
};

/// Reclaims SQLite WAL and freelist space for one database kind (`project.db` under `project_root`,
/// or global `ymir.db` / `planner.db` under `state_root`), returning reclaimed byte deltas.
/// `session` and `run_session` are one bounded round over the ended ones of the project: it can
/// take seconds, so call it off the loop thread.
pub fn reclaim_database_space(
    io: std.Io,
    arena: std.mem.Allocator,
    kind: store.Kind,
    project_root: []const u8,
    state_root: []const u8,
    options: store.ReclaimOptions,
) StorageCleanupResult {
    var result: StorageCleanupResult = .{};
    switch (kind) {
        .project => {
            if (project_root.len == 0) return result;
            const db_path = paths.project_file(arena, .native, project_root, .project_db) catch
                return result;
            add_reclaim(io, arena, .project, db_path, options, &result);
        },
        .ymir => {
            if (state_root.len == 0) return result;
            const db_path = paths.join(arena, .native, &.{ state_root, "ymir.db" }) catch
                return result;
            add_reclaim(io, arena, .ymir, db_path, options, &result);
        },
        .planner => {
            if (state_root.len == 0) return result;
            const db_path = paths.join(arena, .native, &.{ state_root, "planner.db" }) catch
                return result;
            add_reclaim(io, arena, .planner, db_path, options, &result);
        },
        .session => add_folds(io, arena, project_root, .sessions, &result),
        .run_session => add_folds(io, arena, project_root, .runs, &result),
        .host, .mcp, .plugins => {},
    }
    return result;
}
/// Runs storage cleanup across project and host SQLite databases (WAL checkpoint + conditional
/// VACUUM) and reports total reclaimed bytes accurately.
pub fn cleanup_storage(
    io: std.Io,
    arena: std.mem.Allocator,
    project_root: []const u8,
    state_root: []const u8,
    options: store.ReclaimOptions,
) StorageCleanupResult {
    var total: StorageCleanupResult = .{};
    for ([_]store.Kind{ .project, .ymir, .planner, .session, .run_session }) |kind| {
        const one = reclaim_database_space(io, arena, kind, project_root, state_root, options);
        total.reclaimed_bytes +|= one.reclaimed_bytes;
        total.wal_reclaimed_bytes +|= one.wal_reclaimed_bytes;
        total.databases_compacted +|= one.databases_compacted;
        total.vacuumed +|= one.vacuumed;
        total.databases_live +|= one.databases_live;
        total.databases_busy +|= one.databases_busy;
        total.databases_failed +|= one.databases_failed;
        total.databases_left +|= one.databases_left;
    }
    return total;
}

fn add_reclaim(
    io: std.Io,
    arena: std.mem.Allocator,
    kind: store.Kind,
    db_path: []const u8,
    options: store.ReclaimOptions,
    out: *StorageCleanupResult,
) void {
    const one = store.reclaim_database_space(io, arena, kind, db_path, options) catch return;
    if (one.bytes_before == 0) return;
    out.databases_compacted += 1;
    out.reclaimed_bytes +|= @intCast(@min(one.reclaimed_bytes, @as(u64, std.math.maxInt(i64))));
    const wal_delta = one.wal_before -| one.wal_after;
    out.wal_reclaimed_bytes +|= @intCast(@min(wal_delta, @as(u64, std.math.maxInt(i64))));
    if (one.vacuumed) out.vacuumed += 1;
}

/// One round of WAL folds over the ended runs or sessions of the project.
fn add_folds(
    io: std.Io,
    arena: std.mem.Allocator,
    project_root: []const u8,
    folder: session_module.fold.Folder,
    out: *StorageCleanupResult,
) void {
    if (project_root.len == 0) return;
    const report = session_module.fold.fold_folder(arena, io, project_root, folder, .{}) catch |err|
        return std.log.warn("gui_ops: the {t} were not folded: {t}", .{ folder, err });
    const bytes_max: u64 = std.math.maxInt(i64);
    out.reclaimed_bytes +|= @intCast(@min(report.reclaimed(), bytes_max));
    out.wal_reclaimed_bytes +|= @intCast(@min(report.wal_before -| report.wal_after, bytes_max));
    out.databases_compacted +|= report.folded;
    out.databases_live +|= report.live;
    out.databases_busy +|= report.busy;
    out.databases_failed +|= report.failed;
    out.databases_left +|= report.left;
}

fn dir_bytes_bounded(io: std.Io, arena: std.mem.Allocator, root_path: []const u8) i64 {
    var total: i64 = 0;
    var entries_seen: usize = 0;
    walk_dir_bytes(io, arena, root_path, 0, &entries_seen, &total);
    return total;
}

fn walk_dir_bytes(
    io: std.Io,
    arena: std.mem.Allocator,
    dir_path: []const u8,
    depth: u32,
    entries_seen: *usize,
    total: *i64,
) void {
    if (depth > WALK_DEPTH_MAX or entries_seen.* >= WALK_ENTRIES_MAX) return;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entries_seen.* >= WALK_ENTRIES_MAX) return;
        entries_seen.* += 1;
        switch (entry.kind) {
            .file => {
                const stat = dir.statFile(io, entry.name, .{}) catch continue;
                total.* +|= @intCast(@min(stat.size, @as(u64, std.math.maxInt(i64))));
            },
            .directory => {
                const child = std.fs.path.join(arena, &.{ dir_path, entry.name }) catch continue;
                walk_dir_bytes(io, arena, child, depth + 1, entries_seen, total);
            },
            else => {},
        }
    }
}

const GitOut = struct {
    ok: bool,
    stdout: []const u8,
    stderr: []const u8,
};

fn run_git(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    extra: []const []const u8,
) !GitOut {
    var argv: [16][]const u8 = undefined;
    const prefix = [_][]const u8{
        "git",
        "--no-optional-locks",
        "-C",
        cwd,
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.quotePath=false",
    };
    if (prefix.len + extra.len > argv.len) return error.OutOfMemory;
    @memcpy(argv[0..prefix.len], &prefix);
    @memcpy(argv[prefix.len..][0..extra.len], extra);
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(10_000),
        .clock = .awake,
    } };
    const out = try std.process.run(arena, io, .{
        .argv = argv[0 .. prefix.len + extra.len],
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(16 * 1024),
        .timeout = timeout.toDeadline(io),
    });
    return .{
        .ok = out.term.eql(.success),
        .stdout = out.stdout,
        .stderr = out.stderr,
    };
}

fn first_worktree_path(porcelain: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, porcelain, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "worktree ")) {
            const p = line["worktree ".len..];
            if (p.len > 0) return p;
        }
    }
    return null;
}

pub fn reply_json(comptime T: type, h: *Host, ref: Ref, id: []const u8, value: T) void {
    const arena = h.arena.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    codec.encode(&out.writer, value) catch {
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    host.reply_raw(h, ref, id, .result, out.written());
}

const testing = std.testing;

// reference: src/git/overview_test.odin:19
test "gui_ops: worktree_path matches reference sibling naming" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try worktree_path(arena_state.allocator(), "/src/ymir", "feat/x");
    try testing.expectEqualStrings("/src/ymir-feat-x", got);
}

// no reference test: git grep -n 'open_sessions\.json' a0301b53d -- src (Zig host extension)
test "gui_ops: valid_branch_name rejects unsafe refs and open_sessions round-trips atomically" {
    try testing.expect(valid_branch_name("feat/gui-wire"));
    try testing.expect(valid_branch_name("release-1.0"));
    try testing.expect(!valid_branch_name(""));
    try testing.expect(!valid_branch_name("-b"));
    try testing.expect(!valid_branch_name("a..b"));
    try testing.expect(!valid_branch_name("a@{0}"));
    try testing.expect(!valid_branch_name("bad name"));
    try testing.expect(!valid_branch_name("head.lock"));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    const empty = try read_open_sessions(arena, testing.io, root);
    try testing.expectEqual(@as(usize, 0), empty.len);

    const entries = [_]protocol.XOpenSessionEntry{
        .{ .session = "s_1", .project = "p_1", .root = "/repo", .active = true },
        .{ .session = "s_2", .project = "p_1", .root = "/repo", .active = false },
    };
    try write_open_sessions(arena, testing.io, root, &entries);
    const loaded = try read_open_sessions(arena, testing.io, root);
    try testing.expectEqual(@as(usize, 2), loaded.len);
    try testing.expectEqualStrings("s_1", loaded[0].session);
    try testing.expect(loaded[0].active);
    try testing.expectEqualStrings("s_2", loaded[1].session);
}

test "gui_ops: cleanup_storage reclaims SQLite WAL and freelist space with accurate byte delta" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const project_root = try std.fs.path.join(arena, &.{ root, "proj" });
    const state_root = try std.fs.path.join(arena, &.{ root, "state" });
    try tmp.dir.createDirPath(testing.io, "proj/.ymir/local");
    try tmp.dir.createDirPath(testing.io, "state");

    const project_db_path = try paths.project_file(arena, .native, project_root, .project_db);
    const project_db_z = try arena.dupeSentinel(u8, project_db_path, 0);
    const ymir_db_path = try paths.join(arena, .native, &.{ state_root, "ymir.db" });
    const ymir_db_z = try arena.dupeSentinel(u8, ymir_db_path, 0);

    var refusal: store.Refusal = .{};
    const payload = try arena.alloc(u8, 4096);
    @memset(payload, 'A');

    // Fill and prune project.db to leave reclaimable freelist pages.
    {
        var db = try store.open(.project, project_db_z, .read_write, &refusal);
        defer db.close();
        try db.begin_immediate();
        var ins = try db.prepare(
            "INSERT INTO run (id, parent, name, state, created, data) " ++
                "VALUES (?, 's1', 'n', 'done', 1, ?)",
        );
        for (0..64) |i| {
            var id_buf: [24]u8 = undefined;
            const id = try std.fmt.bufPrint(&id_buf, "yw_{d}", .{i});
            ins.reset();
            try ins.bind_text(1, id);
            try ins.bind_text(2, payload);
            _ = try ins.step();
        }
        try db.commit();
        try db.exec("DELETE FROM run");
    }

    // Fill and prune ymir.db as well.
    {
        var db = try store.open(.ymir, ymir_db_z, .read_write, &refusal);
        defer db.close();
        try db.begin_immediate();
        var ins = try db.prepare("INSERT INTO kv (key, value, at) VALUES (?, ?, 1)");
        defer ins.finalize();
        for (0..64) |i| {
            var k_buf: [24]u8 = undefined;
            const k = try std.fmt.bufPrint(&k_buf, "k_{d}", .{i});
            ins.reset();
            try ins.bind_text(1, k);
            try ins.bind_text(2, payload);
            _ = try ins.step();
        }
        try db.commit();
        try db.exec("DELETE FROM kv");
    }

    const before_proj = store.db_disk_bytes(testing.io, arena, project_db_path).total();
    const before_ymir = store.db_disk_bytes(testing.io, arena, ymir_db_path).total();

    const cleanup = cleanup_storage(
        testing.io,
        arena,
        project_root,
        state_root,
        .{ .vacuum_freelist_bytes_min = 4096 },
    );

    const after_proj = store.db_disk_bytes(testing.io, arena, project_db_path).total();
    const after_ymir = store.db_disk_bytes(testing.io, arena, ymir_db_path).total();
    const expected_reclaimed: i64 = @intCast(
        (before_proj -| after_proj) + (before_ymir -| after_ymir),
    );
    try testing.expectEqual(@as(u32, 2), cleanup.vacuumed);
    try testing.expect(cleanup.reclaimed_bytes > 0);
    try testing.expectEqual(expected_reclaimed, cleanup.reclaimed_bytes);
}

test "gui_ops: valid_base_ref and worktree porcelain/status/branch parsers" {
    try testing.expect(valid_base_ref("main"));
    try testing.expect(valid_base_ref("origin/main"));
    try testing.expect(valid_base_ref("HEAD~1"));
    try testing.expect(valid_base_ref("release/1.0"));
    try testing.expect(!valid_base_ref(""));
    try testing.expect(!valid_base_ref("-b"));
    try testing.expect(!valid_base_ref("--orphan"));
    try testing.expect(!valid_base_ref("main\x00evil"));
    try testing.expect(!valid_base_ref("main\nother"));
    try testing.expect(!valid_base_ref("main\tbad"));
    try testing.expect(!valid_base_ref("a..b"));
    try testing.expect(!valid_base_ref("HEAD@{0}"));
    try testing.expect(!valid_base_ref("ref.lock"));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const porcelain =
        "worktree /repo\n" ++
        "HEAD aaaaaaa\n" ++
        "branch refs/heads/main\n" ++
        "\n" ++
        "worktree /repo-feat\n" ++
        "HEAD bbbbbbb\n" ++
        "branch refs/heads/feat/one\n" ++
        "\n" ++
        "worktree /repo-det\n" ++
        "HEAD ccccccc\n" ++
        "detached\n";
    const wts = try parse_worktree_porcelain(arena, porcelain);
    try testing.expectEqual(@as(usize, 3), wts.len);
    try testing.expect(wts[0].is_main);
    try testing.expectEqualStrings("main", wts[0].branch);
    try testing.expect(!wts[1].is_main);
    try testing.expectEqualStrings("feat/one", wts[1].branch);
    try testing.expect(wts[2].detached);
    try testing.expectEqualStrings("", wts[2].branch);

    const st_clean = parse_status_porcelain_v2(
        "# branch.oid abc\n# branch.head feat\n# branch.ab +3 -2\n",
    );
    try testing.expect(!st_clean.dirty);
    try testing.expect(st_clean.has_ab);
    try testing.expectEqual(@as(i64, 3), st_clean.ahead);
    try testing.expectEqual(@as(i64, 2), st_clean.behind);

    const st_dirty = parse_status_porcelain_v2(
        "# branch.head feat\n? untracked.txt\n",
    );
    try testing.expect(st_dirty.dirty);
    try testing.expect(!st_dirty.has_ab);

    const lr = parse_left_right_count("4\t7\n").?;
    try testing.expectEqual(@as(i64, 4), lr.behind);
    try testing.expectEqual(@as(i64, 7), lr.ahead);

    const branches_raw =
        "refs/heads/main\tmain\t*\n" ++
        "refs/heads/feat/a\tfeat/a\t \n" ++
        "refs/remotes/origin/HEAD\torigin/HEAD\t \n" ++
        "refs/remotes/origin/main\torigin/main\t \n";
    const branches = try parse_branches_output(arena, branches_raw);
    try testing.expectEqual(@as(usize, 3), branches.len);
    try testing.expectEqualStrings("main", branches[0].name);
    try testing.expect(branches[0].current and !branches[0].remote);
    try testing.expectEqualStrings("feat/a", branches[1].name);
    try testing.expect(!branches[1].current and !branches[1].remote);
    try testing.expectEqualStrings("origin/main", branches[2].name);
    try testing.expect(branches[2].remote and !branches[2].current);
}
