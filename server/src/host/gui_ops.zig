//! Host-level GUI operations: session trash/untrash, persisted open sessions, quit/cleanup
//! summary, and Git worktree creation.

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
    const from_id = if (params.project) |proj_id| host.project_of_id(h, proj_id) else null;
    const project_index = known orelse from_id orelse {
        return host.reply_error(h, ref, id, .not_found, "no such project");
    };
    const root = h.projects.items[project_index].root;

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
    const add_out = if (check_branch.ok)
        run_git(arena, h.io, root, &.{ "worktree", "add", wt_path, params.branch }) catch {
            return host.reply_error(h, ref, id, .internal, "git worktree add failed");
        }
    else
        run_git(arena, h.io, root, &.{ "worktree", "add", "-b", params.branch, wt_path }) catch {
            return host.reply_error(h, ref, id, .internal, "git worktree add failed");
        };
    if (!add_out.ok) {
        const raw_msg = if (add_out.stderr.len > 0) add_out.stderr else add_out.stdout;
        const msg = std.mem.trim(u8, raw_msg, " \t\r\n");
        return host.reply_error(
            h,
            ref,
            id,
            .conflict,
            if (msg.len > 0) msg else "git worktree add failed",
        );
    }

    reply_json(protocol.XWorktreeCreateResult, h, ref, id, .{
        .path = wt_path,
        .branch = params.branch,
        .created_branch = created_branch,
    });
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
};

/// Reclaims SQLite WAL and freelist space for one database kind (`project.db` under `project_root`,
/// or global `ymir.db` / `planner.db` under `state_root`), returning reclaimed byte deltas.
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
        .session, .run_session, .host, .mcp, .plugins => {},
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
    for ([_]store.Kind{ .project, .ymir, .planner }) |kind| {
        const one = reclaim_database_space(io, arena, kind, project_root, state_root, options);
        total.reclaimed_bytes +|= one.reclaimed_bytes;
        total.wal_reclaimed_bytes +|= one.wal_reclaimed_bytes;
        total.databases_compacted +|= one.databases_compacted;
        total.vacuumed +|= one.vacuumed;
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
        .ok = out.term.success(),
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

fn reply_json(comptime T: type, h: *Host, ref: Ref, id: []const u8, value: T) void {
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
