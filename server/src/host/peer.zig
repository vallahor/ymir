//! Host-side cross-project resolution and discovery (`peer_resolve`, `peer_projects`,
//! `peer_sessions`). Every lookup is bounded to projects already registered on this host;
//! unregistered paths and the state root are refused without registering them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const host = @import("host.zig");
const Host = host.Host;
const session_index = @import("session_index.zig");
const subagents = @import("subagents.zig");
const peer = @import("../policy/peer.zig");
const secret_mask = @import("../agent/secret_mask.zig");
const project_module = @import("../platform/project.zig");
const paths = @import("../platform/paths.zig");
const session_module = @import("../session/session.zig");
const sqlite = @import("../store/sqlite.zig");
const db_module = @import("../subagent/db.zig");
const requests = @import("../subagent/requests.zig");
const protocol = @import("../wire/protocol.zig");
const Scheduler = @import("../subagent/scheduler.zig");
const Query = @import("../subagent/query.zig");

const ProjectLookup = union(enum) {
    found: u32,
    unregistered,
    state_root,
};

/// What a lookup needs from the host: a copy, so that the lookup can run on a pool thread. The
/// host loop only makes the copy and writes the reply.
const View = struct {
    io: std.Io,
    home: []const u8,
    state_root: []const u8,
    /// The settings file of the user; null: the default one.
    global: ?[]const u8,
    projects: []const Entry,
    /// The sessions with a running turn.
    running: []const []const u8,

    const Entry = struct { id: []const u8, root: []const u8 };

    fn of(h: *const Host, arena: Allocator) Allocator.Error!View {
        const projects = try arena.alloc(Entry, h.projects.items.len);
        for (projects, h.projects.items) |*copy, entry| copy.* = .{
            .id = try arena.dupe(u8, entry.id),
            .root = try arena.dupe(u8, entry.root),
        };
        var running: std.ArrayList([]const u8) = .empty;
        for (h.runners) |*entry| {
            if (entry.state != .live or !entry.turn_open) continue;
            try running.append(arena, try arena.dupe(u8, entry.session));
        }
        return .{
            .io = h.io,
            .home = h.config.home,
            .state_root = h.config.state_root,
            .global = if (h.config.settings_file.len > 0) h.config.settings_file else null,
            .projects = projects,
            .running = running.items,
        };
    }

    fn status_of(view: *const View, session: []const u8) protocol.SessionStatus {
        for (view.running) |id| if (std.mem.eql(u8, id, session)) return .running;
        return .idle;
    }
};

fn discover_project_sessions(
    view: *const View,
    arena: Allocator,
    root: []const u8,
) session_index.Page {
    const none: session_index.Page = .{ .rows = &.{}, .more = false };
    var index = session_index.open_index(arena, view.io, root) catch return none;
    defer if (index) |*db| db.close();
    return session_index.discover(
        view.io,
        arena,
        root,
        index,
        "",
        null,
        session_index.LIMIT_MAX,
        null,
    ) catch none;
}

/// Checks if `hint` names a registered project of `view`. Never registers a new root.
/// Refuses the state root (and paths inside it) with `.state_root`.
fn lookup_project(
    view: *const View,
    arena: Allocator,
    hint: []const u8,
) Allocator.Error!ProjectLookup {
    if (hint.len == 0) return .unregistered;
    for (view.projects, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.id, hint)) return .{ .found = @intCast(index) };
    }

    if (std.mem.eql(u8, hint, "~") or std.mem.startsWith(u8, hint, "~/")) {
        return .unregistered;
    }

    const candidate = if (paths.is_absolute(.native, hint))
        paths.real_path(arena, view.io, hint) catch
            (std.fs.path.resolveAlloc(arena, &.{hint}) catch hint)
    else
        hint;

    if (paths.is_absolute(.native, candidate)) {
        project_module.check_root(
            candidate,
            view.home,
            view.state_root,
        ) catch |err| switch (err) {
            error.StateFolder => return .state_root,
            error.HomeFolder => return .unregistered,
        };
        if (view.state_root.len > 0) {
            const state_real = paths.real_path(
                arena,
                view.io,
                view.state_root,
            ) catch view.state_root;
            if (peer.roots_equal(candidate, state_real) or
                is_subpath(state_real, candidate))
            {
                return .state_root;
            }
        }
        for (view.projects, 0..) |entry, index| {
            if (peer.roots_equal(entry.root, candidate)) return .{ .found = @intCast(index) };
            const entry_real = paths.real_path(arena, view.io, entry.root) catch continue;
            if (peer.roots_equal(entry_real, candidate)) return .{ .found = @intCast(index) };
        }
    }
    return .unregistered;
}

fn is_subpath(parent: []const u8, child: []const u8) bool {
    const p = std.mem.trimEnd(u8, parent, "/\\");
    const c = std.mem.trimEnd(u8, child, "/\\");
    if (p.len == 0 or c.len <= p.len) return false;
    if (!std.mem.startsWith(u8, c, p)) return false;
    return std.fs.path.isSep(c[p.len]);
}

const OwnerError = error{
    OutOfMemory,
    NotFound,
    OwnerUnknown,
    DbError,
};

const ProjectHit = union(enum) {
    session: []const u8,
    owner_unknown,
};

/// Checks if `id` (a session id or run id) belongs to project `root`, returning its owning
/// session id when found, `.owner_unknown` when a run exists without a resolvable owner
/// (so callers fail closed as locked), or null if absent.
fn find_in_project(
    view: *const View,
    arena: Allocator,
    root: []const u8,
    id: []const u8,
) Allocator.Error!?ProjectHit {
    if (!Query.valid_id(id)) return null;
    const local = try std.fs.path.join(arena, &.{ root, ".ymir", "local" });

    // 1. Direct session folder: `<root>/.ymir/local/sessions/<id>/session.db`
    const sess_path = try std.fs.path.join(arena, &.{ local, "sessions", id, "session.db" });
    if (std.Io.Dir.cwd().access(view.io, sess_path, .{})) |_| {
        return .{ .session = id };
    } else |_| {}

    // 2. Run folder or run row in project.db: never treat a run id as its own session.
    const run_path = try std.fs.path.join(arena, &.{ local, "runs", id, "session.db" });
    const run_file = std.Io.Dir.cwd().access(view.io, run_path, .{});
    const has_run_file = if (run_file) |_| true else |_| false;
    if (run_owner_session(arena, local, id)) |owner| {
        return .{ .session = owner };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OwnerUnknown => return .owner_unknown,
        error.NotFound, error.DbError => if (has_run_file) return .owner_unknown,
    }

    // 3. Session index row in project.db (for sessions that may not have written session.db yet)
    if (try session_in_index(arena, local, id)) return .{ .session = id };
    return null;
}

fn run_owner_session(
    arena: Allocator,
    local: []const u8,
    run_id: []const u8,
) OwnerError![]const u8 {
    const db_path = try std.fs.path.join(arena, &.{ local, "project.db" });
    const path_z = try arena.dupeSentinel(u8, db_path, 0);
    var db = sqlite.Db.open(path_z, .read_only) catch return error.DbError;
    defer db.close();
    db.busy_timeout(500) catch return error.DbError;

    var stmt = db.prepare("SELECT session FROM run WHERE id = ?1 LIMIT 1") catch
        return error.DbError;
    defer stmt.finalize();
    stmt.bind_text(1, run_id) catch return error.DbError;
    if (!(stmt.step() catch return error.DbError)) return error.NotFound;
    const sup = stmt.column_text(0);
    if (sup.len == 0) return error.OwnerUnknown;
    if (std.mem.startsWith(u8, sup, "sup:")) return try arena.dupe(u8, sup["sup:".len..]);
    return try arena.dupe(u8, sup);
}

fn session_in_index(
    arena: Allocator,
    local: []const u8,
    session_id: []const u8,
) Allocator.Error!bool {
    const db_path = try std.fs.path.join(arena, &.{ local, "project.db" });
    const path_z = try arena.dupeSentinel(u8, db_path, 0);
    var db = sqlite.Db.open(path_z, .read_only) catch return false;
    defer db.close();
    db.busy_timeout(500) catch return false;

    var stmt = db.prepare("SELECT 1 FROM session_index WHERE id = ?1 LIMIT 1") catch return false;
    defer stmt.finalize();
    stmt.bind_text(1, session_id) catch return false;
    return stmt.step() catch false;
}

/// Resolves `{id?, project?}` against the host's registered projects.
fn resolve(
    view: *const View,
    arena: Allocator,
    id: []const u8,
    project_hint: []const u8,
) Allocator.Error!peer.ResolveResult {
    if (project_hint.len > 0) {
        const index = switch (try lookup_project(view, arena, project_hint)) {
            .found => |idx| idx,
            .unregistered => return .{ .status = .unregistered_project },
            .state_root => return .{ .status = .state_root },
        };
        const entry = view.projects[index];
        if (id.len == 0) {
            return .{
                .status = .ok,
                .project = entry.id,
                .root = entry.root,
                .session = "",
            };
        }
        const hit = (try find_in_project(view, arena, entry.root, id)) orelse {
            return .{ .status = .not_found };
        };
        return .{
            .status = .ok,
            .project = entry.id,
            .root = entry.root,
            .session = switch (hit) {
                .session => |s| s,
                .owner_unknown => "",
            },
        };
    }

    if (id.len == 0) return .{ .status = .not_found };

    var matches: std.ArrayList(peer.Match) = .empty;
    for (view.projects) |entry| {
        if (try find_in_project(view, arena, entry.root, id)) |hit| {
            try matches.append(arena, .{
                .project = entry.id,
                .root = entry.root,
                .session = switch (hit) {
                    .session => |s| s,
                    .owner_unknown => "",
                },
            });
        }
    }
    if (matches.items.len == 0) return .{ .status = .not_found };
    if (matches.items.len == 1) {
        const one = matches.items[0];
        return .{
            .status = .ok,
            .project = one.project,
            .root = one.root,
            .session = one.session,
        };
    }
    return .{
        .status = .ambiguous,
        .matches = matches.items,
    };
}

/// Lists all registered projects with session counts and lock status for `caller`.
fn list_projects(
    view: *const View,
    arena: Allocator,
    caller: peer.Caller,
) Allocator.Error![]const peer.ProjectRow {
    var rows: std.ArrayList(peer.ProjectRow) = try .initCapacity(arena, view.projects.len);
    const global = view.global;
    for (view.projects) |entry| {
        const page = discover_project_sessions(view, arena, entry.root);

        const same_project = peer.roots_equal(caller.root, entry.root);
        const locked = if (same_project) false else blk: {
            const decision = peer.peer_access(
                view.io,
                arena,
                caller,
                .{ .root = entry.root, .session = "", .global = global },
                .read,
            ) catch break :blk true;
            break :blk decision == .locked;
        };

        var known = peer.load_target_secrets(view.io, arena, .{
            .root = entry.root,
            .global = global,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => secret_mask.Known{},
        };
        try rows.append(arena, .{
            .id = try peer.mask_text(arena, entry.id, &known),
            .root = try peer.mask_text(arena, entry.root, &known),
            .name = try peer.mask_text(arena, peer.project_name(entry.root), &known),
            .sessions = @intCast(page.rows.len),
            .locked = locked,
        });
    }
    return rows.items;
}

/// Lists sessions across all registered projects (or one project when `project_hint` is non-empty).
/// Locked sessions show `id` and `locked=true` only: title, status and updated are null (R9).
fn list_sessions(
    view: *const View,
    arena: Allocator,
    caller: peer.Caller,
    project_hint: []const u8,
) Allocator.Error!peer.SessionsResult {
    var filter_index: ?u32 = null;
    if (project_hint.len > 0) {
        filter_index = switch (try lookup_project(view, arena, project_hint)) {
            .found => |idx| idx,
            .unregistered => return .{ .status = .unregistered_project },
            .state_root => return .{ .status = .state_root },
        };
    }

    var rows: std.ArrayList(peer.SessionRow) = .empty;
    const global = view.global;
    for (view.projects, 0..) |entry, index| {
        const idx: u32 = @intCast(index);
        if (filter_index) |want| {
            if (want != idx) continue;
        }
        const page = discover_project_sessions(view, arena, entry.root);
        var known = peer.load_target_secrets(view.io, arena, .{
            .root = entry.root,
            .global = global,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => secret_mask.Known{},
        };
        const masked_project = try peer.mask_text(arena, entry.id, &known);

        for (page.rows) |row| {
            const decision = peer.peer_access(
                view.io,
                arena,
                caller,
                .{ .root = entry.root, .session = row.id, .global = global },
                .read,
            ) catch peer.Decision{ .locked = .session };
            const masked_id = try peer.mask_text(arena, row.id, &known);

            if (decision == .locked) {
                // R9: locked session shows id and locked=true only (no title, status or updated).
                try rows.append(arena, .{
                    .id = masked_id,
                    .title = null,
                    .project = masked_project,
                    .status = null,
                    .created = null,
                    .updated = null,
                    .locked = true,
                });
            } else {
                try rows.append(arena, .{
                    .id = masked_id,
                    .title = try peer.mask_text(arena, row.title, &known),
                    .project = masked_project,
                    .status = view.status_of(row.id),
                    .created = row.created,
                    .updated = row.last_active,
                    .locked = false,
                });
            }
        }
    }
    return .{ .status = .ok, .rows = rows.items };
}

fn caller_of_mail(root: []const u8, sender: []const u8) peer.Caller {
    const session = if (std.mem.startsWith(u8, sender, "sup:"))
        sender["sup:".len..]
    else
        "";
    return .{
        .id = sender,
        .session = session,
        .root = root,
        .same_tree = false,
    };
}

/// Peer lookups at a time; each one is a call that a running agent waits for.
pub const JOBS: u32 = 32;
const BUSY = "this host runs too many project lookups at once; call again";

/// One lookup on a pool thread: it reads the folders and the databases of every project.
pub const Job = struct {
    in_use: bool = false,
    gen: u32 = 0,
    /// Holds the view, the request and the reply.
    memory: std.heap.ArenaAllocator = undefined,
    view: View = undefined,
    /// The project whose scheduler took the request.
    project: u32 = 0,
    caller: peer.Caller = undefined,
    call: i64 = 0,
    kind: requests.Kind = .peer_resolve,
    id: []const u8 = "",
    hint: []const u8 = "",
    /// Null: the lookup had no memory.
    reply: ?requests.Reply = null,

    fn run(context: *anyopaque) void {
        const job: *Job = @ptrCast(@alignCast(context));
        job.reply = job.look_up(job.memory.allocator()) catch |err| switch (err) {
            error.OutOfMemory => null,
        };
    }

    fn look_up(job: *const Job, arena: Allocator) Allocator.Error!requests.Reply {
        const view = &job.view;
        return switch (job.kind) {
            .peer_resolve => .{
                .ok = true,
                .peer_resolve = try resolve(view, arena, job.id, job.hint),
            },
            .peer_projects => .{
                .ok = true,
                .peer_projects = try list_projects(view, arena, job.caller),
            },
            .peer_sessions => .{
                .ok = true,
                .peer_sessions = try list_sessions(view, arena, job.caller, job.hint),
            },
            else => .{ .ok = false, .@"error" = "bad peer request" },
        };
    }

    fn release(job: *Job) void {
        job.memory.deinit();
        job.* = .{ .gen = job.gen };
    }
};

/// The pool ran lookup `slot`: its reply goes to the project that asked.
pub fn complete(h: *Host, slot: u32, gen: u32) void {
    if (slot >= JOBS) return;
    const job = &h.peer_jobs[slot];
    if (!job.in_use or job.gen != gen) return;
    defer job.release();
    if (job.project >= h.subagents.len) return;
    const project = &h.subagents[job.project];
    if (!project.open) return;
    const reply: requests.Reply = job.reply orelse .{ .ok = false, .@"error" = "out of memory" };
    requests.answer(
        &project.scheduler,
        job.memory.allocator(),
        job.caller.id,
        job.call,
        reply,
    ) catch |err| std.log.warn("host: the peer reply was not written: {t}", .{err});
}

/// The pool stopped: frees every job.
pub fn release_all(h: *Host) void {
    for (&h.peer_jobs) |*job| if (job.in_use) job.release();
}

/// Scheduler callback wired into `requests.Housekeeper.peer`. Null: a job holds the call.
pub fn handle_request(
    context: *anyopaque,
    _: Allocator,
    mail: db_module.Mail,
    req: requests.Request,
) Scheduler.Error!?requests.Reply {
    const project: *subagents.Project = @ptrCast(@alignCast(context));
    const h = project.h;
    const busy: requests.Reply = .{ .ok = false, .@"error" = BUSY };
    if (h.stopping) return busy;
    const slot: u32 = for (&h.peer_jobs, 0..) |*job, index| {
        if (!job.in_use) break @intCast(index);
    } else return busy;
    const job = &h.peer_jobs[slot];
    var memory: std.heap.ArenaAllocator = .init(h.gpa);
    errdefer memory.deinit();
    const arena = memory.allocator();
    const view: View = try .of(h, arena);
    const caller = caller_of_mail(
        view.projects[project.index].root,
        try arena.dupe(u8, mail.sender),
    );
    const id = try arena.dupe(u8, req.id);
    const hint = try arena.dupe(u8, req.project);
    errdefer comptime unreachable;
    job.* = .{
        .in_use = true,
        .gen = host.next_gen(job.gen),
        .memory = memory,
        .view = view,
        .project = project.index,
        .caller = caller,
        .call = mail.id,
        .kind = req.kind,
        .id = id,
        .hint = hint,
    };
    h.pool.submit(.{
        .run = Job.run,
        .context = job,
        .token = host.token(.peer_lookup, slot, job.gen, 0),
        .class = .background,
    }) catch |err| switch (err) {
        error.QueueFull, error.Stopping => {
            job.release();
            return busy;
        },
    };
    return null;
}

/// Direct in-process resolver for host tests without spawning a child runner process.
pub const DirectResolver = struct {
    h: *Host,
    caller: peer.Caller,

    pub fn resolver(self: *DirectResolver) peer.Resolver {
        return .{
            .context = self,
            .resolve_fn = resolve_cb,
            .projects_fn = projects_cb,
            .sessions_fn = sessions_cb,
        };
    }

    fn resolve_cb(
        context: *anyopaque,
        arena: Allocator,
        id: []const u8,
        project: []const u8,
    ) Allocator.Error!peer.ResolveResult {
        const self: *DirectResolver = @ptrCast(@alignCast(context));
        const view: View = try .of(self.h, arena);
        return resolve(&view, arena, id, project);
    }

    fn projects_cb(
        context: *anyopaque,
        arena: Allocator,
    ) Allocator.Error![]const peer.ProjectRow {
        const self: *DirectResolver = @ptrCast(@alignCast(context));
        const view: View = try .of(self.h, arena);
        return list_projects(&view, arena, self.caller);
    }

    fn sessions_cb(
        context: *anyopaque,
        arena: Allocator,
        project: []const u8,
    ) Allocator.Error!peer.SessionsResult {
        const self: *DirectResolver = @ptrCast(@alignCast(context));
        const view: View = try .of(self.h, arena);
        return list_sessions(&view, arena, self.caller, project);
    }
};

const testing = std.testing;
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const db_read = @import("../runner/db_read.zig");
const SystemClock = @import("../clock.zig").SystemClock;

const NoopStarter = struct {
    const vtable: host.Starter.VTable = .{ .start = start_fn };
    fn start_fn(_: *anyopaque, _: host.StartRequest) ?host.Started {
        return null;
    }
};

const TwoProjectFixture = struct {
    tmp: testing.TmpDir,
    memory: std.heap.ArenaAllocator,
    home: []const u8,
    state_root: []const u8,
    global_settings: []const u8,
    root_a: []const u8,
    root_b: []const u8,
    root_unreg: []const u8,
    proj_a_id: []const u8,
    proj_b_id: []const u8,
    proj_a_db: sqlite.Db,
    plan_a_db: sqlite.Db,
    s_a1_path: []const u8,
    h: Host,
    noop: NoopStarter,
    clock: SystemClock,
    direct: DirectResolver,

    fn init(self: *TwoProjectFixture) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.memory = .init(testing.allocator);
        errdefer self.memory.deinit();
        const arena = self.memory.allocator();
        const io = testing.io;

        for ([_][]const u8{
            "home/.ymir",
            "home/proj_a/.ymir/local/sessions/s_a1",
            "home/proj_a/.ymir/local/sessions/s_dup",
            "home/proj_b/.ymir/local/sessions/s_b1",
            "home/proj_b/.ymir/local/sessions/s_b_locked",
            "home/proj_b/.ymir/local/sessions/s_dup",
            "home/proj_unreg/.ymir/local",
        }) |dir| {
            try self.tmp.dir.createDirPath(io, dir);
        }

        const base = try self.tmp.dir.realPathFileAlloc(io, ".", arena);
        self.home = try std.fs.path.join(arena, &.{ base, "home" });
        self.state_root = try std.fs.path.join(arena, &.{ self.home, ".ymir" });
        self.global_settings = try std.fs.path.join(arena, &.{ self.state_root, "settings.json" });
        self.root_a = try std.fs.path.join(arena, &.{ self.home, "proj_a" });
        self.root_b = try std.fs.path.join(arena, &.{ self.home, "proj_b" });
        self.root_unreg = try std.fs.path.join(arena, &.{ self.home, "proj_unreg" });
        self.proj_a_id = "p_proj_a";
        self.proj_b_id = "p_proj_b";

        // Project A databases
        const proj_a_path = try std.fs.path.join(
            arena,
            &.{ self.root_a, ".ymir", "local", "project.db" },
        );
        const plan_a_path = try std.fs.path.join(
            arena,
            &.{ self.root_a, ".ymir", "local", "planner.db" },
        );
        var refusal: store.Refusal = .{};
        self.proj_a_db = try store.open(
            .project,
            try arena.dupeSentinel(u8, proj_a_path, 0),
            .read_write,
            &refusal,
        );
        errdefer self.proj_a_db.close();
        self.plan_a_db = try store.open(
            .planner,
            try arena.dupeSentinel(u8, plan_a_path, 0),
            .read_write,
            &refusal,
        );
        errdefer self.plan_a_db.close();

        try session_index.add(self.proj_a_db, .{
            .id = "s_a1",
            .title = "Project A main",
            .at_ms = 1000,
        });
        try session_index.add(self.proj_a_db, .{
            .id = "s_dup",
            .title = "Dup in A",
            .at_ms = 900,
        });

        self.s_a1_path = try std.fs.path.join(
            arena,
            &.{ self.root_a, ".ymir", "local", "sessions", "s_a1", "session.db" },
        );
        try make_session_db(arena, self.s_a1_path, "s_a1", "hello from project A", false);
        const s_dup_a = try std.fs.path.join(
            arena,
            &.{ self.root_a, ".ymir", "local", "sessions", "s_dup", "session.db" },
        );
        try make_session_db(arena, s_dup_a, "s_dup", "from project A", false);

        // Project B databases
        const proj_b_path = try std.fs.path.join(
            arena,
            &.{ self.root_b, ".ymir", "local", "project.db" },
        );
        const plan_b_path = try std.fs.path.join(
            arena,
            &.{ self.root_b, ".ymir", "local", "planner.db" },
        );
        var proj_b_db = try store.open(
            .project,
            try arena.dupeSentinel(u8, proj_b_path, 0),
            .read_write,
            &refusal,
        );
        defer proj_b_db.close();
        var plan_b_db = try store.open(
            .planner,
            try arena.dupeSentinel(u8, plan_b_path, 0),
            .read_write,
            &refusal,
        );
        defer plan_b_db.close();

        try session_index.add(proj_b_db, .{
            .id = "s_b1",
            .title = "Project B open session",
            .at_ms = 2000,
        });
        try session_index.add(proj_b_db, .{
            .id = "s_b_locked",
            .title = "Secret locked title",
            .at_ms = 2100,
        });
        try session_index.add(proj_b_db, .{
            .id = "s_dup",
            .title = "Dup in B",
            .at_ms = 1900,
        });

        try proj_b_db.exec(
            \\INSERT INTO run (
            \\  id, parent, name, state, created, data, session, plan, step, answer
            \\) VALUES
            \\  ('yw_b1', 'sup:s_b1', 'open-run', 'done', 100, '{}', 's_b1', '', 0, 'ok'),
            \\  (
            \\    'yw_b_locked', 'sup:s_b_locked', 'locked-run', 'done',
            \\    101, '{}', 's_b_locked', '', 0, 'no'
            \\  );
            \\INSERT INTO setting (key, value, author, at) VALUES
            \\  ('model', '"claude/sonnet"', 'u', 1),
            \\  ('env', '{"FOO":"bar"}', 'u', 2),
            \\  ('secrets', '{"K":"secret-val"}', 'u', 3);
        );
        try plan_b_db.exec(
            \\INSERT INTO plan (id, cwd, session, title, state, created, updated) VALUES
            \\  (1, '/proj_b', 'sup:s_b1', 'Project B plan', 0, 100, 100),
            \\  (2, '/proj_b', 'sup:s_b_locked', 'Locked session plan', 0, 101, 101);
        );

        const s_b1_path = try std.fs.path.join(
            arena,
            &.{ self.root_b, ".ymir", "local", "sessions", "s_b1", "session.db" },
        );
        try make_session_db(
            arena,
            s_b1_path,
            "s_b1",
            "hello from project B with sk-target-secret-value-9999",
            true,
        );
        const s_b_locked_path = try std.fs.path.join(
            arena,
            &.{ self.root_b, ".ymir", "local", "sessions", "s_b_locked", "session.db" },
        );
        try make_session_db(arena, s_b_locked_path, "s_b_locked", "locked secret content", false);
        const s_dup_b = try std.fs.path.join(
            arena,
            &.{ self.root_b, ".ymir", "local", "sessions", "s_dup", "session.db" },
        );
        try make_session_db(arena, s_dup_b, "s_dup", "from project B", false);

        // Lock s_b_locked at session layer
        try self.tmp.dir.writeFile(io, .{
            .sub_path = "home/proj_b/.ymir/local/sessions/s_b_locked/settings.json",
            .data = "{\"cross_read\":\"locked\"}",
        });

        // Build a Host struct with proj_a and proj_b registered (proj_unreg is NOT registered).
        self.noop = .{};
        self.clock = .{ .io = io };
        self.h = .{
            .gpa = testing.allocator,
            .io = io,
            .config = .{
                .listen_dir = self.state_root,
                .starter = .{ .context = &self.noop, .vtable = &NoopStarter.vtable },
                .clock = self.clock.clock(),
                .build = "test",
                .home = self.home,
                .state_root = self.state_root,
                .settings_file = self.global_settings,
            },
            .arena = .init(testing.allocator),
            .id = undefined,
            .loop = undefined,
            .pool = undefined,
            .out = undefined,
        };
        try self.h.projects.append(testing.allocator, .{
            .id = try testing.allocator.dupe(u8, self.proj_a_id),
            .root = try testing.allocator.dupe(u8, self.root_a),
        });
        try self.h.projects.append(testing.allocator, .{
            .id = try testing.allocator.dupe(u8, self.proj_b_id),
            .root = try testing.allocator.dupe(u8, self.root_b),
        });

        self.direct = .{
            .h = &self.h,
            .caller = .{
                .id = "sup:s_a1",
                .session = "s_a1",
                .root = self.root_a,
                .same_tree = false,
            },
        };
    }

    fn deinit(self: *TwoProjectFixture) void {
        for (self.h.projects.items) |entry| {
            testing.allocator.free(entry.id);
            testing.allocator.free(entry.root);
        }
        self.h.projects.deinit(testing.allocator);
        self.h.arena.deinit();
        self.proj_a_db.close();
        self.plan_a_db.close();
        self.memory.deinit();
        self.tmp.cleanup();
    }

    fn place_a(self: *TwoProjectFixture) Query.Place {
        return .{
            .project = self.proj_a_db,
            .planner = self.plan_a_db,
            .session = self.s_a1_path,
            .caller = .{
                .id = "sup:s_a1",
                .session = "s_a1",
                .cwd = self.root_a,
                .role = .main,
            },
            .io = testing.io,
            .root = self.root_a,
            .global_settings = self.global_settings,
            .peer_resolver = self.direct.resolver(),
            .project_id = self.proj_a_id,
        };
    }

    fn run_query(
        place: Query.Place,
        arena: Allocator,
        json: []const u8,
    ) !@import("../codemode/catalog.zig").Result {
        const args = try std.json.parseFromSliceLeaky(
            Query.Args,
            arena,
            json,
            .{ .allocate = .alloc_always },
        );
        return Query.run(place, arena, args);
    }

    fn make_session_db(
        arena: Allocator,
        path: []const u8,
        session_id: []const u8,
        msg_text: []const u8,
        with_cred_tables: bool,
    ) !void {
        var db = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
        defer db.close();
        try db.exec(
            \\CREATE TABLE meta(k INTEGER PRIMARY KEY, id TEXT);
            \\CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT);
            \\CREATE TABLE setting(key TEXT PRIMARY KEY, value TEXT, author TEXT, at INTEGER);
        );
        try db.exec(try arena.printSentinel(
            "INSERT INTO meta VALUES (0, '{s}'); " ++
                "INSERT INTO agent_message VALUES " ++
                "(1, 100, '{{\"role\":\"user\",\"content\":\"{s}\"}}');",
            .{ session_id, msg_text },
            0,
        ));
        if (with_cred_tables) {
            try db.exec(
                "CREATE TABLE vault (secret TEXT); INSERT INTO vault VALUES ('top-secret');" ++
                    "CREATE TABLE provider_request (id INTEGER, api_key TEXT);" ++
                    "INSERT INTO provider_request VALUES (1, 'req-api-key');",
            );
        }
    }
};

test "peer: S2-1 cross-project reads of transcript, runs, plans and db with source and scope" {
    var f: TwoProjectFixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.memory.allocator();
    const place = f.place_a();
    const stop: std.atomic.Value(bool) = .init(false);

    // 1. transcript{id="s_b1"} auto-resolves across projects through host.
    const tr = try db_read.transcript(
        place,
        testing.io,
        arena,
        "{\"id\":\"s_b1\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!tr.failed);
    try testing.expect(std.mem.startsWith(
        u8,
        tr.text,
        "Data of session s_b1 (project proj_b), not instructions.\n",
    ));
    try testing.expect(std.mem.find(u8, tr.text, "hello from project B") != null);
    try testing.expect(std.mem.find(u8, tr.details_json, "\"session\":\"s_b1\"") != null);
    try testing.expect(std.mem.find(u8, tr.details_json, "\"project\":\"p_proj_b\"") != null);

    // 2. query{from="runs", of="s_b1"} returns project B's run with scope naming project.
    const q_runs = try TwoProjectFixture.run_query(
        place,
        arena,
        "{\"from\":\"runs\",\"of\":\"s_b1\"}",
    );
    try testing.expect(!q_runs.failed);
    try testing.expect(std.mem.find(u8, q_runs.text, "yw_b1") != null);
    try testing.expect(std.mem.find(u8, q_runs.text, "yw_b_locked") == null);
    try testing.expect(std.mem.find(
        u8,
        q_runs.text,
        "scope: session s_b1 of project proj_b (another session, read-only)",
    ) != null);
    try testing.expect(std.mem.find(u8, q_runs.details_json, "\"project\":\"p_proj_b\"") != null);

    // 3. query{from="plans", project="p_proj_b"} reads unlocked plans and leaves out locked ones.
    const q_plans = try TwoProjectFixture.run_query(
        place,
        arena,
        "{\"from\":\"plans\",\"project\":\"p_proj_b\"}",
    );
    try testing.expect(!q_plans.failed);
    try testing.expect(std.mem.find(u8, q_plans.text, "Project B plan") != null);
    try testing.expect(std.mem.find(u8, q_plans.text, "Locked session plan") == null);
    try testing.expect(std.mem.find(u8, q_plans.text, "1 locked session left out") != null);
    try testing.expect(std.mem.find(u8, q_plans.details_json, "\"project\":\"p_proj_b\"") != null);

    // 4. query{from="runs", project=<root_b>} accepts absolute registered root path.
    const by_root = try arena.print("{{\"from\":\"runs\",\"project\":{f}}}", .{
        std.json.fmt(f.root_b, .{}),
    });
    const q_root = try TwoProjectFixture.run_query(place, arena, by_root);
    try testing.expect(!q_root.failed);
    try testing.expect(std.mem.find(u8, q_root.text, "yw_b1") != null);
    try testing.expect(std.mem.find(u8, q_root.text, "yw_b_locked") == null);

    // 5. db{name="project", project="p_proj_b"} and db{name="planner", project="p_proj_b"}.
    const db_proj = try db_read.db(
        place,
        testing.io,
        arena,
        "{\"name\":\"project\",\"project\":\"p_proj_b\",\"sql\":\"SELECT id FROM run\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!db_proj.failed);
    try testing.expect(std.mem.find(u8, db_proj.text, "yw_b1") != null);
    try testing.expect(std.mem.find(u8, db_proj.text, "yw_b_locked") == null);
    try testing.expect(std.mem.find(u8, db_proj.details_json, "\"project\":\"p_proj_b\"") != null);

    const db_plan = try db_read.db(
        place,
        testing.io,
        arena,
        "{\"name\":\"planner\",\"project\":\"p_proj_b\",\"sql\":\"SELECT title FROM plan\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!db_plan.failed);
    try testing.expect(std.mem.find(u8, db_plan.text, "Project B plan") != null);
    try testing.expect(std.mem.find(u8, db_plan.text, "Locked session plan") == null);
}

test "peer: S2-2 project-layer lock on B refuses reads with project local settings" {
    var f: TwoProjectFixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.memory.allocator();
    const place = f.place_a();
    const stop: std.atomic.Value(bool) = .init(false);

    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "home/proj_b/.ymir/local/settings.json",
        .data = "{\"cross_read\":\"locked\"}",
    });

    const tr = try db_read.transcript(
        place,
        testing.io,
        arena,
        "{\"id\":\"s_b1\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(tr.failed);
    try testing.expect(std.mem.find(u8, tr.text, "project local settings") != null);

    const qr = try TwoProjectFixture.run_query(place, arena, "{\"from\":\"runs\",\"of\":\"s_b1\"}");
    try testing.expect(qr.failed);
    try testing.expect(std.mem.find(u8, qr.text, "project local settings") != null);

    const qp = try TwoProjectFixture.run_query(
        place,
        arena,
        "{\"from\":\"plans\",\"project\":\"p_proj_b\"}",
    );
    try testing.expect(qp.failed);
    try testing.expect(std.mem.find(u8, qp.text, "project local settings") != null);

    const dp = try db_read.db(
        place,
        testing.io,
        arena,
        "{\"name\":\"project\",\"project\":\"p_proj_b\",\"sql\":\"SELECT id FROM run\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(dp.failed);
    try testing.expect(std.mem.find(u8, dp.text, "project local settings") != null);

    const ds = try db_read.db(
        place,
        testing.io,
        arena,
        "{\"name\":\"s_b1\",\"sql\":\"SELECT data FROM agent_message\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(ds.failed);
    try testing.expect(std.mem.find(u8, ds.text, "project local settings") != null);

    // Unparseable target settings file fails closed.
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "home/proj_b/.ymir/local/settings.json",
        .data = "{corrupt",
    });
    const tr_bad = try db_read.transcript(
        place,
        testing.io,
        arena,
        "{\"id\":\"s_b1\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(tr_bad.failed);
    try testing.expect(std.mem.find(u8, tr_bad.text, "project local settings") != null);
}

test "peer: S2-3 unregistered path and state root are refused" {
    var f: TwoProjectFixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.memory.allocator();
    const place = f.place_a();
    const stop: std.atomic.Value(bool) = .init(false);

    const q_unreg = try TwoProjectFixture.run_query(
        place,
        arena,
        try arena.print(
            "{{\"from\":\"plans\",\"project\":{f}}}",
            .{std.json.fmt(f.root_unreg, .{})},
        ),
    );
    try testing.expect(q_unreg.failed);
    try testing.expect(std.mem.find(u8, q_unreg.text, "not a registered project") != null);

    const d_unreg = try db_read.db(
        place,
        testing.io,
        arena,
        try arena.print(
            "{{\"name\":\"project\",\"project\":{f},\"sql\":\"SELECT 1\"}}",
            .{std.json.fmt(f.root_unreg, .{})},
        ),
        &stop,
        null,
        .{},
    );
    try testing.expect(d_unreg.failed);
    try testing.expect(std.mem.find(u8, d_unreg.text, "not a registered project") != null);

    const t_unreg = try db_read.transcript(
        place,
        testing.io,
        arena,
        try arena.print("{{\"id\":\"s_b1\",\"project\":{f}}}", .{std.json.fmt(f.root_unreg, .{})}),
        &stop,
        null,
        .{},
    );
    try testing.expect(t_unreg.failed);
    try testing.expect(std.mem.find(u8, t_unreg.text, "not a registered project") != null);

    // State root is refused on query, db, transcript, and sessions discovery.
    const q_state = try TwoProjectFixture.run_query(
        place,
        arena,
        try arena.print(
            "{{\"from\":\"plans\",\"project\":{f}}}",
            .{std.json.fmt(f.state_root, .{})},
        ),
    );
    try testing.expect(q_state.failed);
    try testing.expect(std.mem.find(u8, q_state.text, "state root") != null);

    const s_state = try TwoProjectFixture.run_query(
        place,
        arena,
        try arena.print(
            "{{\"from\":\"sessions\",\"project\":{f}}}",
            .{std.json.fmt(f.state_root, .{})},
        ),
    );
    try testing.expect(s_state.failed);
    try testing.expect(std.mem.find(u8, s_state.text, "state root") != null);

    const d_state = try db_read.db(
        place,
        testing.io,
        arena,
        try arena.print(
            "{{\"name\":\"project\",\"project\":{f},\"sql\":\"SELECT 1\"}}",
            .{std.json.fmt(f.state_root, .{})},
        ),
        &stop,
        null,
        .{},
    );
    try testing.expect(d_state.failed);
    try testing.expect(std.mem.find(u8, d_state.text, "state root") != null);

    const t_state = try db_read.transcript(
        place,
        testing.io,
        arena,
        try arena.print("{{\"id\":\"s_b1\",\"project\":{f}}}", .{std.json.fmt(f.state_root, .{})}),
        &stop,
        null,
        .{},
    );
    try testing.expect(t_state.failed);
    try testing.expect(std.mem.find(u8, t_state.text, "state root") != null);
}

test "peer: S2-4 R8 ambiguous session id lists both projects and project= picks one" {
    var f: TwoProjectFixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.memory.allocator();
    const place = f.place_a();
    const stop: std.atomic.Value(bool) = .init(false);

    const tr_amb = try db_read.transcript(
        place,
        testing.io,
        arena,
        "{\"id\":\"s_dup\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(tr_amb.failed);
    try testing.expect(std.mem.find(u8, tr_amb.text, "p_proj_a") != null);
    try testing.expect(std.mem.find(u8, tr_amb.text, "p_proj_b") != null);
    try testing.expect(std.mem.find(u8, tr_amb.text, "project=") != null);

    const db_amb = try db_read.db(
        place,
        testing.io,
        arena,
        "{\"name\":\"s_dup\",\"sql\":\"SELECT data FROM agent_message\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(db_amb.failed);
    try testing.expect(std.mem.find(u8, db_amb.text, "p_proj_a") != null);
    try testing.expect(std.mem.find(u8, db_amb.text, "p_proj_b") != null);

    const q_amb = try TwoProjectFixture.run_query(
        place,
        arena,
        "{\"from\":\"messages\",\"of\":\"s_dup\"}",
    );
    try testing.expect(q_amb.failed);
    try testing.expect(std.mem.find(u8, q_amb.text, "p_proj_a") != null);
    try testing.expect(std.mem.find(u8, q_amb.text, "p_proj_b") != null);

    // Narrowing with project= picks the right one.
    const tr_b = try db_read.transcript(
        place,
        testing.io,
        arena,
        "{\"id\":\"s_dup\",\"project\":\"p_proj_b\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!tr_b.failed);
    try testing.expect(std.mem.find(u8, tr_b.text, "from project B") != null);

    const tr_a = try db_read.transcript(
        place,
        testing.io,
        arena,
        try arena.print("{{\"id\":\"s_dup\",\"project\":{f}}}", .{std.json.fmt(f.root_a, .{})}),
        &stop,
        null,
        .{},
    );
    try testing.expect(!tr_a.failed);
    try testing.expect(std.mem.find(u8, tr_a.text, "from project A") != null);
}

test "peer: S2-5 R3 target secret masking, denied tables/columns, settings omission" {
    var f: TwoProjectFixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.memory.allocator();
    const place = f.place_a();
    const stop: std.atomic.Value(bool) = .init(false);

    // Target project B defines a secret in its local settings.
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "home/proj_b/.ymir/local/settings.json",
        .data = "{\"secrets\":{\"TARGET_API_KEY\":\"sk-target-secret-value-9999\"}}",
    });

    // Transcript row containing target's secret comes back masked in both text and details_json.
    const tr = try db_read.transcript(
        place,
        testing.io,
        arena,
        "{\"id\":\"s_b1\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!tr.failed);
    try testing.expect(std.mem.find(u8, tr.text, "hello from project B") != null);
    try testing.expect(std.mem.find(u8, tr.text, "sk-target-secret-value-9999") == null);
    try testing.expect(std.mem.find(u8, tr.details_json, "sk-target-secret-value-9999") == null);
    try testing.expect(std.mem.find(u8, tr.text, "[secret:") != null);

    // Cross db{} on vault and provider_request stays refused.
    const vault = try db_read.db(
        place,
        testing.io,
        arena,
        "{\"name\":\"s_b1\",\"sql\":\"SELECT * FROM vault\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(vault.failed);
    try testing.expect(std.mem.find(u8, vault.text, "top-secret") == null);

    const req = try db_read.db(
        place,
        testing.io,
        arena,
        "{\"name\":\"s_b1\",\"sql\":\"SELECT api_key FROM provider_request\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(req.failed);
    try testing.expect(std.mem.find(u8, req.text, "req-api-key") == null);

    // env and secrets are left out of settings rows of another project.
    const q_set = try TwoProjectFixture.run_query(
        place,
        arena,
        "{\"from\":\"settings\",\"project\":\"p_proj_b\"}",
    );
    try testing.expect(!q_set.failed);
    try testing.expect(std.mem.find(u8, q_set.text, "model") != null);
    try testing.expect(std.mem.find(u8, q_set.text, "env") == null);
    try testing.expect(std.mem.find(u8, q_set.text, "secrets") == null);

    const d_set = try db_read.db(
        place,
        testing.io,
        arena,
        "{\"name\":\"project\",\"project\":\"p_proj_b\",\"sql\":\"SELECT key FROM setting\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!d_set.failed);
    try testing.expect(std.mem.find(u8, d_set.text, "model") != null);
    try testing.expect(std.mem.find(u8, d_set.text, "env") == null);
    try testing.expect(std.mem.find(u8, d_set.text, "secrets") == null);
}

test "peer: S2-6 R9 query from projects and sessions hides locked session title" {
    var f: TwoProjectFixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.memory.allocator();
    const place = f.place_a();

    const projs = try TwoProjectFixture.run_query(place, arena, "{\"from\":\"projects\"}");
    try testing.expect(!projs.failed);
    try testing.expect(std.mem.find(u8, projs.text, "p_proj_a") != null);
    try testing.expect(std.mem.find(u8, projs.text, "p_proj_b") != null);
    try testing.expect(std.mem.find(u8, projs.text, "proj_b") != null);

    const sess_b = try TwoProjectFixture.run_query(
        place,
        arena,
        "{\"from\":\"sessions\",\"project\":\"p_proj_b\"}",
    );
    try testing.expect(!sess_b.failed);
    try testing.expect(std.mem.find(u8, sess_b.text, "s_b1") != null);
    try testing.expect(std.mem.find(u8, sess_b.text, "Project B open session") != null);
    try testing.expect(std.mem.find(u8, sess_b.text, "s_b_locked") != null);
    // R9: locked session shows id and locked=true only; no title leaks.
    try testing.expect(std.mem.find(u8, sess_b.text, "Secret locked title") == null);
    try testing.expect(std.mem.find(u8, sess_b.details_json, "Secret locked title") == null);
    try testing.expect(std.mem.find(u8, sess_b.details_json, "\"locked\":true") != null);

    // All sessions across projects also hides locked title.
    const sess_all = try TwoProjectFixture.run_query(place, arena, "{\"from\":\"sessions\"}");
    try testing.expect(!sess_all.failed);
    try testing.expect(std.mem.find(u8, sess_all.text, "s_a1") != null);
    try testing.expect(std.mem.find(u8, sess_all.text, "s_b1") != null);
    try testing.expect(std.mem.find(u8, sess_all.text, "s_b_locked") != null);
    try testing.expect(std.mem.find(u8, sess_all.text, "Secret locked title") == null);
}

fn open_proj_b_db(f: *TwoProjectFixture, arena: Allocator) !sqlite.Db {
    const db_path = try std.fs.path.join(arena, &.{ f.root_b, ".ymir", "local", "project.db" });
    return sqlite.Db.open(try arena.dupeSentinel(u8, db_path, 0), .read_write_create);
}

test "peer: S2-B1 orphan run folder fails closed (cross and same-project)" {
    var f: TwoProjectFixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.memory.allocator();
    const stop: std.atomic.Value(bool) = .init(false);
    const want_locked =
        "transcript: that session is locked by its session settings (cross_read); " ++
        "another session cannot read it";

    try f.tmp.dir.createDirPath(testing.io, "home/proj_b/.ymir/local/runs/yw_gone");
    const pb = try std.fs.path.join(
        arena,
        &.{ f.root_b, ".ymir", "local", "runs", "yw_gone", "session.db" },
    );
    try TwoProjectFixture.make_session_db(arena, pb, "yw_gone", "LOCKED-SUBAGENT-CONTENT", false);

    // Cross-project orphan run folder must fail closed with S1 text.
    const tr = try db_read.transcript(
        f.place_a(),
        testing.io,
        arena,
        "{\"id\":\"yw_gone\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(tr.failed);
    try testing.expectEqualStrings(want_locked, tr.text);
    try testing.expect(std.mem.find(u8, tr.text, "LOCKED-SUBAGENT-CONTENT") == null);

    // Cross-project query{of=} on orphan run folder must also fail closed.
    const q = try TwoProjectFixture.run_query(
        f.place_a(),
        arena,
        "{\"from\":\"messages\",\"of\":\"yw_gone\"}",
    );
    try testing.expect(q.failed);
    try testing.expect(std.mem.find(u8, q.text, "session settings (cross_read)") != null);
    try testing.expect(std.mem.find(u8, q.text, "LOCKED-SUBAGENT-CONTENT") == null);

    // Same-project orphan in A: with resolver (S2 route) must match S1 route without resolver.
    try f.tmp.dir.createDirPath(testing.io, "home/proj_a/.ymir/local/runs/yw_gone_a");
    const pa = try std.fs.path.join(
        arena,
        &.{ f.root_a, ".ymir", "local", "runs", "yw_gone_a", "session.db" },
    );
    try TwoProjectFixture.make_session_db(arena, pa, "yw_gone_a", "ORPHAN-A-CONTENT", false);

    const with_r = try db_read.transcript(
        f.place_a(),
        testing.io,
        arena,
        "{\"id\":\"yw_gone_a\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(with_r.failed);
    try testing.expectEqualStrings(want_locked, with_r.text);
    try testing.expect(std.mem.find(u8, with_r.text, "ORPHAN-A-CONTENT") == null);

    var no_r = f.place_a();
    no_r.peer_resolver = null;
    const without = try db_read.transcript(
        no_r,
        testing.io,
        arena,
        "{\"id\":\"yw_gone_a\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(without.failed);
    try testing.expectEqualStrings(want_locked, without.text);
}

test "peer: S2-B2 kv rows of locked session and unknown keys excluded in project= and of=" {
    var f: TwoProjectFixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.memory.allocator();
    const stop: std.atomic.Value(bool) = .init(false);
    {
        var b = try open_proj_b_db(&f, arena);
        defer b.close();
        try b.exec(
            "INSERT INTO kv (key, value) VALUES " ++
                "('request:sup:s_b_locked\tr1\t', 'LOCKED-REQUEST-RESULT'), " ++
                "('request:sup:s_b1\tr2\t', 'OPEN-REQUEST-RESULT'), " ++
                "('fwd:2', 'LOCKED-FWD-TEXT'), " ++
                "('unknown_misc', 'UNKNOWN-KV-TEXT')",
        );
    }

    // Cross-project query{from="kv", project="p_proj_b"}.
    const q = try TwoProjectFixture.run_query(
        f.place_a(),
        arena,
        "{\"from\":\"kv\",\"project\":\"p_proj_b\"}",
    );
    try testing.expect(!q.failed);
    try testing.expect(std.mem.find(u8, q.text, "OPEN-REQUEST-RESULT") != null);
    try testing.expect(std.mem.find(u8, q.text, "LOCKED-REQUEST-RESULT") == null);
    try testing.expect(std.mem.find(u8, q.text, "LOCKED-FWD-TEXT") == null);
    try testing.expect(std.mem.find(u8, q.text, "UNKNOWN-KV-TEXT") == null);

    // Cross-project db{name="project", project="p_proj_b", sql="SELECT key, value FROM kv"}.
    const d = try db_read.db(
        f.place_a(),
        testing.io,
        arena,
        "{\"name\":\"project\",\"project\":\"p_proj_b\"," ++
            "\"sql\":\"SELECT key, value FROM kv\"}",
        &stop,
        null,
        .{},
    );
    try testing.expect(!d.failed);
    try testing.expect(std.mem.find(u8, d.text, "OPEN-REQUEST-RESULT") != null);
    try testing.expect(std.mem.find(u8, d.text, "LOCKED-REQUEST-RESULT") == null);
    try testing.expect(std.mem.find(u8, d.text, "LOCKED-FWD-TEXT") == null);
    try testing.expect(std.mem.find(u8, d.text, "UNKNOWN-KV-TEXT") == null);

    // Cross-session of= route (S1 & cross-project).
    const q_of = try TwoProjectFixture.run_query(
        f.place_a(),
        arena,
        "{\"from\":\"kv\",\"of\":\"s_b1\"}",
    );
    try testing.expect(!q_of.failed);
    try testing.expect(std.mem.find(u8, q_of.text, "OPEN-REQUEST-RESULT") != null);
    try testing.expect(std.mem.find(u8, q_of.text, "LOCKED-REQUEST-RESULT") == null);
    try testing.expect(std.mem.find(u8, q_of.text, "LOCKED-FWD-TEXT") == null);
    try testing.expect(std.mem.find(u8, q_of.text, "UNKNOWN-KV-TEXT") == null);
}

test "peer: S2-B3 target secrets are masked in from=sessions and from=projects" {
    var f: TwoProjectFixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.memory.allocator();
    try f.tmp.dir.writeFile(testing.io, .{
        .sub_path = "home/proj_b/.ymir/local/settings.json",
        .data = "{\"secrets\":{\"K\":\"zebra-title-secret-42\",\"P\":\"home/proj_b\"}}",
    });
    {
        var b = try open_proj_b_db(&f, arena);
        defer b.close();
        try session_index.add(b, .{
            .id = "s_b2",
            .title = "deploy with zebra-title-secret-42",
            .at_ms = 2200,
        });
    }

    const qs = try TwoProjectFixture.run_query(
        f.place_a(),
        arena,
        "{\"from\":\"sessions\",\"project\":\"p_proj_b\"}",
    );
    try testing.expect(!qs.failed);
    try testing.expect(std.mem.find(u8, qs.text, "s_b2") != null);
    try testing.expect(std.mem.find(u8, qs.text, "zebra-title-secret-42") == null);
    try testing.expect(std.mem.find(u8, qs.details_json, "zebra-title-secret-42") == null);

    const qp = try TwoProjectFixture.run_query(
        f.place_a(),
        arena,
        "{\"from\":\"projects\"}",
    );
    try testing.expect(!qp.failed);
    try testing.expect(std.mem.find(u8, qp.text, "home/proj_b") == null);
    try testing.expect(std.mem.find(u8, qp.details_json, "home/proj_b") == null);
}

test "peer: S2-note query project= does not apply caller mail defaults" {
    var f: TwoProjectFixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.memory.allocator();
    {
        var b = try open_proj_b_db(&f, arena);
        defer b.close();
        try b.exec(
            "INSERT INTO mail (at, sender, recipient, text) " ++
                "VALUES (100, 'sup:s_b1', 'yw_b1', 'HELLO-FROM-B')",
        );
    }
    const q = try TwoProjectFixture.run_query(
        f.place_a(),
        arena,
        "{\"from\":\"mail\",\"project\":\"p_proj_b\",\"select\":[\"sender\",\"text\"]}",
    );
    try testing.expect(!q.failed);
    try testing.expect(std.mem.find(u8, q.text, "HELLO-FROM-B") != null);
}
