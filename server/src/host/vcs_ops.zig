//! Off-loop read-only session operations served directly by the session host when no live ready
//! runner owns the session (idle or still launching):
//!   - `vcs/status`
//!   - `vcs/diff` (including `stats_only` and `subagent` worktree diffs)
//!   - `x-ymir/fs/exists`
//!   - `x-ymir/grammars/status`
//! and, for every session, the Git panel: `x-ymir/git/panel` and `x-ymir/git/action`. The session
//! list (`project/sessions`, `x-ymir/sessions/find`) runs here too; it adds missing index rows.
//!
//! Running these on `h.pool` avoids cold-spawning a runner process (and never stalls the host
//! event loop) so opening a session shows Git status, diffs, file links, and grammar status in
//! real time.

const std = @import("std");
const host = @import("host.zig");
const codec = @import("../wire/codec.zig");
const protocol = @import("../wire/protocol.zig");
const vcs_rpc = @import("../git/vcs_rpc.zig");
const panel_rpc = @import("../git/panel_rpc.zig");
const store = @import("../store/store.zig");
const session_module = @import("../session/session.zig");
const session_index = @import("session_index.zig");
const files = @import("../settings/files.zig");
const layers = @import("../settings/layers.zig");
const confine = @import("../search/confine.zig");
const paths = @import("../platform/paths.zig");
const PolicyGate = @import("../policy/gate.zig");
const policy_check = @import("../policy/check.zig");
const highlight = @import("../syntax/highlight.zig");
const census_module = @import("../syntax/census.zig");
const GrammarStore = @import("../syntax/installer.zig");
const Stop = @import("../search/stop.zig");

/// Maximum concurrent off-loop read-only host jobs across all clients.
pub const OPS_JOBS: u32 = 16;

const FS_EXISTS_PATHS_MAX = 256;
const WORK_DIR_KEY = "x-ymir/work_dir";

pub const OpKind = enum(u8) {
    vcs_status,
    vcs_diff,
    fs_exists,
    grammars_status,
    git_panel,
    git_action,
    session_list,
    session_find,
};

const Reply = union(enum) {
    result: []const u8,
    sessions: session_index.Found,
    err: struct {
        kind: host.ErrorKind,
        message: []const u8,
        extra: []const u8 = "",
    },
};

pub const Job = struct {
    in_use: bool = false,
    slot: u32 = 0,
    gen: u32 = 0,
    gpa: std.mem.Allocator = undefined,
    arena: std.heap.ArenaAllocator = undefined,
    io: std.Io = undefined,
    client: host.Ref = undefined,
    id: []const u8 = "",
    kind: OpKind = .vcs_status,
    root: []const u8 = "",
    /// The session of the request; for `session_find` the text of the search.
    session: []const u8 = "",
    home: []const u8 = "",
    state_root: []const u8 = "",
    settings_file: []const u8 = "",
    raw_params: []const u8 = "",
    /// The client asked for another search text: the job ends early, which frees its slot.
    canceled: session_index.Canceled = .init(false),
    highlighter: ?*highlight.Highlighter = null,
    reply: ?Reply = null,
};

/// A client waits for one search text at a time. The searches of its older texts, one for each
/// project, end at the next session that they read; each still gets a reply.
pub fn cancel_searches(h: *host.Host, ref: host.Ref, query: []const u8) void {
    for (&h.vcs_ops) |*job| {
        if (!job.in_use or job.kind != .session_find or job.session.len == 0) continue;
        if (!std.meta.eql(job.client, ref) or std.mem.eql(u8, job.session, query)) continue;
        job.canceled.store(true, .release);
    }
}
pub fn submit(
    h: *host.Host,
    ref: host.Ref,
    id: []const u8,
    kind: OpKind,
    project_index: u32,
    session: []const u8,
    raw_params: []const u8,
) void {
    const slot = find_free_slot(h) orelse {
        return host.reply_overloaded(h, ref, id, "too many read-only queries in progress");
    };
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    const memory = arena.allocator();
    const id_copy = memory.dupe(u8, id) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const root_copy = memory.dupe(u8, h.projects.items[project_index].root) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const session_copy = memory.dupe(u8, session) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const raw_copy = memory.dupe(u8, raw_params) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const home_copy = memory.dupe(u8, h.config.home) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const state_copy = memory.dupe(u8, h.config.state_root) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };
    const settings_copy = memory.dupe(u8, h.config.settings_file) catch {
        arena.deinit();
        return host.reply_error(h, ref, id, .internal, "out of memory");
    };

    const job = &h.vcs_ops[slot];
    const next_gen = host.next_gen(job.gen);
    job.* = .{
        .in_use = true,
        .slot = slot,
        .gen = next_gen,
        .gpa = h.gpa,
        .arena = arena,
        .io = h.io,
        .client = ref,
        .id = id_copy,
        .kind = kind,
        .root = root_copy,
        .session = session_copy,
        .home = home_copy,
        .state_root = state_copy,
        .settings_file = settings_copy,
        .raw_params = raw_copy,
        .highlighter = h.highlighter,
        .reply = null,
    };
    h.pool.submit(.{
        .run = run_job,
        .context = job,
        .token = host.token(.vcs_op, slot, next_gen, 0),
        // A slow git must not hold the threads of the other requests, and a read does not wait
        // for a checkout or the delete of a tree.
        .class = switch (kind) {
            .vcs_status, .vcs_diff, .git_panel => .git_read,
            .git_action => .background,
            .fs_exists, .grammars_status, .session_list, .session_find => .request,
        },
    }) catch {
        release_slot(job);
        return host.reply_overloaded(h, ref, id, "cannot queue read-only query");
    };
}

fn find_free_slot(h: *host.Host) ?u32 {
    for (&h.vcs_ops, 0..) |*slot, i| {
        if (!slot.in_use) return @intCast(i);
    }
    return null;
}

pub fn complete(h: *host.Host, slot: u32, gen: u32) void {
    if (slot >= OPS_JOBS) return;
    const job = &h.vcs_ops[slot];
    if (!job.in_use or job.gen != gen) return;
    defer release_slot(job);
    if (h.client(job.client) == null) return;
    if (job.reply) |*reply| switch (reply.*) {
        .sessions => |*found| session_index.reply(
            h,
            job.arena.allocator(),
            job.client,
            job.id,
            job.root,
            found,
        ),
        .result => |json| host.reply_raw(h, job.client, job.id, .result, json),
        .err => |err| host.reply_error_extra(
            h,
            job.client,
            job.id,
            err.kind,
            err.message,
            err.extra,
        ),
    } else {
        host.reply_error(h, job.client, job.id, .internal, "read-only query failed");
    }
    host.flush(h, job.client.slot);
}

/// On shutdown the pool has stopped, including jobs that did not begin.
pub fn release_all(h: *host.Host) void {
    for (&h.vcs_ops) |*job| {
        if (job.in_use) release_slot(job);
    }
}

fn release_slot(job: *Job) void {
    if (!job.in_use) return;
    const gen = job.gen;
    job.arena.deinit();
    job.* = .{ .gen = gen };
}

fn run_job(context: *anyopaque) void {
    const job: *Job = @ptrCast(@alignCast(context));
    job.reply = execute(job) catch .{ .err = .{
        .kind = .internal,
        .message = "read-only query failed",
    } };
}

fn execute(job: *Job) (error{OutOfMemory} || codec.EncodeError)!Reply {
    return switch (job.kind) {
        .vcs_status => execute_vcs_status(job),
        .vcs_diff => execute_vcs_diff(job),
        .fs_exists => execute_fs_exists(job),
        .grammars_status => execute_grammars_status(job),
        .git_panel => execute_git_panel(job),
        .git_action => execute_git_action(job),
        .session_list, .session_find => execute_sessions(job),
    };
}

fn execute_sessions(job: *Job) error{OutOfMemory}!Reply {
    const outcome = session_index.read(job.arena.allocator(), job.io, .{
        .root = job.root,
        .params = job.raw_params,
        .find = job.kind == .session_find,
        .canceled = &job.canceled,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Canceled) return .{ .err = .{
            .kind = .conflict,
            .message = "a newer search text took the place of this one",
        } };
        std.log.warn("host: the session index was not read: {t}", .{err});
        return .{ .err = .{ .kind = .internal, .message = "the session index was not read" } };
    };
    return switch (outcome) {
        .found => |found| .{ .sessions = found },
        .invalid => |message| .{ .err = .{ .kind = .invalid_params, .message = message } },
    };
}

fn encode_result(
    arena: std.mem.Allocator,
    value: anytype,
) (error{OutOfMemory} || codec.EncodeError)!Reply {
    var out: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&out.writer, value);
    return .{ .result = out.written() };
}

fn path_error(
    arena: std.mem.Allocator,
    path_name: []const u8,
    message: []const u8,
) error{OutOfMemory}!Reply {
    var extra: std.Io.Writer.Allocating = .init(arena);
    extra.writer.writeAll(",\"path\":") catch return error.OutOfMemory;
    host.quote(&extra.writer, path_name) catch return error.OutOfMemory;
    return .{ .err = .{
        .kind = .invalid_params,
        .message = message,
        .extra = extra.written(),
    } };
}

fn resolve_work_dir(arena: std.mem.Allocator, root: []const u8, session: []const u8) []const u8 {
    if (session.len == 0) return root;
    const db_file = session_module.db_path(arena, root, session) catch return root;
    const db_z = arena.dupeSentinel(u8, db_file, 0) catch return root;
    var refusal: store.Refusal = undefined;
    var db = store.open(.session, db_z, .read_only, &refusal) catch return root;
    defer db.close();
    var stmt = db.prepare("SELECT value FROM setting WHERE key = ?1 LIMIT 1") catch return root;
    defer stmt.finalize();
    stmt.bind_text(1, WORK_DIR_KEY) catch return root;
    if (!(stmt.step() catch return root)) return root;
    const raw = arena.dupe(u8, stmt.column_text(0)) catch return root;
    const plain = layers.plain_string(raw) orelse return root;
    if (plain.len == 0) return root;
    return plain;
}

fn execute_vcs_status(job: *Job) (error{OutOfMemory} || codec.EncodeError)!Reply {
    const arena = job.arena.allocator();
    _ = codec.decode(protocol.SessionParams, arena, job.raw_params, null) catch {
        return .{ .err = .{ .kind = .invalid_params, .message = "invalid vcs/status params" } };
    };
    const work = resolve_work_dir(arena, job.root, job.session);
    const result = vcs_rpc.compute_vcs_status(arena, job.io, work);
    return encode_result(arena, result);
}

fn execute_git_panel(job: *Job) (error{OutOfMemory} || codec.EncodeError)!Reply {
    const arena = job.arena.allocator();
    const work = resolve_work_dir(arena, job.root, job.session);
    return encode_result(arena, try panel_rpc.read(arena, job.io, work));
}

fn execute_git_action(job: *Job) (error{OutOfMemory} || codec.EncodeError)!Reply {
    const arena = job.arena.allocator();
    const params = codec.decode(protocol.XGitActionParams, arena, job.raw_params, null) catch {
        return .{ .err = .{
            .kind = .invalid_params,
            .message = "invalid x-ymir/git/action params",
        } };
    };
    if (panel_rpc.refusal_of(&params)) |message| {
        return .{ .err = .{ .kind = .invalid_params, .message = message } };
    }
    const work = resolve_work_dir(arena, job.root, job.session);
    return encode_result(arena, try panel_rpc.act(arena, job.io, work, &params));
}

fn execute_vcs_diff(job: *Job) (error{OutOfMemory} || codec.EncodeError)!Reply {
    const arena = job.arena.allocator();
    const params = codec.decode(protocol.VcsDiffParams, arena, job.raw_params, null) catch {
        return .{ .err = .{ .kind = .invalid_params, .message = "invalid vcs/diff params" } };
    };
    if (params.path) |p| {
        if (vcs_rpc.validate_diff_path(p)) |msg| return try path_error(arena, "path", msg);
    }
    const work = resolve_work_dir(arena, job.root, job.session);
    var target_dir: []const u8 = work;
    var against: ?[]const u8 = params.against;
    var worktree_out: ?[]const u8 = null;
    var base_out: ?[]const u8 = null;
    var shared = false;

    if (params.subagent) |subagent_id| {
        if (subagent_id.len == 0) {
            return try path_error(arena, "subagent", "expected a subagent run id");
        }
        const project_db_path = paths.project_file(arena, .native, job.root, .project_db) catch {
            return .{ .err = .{ .kind = .not_found, .message = "no such subagent" } };
        };
        const project_db_z = try arena.dupeSentinel(u8, project_db_path, 0);
        var refusal: store.Refusal = undefined;
        var project_db = store.open(.project, project_db_z, .read_only, &refusal) catch {
            return .{ .err = .{ .kind = .not_found, .message = "no such subagent" } };
        };
        defer project_db.close();
        const resolved = vcs_rpc.resolve_subagent_worktree(
            project_db,
            arena,
            job.root,
            work,
            subagent_id,
        ) catch return .{ .err = .{ .kind = .internal, .message = "Git diff failed." } };
        const tree = switch (resolved) {
            .ok => |t| t,
            .invalid_subagent => return try path_error(
                arena,
                "subagent",
                "expected a subagent run id",
            ),
            .not_found => return .{ .err = .{ .kind = .not_found, .message = "no such subagent" } },
            .outside => return .{ .err = .{
                .kind = .forbidden,
                .message = "Subagent worktree is outside the project worktree folder.",
            } },
        };
        target_dir = tree.folder;
        worktree_out = tree.worktree orelse job.root;
        base_out = tree.base;
        if (against == null) against = tree.base;
        shared = tree.worktree == null;
        if (tree.worktree) |folder| {
            std.Io.Dir.cwd().access(job.io, folder, .{}) catch |err| switch (err) {
                error.FileNotFound => return encode_result(arena, protocol.VcsDiffResult{
                    .diff = "",
                    .worktree = folder,
                    .base = base_out,
                    .shared = false,
                    .removed = true,
                }),
                else => {},
            };
        }
    }

    if (against) |base| {
        if (vcs_rpc.validate_diff_against(base)) |msg| {
            return try path_error(arena, "against", msg);
        }
    }

    const diff_job: vcs_rpc.DiffJob = .{
        .id = job.id,
        .target_dir = target_dir,
        .against = against,
        .path = params.path orelse ".",
        .worktree_out = worktree_out,
        .base_out = base_out,
        .shared = shared,
    };
    const outcome = if (params.stats_only)
        vcs_rpc.compute_stats_vcs_diff(job.gpa, job.io, arena, diff_job)
    else
        vcs_rpc.compute_full_vcs_diff(job.gpa, job.io, job.highlighter, null, arena, diff_job);

    return switch (outcome) {
        .canceled => .{ .err = .{ .kind = .internal, .message = "Git diff canceled." } },
        .out_of_memory => error.OutOfMemory,
        .timed_out => .{ .err = .{ .kind = .internal, .message = "Git diff timed out." } },
        .failed => .{ .err = .{ .kind = .internal, .message = "Git diff failed." } },
        .no_git => .{ .err = .{
            .kind = .unsupported,
            .message = "Not a git repository",
            .extra = ",\"capability\":\"git-worktree\"",
        } },
        .not_found => .{ .err = .{
            .kind = .not_found,
            .message = "The working tree or comparison revision is unavailable.",
        } },
        .ok => |result| encode_result(arena, result),
    };
}

fn project_relative(root: []const u8, path: []const u8) ?[]const u8 {
    if (!std.fs.path.isAbsolute(path)) return path;
    if (!std.mem.startsWith(u8, path, root)) return null;
    const rest = path[root.len..];
    if (rest.len == 0) return rest;
    if (!std.fs.path.isSep(rest[0])) return null;
    return rest[1..];
}

fn execute_fs_exists(job: *Job) (error{OutOfMemory} || codec.EncodeError)!Reply {
    const arena = job.arena.allocator();
    const params = codec.decode(protocol.XFsExistsParams, arena, job.raw_params, null) catch {
        return .{ .err = .{
            .kind = .invalid_params,
            .message = "invalid x-ymir/fs/exists params",
        } };
    };
    if (params.paths.len > FS_EXISTS_PATHS_MAX) {
        return try path_error(arena, "paths", "paths: at most 256");
    }

    var file_root = std.Io.Dir.cwd().openDir(job.io, job.root, .{}) catch {
        return .{ .err = .{ .kind = .forbidden, .message = "Project folder unavailable" } };
    };
    defer file_root.close(job.io);

    const session_dir = paths.run_file(arena, .native, job.root, .session, job.session) catch "";
    const settings_files: files.Files = .{
        .global = if (job.settings_file.len > 0) job.settings_file else null,
        .shared = paths.project_file(arena, .native, job.root, .shared_settings) catch null,
        .local = paths.project_file(arena, .native, job.root, .local_settings) catch null,
        .session = if (session_dir.len > 0)
            paths.join(arena, .native, &.{ session_dir, paths.SETTINGS_FILE }) catch null
        else
            null,
    };
    const loaded = files.load(arena, job.io, .cwd(), settings_files) catch
        return .{ .err = .{ .kind = .internal, .message = "cannot load settings" } };
    const roots: PolicyGate.Roots = .{
        .home = job.home,
        .state = job.state_root,
        .project = job.root,
        .workspace = job.root,
    };
    var policy = PolicyGate.load_settings(
        job.gpa,
        &loaded.stack,
        roots,
        null,
        .main,
        null,
    ) catch return .{ .err = .{ .kind = .internal, .message = "cannot load policy" } };
    defer policy.deinit();

    const resolver: policy_check.Resolver = .{ .io = job.io };
    const read_roots = try policy_check.read_roots(arena, &policy, resolver);
    const grants: policy_check.Grants = .{};

    const answers = try arena.alloc(protocol.XFsExistsAnswer, params.paths.len);
    for (params.paths, answers) |path, *answer| {
        answer.* = .{ .path = path, .exists = false };
        const relative = project_relative(job.root, path) orelse continue;
        confine.check_text(relative) catch continue;
        const abs = try std.fs.path.resolveAlloc(arena, &.{ job.root, relative });
        if (!try policy_check.allows_read_in(
            arena,
            &policy,
            abs,
            resolver,
            &read_roots,
            grants,
        )) continue;
        const kind = confine.kind_of(job.io, file_root, relative) catch continue;
        if (kind != .file) continue;
        answer.exists = true;
        answer.abs = abs;
    }
    return encode_result(arena, protocol.XFsExistsResult{ .paths = answers });
}

const NoopGrammarTools = struct {
    fn fetch(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
        _: []const u8,
        _: u32,
        _: ?*GrammarStore.ToolDiagnostics,
    ) GrammarStore.ToolCallError!void {
        return error.NotRun;
    }

    fn found(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
    ) std.mem.Allocator.Error!bool {
        return false;
    }

    fn run(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: []const []const u8,
        _: []const u8,
        _: ?*GrammarStore.ToolDiagnostics,
    ) GrammarStore.ToolCallError!void {
        return error.NotRun;
    }

    const COMPILER_VTABLE: GrammarStore.Compiler.VTable = .{
        .found = found,
        .run = run,
    };
};

fn execute_grammars_status(job: *Job) (error{OutOfMemory} || codec.EncodeError)!Reply {
    const arena = job.arena.allocator();
    _ = codec.decode(protocol.SessionParams, arena, job.raw_params, null) catch {
        return .{ .err = .{
            .kind = .invalid_params,
            .message = "invalid x-ymir/grammars/status params",
        } };
    };

    var grammar_store: GrammarStore = undefined;
    var has_store = false;
    var dummy: u8 = 0;
    if (job.state_root.len > 0) {
        const grammars_dir = paths.join(arena, .native, &.{ job.state_root, "grammars" }) catch "";
        if (grammars_dir.len > 0) {
            if (grammar_store.init(.{
                .gpa = job.gpa,
                .io = job.io,
                .root = grammars_dir,
                .network = .{ .context = &dummy, .fetch = NoopGrammarTools.fetch },
                .compiler = .{
                    .context = &dummy,
                    .vtable = &NoopGrammarTools.COMPILER_VTABLE,
                },
                .auto_download = false,
            })) |_| {
                has_store = true;
            } else |_| {
                has_store = false;
            }
        }
    }
    defer if (has_store) grammar_store.deinit();

    var cancel: std.atomic.Value(bool) = .init(false);
    const stop: Stop = .after_ms(job.io, &cancel, census_module.MS_MAX);
    const census = census_module.take(
        arena,
        job.io,
        stop,
        job.root,
        if (has_store) &grammar_store else null,
    ) catch census_module.Census{
        .languages = &.{},
        .files = 0,
        .truncated = true,
    };

    const listed = try arena.alloc(protocol.XGrammarLanguage, census.languages.len);
    for (census.languages, listed) |language, *out| out.* = .{
        .name = language.name,
        .status = switch (language.status) {
            .builtin => .builtin,
            .installed => .installed,
            .missing => .missing,
            .unknown => .unknown,
        },
        .files = language.files,
        .version = if (language.version.len > 0) language.version else null,
        .bytes = if (language.bytes > 0) language.bytes else null,
    };
    return encode_result(arena, protocol.XGrammarsStatusResult{
        .languages = listed,
        .files = census.files,
        .truncated = census.truncated,
    });
}
