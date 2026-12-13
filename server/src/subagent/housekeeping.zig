//! Select subagent artifacts off the host loop. Recheck ownership before removing them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const subagent_db = @import("db.zig");
const branch_ledger = @import("branch_ledger.zig");
const created_paths = @import("created_paths.zig");
const Run = @import("run.zig").Run;
const State = @import("run.zig").State;
const Cleanup = @import("run.zig").Cleanup;
const Caller = @import("tools.zig").Caller;
const git = @import("git_exec.zig").git;
const codec = @import("../wire/codec.zig");
const paths = @import("../platform/paths.zig");
const Result = @import("../codemode/catalog.zig").Result;
const Scheduler = @import("scheduler.zig");
const Cleaner = @import("cleanup.zig").Cleaner;
const artifacts = @import("cleanup_artifacts.zig");
const store = @import("../store/store.zig");

const DEPTH_MAX = 64;
const ITEMS_BYTES_MAX = 3800;
const WORKTREES_MAX = 1024;
const IDS_MAX = 1024;
/// Default rows per list call; `offset` pages past them and `limit` tunes up to `ROWS_LIMIT_MAX`.
const ROWS_PAGE_MAX = 20;
const ROWS_LIMIT_MAX = 100;
const StateFilter = enum { queued, running, sleeping, done, failed, cancelled, died, live, ended };
const Tree = enum { me, all };
pub const Action = enum { find, orphans, delete };
const Orphan = enum { worktree, branch, row };
const Dirty = enum { clean, build, ignored, source, unknown };
const Decision = enum { delete, deleted, refused };

pub const Args = struct {
    id: []const u8 = "",
    ids: []const []const u8 = &.{},
    state: ?StateFilter = null,
    match: []const u8 = "",
    plan: i64 = 0,
    step: u32 = 0,
    merged: ?bool = null,
    has_worktree: ?bool = null,
    has_branch: ?bool = null,
    older_than: f64 = 0,
    tree: Tree = .me,
    orphans: bool = false,
    leftovers: bool = false,
    dry: bool = false,
    discard: bool = false,
    expect: ?u32 = null,
    /// List only: the rows to skip, newest first, to page past `ROWS_PAGE_MAX`.
    offset: u32 = 0,
    /// List only: optional page size, clamped safely to `1..ROWS_LIMIT_MAX`.
    limit: ?u32 = null,
    fn narrowed(args: Args) bool {
        return args.id.len != 0 or args.ids.len != 0 or args.state != null or
            args.match.len != 0 or args.plan != 0 or args.step != 0 or args.merged != null or
            args.has_worktree != null or args.has_branch != null or args.older_than != 0 or
            args.orphans or args.leftovers;
    }
};

pub const ParsedArgs = union(enum) {
    args: Args,
    refused: []const u8,
};

/// Tree and state have their own refusal text. Decode them before the other filters.
pub fn decode_args(arena: Allocator, input: std.json.Value) std.json.ParseFromValueError!ParsedArgs {
    if (input != .object) return .{ .refused = "the arguments are not an object" };
    var fields = try input.object.clone(arena);
    if (fields.get("filters")) |nested| {
        if (nested != .object) return .{ .refused = "filters must be an object" };
        var it = nested.object.iterator();
        while (it.next()) |entry| {
            if (!fields.contains(entry.key_ptr.*)) {
                try fields.put(arena, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
        _ = fields.orderedRemove("filters");
    }
    const tree_text = filter_text(fields, "tree");
    const tree: Tree = if (tree_text.len == 0) .me else std.meta.stringToEnum(Tree, tree_text) orelse
        return .{ .refused = "tree is me (runs you command) or all (your whole session tree)" };
    const state_text = filter_text(fields, "state");
    const state: ?StateFilter = if (state_text.len == 0) null else std.meta.stringToEnum(StateFilter, state_text) orelse return .{ .refused = try arena.print(
        "state {q} is one of queued, running, sleeping, done, failed, cancelled, died, live, ended",
        .{state_text},
    ) };
    const limit: ?u32 = if (fields.get("limit")) |raw| switch (raw) {
        .null => null,
        .integer => |n| @intCast(@min(@max(n, 1), ROWS_LIMIT_MAX)),
        .float => |n| blk: {
            if (!std.math.isFinite(n)) return .{ .refused = "limit must be a positive integer" };
            const clamped = @min(@max(n, 1.0), @as(f64, @floatFromInt(ROWS_LIMIT_MAX)));
            break :blk @intFromFloat(clamped);
        },
        else => return .{ .refused = "limit must be a positive integer" },
    } else null;
    _ = fields.orderedRemove("tree");
    _ = fields.orderedRemove("state");
    _ = fields.orderedRemove("limit");
    var args = try std.json.parseFromValueLeaky(Args, arena, .{ .object = fields }, .{
        .ignore_unknown_fields = true,
    });
    args.tree = tree;
    args.state = state;
    args.limit = limit;
    return .{ .args = args };
}

fn filter_text(fields: std.json.ObjectMap, key: []const u8) []const u8 {
    const field = fields.get(key) orelse return "";
    return if (field == .string) field.string else "";
}

pub const Delete = struct {
    cwd: []const u8,
    args: Args,

    pub fn clone(delete: Delete, arena: Allocator) Allocator.Error!Delete {
        var args = delete.args;
        args.id = try arena.dupe(u8, args.id);
        args.match = try arena.dupe(u8, args.match);
        const ids = try arena.alloc([]const u8, args.ids.len);
        for (ids, args.ids) |*id, value| id.* = try arena.dupe(u8, value);
        args.ids = ids;
        return .{ .cwd = try arena.dupe(u8, delete.cwd), .args = args };
    }
};

const Row = struct {
    id: []const u8,
    state: ?State = null,
    name: []const u8 = "",
    plan: i64 = 0,
    step: u32 = 0,
    branch: []const u8 = "",
    worktree: []const u8 = "",
    tree_inode: ?Io.File.INode = null,
    base: []const u8 = "",
    head: []const u8 = "",
    subject: []const u8 = "",
    has_branch: bool = false,
    has_worktree: bool = false,
    merged: bool = false,
    ahead: u32 = 0,
    dirty: ?Dirty = null,
    cleanup: Cleanup = .none,
    orphan: ?Orphan = null,
    age_min: i64 = 0,
    /// The run's end, or its start while it runs: the list shows the newest first.
    stamp_ms: i64 = 0,
    action: ?Decision = null,
    why: []const u8 = "",
    leftover: bool = false,

    fn of(arena: Allocator, run: Run, now: i64) Allocator.Error!Row {
        return .{
            .id = run.id,
            .state = run.state,
            .name = run.name,
            .plan = run.plan,
            .step = run.step,
            .branch = if (run.worktree and run.wt_branch.len == 0 and run.cleanup != .deleted)
                try arena.print("ymir/{s}", .{run.id})
            else
                run.wt_branch,
            .worktree = run.wt_path,
            .base = run.wt_base,
            .cleanup = run.cleanup,
            .age_min = age(now, stamp_of(run)),
            .stamp_ms = stamp_of(run),
        };
    }

    fn stamp_of(run: Run) i64 {
        return if (run.state.terminal() and run.ended_ms > 0) run.ended_ms else run.created_ms;
    }

    fn live(row: Row) bool {
        const state = row.state orelse return false;
        return state.live();
    }

    /// Live rows first, then the newest end or start; the id breaks a tie.
    fn newer(_: void, left: Row, right: Row) bool {
        if (left.live() != right.live()) return left.live();
        if (left.stamp_ms != right.stamp_ms) return left.stamp_ms > right.stamp_ms;
        return std.mem.order(u8, left.id, right.id) == .lt;
    }

    fn state_text(row: Row) []const u8 {
        return if (row.state) |state| @tagName(state) else "none";
    }
};

const Checkout = struct { path: []const u8, branch: []const u8 = "" };
const Repo = struct {
    io: Io,
    root: []const u8 = "",
    checkouts: []const Checkout = &.{},
    base: []const u8 = "",

    fn open(arena: Allocator, io: Io, root: []const u8) Allocator.Error!Repo {
        if (root.len == 0) return .{ .io = io };
        const args = &.{ "worktree", "list", "--porcelain", "-z" };
        const raw = (try git(arena, io, root, args)) orelse return .{ .io = io };
        var checkouts: std.ArrayList(Checkout) = .empty;
        var checkout: Checkout = .{ .path = "" };
        var fields = std.mem.splitScalar(u8, raw, 0);
        while (fields.next()) |field| {
            if (std.mem.cutPrefix(u8, field, "worktree ")) |path| {
                checkout = .{ .path = path };
            } else if (std.mem.cutPrefix(u8, field, "branch refs/heads/")) |branch| {
                checkout.branch = branch;
            } else if (field.len == 0 and checkout.path.len != 0) {
                if (checkouts.items.len == WORKTREES_MAX) return .{ .io = io };
                try checkouts.append(arena, checkout);
                checkout.path = "";
            }
        }
        if (checkouts.items.len == 0) return .{ .io = io };
        const main = checkouts.items[0];
        return .{ .io = io, .root = main.path, .base = main.branch, .checkouts = checkouts.items };
    }

    fn facts(repo: Repo, arena: Allocator, row: *Row, now: i64) Allocator.Error!void {
        const physical = try real_path(arena, repo.io, row.worktree);
        row.has_worktree = physical != null;
        if (repo.root.len == 0 or (!row.has_worktree and row.branch.len == 0)) return;
        if (row.base.len == 0 or eql(row.base, "HEAD")) row.base = repo.base;
        row.head = try repo.commit(arena, row.branch);
        row.has_branch = row.head.len != 0;
        var tip = row.head;
        if (physical) |tree| {
            row.dirty = .unknown;
            for (repo.checkouts) |checkout| if (eql(checkout.path, tree)) {
                row.tree_inode = inode_at(repo.io, tree);
                row.dirty = try dirty_of(arena, repo.io, tree);
                const head = try line(arena, repo.io, tree, &.{ "rev-parse", "HEAD^{commit}" });
                if (head.len != 0) tip = head;
                break;
            };
        }
        if (tip.len == 0) return;
        if (row.head.len == 0) row.head = tip;
        if (row.base.len != 0) {
            const base = try arena.print("refs/heads/{s}", .{row.base});
            row.merged = (try git(arena, repo.io, repo.root, &.{
                "merge-base", "--is-ancestor", tip, base,
            })) != null and (eql(tip, row.head) or (try git(arena, repo.io, repo.root, &.{
                "merge-base", "--is-ancestor", row.head, base,
            })) != null);
            const range = try arena.print("{s}..{s}", .{ base, tip });
            const count = try line(arena, repo.io, repo.root, &.{ "rev-list", "--count", range });
            row.ahead = std.fmt.parseInt(u32, count, 10) catch 0;
        }
        row.subject = try line(arena, repo.io, repo.root, &.{ "log", "-1", "--format=%s", tip });
        if (row.state == null) {
            const stamp = try line(arena, repo.io, repo.root, &.{
                "log", "-1", "--format=%ct", tip,
            });
            row.age_min = age(now, (std.fmt.parseInt(i64, stamp, 10) catch 0) *| 1000);
        }
    }

    fn commit(repo: Repo, arena: Allocator, branch: []const u8) Allocator.Error![]const u8 {
        if (branch.len == 0 or eql(branch, "HEAD")) return "";
        const ref = try arena.print("refs/heads/{s}^{{commit}}", .{branch});
        return line(arena, repo.io, repo.root, &.{ "rev-parse", "--verify", "-q", ref });
    }
};

fn age(now: i64, since: i64) i64 {
    return if (since > 0 and now > since) @divTrunc(now - since, 60_000) else 0;
}

fn eql(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn line(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    args: []const []const u8,
) Allocator.Error![]const u8 {
    return std.mem.trimEnd(u8, (try git(arena, io, cwd, args)) orelse "", "\r\n");
}

fn real_path(arena: Allocator, io: Io, path: []const u8) Allocator.Error!?[]const u8 {
    if (!std.fs.path.isAbsolute(path)) return null;
    var dir = Io.Dir.cwd().openDir(io, path, .{}) catch return null;
    defer dir.close(io);
    return dir.realPathFileAlloc(io, ".", arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn dirty_of(arena: Allocator, io: Io, tree: []const u8) Allocator.Error!Dirty {
    const options: Io.Dir.OpenOptions = .{ .follow_symlinks = false };
    var tree_dir = Io.Dir.cwd().openDir(io, tree, options) catch return .unknown;
    defer tree_dir.close(io);
    // No `.git` of its own: git would walk up and report the repository above it.
    const has_git = artifacts.has_git(io, tree_dir, ".git") catch |err| switch (err) {
        error.Canceled => return .unknown,
    };
    if (!has_git) return .unknown;
    const status = (try git(arena, io, tree, &.{
        "--no-optional-locks", "status", "--porcelain", "-z", "--untracked-files=normal",
        "--ignored=matching",
    })) orelse return .unknown;
    var items = std.mem.tokenizeScalar(u8, status, 0);
    var ignored: Dirty = .clean;
    while (items.next()) |item| {
        const path = std.mem.cutPrefix(u8, item, "!! ") orelse return .source;
        if (ignored == .ignored) continue;
        ignored = .ignored;
        // A path in a regenerable folder at the root whose marker file is there too.
        const slash = std.mem.findScalar(u8, path, '/') orelse continue;
        const build = artifacts.regenerable(io, tree_dir, path[0..slash]) catch |err| switch (err) {
            error.Canceled => return .unknown,
        };
        if (build) ignored = .build;
    }
    return ignored;
}

const Runs = struct {
    items: []const Run,
    by_id: std.StringHashMapUnmanaged(u32) = .empty,

    fn index(arena: Allocator, items: []const Run) Allocator.Error!Runs {
        var runs: Runs = .{ .items = items };
        try runs.by_id.ensureTotalCapacity(arena, @intCast(items.len));
        for (items, 0..) |run, number| runs.by_id.putAssumeCapacity(run.id, @intCast(number));
        return runs;
    }

    fn root(runs: Runs, id: []const u8) ?[]const u8 {
        var here = id;
        for (0..DEPTH_MAX) |_| {
            const number = runs.by_id.get(here) orelse return session_id(here);
            here = runs.items[number].parent;
        }
        return null;
    }

    fn commands(runs: Runs, caller: Caller, id: []const u8) bool {
        var here = id;
        for (0..DEPTH_MAX) |_| {
            const number = runs.by_id.get(here) orelse return caller.role == .main and
                caller.session.len != 0 and eql(caller.session, session_id(here));
            here = runs.items[number].parent;
            if (eql(here, caller.id)) return true;
        }
        return false;
    }
};

/// The most sessions whose bell answer a snapshot keeps: each run has one root session.
const SESSIONS_MAX = subagent_db.ROWS_MAX;
/// The most resolved paths a snapshot keeps: each run's two folders, the caller's, the
/// project root and the host's.
const PATHS_MAX = 2 * subagent_db.ROWS_MAX + 3;

/// What a selection or a delete check looks up for each row, read once per snapshot of
/// the runs: the sessions that hold a live run, each session's bell answer and each
/// resolved folder of the runs and the caller. A row's own worktree is not kept here: a
/// delete changes it.
const Snapshot = struct {
    /// The root sessions of the live runs; null: not built yet.
    live_roots: ?std.StringHashMapUnmanaged(void) = null,
    /// The `ended_session` answer of each session: one bell query per session.
    sessions: std.StringHashMapUnmanaged(bool) = .empty,
    /// The real path of each folder (`real_path`); null: it does not resolve.
    paths: std.StringHashMapUnmanaged(?[]const u8) = .empty,

    fn roots(
        snapshot: *Snapshot,
        arena: Allocator,
        runs: Runs,
    ) Allocator.Error!*const std.StringHashMapUnmanaged(void) {
        if (snapshot.live_roots == null) {
            var live: std.StringHashMapUnmanaged(void) = .empty;
            for (runs.items) |run| {
                if (run.state.terminal()) continue;
                try live.put(arena, runs.root(run.id) orelse continue, {});
            }
            snapshot.live_roots = live;
        }
        return &snapshot.live_roots.?;
    }

    fn resolved(
        snapshot: *Snapshot,
        arena: Allocator,
        io: Io,
        path: []const u8,
    ) Allocator.Error!?[]const u8 {
        if (snapshot.paths.get(path)) |known| return known;
        const physical = try real_path(arena, io, path);
        if (snapshot.paths.count() < PATHS_MAX) try snapshot.paths.put(arena, path, physical);
        return physical;
    }
};

fn session_id(address: []const u8) []const u8 {
    return std.mem.cutPrefix(u8, address, "sup:") orelse address;
}

fn named(args: Args, row: Row) bool {
    if (args.id.len == 0 and args.ids.len == 0) return true;
    if (eql(args.id, row.id) or (row.name.len > 0 and eql(args.id, row.name))) return true;
    for (args.ids) |id| {
        if (eql(id, row.id) or (row.name.len > 0 and eql(id, row.name))) return true;
    }
    return false;
}

fn matches(args: Args, row: Row, task: []const u8) bool {
    if (!named(args, row)) return false;
    if (args.state) |wanted| {
        const state = row.state orelse return false;
        const ok = switch (wanted) {
            .live => state.live(),
            .ended => state.terminal(),
            .queued => state == .queued,
            .running => state == .running,
            .sleeping => state == .sleeping,
            .done => state == .done,
            .failed => state == .failed,
            .cancelled => state == .cancelled,
            .died => state == .died,
        };
        if (!ok) return false;
    }
    if (args.plan != 0 and row.plan != args.plan) return false;
    if (args.step != 0 and row.step != args.step) return false;
    if (row.state != null and !matches_age(args, row)) return false;
    if (args.match.len != 0) {
        for ([_][]const u8{ row.id, row.name, task }) |part| {
            if (std.mem.find(u8, part, args.match) != null) return true;
        }
        return false;
    }
    return true;
}

fn matches_git(args: Args, row: Row) bool {
    if (args.merged) |flag| if (row.merged != flag) return false;
    if (args.has_worktree) |flag| if (row.has_worktree != flag) return false;
    if (args.has_branch) |flag| if (row.has_branch != flag) return false;
    return matches_age(args, row);
}

fn matches_age(args: Args, row: Row) bool {
    return @as(f64, @floatFromInt(row.age_min)) >= args.older_than;
}

pub const Error = subagent_db.Error || codec.EncodeError;

fn ended_session(
    arena: Allocator,
    db: subagent_db.Db,
    runs: Runs,
    snapshot: *Snapshot,
    session: []const u8,
) Error!bool {
    if (session.len == 0) return false;
    if (snapshot.sessions.get(session)) |ended| return ended;
    const roots = try snapshot.roots(arena, runs);
    const ended = if (roots.contains(session)) false else ended: {
        // A registered orchestrator bell holds the session. The host prunes it, not a read.
        var live = try db.prepare("SELECT 1 FROM bell WHERE who='sup:'||?1 LIMIT 1");
        defer live.finalize();
        try live.bind_text(1, session);
        break :ended !try live.step();
    };
    if (snapshot.sessions.count() < SESSIONS_MAX) try snapshot.sessions.put(arena, session, ended);
    return ended;
}

fn orphan_rows(
    arena: Allocator,
    repo: Repo,
    runs: Runs,
    args: Args,
    now: i64,
    rows: *std.ArrayList(Row),
) Error!void {
    if (repo.root.len == 0) return;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (repo.checkouts[1..]) |checkout| {
        const id = if (std.mem.startsWith(u8, checkout.branch, "ymir/yw_"))
            checkout.branch["ymir/".len..]
        else
            std.fs.path.basename(checkout.path);
        if (!std.mem.startsWith(u8, id, "yw_") or runs.by_id.contains(id)) continue;
        try seen.put(arena, id, {});
        var row: Row = .{
            .id = id,
            .worktree = checkout.path,
            .branch = checkout.branch,
            .orphan = .worktree,
            .leftover = args.leftovers,
        };
        if (!matches(args, row, "")) continue;
        try repo.facts(arena, &row, now);
        if (matches_git(args, row)) try rows.append(arena, row);
    }
    const refs = (try git(arena, repo.io, repo.root, &.{
        "for-each-ref", "--format=%(refname:short)", "refs/heads/ymir/yw_*",
    })) orelse return;
    var branches = std.mem.tokenizeAny(u8, refs, "\r\n");
    while (branches.next()) |branch| {
        const id = std.mem.cutPrefix(u8, branch, "ymir/yw_") orelse continue;
        const run_id = branch["ymir/".len..];
        if (id.len == 0 or seen.contains(run_id) or runs.by_id.contains(run_id)) continue;
        var row: Row = .{
            .id = run_id,
            .branch = branch,
            .orphan = .branch,
            .leftover = args.leftovers,
        };
        if (!matches(args, row, "")) continue;
        try repo.facts(arena, &row, now);
        if (matches_git(args, row)) try rows.append(arena, row);
    }
}

fn refusal(
    arena: Allocator,
    repo: Repo,
    runs: Runs,
    snapshot: *Snapshot,
    caller: Caller,
    row: Row,
    discard: bool,
) Error![]const u8 {
    // The row's own worktree is resolved now, once: a delete changes it.
    const own = if (row.has_worktree) try real_path(arena, repo.io, row.worktree) else null;
    if (row.state) |state| {
        if (state.live()) return arena.print("it is {t}: only ended runs are deleted", .{state});
        if (eql(row.id, caller.id)) return "it is you";
        if (!row.leftover and !runs.commands(caller, row.id)) {
            return "outside your tree: only its parent or the orchestrator of its tree deletes it";
        }
    } else if (caller.role != .main) return "an orphan has no run: only a main session deletes it";
    if (row.has_worktree) {
        const tree = own orelse return "its worktree path does not resolve";
        if (repo.root.len == 0 or eql(tree, repo.root)) return "its worktree is a main checkout";
        if (try inside(arena, repo.io, snapshot, caller.cwd, tree)) {
            return "your own folder is in its worktree";
        }
        for (runs.items) |run| {
            if (run.state.terminal() or eql(row.id, run.id)) continue;
            if (try inside(arena, repo.io, snapshot, run.cwd, tree) or
                try inside(arena, repo.io, snapshot, run.wt_path, tree)) return arena.print(
                "its worktree is in use by {s}, which still runs",
                .{run.id},
            );
        }
        if (row.dirty == .unknown) return "git status of its worktree failed";
        if (row.dirty == .source and !discard) return arena.print(
            "its worktree has uncommitted or untracked source (head {s}); discard=true removes it",
            .{row.head},
        );
    }
    if (row.has_branch) {
        if (eql(row.branch, row.base)) return "its branch is the base branch";
        for (repo.checkouts) |checkout| {
            if (!eql(checkout.branch, row.branch)) continue;
            if (!row.has_worktree or !eql(checkout.path, own orelse "")) {
                return arena.print("its branch is checked out in {s}", .{checkout.path});
            }
        }
    }
    if ((row.has_branch or row.has_worktree) and !row.merged and !discard) return arena.print(
        "{s} has {d} commits not in {s} (head {s}); discard=true deletes it",
        .{
            if (row.has_branch) row.branch else "its worktree",
            row.ahead,
            if (row.base.len == 0) "its base (unknown)" else row.base,
            row.head,
        },
    );
    return "";
}

fn inside(
    arena: Allocator,
    io: Io,
    snapshot: *Snapshot,
    path: []const u8,
    tree: []const u8,
) Allocator.Error!bool {
    const resolved = (try snapshot.resolved(arena, io, path)) orelse return false;
    return paths.is_inside(.native, resolved, tree);
}

pub const Context = struct {
    db: subagent_db.Db,
    io: Io,
    caller: Caller,
    root: []const u8,
    now: i64,
};

const Selection = union(enum) { rows: []Row, refused: Result };

pub fn inspect(arena: Allocator, context: Context, action: Action, args: Args) Error!Result {
    var snapshot: Snapshot = .{};
    return switch (try select(arena, context, action, args, &snapshot)) {
        .refused => |result| result,
        .rows => |rows| try output(arena, action, args, rows, false),
    };
}

fn select(
    arena: Allocator,
    context: Context,
    action: Action,
    args: Args,
    snapshot: *Snapshot,
) Error!Selection {
    const caller = context.caller;
    if (args.leftovers and caller.role != .main) return .{ .refused = .{
        .text = try arena.print(
            "subagent {t}: leftovers is a main session's: " ++
                "a subagent sees only its own session tree",
            .{action},
        ),
        .failed = true,
    } };
    if (args.ids.len > IDS_MAX) return .{ .refused = .{
        .text = "ids is a list of run ids",
        .failed = true,
    } };
    if (action == .delete and !args.narrowed()) return .{ .refused = .{
        .text = "subagent delete: delete needs ids or a filter (state, match, plan, step, " ++
            "merged, has_worktree, has_branch, older_than, orphans, leftovers)",
        .failed = true,
    } };
    const runs = try Runs.index(arena, try subagent_db.run_load_all(context.db, arena));
    // `run_load_all` stops one past `RUNS_ALL_MAX`. A partial check cannot classify orphans or
    // approve a preview.
    if (runs.items.len > subagent_db.RUNS_ALL_MAX) return .{ .refused = .{
        .text = "subagent: the subagent list is too large to inspect",
        .failed = true,
    } };
    const root = if (context.root.len != 0) context.root else caller.cwd;
    const repo = try Repo.open(arena, context.io, root);
    var rows: std.ArrayList(Row) = .empty;
    if (args.orphans or args.leftovers or action == .orphans) {
        try orphan_rows(arena, repo, runs, args, context.now, &rows);
    }
    const own = runs.root(caller.id) orelse return .{ .rows = &.{} };
    for (runs.items) |run| {
        if (args.leftovers) {
            const session = runs.root(run.id) orelse continue;
            if (eql(own, session)) continue;
        } else if (args.tree == .me) {
            if (!runs.commands(caller, run.id)) continue;
        } else if (!eql(runs.root(run.id) orelse continue, own)) continue;
        var row = try Row.of(arena, run, context.now);
        if (args.leftovers) {
            row.leftover = true;
            row.name = "";
            row.plan = 0;
            row.step = 0;
        }
        if (!matches(args, row, if (row.leftover) "" else run.task)) continue;
        if (row.leftover and
            !try ended_session(arena, context.db, runs, snapshot, runs.root(run.id).?))
        {
            if (action == .delete and (args.id.len > 0 or args.ids.len > 0)) {
                row.branch = "";
                row.worktree = "";
                row.action = .refused;
                row.why = "its session is live: only runs of ended sessions are leftovers";
                try rows.append(arena, row);
            }
            continue;
        }
        try repo.facts(arena, &row, context.now);
        if (row.leftover and !row.has_branch and !row.has_worktree) continue;
        if (run.state.terminal() and run.cleanup != .deleted and
            ((row.worktree.len > 0 and !row.has_worktree) or
                (row.branch.len > 0 and !eql(row.branch, "HEAD") and !row.has_branch)))
            row.orphan = .row;
        if ((args.orphans or action == .orphans) and row.orphan == null) continue;
        if (matches_git(args, row)) try rows.append(arena, row);
    }
    if (action == .delete) {
        var write: usize = 0;
        for (rows.items) |row| {
            var candidate = row;
            if (row.action == null) {
                if (!row.has_worktree and !row.has_branch and row.orphan != .row) continue;
                candidate.why = try refusal(
                    arena,
                    repo,
                    runs,
                    snapshot,
                    caller,
                    row,
                    args.discard,
                );
                candidate.action = if (candidate.why.len == 0) .delete else .refused;
            }
            rows.items[write] = candidate;
            write += 1;
        }
        rows.shrinkRetainingCapacity(write);
    }
    return .{ .rows = rows.items };
}

pub const BUSY = "another delete is at work; retry in a moment";
pub const DB_FAILED = "the delete could not look at the runs " ++
    "(the subagents' database does not open)";
pub const ENCODE_FAILED = "the delete's answer could not be written";
const CLEANUP_BUSY = "a cleanup check is at work on it; retry in a moment";

/// The host owns this job until its pool token comes back. Only the pool reads its own DB.
pub const Job = struct {
    memory: std.heap.ArenaAllocator,
    io: Io,
    root: []const u8,
    sender: []const u8,
    call: i64,
    request: Delete,
    now: i64,
    selection: Selection = .{ .refused = .{ .text = DB_FAILED, .failed = true } },

    pub fn collect(context: *anyopaque) void {
        const job: *Job = @ptrCast(@alignCast(context));
        job.read() catch |err| std.log.warn("subagents: delete selection failed: {t}", .{err});
    }

    fn read(job: *Job) !void {
        const arena = job.memory.allocator();
        const path = try paths.project_file(arena, .native, job.root, .project_db);
        var diagnostics: store.Refusal = .{};
        var db = try store.open(.project, try arena.dupeSentinel(u8, path, 0), .read_only, &diagnostics);
        defer db.close();
        const runs = try Runs.index(arena, try subagent_db.run_load_all(db, arena));
        if (runs.items.len > subagent_db.RUNS_ALL_MAX) {
            job.selection = .{ .refused = .{
                .text = "subagent: the subagent list is too large to inspect",
                .failed = true,
            } };
            return;
        }
        const caller = caller_of(runs, job.sender, job.request.cwd) orelse {
            job.selection = .{
                .refused = .{ .text = "subagent delete: no such caller", .failed = true },
            };
            return;
        };
        var snapshot: Snapshot = .{};
        job.selection = try select(arena, .{
            .db = db,
            .io = job.io,
            .caller = caller,
            .root = job.root,
            .now = job.now,
        }, .delete, job.request.args, &snapshot);
    }

    pub fn finish(job: *Job, scheduler: *Scheduler, cleaner: *const Cleaner) Result {
        return job.apply(scheduler, cleaner) catch |err| {
            std.log.warn("subagents: delete answer failed: {t}", .{err});
            return .{ .text = ENCODE_FAILED, .failed = true };
        };
    }

    fn apply(job: *Job, scheduler: *Scheduler, cleaner: *const Cleaner) Error!Result {
        const rows = switch (job.selection) {
            .refused => |result| return result,
            .rows => |rows| rows,
        };
        const arena = job.memory.allocator();
        const now = scheduler.clock.wall_ms();
        const args = job.request.args;
        const runs = try Runs.index(arena, try subagent_db.run_load_all(scheduler.db, arena));
        if (runs.items.len > subagent_db.RUNS_ALL_MAX) {
            return .{ .text = DB_FAILED, .failed = true };
        }
        const caller = caller_of(runs, job.sender, job.request.cwd) orelse
            return .{ .text = "subagent delete: no such caller", .failed = true };
        if (args.leftovers and caller.role != .main) return .{
            .text = "subagent delete: leftovers is a main session's: " ++
                "a subagent sees only its own session tree",
            .failed = true,
        };
        const check: Context = .{
            .db = scheduler.db,
            .io = job.io,
            .caller = caller,
            .root = job.root,
            .now = now,
        };
        const repo = try Repo.open(arena, job.io, job.root);
        const host_cwd = Io.Dir.cwd().realPathFileAlloc(job.io, ".", arena) catch "";
        if (host_cwd.len == 0) return .{ .text = DB_FAILED, .failed = true };
        var count: u32 = 0;
        var snapshot: Snapshot = .{};
        for (rows) |*row| {
            if (row.action != .delete) continue;
            row.why = try recheck(
                arena,
                check,
                cleaner,
                scheduler,
                repo,
                runs,
                &snapshot,
                row.*,
                host_cwd,
                args.discard,
            );
            if (row.why.len == 0) count += 1 else row.action = .refused;
        }
        const stopped = if (args.expect) |expected| count != expected else false;
        if (args.dry or stopped) return output(arena, .delete, args, rows, false);
        // The removals look at the folders again, once.
        snapshot = .{};
        for (rows) |*row| {
            if (row.action != .delete) continue;
            // Another row can share this tree or branch. Reopen the registry before each removal.
            const current = try Repo.open(arena, job.io, job.root);
            row.why = try recheck(
                arena,
                check,
                cleaner,
                scheduler,
                current,
                runs,
                &snapshot,
                row.*,
                host_cwd,
                args.discard,
            );
            if (row.why.len != 0) {
                row.action = .refused;
                continue;
            }
            try remove_row(arena, scheduler, current, runs, caller, row, now);
        }
        return output(arena, .delete, args, rows, true);
    }
};

fn caller_of(runs: Runs, sender: []const u8, cwd: []const u8) ?Caller {
    if (std.mem.cutPrefix(u8, sender, "sup:")) |session| {
        if (session.len == 0) return null;
        return .{ .id = sender, .session = session, .cwd = cwd };
    }
    const run = runs.items[runs.by_id.get(sender) orelse return null];
    const session = runs.root(sender) orelse return null;
    return .{
        .id = sender,
        .session = session,
        .cwd = if (cwd.len != 0) cwd else run.cwd,
        .role = run.role,
    };
}

fn inode_at(io: Io, path: []const u8) ?Io.File.INode {
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return if (stat.kind == .directory) stat.inode else null;
}

fn recheck(
    arena: Allocator,
    context: Context,
    cleaner: *const Cleaner,
    scheduler: *const Scheduler,
    repo: Repo,
    runs: Runs,
    snapshot: *Snapshot,
    row: Row,
    host_cwd: []const u8,
    discard: bool,
) Error![]const u8 {
    if (row.state != null) {
        if (scheduler.actor.find(row.id)) |index| {
            const run: *const Run = &scheduler.actor.entries.items[index].run;
            if (!run.state.terminal()) return arena.print("it is {t}: only ended runs are deleted", .{run.state});
            if (cleaner.reserves(index)) return CLEANUP_BUSY;
        }
        const number = runs.by_id.get(row.id) orelse return "the run no longer exists";
        const run = runs.items[number];
        if (!run.state.terminal()) return arena.print("it is {t}: only ended runs are deleted", .{run.state});
        const session = runs.root(run.id) orelse "";
        if (row.leftover and !try ended_session(arena, context.db, runs, snapshot, session)) {
            return "its session is live: only runs of ended sessions are leftovers";
        }
        const current = try Row.of(arena, run, context.now);
        if (!eql(current.worktree, row.worktree) or !eql(current.branch, row.branch)) {
            return "its worktree or branch changed during the delete check";
        }
    } else if (runs.by_id.contains(row.id)) {
        return "its worktree or branch changed during the delete check";
    }
    if (repo.root.len == 0 and (row.has_branch or row.has_worktree or row.orphan != null)) {
        return "its worktree registry could not be read";
    }
    const tree = try real_path(arena, repo.io, row.worktree) orelse "";
    if (cleaner.reserves_artifacts(tree, if (row.has_branch) row.branch else "")) {
        return CLEANUP_BUSY;
    }
    for (scheduler.actor.entries.items) |*entry| {
        const run = &entry.run;
        if (!run.state.live() or eql(run.id, row.id)) continue;
        // The actor may have a new owner whose row is not saved yet.
        if (tree.len != 0 and (try inside(arena, repo.io, snapshot, run.cwd, tree) or
            try inside(arena, repo.io, snapshot, run.wt_path, tree)))
        {
            return arena.print("its worktree is in use by {s}, which still runs", .{run.id});
        }
        if (row.has_branch and eql(run.wt_branch, row.branch)) {
            return "its worktree or branch changed during the delete check";
        }
    }
    if (tree.len != 0) {
        if (try inside(arena, repo.io, snapshot, context.caller.cwd, tree)) {
            return "your own folder is in its worktree";
        }
        if (runs.by_id.get(context.caller.id)) |number| {
            const run = runs.items[number];
            if (try inside(arena, repo.io, snapshot, run.cwd, tree) or
                try inside(arena, repo.io, snapshot, run.wt_path, tree))
            {
                return "your own folder is in its worktree";
            }
        }
        if (try inside(arena, repo.io, snapshot, context.root, tree) or
            try inside(arena, repo.io, snapshot, host_cwd, tree))
            return "the running Ymir's folder is in its worktree";
        // Git must still register this path on the branch we selected. Do not adopt a replacement.
        for (repo.checkouts) |checkout| {
            if (!eql(checkout.path, tree)) continue;
            const branch = if (eql(row.branch, "HEAD")) "" else row.branch;
            if (!eql(checkout.branch, branch)) return "its worktree or branch changed during the delete check";
            break;
        } else return "its worktree changed during the delete check";
    } else if (row.worktree.len != 0 and !absent(repo.io, row.worktree)) {
        return "its worktree path does not resolve";
    }
    var current = row;
    current.has_branch = false;
    current.head = "";
    current.dirty = null;
    current.tree_inode = null;
    try repo.facts(arena, &current, context.now);
    if (row.has_worktree) {
        if (!current.has_worktree or row.tree_inode == null or current.tree_inode != row.tree_inode) {
            return "its worktree changed during the delete check";
        }
    } else if (current.has_worktree) return "its worktree changed during the delete check";
    if (row.has_branch and row.has_branch == current.has_branch and !eql(row.head, current.head)) {
        return branch_moved(arena, row, "");
    }
    if (row.has_branch != current.has_branch or row.dirty != current.dirty or
        (row.has_worktree and !eql(row.head, current.head)))
    {
        return "its worktree or branch changed during the delete check";
    }
    return refusal(arena, repo, runs, snapshot, context.caller, current, discard);
}

fn remove_row(
    arena: Allocator,
    scheduler: *Scheduler,
    repo: Repo,
    runs: Runs,
    caller: Caller,
    row: *Row,
    now: i64,
) Error!void {
    var note: []const u8 = "";
    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    var git_mem: [64 * 1024]u8 = undefined;
    var prepared: ?branch_ledger.PreparedBundle = null;
    if (row.has_branch) {
        const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, repo.root, row.id) orelse "";
        const base_ref = if (row.base.len != 0) row.base else repo.base;
        var diagnostics: branch_ledger.BundleDiagnostics = .{};
        prepared = branch_ledger.prepare_bundle(
            repo.io,
            &git_mem,
            repo.root,
            row.branch,
            bundle_path,
            .{ .base = base_ref, .diagnostics = &diagnostics },
        ) catch |err| {
            var text_buf: [256]u8 = undefined;
            row.action = .refused;
            row.why = try arena.dupe(u8, branch_ledger.bundle_refusal_text(
                &text_buf,
                err,
                diagnostics.unmerged_commits,
            ));
            return;
        };
    }
    if (row.has_worktree) {
        const argv: []const []const u8 = if (row.dirty == .source)
            &.{ "worktree", "remove", "--force", "--", row.worktree }
        else
            &.{ "worktree", "remove", "--", row.worktree };
        const removed = (try git(arena, repo.io, repo.root, argv)) != null;
        if (!removed or !absent(repo.io, row.worktree)) {
            if (prepared) |p| {
                if (p.outcome == .written) branch_ledger.delete_file_quiet(repo.io, p.path);
            }
            row.action = .refused;
            row.why = try arena.print("git could not remove the worktree {s}", .{row.worktree});
            return;
        }
        _ = created_paths.mark_removed(
            scheduler.db,
            row.id,
            .worktree,
            row.worktree,
            now,
        ) catch |err| {
            std.log.warn("subagents: created_paths worktree removal for {s} failed: {t}", .{
                row.id,
                err,
            });
        };
        note = try arena.print("worktree {s} removed; ", .{row.worktree});
    }
    if (row.has_branch) {
        const after = try Repo.open(arena, repo.io, repo.root);
        const unused = for (after.checkouts) |tree| {
            if (eql(tree.branch, row.branch)) break false;
        } else after.root.len != 0;
        const p = prepared.?;
        const deleted = unused and blk: {
            branch_ledger.delete_ref_prepared(
                repo.io,
                &git_mem,
                repo.root,
                row.branch,
                row.head,
                p,
            ) catch break :blk false;
            break :blk true;
        };
        if (!deleted) {
            if (p.outcome == .written) branch_ledger.delete_file_quiet(repo.io, p.path);
            // Record a failed compare-and-delete even without a worktree removal.
            // If the guard skipped Git, record only a removal that already happened.
            if (row.state != null and (unused or note.len != 0)) {
                try mark(arena, scheduler, runs, caller.id, row.*, note, false, now);
            }
            row.action = .refused;
            row.why = try branch_moved(arena, row.*, note);
            return;
        }
        if (p.outcome == .written) {
            _ = branch_ledger.set_bundle(scheduler.db, row.id, p.path) catch |err| {
                std.log.warn("subagents: housekeeping bundle update for {s} failed: {t}", .{
                    row.id,
                    err,
                });
            };
            created_paths.record(scheduler.db, row.id, .bundle, p.path, now) catch |err| {
                std.log.warn("subagents: created_paths bundle for {s} failed: {t}", .{
                    row.id,
                    err,
                });
            };
        }
        _ = created_paths.mark_removed(scheduler.db, row.id, .branch, row.branch, now) catch |err| {
            std.log.warn("subagents: created_paths branch removal for {s} failed: {t}", .{
                row.id,
                err,
            });
        };
        note = try arena.print("{s}branch {s} deleted at {s}; ", .{ note, row.branch, row.head });
    }
    if (row.state != null) try mark(arena, scheduler, runs, caller.id, row.*, note, true, now);
    row.why = std.mem.trimEnd(u8, note, "; ");
    row.action = .deleted;
}

fn absent(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err|
        return err == error.FileNotFound;
    return false;
}

fn branch_moved(arena: Allocator, row: Row, note: []const u8) Allocator.Error![]const u8 {
    return arena.print("{s}the branch {s} could not be deleted (it moved from {s}?)", .{
        note, row.branch, row.head,
    });
}

fn mark(
    arena: Allocator,
    scheduler: *Scheduler,
    runs: Runs,
    sender: []const u8,
    row: Row,
    note: []const u8,
    branch_gone: bool,
    now: i64,
) Error!void {
    const trimmed = std.mem.trimEnd(u8, note, "; ");
    const what = if (trimmed.len == 0) "its worktree and branch were already gone" else trimmed;
    const why = try arena.print("deleted by {s}: {s}", .{ sender, what });
    if (scheduler.actor.find(row.id)) |index| {
        const run = scheduler.actor.get(index);
        try mark_run(scheduler.gpa, run, why, branch_gone);
        scheduler.persist(index) catch |err| std.log.warn(
            "subagents: delete row save failed: {t}",
            .{err},
        );
    } else if (runs.by_id.get(row.id)) |number| {
        var run = runs.items[number];
        try mark_run(arena, &run, why, branch_gone);
        try subagent_db.run_put(scheduler.db, arena, &run, runs.root(row.id) orelse "", null);
    }
    try subagent_db.event_add(scheduler.db, now, row.id, .cleanup, why);
}

fn mark_run(gpa: Allocator, run: *Run, why: []const u8, branch_gone: bool) Allocator.Error!void {
    std.debug.assert(run.state.terminal());
    try run.set(gpa, "cleanup_why", why);
    try run.set(gpa, "wt_path", "");
    if (branch_gone) try run.set(gpa, "wt_branch", "");
    run.cleanup = .deleted;
}

const Item = struct {
    id: []const u8,
    state: []const u8,
    name: []const u8,
    orphan: ?Orphan,
    plan: ?i64,
    step: ?u32,
    branch: []const u8,
    has_branch: bool,
    merged: bool,
    ahead: u32,
    head: []const u8,
    worktree: []const u8,
    has_worktree: bool,
    dirty: ?Dirty,
    cleanup: []const u8,
    age_min: i64,
    subject: []const u8,
    action: ?Decision,
    why: []const u8,
    pub const omit_empty = .{
        "name",    "orphan", "plan", "step", "branch", "head", "worktree", "dirty", "cleanup",
        "subject", "action", "why",
    };
};

const Leftover = struct {
    id: []const u8,
    state: []const u8,
    branch: []const u8,
    worktree: []const u8,
    has_worktree: bool,
    merged: bool,
    dirty: ?Dirty,
    age_min: i64,
    action: ?Decision,
    why: []const u8,
    pub const omit_empty = .{ "branch", "worktree", "dirty", "action", "why" };
};

fn encode_row(writer: *Io.Writer, row: Row) codec.EncodeError!void {
    if (row.leftover) return codec.encode(writer, Leftover{
        .id = row.id,
        .state = row.state_text(),
        .branch = row.branch,
        .worktree = row.worktree,
        .has_worktree = row.has_worktree,
        .merged = row.merged,
        .dirty = row.dirty,
        .age_min = row.age_min,
        .action = row.action,
        .why = row.why,
    });
    return codec.encode(writer, Item{
        .id = row.id,
        .state = row.state_text(),
        .name = row.name,
        .orphan = row.orphan,
        .plan = if (row.plan == 0) null else row.plan,
        .step = if (row.step == 0) null else row.step,
        .branch = row.branch,
        .has_branch = row.has_branch,
        .merged = row.merged,
        .ahead = row.ahead,
        .head = row.head,
        .worktree = row.worktree,
        .has_worktree = row.has_worktree,
        .dirty = row.dirty,
        .cleanup = row.cleanup.text(),
        .age_min = row.age_min,
        .subject = row.subject,
        .action = row.action,
        .why = row.why,
    });
}

fn output(arena: Allocator, action: Action, args: Args, rows: []const Row, applied: bool) Error!Result {
    var json: Io.Writer.Allocating = .init(arena);
    var text: Io.Writer.Allocating = .init(arena);
    try json.writer.writeAll("{\"runs\":[");
    var shown: u32 = 0;
    var stopped = false;
    if (action == .delete) {
        var count: u32 = 0;
        const counted: Decision = if (applied) .deleted else .delete;
        for (rows) |row| if (row.action == counted) {
            count += 1;
        };
        stopped = !applied and if (args.expect) |expected| expected != count else false;
        if (applied) {
            try text.writer.print("{d} deleted.\n", .{count});
        } else if (stopped) {
            try text.writer.print("expect={d}, but {d} would go: nothing deleted.\n", .{
                args.expect.?, count,
            });
        } else try text.writer.print("dry run: {d} would go.\n", .{count});
    }
    if (rows.len == 0) {
        const empty = if (action == .delete) "Nothing to delete." else "No subagents match.";
        try text.writer.writeAll(empty);
    }
    // A delete lists every row it judged; a list shows one page, live and newest first.
    const paged = action != .delete;
    const ordered: []const Row = if (paged) sorted: {
        const copy = try arena.dupe(Row, rows);
        std.mem.sort(Row, copy, {}, Row.newer);
        break :sorted copy;
    } else rows;
    const start: usize = if (paged) @min(args.offset, ordered.len) else 0;
    const page_max: usize = if (args.limit) |lim|
        @min(@max(lim, 1), ROWS_LIMIT_MAX)
    else
        ROWS_PAGE_MAX;
    for (ordered[start..], 0..) |row, number| {
        if (paged and shown == page_max) break;
        if (!paged) {
            if (number != 0) try text.writer.writeByte('\n');
            try write_row(&text.writer, row);
        }
        if (shown == number) {
            var memory: [ITEMS_BYTES_MAX]u8 = undefined;
            var encoded: Io.Writer = .fixed(&memory);
            encode_row(&encoded, row) catch |err| switch (err) {
                error.WriteFailed => if (paged) break else continue,
                else => return err,
            };
            const array_len = json.written().len - "{\"runs\":".len;
            if (array_len + encoded.buffered().len + 2 > ITEMS_BYTES_MAX) {
                if (paged) break else continue;
            }
            if (shown != 0) try json.writer.writeByte(',');
            try json.writer.writeAll(encoded.buffered());
            if (paged) {
                if (shown != 0) try text.writer.writeByte('\n');
                try write_row(&text.writer, row);
            }
            shown += 1;
        }
    }
    if (!paged and shown < rows.len) try text.writer.print(
        "\n(the runs data holds the first {d} of {d} rows)",
        .{ shown, rows.len },
    );
    if (paged and shown == 0 and ordered.len != 0) try text.writer.print(
        "offset {d} is past the {d} matching rows.",
        .{ args.offset, ordered.len },
    );
    const end = start + shown;
    if (paged and shown != 0 and (start != 0 or end < ordered.len)) {
        try text.writer.print("\n(rows {d}-{d} of {d}, live first, then newest", .{
            start + 1, end, ordered.len,
        });
        if (end < ordered.len) try text.writer.print(
            "; {d} more: subagent.list{{offset={d}}} lists them",
            .{ ordered.len - end, end },
        );
        try text.writer.writeByte(')');
    }
    try json.writer.writeAll("]}");
    return .{ .text = text.written(), .details_json = json.written(), .failed = stopped };
}

fn write_row(writer: *Io.Writer, row: Row) Io.Writer.Error!void {
    try writer.writeAll(row.id);
    if (!row.leftover and row.name.len != 0) try writer.print(" ({s})", .{row.name});
    try writer.print(" · {s}", .{row.state_text()});
    if (!row.leftover) {
        if (row.orphan) |orphan| try writer.print(" · orphan {t}", .{orphan});
        if (row.plan != 0) try writer.print(" · P{d}/{d}", .{ row.plan, row.step });
    }
    if (row.has_branch or (row.leftover and row.branch.len > 0)) {
        const merge = if (row.merged) "merged" else "unmerged";
        try writer.print(" · branch {s} {s}", .{ row.branch, merge });
        if (!row.leftover) try writer.print(" (ahead {d} of {s})", .{ row.ahead, row.base });
    }
    if (row.has_worktree) try writer.print(" · worktree {s} [{t}]", .{
        row.worktree, row.dirty orelse .unknown,
    });
    if (!row.leftover) {
        const head = row.head[0..@min(12, row.head.len)];
        if (head.len != 0) try writer.print(" · head {s}", .{head});
        if (row.cleanup != .none) try writer.print(" · cleanup {t}", .{row.cleanup});
    }
    try writer.print(" · {d} min", .{row.age_min});
    if (!row.leftover and row.subject.len != 0) {
        try writer.writeAll(" · ");
        try std.json.Stringify.value(row.subject, .{}, writer);
    }
    if (row.action) |action| {
        try writer.print(" → {t}", .{action});
        if (row.why.len != 0) try writer.print(": {s}", .{row.why});
    }
}

const testing = std.testing;

test "subagents housekeeping: the leftover rows of one ended session read its bell once" {
    var t = try subagent_db.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Six ended runs of session s1 and one live run of session s2: rows of other sessions.
    const ended_count = 6;
    for (0..ended_count + 1) |number| {
        var run: Run = .{ .state = if (number < ended_count) .done else .running };
        try run.set(arena, "id", try arena.print("yw_{d}", .{number}));
        try run.set(arena, "parent", if (number < ended_count) "sup:s1" else "sup:s2");
        try subagent_db.run_put(t.db, arena, &run, "", null);
    }
    var snapshot: Snapshot = .{};
    const selection = try select(arena, .{
        .db = t.db,
        .io = testing.io,
        .caller = .{ .id = "sup:s0", .session = "s0", .cwd = "" },
        .root = "",
        .now = 1_000,
    }, .find, .{ .leftovers = true }, &snapshot);
    // No row has a branch or a worktree: none is shown.
    try testing.expectEqual(0, selection.rows.len);
    // One answer per session, not one per row: s1 from its bell, s2 from the live runs.
    try testing.expectEqual(2, snapshot.sessions.count());
    try testing.expectEqual(true, snapshot.sessions.get("s1"));
    try testing.expectEqual(false, snapshot.sessions.get("s2"));
}

// no reference test: src/subagent_host/housekeep.odin:287 at a0301b53d runs git status in the
// tree without a `.git` check, and git grep -n "housekeep_dirty" a0301b53d -- src finds no
// test. Lesson 159: the check is better behavior (as in cleanup_artifacts.tree_work).
test "subagents housekeeping: a folder without .git is unknown; git does not read the parent" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try artifacts.test_build_repo(io, try arena.alloc(u8, 4 * 64 * 1024), root);
    // A clean repository above an empty folder: git there would say "clean".
    try tmp.dir.createDirPath(io, "yw_plain");
    const plain = try arena.print("{s}/yw_plain", .{root});
    try testing.expectEqual(Dirty.unknown, try dirty_of(arena, io, plain));
    try testing.expectEqual(Dirty.clean, try dirty_of(arena, io, root));
}

// no reference test: Odin runs_all in src/subagent_data/db.odin has no ROWS_MAX cap;
// searched src/subagent_host/housekeep_test.odin for 1024/cap/limit/large and found none.
test "subagents housekeeping: live inspect works past the run_load row cap" {
    var t = try subagent_db.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ended_count = subagent_db.ROWS_MAX + 5;
    for (0..ended_count) |number| {
        var run: Run = .{ .state = .done, .created_ms = @intCast(number + 1) };
        try run.set(arena, "id", try arena.print("yw_{d:0>4}", .{number}));
        try run.set(arena, "parent", "sup:s0");
        try subagent_db.run_put(t.db, arena, &run, "s0", null);
    }
    // Live runs created after the cap: direct child, grandchild of an ended run, and another tree.
    var live_direct: Run = .{ .state = .running, .created_ms = ended_count + 10 };
    try live_direct.set(arena, "id", "yw_live_1");
    try live_direct.set(arena, "parent", "sup:s0");
    try subagent_db.run_put(t.db, arena, &live_direct, "s0", null);

    var live_child: Run = .{ .state = .queued, .created_ms = ended_count + 11 };
    try live_child.set(arena, "id", "yw_live_2");
    try live_child.set(arena, "parent", "yw_0000");
    try subagent_db.run_put(t.db, arena, &live_child, "s0", null);

    var other_live: Run = .{ .state = .running, .created_ms = ended_count + 12 };
    try other_live.set(arena, "id", "yw_other");
    try other_live.set(arena, "parent", "sup:s1");
    try subagent_db.run_put(t.db, arena, &other_live, "s1", null);

    const result = try inspect(arena, .{
        .db = t.db,
        .io = testing.io,
        .caller = .{ .id = "sup:s0", .session = "s0", .cwd = "" },
        .root = "",
        .now = 10_000,
    }, .find, .{ .state = .live });
    try testing.expect(!result.failed);
    try testing.expect(std.mem.find(u8, result.text, "yw_live_1") != null);
    try testing.expect(std.mem.find(u8, result.text, "yw_live_2") != null);
    try testing.expect(std.mem.find(u8, result.text, "yw_other") == null);
}

// no reference test: Odin runs_all in src/subagent_data/db.odin has no ROWS_MAX cap;
// searched src/subagent_host/housekeep_test.odin for 1024/cap/limit/large and found none.
test "subagents housekeeping: leftovers and delete preview work past the run_load row cap" {
    var t = try subagent_db.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ended_count = subagent_db.ROWS_MAX + 2;
    for (0..ended_count) |number| {
        var run: Run = .{ .state = .done, .created_ms = @intCast(number + 1) };
        try run.set(arena, "id", try arena.print("yw_{d:0>4}", .{number}));
        try run.set(arena, "parent", if (number == ended_count - 1) "sup:s1" else "sup:s0");
        try subagent_db.run_put(t.db, arena, &run, "", null);
    }
    var snapshot: Snapshot = .{};
    const leftovers = try select(arena, .{
        .db = t.db,
        .io = testing.io,
        .caller = .{ .id = "sup:s0", .session = "s0", .cwd = "" },
        .root = "",
        .now = 10_000,
    }, .find, .{ .leftovers = true }, &snapshot);
    switch (leftovers) {
        .rows => |rows| try testing.expectEqual(0, rows.len),
        .refused => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(true, snapshot.sessions.get("s1"));

    var delete_snapshot: Snapshot = .{};
    const preview = try select(arena, .{
        .db = t.db,
        .io = testing.io,
        .caller = .{ .id = "sup:s0", .session = "s0", .cwd = "" },
        .root = "",
        .now = 10_000,
    }, .delete, .{ .state = .ended, .dry = true }, &delete_snapshot);
    switch (preview) {
        .rows => |rows| try testing.expectEqual(0, rows.len),
        .refused => return error.TestUnexpectedResult,
    }
}

test "subagents housekeeping: the list pages live and newest rows first past the row cap" {
    var t = try subagent_db.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // One old live run, many old ended runs of one plan, then two recent ended runs.
    const old_count = 40;
    var live: Run = .{ .state = .running, .created_ms = 1 };
    try live.set(arena, "id", "yw_live");
    try live.set(arena, "parent", "sup:s0");
    try subagent_db.run_put(t.db, arena, &live, "s0", null);
    for (0..old_count) |number| {
        var run: Run = .{
            .state = .cancelled,
            .plan = 931,
            .step = 1,
            .created_ms = @intCast(number + 2),
            .ended_ms = @intCast(number + 100),
        };
        try run.set(arena, "id", try arena.print("yw_old_{d:0>2}", .{number}));
        try run.set(arena, "parent", "sup:s0");
        try subagent_db.run_put(t.db, arena, &run, "s0", null);
    }
    for ([_][]const u8{ "yw_new_a", "yw_new_b" }, 0..) |id, number| {
        var run: Run = .{
            .state = .done,
            .created_ms = @intCast(number + 1000),
            .ended_ms = @intCast(number + 2000),
        };
        try run.set(arena, "id", id);
        try run.set(arena, "parent", "sup:s0");
        try subagent_db.run_put(t.db, arena, &run, "s0", null);
    }
    const context: Context = .{
        .db = t.db,
        .io = testing.io,
        .caller = .{ .id = "sup:s0", .session = "s0", .cwd = "" },
        .root = "",
        .now = 10_000,
    };
    const first = try inspect(arena, context, .find, .{});
    try testing.expect(!first.failed);
    // The live run, then the newest ended runs, in the text and in the rows.
    try testing.expect(std.mem.startsWith(u8, first.text, "yw_live · running"));
    const order = [_][]const u8{ "\nyw_new_b · done", "\nyw_new_a · done", "\nyw_old_39 · " };
    var last: usize = 0;
    for (order) |part| {
        const at = std.mem.find(u8, first.text, part) orelse return error.TestUnexpectedResult;
        try testing.expect(at > last);
        last = at;
    }
    const first_row = "{\"runs\":[{\"id\":\"yw_live\"";
    try testing.expect(std.mem.startsWith(u8, first.details_json, first_row));
    try testing.expect(std.mem.find(u8, first.details_json, "\"id\":\"yw_new_a\"") != null);
    // The text lists only the rows of the page and says what it left out and how to page.
    try testing.expectEqual(ROWS_PAGE_MAX, std.mem.count(u8, first.text, "\n"));
    const note = try arena.print(
        "\n(rows 1-{d} of 43, live first, then newest; {d} more: " ++
            "subagent.list{{offset={d}}} lists them)",
        .{ ROWS_PAGE_MAX, 43 - ROWS_PAGE_MAX, ROWS_PAGE_MAX },
    );
    try testing.expect(std.mem.endsWith(u8, first.text, note));
    const second = try inspect(arena, context, .find, .{ .offset = ROWS_PAGE_MAX });
    try testing.expect(std.mem.find(u8, second.text, "yw_live") == null);
    try testing.expect(std.mem.startsWith(u8, second.text, try arena.print(
        "yw_old_{d:0>2} · cancelled",
        .{old_count - 1 - (ROWS_PAGE_MAX - 3)},
    )));
    const past = try inspect(arena, context, .find, .{ .offset = 50 });
    try testing.expectEqualStrings("offset 50 is past the 43 matching rows.", past.text);
}

test "subagents housekeeping: N5 bundle failure returns bundle refusal text and keeps worktree" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try artifacts.test_build_repo(io, try arena.alloc(u8, 4 * 64 * 1024), root);

    // Block the bundle path with a directory so prepare_bundle fails before worktree removal.
    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, root, "yw_hk_n5").?;
    try Io.Dir.cwd().createDirPath(io, bundle_path);

    const wt_dir = try arena.print("{s}/wt_n5", .{root});
    const add_argv = &.{ "worktree", "add", "-q", "-b", "ymir/yw_hk_n5", wt_dir };
    _ = (try git(arena, io, root, add_argv)) orelse
        return error.TestUnexpectedResult;
    const fpath = try arena.print("{s}/work.txt", .{wt_dir});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = fpath, .data = "work\n" });
    _ = (try git(arena, io, wt_dir, &.{ "add", "work.txt" })) orelse
        return error.TestUnexpectedResult;
    _ = (try git(arena, io, wt_dir, &.{ "commit", "-q", "-m", "work" })) orelse
        return error.TestUnexpectedResult;

    var row: Row = .{
        .id = "yw_hk_n5",
        .branch = "ymir/yw_hk_n5",
        .worktree = wt_dir,
        .base = "HEAD",
        .has_branch = true,
        .has_worktree = true,
    };
    const repo: Repo = .{ .io = io, .root = root, .base = "HEAD" };
    const runs: Runs = .{ .items = &.{} };
    var sched: Scheduler = undefined;
    try remove_row(
        arena,
        &sched,
        repo,
        runs,
        .{ .id = "sup:s0", .session = "s0", .cwd = root },
        &row,
        10_000,
    );
    try testing.expectEqual(@as(?Decision, .refused), row.action);
    try testing.expectEqualStrings(
        "branch delete refused: no git bundle was written",
        row.why,
    );
    // Worktree is still present because bundle failure aborted before removal.
    try testing.expect(!absent(io, wt_dir));
}

test "subagents housekeeping: find decodes legacy pre-rename run rows without BadRow" {
    var t = try subagent_db.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = [_]struct { id: []const u8, state: []const u8, data: []const u8 }{
        .{
            .id = "yw_legacy_ws",
            .state = "done",
            .data = "{\"id\":\"yw_legacy_ws\",\"parent\":\"sup:s0\",\"name\":\"old-worker\"," ++
                "\"state\":\"done\",\"role\":\"worker\",\"agent\":\"worker\"," ++
                "\"thinking\":\"high\",\"thinking_from\":\"worker_start\"," ++
                "\"wait_kind\":\"worker\",\"held\":\"supervisor\"," ++
                "\"long_wait\":\"worker\",\"reason\":\"waiting_worker\"}",
        },
        .{
            .id = "yw_legacy_wk",
            .state = "done",
            .data = "{\"id\":\"yw_legacy_wk\",\"parent\":\"sup:s0\",\"name\":\"old-sup\"," ++
                "\"state\":\"done\",\"role\":\"supervisor\"," ++
                "\"thinking\":\"medium\",\"thinking_from\":\"workers\"}",
        },
    };
    for (rows, 0..) |row, index| {
        var insert = try t.db.prepare(
            "INSERT INTO run (id, parent, name, state, created, ended, data, answer, session)" ++
                " VALUES (?1, 'sup:s0', 'legacy', ?2, ?3, ?3, ?4, '', 's0')",
        );
        defer insert.finalize();
        try insert.bind_text(1, row.id);
        try insert.bind_text(2, row.state);
        try insert.bind_int(3, @intCast(index + 1));
        try insert.bind_text(4, row.data);
        _ = try insert.step();
    }

    const result = try inspect(arena, .{
        .db = t.db,
        .io = testing.io,
        .caller = .{ .id = "sup:s0", .session = "s0", .cwd = "" },
        .root = "",
        .now = 10_000,
    }, .find, .{});
    try testing.expect(!result.failed);
    try testing.expect(std.mem.find(u8, result.text, "yw_legacy_ws") != null);
    try testing.expect(std.mem.find(u8, result.text, "yw_legacy_wk") != null);
}

test "subagents housekeeping: limit clamps safely and composes with offset" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try subagent_db.TestDb.init();
    defer t.deinit();
    for (0..6) |i| {
        var run: Run = .{
            .state = .done,
            .created_ms = @intCast(i + 1),
            .ended_ms = @intCast(i + 100),
        };
        try run.set(arena, "id", try arena.print("yw_lim_{d}", .{i}));
        try run.set(arena, "parent", "sup:s0");
        try subagent_db.run_put(t.db, arena, &run, "s0", null);
    }

    const context: Context = .{
        .db = t.db,
        .io = testing.io,
        .caller = .{ .id = "sup:s0", .session = "s0", .cwd = "" },
        .root = "",
        .now = 10_000,
    };

    // Explicit limit=2 with offset=1 shows rows 2-3 (newest first: 4, 3).
    const decoded_page = try decode_args(
        arena,
        try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"limit\":2,\"offset\":1}", .{}),
    );
    const page_args = switch (decoded_page) {
        .args => |a| a,
        .refused => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(?u32, 2), page_args.limit);
    const res = try inspect(arena, context, .find, page_args);
    try testing.expect(!res.failed);
    try testing.expect(std.mem.find(u8, res.text, "yw_lim_4") != null);
    try testing.expect(std.mem.find(u8, res.text, "yw_lim_3") != null);
    try testing.expect(std.mem.find(u8, res.text, "yw_lim_5") == null);
    try testing.expect(std.mem.find(u8, res.text, "yw_lim_2") == null);

    // Zero / negative / oversized limits clamp safely to 1..ROWS_LIMIT_MAX.
    for ([_]struct { raw: []const u8, want: u32 }{
        .{ .raw = "{\"limit\":0}", .want = 1 },
        .{ .raw = "{\"limit\":-5}", .want = 1 },
        .{ .raw = "{\"limit\":9999}", .want = ROWS_LIMIT_MAX },
    }) |case| {
        const val = try std.json.parseFromSliceLeaky(std.json.Value, arena, case.raw, .{});
        const dec = try decode_args(arena, val);
        const args = switch (dec) {
            .args => |a| a,
            .refused => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(@as(?u32, case.want), args.limit);
    }
}
