//! Workspace trust. A working tree that the server opens for the first time is untrusted, so a
//! cloned repository cannot steer the agent or run its commands before the user agrees. The
//! trusted working-tree roots are rows of `trusted_root` in `<state>/trust.db`: a consent store
//! with the owner checks of `store/private.zig`, never a file in the repository.
//!
//! - The key is the canonical working-tree root: the nearest folder at or above the working
//!   folder with a `.git` entry (the `.git` file of a linked worktree makes it its own root),
//!   else the working folder itself.
//! - Every failure of the store is an untrusted answer: the check fails closed.
//! - There is no "known before" rule: only explicit consent trusts a tree.
//! - `ymir-server --trust-save DIR [command...]` and the `/ymir-trust` command record a root.
//! - `YMIR_TRUST_ROOTS` (`ENV`) trusts roots for one process and the processes it starts;
//!   nothing is written to the store.
//!
//! Who can grant:
//! - the user, with `/ymir-trust` from a client that may start a turn, or with
//!   `ymir-server --trust-save DIR`: both write a row;
//! - the user who starts a process with `--trust DIR` or with `YMIR_TRUST_ROOTS` in its
//!   environment: that process only;
//! - a client of the host's local Unix socket at a level that permits the admin methods, with
//!   the create key `x-ymir/invocation-trust-root` (what `ymir -p --trust DIR` sends): only the
//!   session that it creates. The session ends with that connection, and a reopen is untrusted;
//! - the host, for a subagent: the parent session's trust (`YMIR_TRUST`) and its accepted hosts
//!   (`YMIR_TRUST_HOSTS`, a JSON list, or null for every host).
//!
//! Limits:
//! - A command that the agent runs is the same user and can reach the host socket. So the
//!   create key and `--trust DIR` are not a barrier against the agent itself. The barrier would
//!   be the sandbox's socket deny list, and today no setting puts the host socket in it. This
//!   code does not depend on that list.
//! - The folder checks of the store name paths and do not pin them: a folder that the same
//!   user renames after the check is not detected.
//! - Every folder above the store must be closed to writes by others, so a store under a sticky
//!   folder such as `/tmp` (mode 1777) is untrusted.

const std = @import("std");
const store = @import("../store/store.zig");
const private = @import("../store/private.zig");
const paths = @import("../platform/paths.zig");
const files = @import("files.zig");
const layers = @import("layers.zig");
const codec = @import("../wire/codec.zig");
const SystemClock = @import("../clock.zig").SystemClock;

const assert = std.debug.assert;

/// The store's file in the global state folder.
pub const STORE_FILE = "trust.db";
/// The process-only trusted roots, joined by the path list delimiter (`:`, Windows `;`).
pub const ENV = "YMIR_TRUST_ROOTS";
pub const ProcessRoots = struct {
    list: []const u8 = "",
    root: []const u8 = "",

    pub fn from_env(env: *const std.process.Environ.Map) ProcessRoots {
        return .{ .list = env.get(ENV) orelse "" };
    }
};
/// Folders walked up from the working folder to its working-tree root.
pub const LEVELS_MAX = 64;
/// The most roots of `ENV` that are read.
pub const ENV_ROOTS_MAX = 64;

/// Why the store gave no answer; the tree then counts as untrusted.
pub const Failure = enum {
    /// The working folder does not resolve, or a `.git` entry above it does not read.
    no_tree_root,
    /// The store or its folder is a link, another user's, or open to others.
    store_unsafe,
    /// The store did not open or did not answer.
    store_unreadable,

    pub fn text(failure: Failure) []const u8 {
        return switch (failure) {
            .no_tree_root => "the working-tree root is unavailable",
            .store_unsafe => "the trust store's ownership or permissions are unsafe",
            .store_unreadable => "the trust store cannot be read",
        };
    }
};

pub const Answer = struct {
    trusted: bool,
    /// The canonical working-tree root; empty when it did not resolve.
    root: []const u8,
    /// Why the store gave no answer (then `trusted` is false); null: it answered.
    failure: ?Failure = null,
    /// The `net_allow` hosts of the tree's shared settings file that the user accepted with
    /// the trust; null: every host (a process-only root).
    hosts: ?[]const []const u8 = &.{},

    /// The trust that narrows the tree's shared settings file.
    pub fn tree(answer: Answer) layers.Tree {
        return if (answer.trusted) .{ .trusted = answer.hosts } else .untrusted;
    }
};

pub const TreeRootError = error{ OutOfMemory, NoTreeRoot };

/// The canonical working-tree root of `folder`, in `arena`.
pub fn tree_root(
    arena: std.mem.Allocator,
    io: std.Io,
    folder: []const u8,
) TreeRootError![]const u8 {
    const dir = std.Io.Dir.cwd().openDir(io, folder, .{}) catch return error.NoTreeRoot;
    defer dir.close(io);
    // Both Git probes and the non-Git fallback refer to this open directory, not the symlink.
    if ((try git_path(arena, io, dir, "--git-dir")) == null) {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = dir.realPath(io, &buffer) catch return error.NoTreeRoot;
        return paths.display_path(arena, .native, buffer[0..len]) catch return error.NoTreeRoot;
    }
    const top = (try git_path(arena, io, dir, "--show-toplevel")) orelse return error.NoTreeRoot;
    if (!std.fs.path.isAbsolute(top)) return error.NoTreeRoot;
    const root = paths.real_path(arena, io, top) catch return error.NoTreeRoot;
    // Git's toplevel can name another folder (`core.worktree`): that tree is not this one.
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &buffer) catch return error.NoTreeRoot;
    const opened = paths.display_path(arena, .native, buffer[0..len]) catch return error.NoTreeRoot;
    if (!holds(root, opened)) return error.NoTreeRoot;
    return root;
}

/// Is `path` the folder `root` or a folder below it?
fn holds(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    return std.mem.endsWith(u8, root, std.fs.path.sep_str) or std.fs.path.isSep(path[root.len]);
}

fn git_path(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    option: []const u8,
) TreeRootError!?[]const u8 {
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    // In particular, an inherited GIT_DIR must not choose a different worktree.
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    const git = if (IS_WINDOWS) "git.exe" else "/usr/bin/git";
    const result = std.process.run(arena, io, .{
        .argv = &.{ git, "rev-parse", option },
        .cwd = .{ .dir = dir },
        .environ_map = &env,
        .stdout_limit = .limited(std.fs.max_path_bytes + 2),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoTreeRoot,
    };
    if (result.term != .exited) return error.NoTreeRoot;
    if (result.term.exited != 0) return null;
    // Strip Git's terminator, not whitespace in the directory's own name.
    return std.mem.cutSuffix(u8, result.stdout, "\n") orelse result.stdout;
}

/// Is the working tree of `folder` trusted? `store_path`: `<state>/trust.db`. `process_roots`:
/// the value of `ENV` (empty: none). A missing store trusts nothing and is not made.
pub fn check(
    arena: std.mem.Allocator,
    io: std.Io,
    store_path: []const u8,
    folder: []const u8,
    process_roots: ProcessRoots,
) error{OutOfMemory}!Answer {
    const root = tree_root(arena, io, folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoTreeRoot => return .{ .trusted = false, .root = "", .failure = .no_tree_root },
    };
    if (std.mem.eql(u8, process_roots.root, root) or listed(process_roots.list, root))
        return .{ .trusted = true, .root = root, .hosts = null };
    std.Io.Dir.cwd().access(io, store_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .trusted = false, .root = root },
        else => return .{ .trusted = false, .root = root, .failure = .store_unreadable },
    };
    return stored(arena, io, store_path, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unsafe => return .{ .trusted = false, .root = root, .failure = .store_unsafe },
        else => return .{ .trusted = false, .root = root, .failure = .store_unreadable },
    };
}

pub const TrustError = private.OpenError || TreeRootError;

/// Records the working tree of `folder` as trusted by the user at `now_ns` (unix
/// nanoseconds), with the `net_allow` hosts its shared settings file has now: they replace the
/// hosts accepted before. Returns the trusted answer, in `arena`. The store and its folder
/// are made when missing.
pub fn trust(
    arena: std.mem.Allocator,
    io: std.Io,
    store_path: []const u8,
    folder: []const u8,
    now_ns: i64,
) TrustError!Answer {
    const root = try tree_root(arena, io, folder);
    const state = std.fs.path.dirname(store_path) orelse return error.Unsafe;
    prepare_save(arena, io, state, store_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unsafe,
    };
    return trust_root(arena, io, store_path, root, now_ns);
}

fn trust_root(
    arena: std.mem.Allocator,
    io: std.Io,
    store_path: []const u8,
    root: []const u8,
    now_ns: i64,
) TrustError!Answer {
    const hosts = try shared_hosts(arena, io, root);
    const path_z = try arena.dupeSentinel(u8, store_path, 0);
    var refusal: store.Refusal = .{};
    var db = try private.open_consent(.trust, path_z, &refusal);
    defer db.close();
    try db.begin_immediate();
    errdefer db.rollback();
    // When the store first recorded a root: other readers of the file use it.
    var since = try db.prepare("INSERT OR IGNORE INTO trust_meta(k, v) VALUES('since', ?1)");
    defer since.finalize();
    try since.bind_int(1, now_ns);
    _ = try since.step();
    var row = try db.prepare("INSERT INTO trusted_root(root, how, at) VALUES(?1, 'user', ?2) ON " ++
        "CONFLICT(root) DO UPDATE SET how = 'user', at = excluded.at");
    defer row.finalize();
    try row.bind_text(1, root);
    try row.bind_int(2, now_ns);
    _ = try row.step();
    var clear = try db.prepare("DELETE FROM trusted_host WHERE root = ?1");
    defer clear.finalize();
    try clear.bind_text(1, root);
    _ = try clear.step();
    var host_row = try db.prepare("INSERT OR IGNORE INTO trusted_host(root, host) VALUES(?1, ?2)");
    defer host_row.finalize();
    for (hosts) |host| {
        host_row.reset();
        try host_row.bind_text(1, root);
        try host_row.bind_text(2, host);
        _ = try host_row.step();
    }
    try db.commit();
    return .{ .trusted = true, .root = root, .hosts = hosts };
}

/// The `net_allow` hosts of the shared settings file of the tree at `root`, in the bounds of
/// `bounded_hosts`; none when the file is missing, does not parse or has no list.
pub fn shared_hosts(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
) error{OutOfMemory}![]const []const u8 {
    const path = paths.project_file(arena, .native, root, .shared_settings) catch return &.{};
    const read = files.read_layer(arena, io, std.Io.Dir.cwd(), path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return &.{},
    };
    const text = read.values.get("net_allow") orelse return &.{};
    const hosts = std.json.parseFromSliceLeaky(
        []const []const u8,
        arena,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    return bounded_hosts(hosts);
}

/// An immutable SQLite connection ignores the WAL. Do not grant from that view if it
/// could predate a revocation or an unfinished rollback. Never open or change a side file.
fn checkpointed(io: std.Io, path: []const u8) bool {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "-wal", "-journal", "-shm" }, 0..) |suffix, i| {
        const file = std.mem.printSentinel(
            &buffer,
            "{s}{s}",
            .{ path, suffix },
            0,
        ) catch return false;
        const stat = std.Io.Dir.cwd().statFile(
            io,
            file,
            .{ .follow_symlinks = false },
        ) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return false,
        };
        if (!private.safe_consent_file(file)) return false;
        if (i < 2 and stat.size != 0) return false;
    }
    return true;
}

/// The two store layouts this reader accepts, told apart only by their exact objects.
const Layout = enum {
    /// `trust_meta`, `trusted_root` and `trusted_host`, as this server makes them.
    current,
    /// `trust_meta` and `trusted_root` only: a store of the earlier program, with no accepted
    /// hosts.
    legacy,
};

/// The layout of an open store: version 0 and `sqlite_schema` exactly the current objects, or
/// exactly their first two (each a table with its known text, in creation order). Any other
/// object, a view or another column refuses the file: it is never read as consent.
fn layout_of(db: store.Db) store.OpenError!Layout {
    const objects = store.schema.of(.trust).objects;
    if (try db.user_version() != 0) return error.VersionNewer;
    var rows = try db.prepare("SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid");
    defer rows.finalize();
    var count: usize = 0;
    while (try rows.step()) : (count += 1) {
        if (count == objects.len) return error.ObjectMismatch;
        const object = objects[count];
        if (!std.mem.eql(u8, rows.column_text(0), "table") or
            !std.mem.eql(u8, rows.column_text(1), object.name) or
            !std.mem.eql(u8, rows.column_text(2), object.name) or
            !std.mem.eql(u8, rows.column_text(3), object.sql)) return error.ObjectMismatch;
    }
    if (count == objects.len) return .current;
    if (count == objects.len - 1) return .legacy;
    return error.ObjectMismatch;
}

/// The store's answer for `root`, with its accepted hosts.
fn stored(
    arena: std.mem.Allocator,
    io: std.Io,
    store_path: []const u8,
    root: []const u8,
) (private.OpenError || error{OutOfMemory})!Answer {
    assert(root.len > 0);
    const path_z = try arena.dupeSentinel(u8, store_path, 0);
    if (!private.safe_folders(std.fs.path.dirname(store_path) orelse return error.Unsafe))
        return error.Unsafe;
    try private.check_existing(path_z);
    if (!private.safe_consent_file(path_z)) return error.Unsafe;
    if (!checkpointed(io, path_z)) return error.Busy;
    var db = try @import("../store/sqlite.zig").Db.open_checkpoint(arena, path_z);
    defer db.close();
    const layout = try layout_of(db);
    // Only explicit consent trusts: a migrated or implicit row of an older store never does.
    var statement = try db.prepare("SELECT 1 FROM trusted_root WHERE root = ?1 AND how = 'user'");
    defer statement.finalize();
    try statement.bind_text(1, root);
    if (!try statement.step()) return .{ .trusted = false, .root = root };
    var hosts: std.ArrayList([]const u8) = .empty;
    if (layout == .legacy) {
        if (!checkpointed(io, path_z)) return error.Busy;
        return .{ .trusted = true, .root = root, .hosts = hosts.items };
    }
    var rows = try db.prepare("SELECT host FROM trusted_host WHERE root = ?1 ORDER BY host");
    defer rows.finalize();
    try rows.bind_text(1, root);
    // One row over the count is enough to refuse the list.
    while (hosts.items.len <= layers.SHARED_HOSTS_MAX and try rows.step()) {
        try hosts.append(arena, try arena.dupe(u8, rows.column_text(0)));
    }
    if (!checkpointed(io, path_z)) return error.Busy;
    return .{ .trusted = true, .root = root, .hosts = bounded_hosts(hosts.items) };
}

/// Read only explicit consent in the HOME store, through the same reader as the primary
/// store: a layout it does not identify exactly grants nothing. The answer keeps the hosts
/// that the user accepted with that consent; null: no consent.
pub fn reference_consent(
    arena: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    root: []const u8,
) error{OutOfMemory}!?Answer {
    if (root.len == 0 or !std.fs.path.isAbsolute(home)) return null;
    const home_z = try arena.dupeSentinel(u8, home, 0);
    if (!private.safe_folder(home_z)) return null;
    const dir = try std.fs.path.join(arena, &.{ home, ".ymir" });
    const path = try std.fs.path.joinZ(arena, &.{ dir, STORE_FILE });
    const answer = stored(arena, io, path, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (answer.trusted) answer else null;
}

/// The one effective trust of the tree of `folder`, for the read before a session, the
/// session's settings and a subagent's: the store of `state_root` and the process roots; then,
/// for a private state (not `HOME/.ymir`), the explicit consent of the HOME store with its
/// accepted hosts. A store that gave no answer stays a refusal: it is never read again as
/// another store.
pub fn effective(
    arena: std.mem.Allocator,
    io: std.Io,
    state_root: []const u8,
    home: []const u8,
    folder: []const u8,
    process_roots: ProcessRoots,
) error{OutOfMemory}!Answer {
    const store_path = try std.fs.path.join(arena, &.{ state_root, STORE_FILE });
    const answer = try check(arena, io, store_path, folder, process_roots);
    if (answer.trusted or answer.failure != null or answer.root.len == 0) return answer;
    if (home.len == 0) return answer;
    const home_state = try std.fs.path.join(arena, &.{ home, ".ymir" });
    if (paths.equal(.native, state_root, home_state)) return answer;
    return (try reference_consent(arena, io, home, answer.root)) orelse answer;
}

/// The most bytes of an accepted-host list as JSON text: `YMIR_TRUST_HOSTS` and the `hosts`
/// of a runner's trust note.
pub const HOSTS_BYTES_MAX: u32 = 64 * 1024;

/// `hosts` when its JSON text (`write_hosts`) is in the bounds of `decode_hosts`, else none.
/// A list over a bound is refused whole, as a subagent refuses its parent's list. A cut list
/// would be a part that the user did not see as such. Each reader applies this before it keeps
/// the list, so the session, its parent's note and its subagents get the same list.
fn bounded_hosts(hosts: []const []const u8) []const []const u8 {
    if (hosts.len > layers.SHARED_HOSTS_MAX) return &.{};
    var counter: std.Io.Writer.Discarding = .init(&.{});
    write_hosts(&counter.writer, hosts) catch unreachable;
    return if (counter.fullCount() > HOSTS_BYTES_MAX) &.{} else hosts;
}

/// The accepted `net_allow` hosts as JSON: a list, or null for every host. The host passes
/// them on to the session's subagents.
pub fn write_hosts(out: *std.Io.Writer, hosts: ?[]const []const u8) std.Io.Writer.Error!void {
    const list = hosts orelse return out.writeAll("null");
    try out.writeByte('[');
    for (list, 0..) |name, index| {
        if (index > 0) try out.writeByte(',');
        try codec.write_string(out, name);
    }
    try out.writeByte(']');
}

/// An accepted-host list as JSON text: `null` (every host) or a list of at most
/// `layers.SHARED_HOSTS_MAX` strings in at most `HOSTS_BYTES_MAX` bytes. The bounds are
/// checked before anything is decoded or copied; another value is `error.BadHosts`.
pub fn decode_hosts(
    arena: std.mem.Allocator,
    text: []const u8,
) error{ OutOfMemory, BadHosts }!?[]const []const u8 {
    if (text.len > HOSTS_BYTES_MAX) return error.BadHosts;
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    switch (scanner.next() catch return error.BadHosts) {
        .null => {
            if ((scanner.next() catch return error.BadHosts) != .end_of_document)
                return error.BadHosts;
            return null;
        },
        .array_begin => {},
        else => return error.BadHosts,
    }
    var hosts: std.ArrayList([]const u8) = .empty;
    for (0..layers.SHARED_HOSTS_MAX + 1) |_| {
        const token = scanner.nextAlloc(arena, .alloc_always) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadHosts,
        };
        switch (token) {
            .array_end => {
                if ((scanner.next() catch return error.BadHosts) != .end_of_document)
                    return error.BadHosts;
                return hosts.items;
            },
            .allocated_string => |host| {
                if (hosts.items.len == layers.SHARED_HOSTS_MAX) return error.BadHosts;
                try hosts.append(arena, host);
            },
            else => return error.BadHosts,
        }
    }
    return error.BadHosts;
}

/// `root` is one of the roots of `list` (an `ENV` value), at most `ENV_ROOTS_MAX` read.
pub fn listed(list: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    var entries = std.mem.splitScalar(u8, list, std.fs.path.delimiter);
    for (0..ENV_ROOTS_MAX) |_| {
        const entry = entries.next() orelse return false;
        if (std.mem.eql(u8, entry, root)) return true;
    }
    return false;
}

pub const Scope = enum { process, save };
const RunError = paths.Error || std.Io.Writer.Error;

pub const Invocation = struct { state: ?[]const u8 = null, granted: ?*?[]const u8 = null };

pub fn run(
    init: std.process.Init,
    scope: Scope,
    args: []const []const u8,
    options: Invocation,
    err: *std.Io.Writer,
) RunError!u8 {
    var system: SystemClock = .init(init.io);
    const now_ns = system.clock().wall_ms() * std.time.ns_per_ms;
    return run_in(
        init.arena.allocator(),
        init.io,
        init.environ_map,
        scope,
        args,
        options,
        now_ns,
        err,
    );
}

fn run_in(
    arena: std.mem.Allocator,
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    scope: Scope,
    args: []const []const u8,
    options: Invocation,
    now_ns: i64,
    err: *std.Io.Writer,
) RunError!u8 {
    const flag = switch (scope) {
        .process => "--trust",
        .save => "--trust-save",
    };
    if (args.len == 0 or args[0].len == 0 or args[0][0] == '-') {
        try err.writeAll(@embedFile("trust_usage.txt"));
        return 2;
    }
    const result = switch (scope) {
        .process => tree_root(arena, io, args[0]),
        .save => if (save(
            arena,
            io,
            environ_map,
            args[0],
            options.state,
            now_ns,
        )) |answer| answer.root else |e| e,
    };
    const root = result catch |failure| {
        const reason = switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoTreeRoot => "the working-tree root is unavailable",
            error.NoHome => "HOME is unavailable",
            error.UnsafeHome => "HOME ownership or permissions are unsafe",
            error.LinkedFolder => "the user directory must not be a symlink",
            error.UnsafeFolder => "Workspace trust user directory ownership or " ++
                "permissions are unsafe",
            error.CreateFolder => "Workspace trust user directory cannot be created",
            error.CreateFile => "Workspace trust database cannot be created",
            error.SetPermissions => "Workspace trust database permissions cannot be set",
            error.Unsafe => "Workspace trust user database ownership, permissions or " ++
                "path are unsafe",
            error.CantOpen,
            error.Corrupt,
            error.NotADatabase,
            error.VersionOlder,
            error.VersionNewer,
            error.ObjectMismatch,
            => "Workspace trust user database cannot be opened",
            error.BadName,
            error.TooManyComponents,
            error.PathTooLong,
            error.NotAbsolute,
            error.NoLocalAppData,
            error.RealUserStateInTest,
            => "Workspace trust user directory path is unsafe",
            error.Sqlite,
            error.Busy,
            error.Locked,
            error.NoMemory,
            error.ReadOnly,
            error.Interrupted,
            error.IoFailed,
            error.Full,
            error.Constraint,
            error.Mismatch,
            error.Misuse,
            error.Range,
            error.TooBig,
            error.Authorization,
            error.ExtraStatement,
            => "workspace trust store cannot be written",
        };
        try err.print("ymir-server {s}: {s}\n", .{ flag, reason });
        return 1;
    };
    if (scope == .process) {
        if (options.granted) |granted| granted.* = root;
    }
    try err.print("ymir-server: trusted {s}\n", .{root});
    return 0;
}

fn save(
    arena: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    folder: []const u8,
    state: ?[]const u8,
    now_ns: i64,
) (TrustError || paths.Error || SaveError)!Answer {
    const root = try tree_root(arena, io, folder);
    const current = paths.real_path(arena, io, ".") catch return error.NoTreeRoot;
    var folders = try paths.native_folders(arena, environ_map);
    if (!std.fs.path.isAbsolute(folders.home)) return error.NoHome;
    const home = paths.real_path(arena, io, folders.home) catch return error.NoHome;
    folders.home = home;
    const home_stat = std.Io.Dir.cwd().statFile(io, home, .{}) catch return error.NoHome;
    if (home_stat.kind != .directory) return error.NoHome;
    if (!private.safe_folder(try arena.dupeSentinel(u8, home, 0))) return error.UnsafeHome;
    const layout = try paths.state_layout(
        arena,
        .native,
        folders,
        paths.state_override(state, environ_map),
        current,
    );
    const store_path = try layout.file(arena, .native, STORE_FILE);
    try prepare_save(arena, io, layout.root, store_path);
    return trust_root(arena, io, store_path, root, now_ns);
}

const SaveError = error{
    UnsafeHome,
    LinkedFolder,
    UnsafeFolder,
    CreateFolder,
    CreateFile,
    SetPermissions,
};

/// The folder policy of every save (`--trust-save` and `/ymir-trust`): the state folder is made
/// without a link, `private.safe_folders` holds for it, and the store and its side files are
/// the user's files, not links. A new store is made with mode 0600; an existing one is not
/// repaired. Windows has only the owner and DACL checks of `private.open_consent`.
fn prepare_save(
    arena: std.mem.Allocator,
    io: std.Io,
    state: []const u8,
    path: []const u8,
) (SaveError || error{ Unsafe, OutOfMemory })!void {
    const cwd = std.Io.Dir.cwd();
    if (IS_WINDOWS) return cwd.createDirPath(io, state) catch error.CreateFolder;
    // Do not create even an intermediate directory through a symlink. Resolve the
    // first existing ancestor before createDirPathOpen can change anything.
    var ancestor = state;
    var resolved: [std.fs.max_path_bytes]u8 = undefined;
    for (0..std.fs.max_path_bytes) |_| {
        const n = cwd.realPathFile(io, ancestor, &resolved) catch |err| switch (err) {
            error.FileNotFound => {
                ancestor = std.fs.path.dirname(ancestor) orelse return error.UnsafeFolder;
                continue;
            },
            else => return error.UnsafeFolder,
        };
        if (!std.mem.eql(u8, ancestor, resolved[0..n])) return error.LinkedFolder;
        break;
    } else return error.UnsafeFolder;
    // The existing chain must pass the folder policy before any descendant is made: a refused
    // save leaves no new folder behind.
    if (!private.safe_folders(ancestor)) return error.UnsafeFolder;
    if (cwd.statFile(io, state, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind == .sym_link) return error.LinkedFolder;
        if (stat.kind != .directory) return error.UnsafeFolder;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.UnsafeFolder,
    }
    const dir = cwd.createDirPathOpen(
        io,
        state,
        .{ .permissions = .fromMode(0o700) },
    ) catch return error.CreateFolder;
    defer dir.close(io);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const n = dir.realPath(io, &buffer) catch return error.UnsafeFolder;
    if (!std.mem.eql(u8, buffer[0..n], state)) return error.LinkedFolder;
    if (!private.safe_folders(state)) return error.UnsafeFolder;
    for ([_][]const u8{ "", "-wal", "-shm", "-journal" }) |suffix| {
        const file = try std.mem.concatWithSentinel(arena, u8, &.{ path, suffix }, 0);
        _ = cwd.statFile(io, file, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return error.Unsafe,
        };
        if (!private.safe_consent_file(file)) return error.Unsafe;
    }
    const path_z = try arena.dupeSentinel(u8, path, 0);
    const flags: std.c.O = .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    };
    const fd = std.c.open(path_z, flags, @as(std.c.mode_t, 0o600));
    if (fd < 0) {
        // An existing store keeps its mode: `private.open_consent` refuses one open to others.
        if (std.c.errno(fd) == .EXIST) return;
        return error.CreateFile;
    }
    defer _ = std.c.close(fd);
    if (std.c.fchmod(fd, 0o600) != 0) return error.SetPermissions;
}

const testing = std.testing;
const IS_WINDOWS = @import("builtin").os.tag == .windows;

/// A temporary folder with two repositories (`repo` with `repo/sub`, and `other`) and a state
/// folder; the paths are real paths in `arena`.
const Fixture = struct {
    tmp: testing.TmpDir,
    base: []const u8,

    fn init(arena: std.mem.Allocator) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for ([_][]const u8{ "repo/sub", "other", "state" }) |folder|
            try tmp.dir.createDirPath(testing.io, folder);
        const base = try paths.real_path(
            arena,
            testing.io,
            try tmp.dir.realPathFileAlloc(testing.io, ".", arena),
        );
        for ([_][]const u8{ "repo", "other" }) |folder| {
            _ = try fixture_git(arena, base, &.{ "-C", folder, "init", "--quiet", "--template=" });
        }
        return .{ .tmp = tmp, .base = base };
    }

    fn path(fixture: *const Fixture, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ fixture.base, name });
    }
};

fn fixture_git(arena: std.mem.Allocator, base: []const u8, args: []const []const u8) !void {
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", base);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{"/usr/bin/git"}, args });
    const result = try std.process.run(arena, testing.io, .{
        .argv = argv,
        .cwd = .{ .path = base },
        .environ_map = &env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    if (!result.term.success()) return error.GitFailed;
}

test "workspace trust: a new tree is untrusted until trust; trust is per working-tree root and lives in the state folder" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const sub = try fixture.path(arena, "repo/sub");
    const first = try check(arena, testing.io, store_path, sub, .{});
    try testing.expect(!first.trusted);
    try testing.expect(first.failure == null);
    try testing.expectEqualStrings(try fixture.path(arena, "repo"), first.root);
    // A check makes no store.
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(testing.io, store_path, .{}),
    );
    const root = (try trust(arena, testing.io, store_path, sub, 1)).root;
    try testing.expectEqualStrings(first.root, root);
    // Trusted at its root and below.
    for ([_][]const u8{ "repo", "repo/sub" }) |name| {
        const answer = try check(arena, testing.io, store_path, try fixture.path(arena, name), .{});
        try testing.expect(answer.trusted);
        try testing.expect(answer.failure == null);
    }
    // Another root stays untrusted.
    try testing.expect(
        !(try check(arena, testing.io, store_path, try fixture.path(arena, "other"), .{})).trusted,
    );
    // The store is in the state folder, not in the repository.
    try std.Io.Dir.cwd().access(testing.io, store_path, .{});
    try testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.access(testing.io, "repo/.ymir/" ++ STORE_FILE, .{}),
    );
    // A second trust keeps one row.
    _ = try trust(arena, testing.io, store_path, sub, 2);
    var refusal: store.Refusal = .{};
    var db = try private.open_consent(.trust, try arena.dupeSentinel(u8, store_path, 0), &refusal);
    defer db.close();
    var statement = try db.prepare("SELECT count(*), max(at), min(how) FROM trusted_root");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 1), statement.column_int(0));
    try testing.expectEqual(@as(i64, 2), statement.column_int(1));
    try testing.expectEqualStrings("user", statement.column_text(2));
}

test "workspace trust: a saved host grants no trust for another root" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init(arena);
    defer fixture.tmp.cleanup();
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const repo = try fixture.path(arena, "repo");
    const other = try fixture.path(arena, "other");
    // Both roots are trusted. Only repo had the host in its settings at consent time.
    _ = try trust(arena, testing.io, store_path, other, 1);
    try fixture.tmp.dir.createDirPath(testing.io, "repo/.ymir");
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "repo/.ymir/settings.json",
        .data = "{\"net_allow\":[\"a.example\"]}",
    });
    _ = try trust(arena, testing.io, store_path, repo, 2);
    const accepted = try check(arena, testing.io, store_path, repo, .{});
    try testing.expect(accepted.trusted);
    try testing.expectEqual(1, accepted.hosts.?.len);
    try testing.expectEqualStrings("a.example", accepted.hosts.?[0]);
    const separate = try check(arena, testing.io, store_path, other, .{});
    try testing.expect(separate.trusted);
    try testing.expectEqual(0, separate.hosts.?.len);
}

test "workspace trust: an alias preserves delimiters and a bogus marker is not a repository" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const name = "not:git;named";
    try fixture.tmp.dir.createDirPath(testing.io, name ++ "/sub");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = name ++ "/.git", .data = "not Git" });
    try fixture.tmp.dir.symLink(testing.io, name ++ "/sub", "alias", .{ .is_directory = true });
    const plain = try fixture.path(arena, name ++ "/sub");
    try testing.expectEqualStrings(
        plain,
        try tree_root(arena, testing.io, try fixture.path(arena, "alias")),
    );
    const repo = try fixture.path(arena, "repo");
    try fixture.tmp.dir.symLink(testing.io, "repo/sub", "git-alias", .{ .is_directory = true });
    try testing.expectEqualStrings(
        repo,
        try tree_root(arena, testing.io, try fixture.path(arena, "git-alias")),
    );
}

test "workspace trust: a Git toplevel that does not hold the opened folder is untrusted" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const other = try fixture.path(arena, "other");
    _ = try trust(arena, testing.io, store_path, other, 1);
    // The repository names another folder as its working tree.
    try fixture_git(arena, fixture.base, &.{ "-C", "repo", "config", "core.worktree", other });
    const answer = try check(arena, testing.io, store_path, try fixture.path(arena, "repo"), .{});
    try testing.expect(!answer.trusted);
    try testing.expectEqual(Failure.no_tree_root, answer.failure.?);
    try testing.expectError(
        error.NoTreeRoot,
        trust(arena, testing.io, store_path, try fixture.path(arena, "repo/sub"), 2),
    );
}

test "workspace trust: a linked worktree is its own root" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    try fixture_git(
        arena,
        fixture.base,
        &.{
            "-C", "repo",   "worktree",                "add", "--orphan",
            "-b", "linked", ".ymir/local/worktrees/w",
        },
    );
    try fixture.tmp.dir.createDirPath(testing.io, "repo/.ymir/local/worktrees/w/src");
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    _ = try trust(arena, testing.io, store_path, try fixture.path(arena, "repo"), 1);
    const answer = try check(
        arena,
        testing.io,
        store_path,
        try fixture.path(arena, "repo/.ymir/local/worktrees/w/src"),
        .{},
    );
    try testing.expect(!answer.trusted);
    try testing.expectEqualStrings(
        try fixture.path(arena, "repo/.ymir/local/worktrees/w"),
        answer.root,
    );
}

test "workspace trust: a private reference store grants only explicit user consent" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    try fixture.tmp.dir.createDirPath(testing.io, ".ymir");
    const path = try std.fs.path.joinZ(arena, &.{ fixture.base, ".ymir", STORE_FILE });
    const root = try fixture.path(arena, "repo");
    try testing.expectEqual(null, try reference_consent(arena, testing.io, fixture.base, root));
    try private.ensure_private(path);
    var db = try @import("../store/sqlite.zig").Db.open(path, .read_write);
    defer db.close();
    try db.exec("CREATE TABLE trust_meta (k TEXT PRIMARY KEY, v INTEGER NOT NULL) WITHOUT " ++
        "ROWID; CREATE TABLE trusted_root (root TEXT PRIMARY KEY, how TEXT NOT NULL, " ++
        "at INTEGER NOT NULL) WITHOUT ROWID");
    var row = try db.prepare("INSERT INTO trusted_root (root, how, at) VALUES (?1, 'known', 1)");
    defer row.finalize();
    try row.bind_text(1, root);
    try testing.expect(!(try row.step()));
    try testing.expectEqual(null, try reference_consent(arena, testing.io, fixture.base, root));
    try db.exec("UPDATE trusted_root SET how = 'user'");
    try testing.expect((try reference_consent(arena, testing.io, fixture.base, root)) != null);
    const base = fixture.base;
    try testing.expectEqual(null, try reference_consent(arena, testing.io, base, base));
    try db.exec("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0");
    try db.exec("DELETE FROM trusted_root");
    // Keep the writer open: the revocation exists only in the WAL. An immutable
    // read of the main file alone would incorrectly resurrect the user grant.
    var dir = try fixture.tmp.dir.openDir(testing.io, ".ymir", .{ .iterate = true });
    defer dir.close(testing.io);
    var snapshot: std.StringHashMapUnmanaged(struct { data: []const u8, modified: i96 }) = .empty;
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        if (snapshot.count() >= 4) return error.UnexpectedStoreFile;
        const name = try arena.dupe(u8, entry.name);
        const data = try dir.readFileAlloc(testing.io, name, arena, .limited(1024 * 1024));
        const stat = try dir.statFile(testing.io, name, .{});
        try snapshot.put(arena, name, .{ .data = data, .modified = stat.mtime.nanoseconds });
    }
    const wal = snapshot.get(STORE_FILE ++ "-wal") orelse return error.NoWal;
    try testing.expect(wal.data.len > 0);
    try testing.expectEqual(null, try reference_consent(arena, testing.io, fixture.base, root));
    entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        const item = snapshot.fetchRemove(entry.name) orelse return error.UnexpectedStoreFile;
        const data = try dir.readFileAlloc(testing.io, entry.name, arena, .limited(1024 * 1024));
        const stat = try dir.statFile(testing.io, entry.name, .{});
        try testing.expectEqualSlices(u8, item.value.data, data);
        try testing.expectEqual(item.value.modified, stat.mtime.nanoseconds);
    }
    try testing.expectEqual(0, snapshot.count());
}

test "workspace trust: a save for another tree never makes a migrated row effective" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const path_z = try arena.dupeSentinel(u8, store_path, 0);
    const repo = try fixture.path(arena, "repo");
    // An older store: the same two tables, with an implicit row for repo.
    try private.ensure_private(path_z);
    {
        var db = try @import("../store/sqlite.zig").Db.open(path_z, .read_write);
        defer db.close();
        try db.exec("CREATE TABLE trust_meta (k TEXT PRIMARY KEY, v INTEGER NOT NULL) " ++
            "WITHOUT ROWID; CREATE TABLE trusted_root (root TEXT PRIMARY KEY, how TEXT NOT " ++
            "NULL, at INTEGER NOT NULL) WITHOUT ROWID");
        var row = try db.prepare("INSERT INTO trusted_root VALUES (?1, 'migrated', 1)");
        defer row.finalize();
        try row.bind_text(1, repo);
        try testing.expect(!(try row.step()));
    }
    // The real writer saves consent for another tree and upgrades the store in place.
    const other = try fixture.path(arena, "other");
    _ = try trust(arena, testing.io, store_path, other, 2);
    try testing.expect((try check(arena, testing.io, store_path, other, .{})).trusted);
    const answer = try check(arena, testing.io, store_path, repo, .{});
    try testing.expect(!answer.trusted);
    try testing.expect(answer.failure == null);
}

test "workspace trust: no known-before rule: a project.db older than the store trusts nothing" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    try fixture.tmp.dir.createDirPath(testing.io, "repo/.ymir/local");
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "repo/.ymir/local/project.db", .data = "" },
    );
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    // The store is made after the project.db, by a trust of another tree.
    _ = try trust(
        arena,
        testing.io,
        store_path,
        try fixture.path(arena, "other"),
        std.math.maxInt(i64),
    );
    try testing.expect(
        !(try check(arena, testing.io, store_path, try fixture.path(arena, "repo"), .{})).trusted,
    );
}

/// The names, sizes, change times and bytes of the files in `folder`, in name order.
fn folder_snapshot(arena: std.mem.Allocator, folder: []const u8) ![]const u8 {
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |name| {
        const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
        const data = try dir.readFileAlloc(io, name, arena, .limited(1024 * 1024));
        try out.appendSlice(arena, try arena.print("{s} {d} {d} ", .{
            name, stat.size, stat.mtime.nanoseconds,
        }));
        try out.appendSlice(arena, data);
        try out.append(arena, '\n');
    }
    return out.items;
}

test "workspace trust: a read, a save and /ymir-trust refuse a store under an open folder" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const state = try fixture.path(arena, "state");
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const repo = try fixture.path(arena, "repo");
    const other = try fixture.path(arena, "other");
    _ = try trust(arena, io, store_path, repo, 1);
    try testing.expect((try check(arena, io, store_path, repo, .{})).trusted);
    // The folder above the state folder, as HOME above HOME/.ymir, is open to its group; the
    // state folder and the store themselves stay private.
    const base_z = try arena.dupeSentinel(u8, fixture.base, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(base_z, 0o775));
    defer _ = std.c.chmod(base_z, 0o755);
    const before = try folder_snapshot(arena, state);
    const answer = try check(arena, io, store_path, repo, .{});
    try testing.expect(!answer.trusted);
    try testing.expectEqual(Failure.store_unsafe, answer.failure.?);
    // The writer of /ymir-trust refuses.
    try testing.expectError(error.Unsafe, trust(arena, io, store_path, other, 2));
    // The CLI save refuses with its message.
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", state);
    var err: std.Io.Writer.Allocating = .init(arena);
    const code = try run_in(arena, io, &env, .save, &.{other}, .{ .state = state }, 3, &err.writer);
    try testing.expectEqual(@as(u8, 1), code);
    try testing.expectEqualStrings("ymir-server --trust-save: Workspace trust user directory " ++
        "ownership or permissions are unsafe\n", err.written());
    try testing.expectEqualStrings(before, try folder_snapshot(arena, state));
}

test "workspace trust: an unsafe ancestor refuses the save before any folder is made" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    try fixture.tmp.dir.createDirPath(io, "open");
    const open = try fixture.path(arena, "open");
    const open_z = try arena.dupeSentinel(u8, open, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(open_z, 0o775));
    defer _ = std.c.chmod(open_z, 0o755);
    const store_path = try fixture.path(arena, "open/a/state/" ++ STORE_FILE);
    const repo = try fixture.path(arena, "repo");
    try testing.expectError(error.Unsafe, trust(arena, io, store_path, repo, 1));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(io, "open/a", .{}));
}

test "workspace trust: an unsafe store is untrusted, fails closed and is not written" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const repo = try fixture.path(arena, "repo");
    _ = try trust(arena, testing.io, store_path, repo, 1);
    try testing.expect((try check(arena, testing.io, store_path, repo, .{})).trusted);
    // Open to others: no answer, and no write.
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.chmod(try arena.dupeSentinel(u8, store_path, 0), 0o644),
    );
    const answer = try check(arena, testing.io, store_path, repo, .{});
    try testing.expect(!answer.trusted);
    try testing.expectEqual(Failure.store_unsafe, answer.failure.?);
    try testing.expectError(error.Unsafe, trust(arena, testing.io, store_path, repo, 2));
    // A store that is not a database: no answer.
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.chmod(try arena.dupeSentinel(u8, store_path, 0), 0o600),
    );
    try fixture.tmp.dir.deleteFile(testing.io, "state/" ++ STORE_FILE);
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "state/" ++ STORE_FILE,
        .data = "not a database, not a database, not a database, not a database, not a database," ++
            " not a database, not a database",
    });
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.chmod(try arena.dupeSentinel(u8, store_path, 0), 0o600),
    );
    const garbled = try check(arena, testing.io, store_path, repo, .{});
    try testing.expect(!garbled.trusted);
    try testing.expectEqual(Failure.store_unreadable, garbled.failure.?);
    // A working folder that does not resolve.
    const missing = try check(arena, testing.io, store_path, try fixture.path(arena, "gone"), .{});
    try testing.expect(!missing.trusted);
    try testing.expectEqual(Failure.no_tree_root, missing.failure.?);
}

test "workspace trust: a process-only root trusts its tree and writes nothing" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const repo = try fixture.path(arena, "repo");
    const list = try std.mem.join(arena, &.{std.fs.path.delimiter}, &.{ "/elsewhere", repo });
    try testing.expect(
        (try check(
            arena,
            testing.io,
            store_path,
            try fixture.path(arena, "repo/sub"),
            .{ .list = list },
        )).trusted,
    );
    const other = try fixture.path(arena, "other");
    const separate = try check(arena, testing.io, store_path, other, .{ .list = list });
    try testing.expect(!separate.trusted);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(testing.io, store_path, .{}),
    );
    // A prefix is not the root; an empty root is never listed.
    try testing.expect(!listed(repo[0 .. repo.len - 1], repo));
    try testing.expect(!listed("", ""));
}

test "workspace trust flags: process consent leaves existing store files and rows unchanged" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const state = try fixture.path(arena, "state");
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const repo = try fixture.path(arena, "repo");
    const sub = try fixture.path(arena, "repo/sub");
    const other = try fixture.path(arena, "other");
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", fixture.base);
    try env.put(paths.STATE_ENV, state);
    var err: std.Io.Writer.Allocating = .init(arena);
    var granted: ?[]const u8 = null;
    const options: Invocation = .{ .granted = &granted };
    try env.put("YMIR_TRUST_ROOT", repo); // An inherited variable is not consent.
    for ([_][]const []const u8{ &.{}, &.{""}, &.{"--host"} }) |invalid| {
        const code = try run_in(arena, io, &env, .process, invalid, .{}, 1, &err.writer);
        try testing.expectEqual(@as(u8, 2), code);
    }
    const missing = try fixture.path(arena, "missing");
    try testing.expectEqual(
        1,
        try run_in(arena, io, &env, .process, &.{missing}, .{}, 1, &err.writer),
    );
    try testing.expect(std.mem.endsWith(
        u8,
        err.written(),
        "ymir-server --trust: the working-tree root is unavailable\n",
    ));
    try testing.expectEqual(
        0,
        try run_in(arena, io, &env, .process, &.{sub}, options, 1, &err.writer),
    );
    try testing.expectEqualStrings(repo, granted.?);
    try testing.expect(!(try check(arena, io, store_path, repo, .from_env(&env))).trusted);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, store_path, .{}));

    _ = try trust(arena, io, store_path, other, 2);
    var dir = try fixture.tmp.dir.openDir(io, "state", .{ .iterate = true });
    defer dir.close(io);
    var snapshot: std.StringHashMapUnmanaged([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (snapshot.count() >= 4) return error.UnexpectedStoreFile;
        const data = try dir.readFileAlloc(io, entry.name, arena, .limited(1024 * 1024));
        try snapshot.put(arena, try arena.dupe(u8, entry.name), data);
    }
    try testing.expect(snapshot.contains(STORE_FILE));
    try testing.expectEqual(
        0,
        try run_in(arena, io, &env, .process, &.{sub}, options, 3, &err.writer),
    );
    try testing.expect((try check(arena, io, store_path, repo, .{ .root = granted.? })).trusted);
    entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        const before = snapshot.fetchRemove(entry.name) orelse return error.UnexpectedStoreFile;
        const after = try dir.readFileAlloc(io, entry.name, arena, .limited(1024 * 1024));
        try testing.expectEqualSlices(u8, before.value, after);
    }
    try testing.expectEqual(0, snapshot.count());
    try testing.expect(!(try check(arena, io, store_path, repo, .{})).trusted);
    try testing.expect((try check(arena, io, store_path, other, .{})).trusted);
}

// no reference test: git grep -n probe a0301b53d -- 'src/server_main/*_test.odin'
test "workspace trust flags: invalid server arguments print full usage on stderr" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const state = try fixture.path(arena, "state");
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", fixture.base);
    try env.put(paths.STATE_ENV, state);
    try env.put("TMPDIR", fixture.base);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "not a folder" });
    const usage = @embedFile("trust_usage.txt");
    // Only the two trust rows differ from the pin (00-phases.md:135); the --probe rows are gone:
    // that command is not callable (decision: release CLI contract).
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(usage, &digest, .{});
    try testing.expectEqualStrings(
        "57682c2625680339b7b81d6b876d192662d1b71eb27932a15aef5860658463ae",
        &std.fmt.bytesToHex(digest, .lower),
    );
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(io, exe, arena);
    const flags: [2][]const u8 = .{ "--trust", "--trust-save" };
    for (flags, 0..) |flag, i| {
        const peer = flags[1 - i];
        const cases: []const []const []const u8 = &.{
            &.{ binary, flag },
            &.{ binary, flag, "" },
            &.{ binary, flag, peer },
            &.{ binary, flag, "missing", "--host", "--state", state },
            &.{ binary, flag, "file", "--host", "--state", state },
        };
        for (cases, 0..) |argv, index| {
            const result = try std.process.run(arena, io, .{
                .argv = argv,
                .environ_map = &env,
                .cwd = .{ .path = fixture.base },
                .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
                .stdout_limit = .limited(4096),
                .stderr_limit = .limited(4096),
            });
            const syntax = index < 3;
            const reason = try arena.print(
                "ymir-server {s}: the working-tree root is unavailable\n",
                .{flag},
            );
            try testing.expectEqual(
                std.process.Child.Term{ .exited = if (syntax) 2 else 1 },
                result.term,
            );
            try testing.expectEqualStrings("", result.stdout);
            try testing.expectEqualStrings(if (syntax) usage else reason, result.stderr);
        }
    }
    try testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.access(io, "state/" ++ STORE_FILE, .{}),
    );
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    _ = try trust(arena, io, store_path, try fixture.path(arena, "other"), 1);
    const before = try fixture.tmp.dir.readFileAlloc(
        io,
        "state/" ++ STORE_FILE,
        arena,
        .limited(1024 * 1024),
    );
    for ([_][]const []const u8{
        &.{ "unknown", "--state", state },
        &.{ "--trust", "other", "--host", "--state", state },
        &.{ "--host", "--state", state, "--bogus", "x" },
        &.{ "--run", "--state", state, "--backend", "bogus" },
    }) |suffix_args| {
        const argv = try std.mem.concat(
            arena,
            []const u8,
            &.{ &.{ binary, "--trust-save", "repo" }, suffix_args },
        );
        const result = try std.process.run(arena, io, .{
            .argv = argv,
            .environ_map = &env,
            .cwd = .{ .path = fixture.base },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        });
        try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
        try testing.expectEqualStrings(usage, result.stderr);
        try testing.expectEqualStrings("", result.stdout);
        const after = try fixture.tmp.dir.readFileAlloc(
            io,
            "state/" ++ STORE_FILE,
            arena,
            .limited(1024 * 1024),
        );
        try testing.expectEqualSlices(u8, before, after);
    }
}

// no reference test: git grep -nE 'dispatch|--help' a0301b53d -- src/server_main
test "P11 CLI: process trust can dispatch help" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", fixture.base);
    try env.put(paths.STATE_ENV, try fixture.path(arena, "state"));
    try env.put("TMPDIR", fixture.base);
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(io, exe, arena);
    const output_bytes_max = 4096;
    const result = try std.process.run(arena, io, .{
        .argv = &.{ binary, "--trust", "repo", "--help" },
        .environ_map = &env,
        .cwd = .{ .path = fixture.base },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        .stdout_limit = .limited(output_bytes_max),
        .stderr_limit = .limited(output_bytes_max),
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try testing.expect(std.mem.startsWith(u8, result.stdout, "usage: ymir-server --version\n"));
    const trusted = try arena.print(
        "ymir-server: trusted {s}\n",
        .{try fixture.path(arena, "repo")},
    );
    try testing.expectEqualStrings(trusted, result.stderr);
}

test "workspace trust flags: a suffix argv error exits 2 before the save; no store file changes" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const state = try fixture.path(arena, "state");
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", fixture.base);
    try env.put(paths.STATE_ENV, state);
    try env.put("TMPDIR", fixture.base);
    const usage = @embedFile("trust_usage.txt");
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(io, exe, arena);
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const repo = try fixture.path(arena, "repo");
    const other = try fixture.path(arena, "other");
    _ = try trust(arena, io, store_path, other, 1);
    // Files that exist but do not read.
    for ([_][]const u8{ "locked.lua", "locked.json" }) |name| {
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
        const path = try arena.dupeSentinel(u8, try fixture.path(arena, name), 0);
        try testing.expectEqual(@as(c_int, 0), std.c.chmod(path, 0));
    }
    // Files that read but pass the command's bound.
    const big_lua = try arena.alloc(u8, @import("../script.zig").SOURCE_MAX + 1);
    @memset(big_lua, ' ');
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "big.lua", .data = big_lua });
    const big_json = try arena.alloc(u8, @import("../providers/descriptor.zig").JSON_BYTES_MAX + 1);
    @memset(big_json, ' ');
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "big.json", .data = big_json });
    const before = try folder_snapshot(arena, state);
    const cases = [_][]const []const u8{
        &.{ "-p", "" },
        &.{ "-p", " \t\n" },
        &.{ "--print", "  ", "repo" },
        &.{ "-p", "hi", "-h", "--bogus" },
        &.{ "--help", "--mode", "yolo" },
        &.{ "script", "missing.lua" },
        &.{ "script", "locked.lua" },
        &.{ "script", "other" },
        &.{ "script", "big.lua" },
        &.{ "provider-check", "missing.json" },
        &.{ "provider-check", "locked.json", "--model", "a/b" },
        &.{ "provider-check", "other" },
        &.{ "provider-check", "big.json" },
        &.{ "fake-provider", "--replay", "missing.jsonl" },
    };
    for ([_][]const u8{ "--trust", "--trust-save" }) |flag| {
        for (cases) |case| {
            const argv = try std.mem.concat(
                arena,
                []const u8,
                &.{ &.{ binary, flag, "repo" }, case },
            );
            const result = try std.process.run(arena, io, .{
                .argv = argv,
                .environ_map = &env,
                .cwd = .{ .path = fixture.base },
                .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
            });
            try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
            try testing.expectEqualStrings(usage, result.stderr);
            try testing.expectEqualStrings("", result.stdout);
            try testing.expectEqualStrings(before, try folder_snapshot(arena, state));
        }
    }
    try testing.expect(!(try check(arena, io, store_path, repo, .{})).trusted);
    try testing.expect((try check(arena, io, store_path, other, .{})).trusted);
}

test "workspace trust flags: the dispatched parser selects the store, not script data" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const exe = @import("test_options").runner_exe;
    // skip: missing test_options.runner_exe build artifact.
    if (exe.len == 0) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(io, exe, arena);
    const state = try fixture.path(arena, "state");
    const flag = try fixture.path(arena, "flagged");
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", fixture.base);
    try env.put(paths.STATE_ENV, state);
    try env.put("TMPDIR", fixture.base);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "empty.lua", .data = "" });
    for ([_][]const []const u8{
        &.{ binary, "--trust-save", "repo", "script", "empty.lua", "--state", flag },
        &.{
            binary,
            "--trust-save",
            "other",
            "plugin",
            "inspect",
            "--root",
            "repo",
            "--state",
            state,
            "--state",
            flag,
        },
    }, [_][]const u8{ "repo", "other" }) |argv, name| {
        const child = try std.process.run(arena, io, .{
            .argv = argv,
            .environ_map = &env,
            .cwd = .{ .path = fixture.base },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        });
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, child.term);
        const tree = try fixture.path(arena, name);
        try testing.expectEqualStrings(
            try arena.print("ymir-server: trusted {s}\n", .{tree}),
            child.stderr,
        );
    }
    const env_store = try fixture.path(arena, "state/" ++ STORE_FILE);
    const flag_store = try fixture.path(arena, "flagged/" ++ STORE_FILE);
    for ([_][]const u8{ "repo", "other" }, 0..) |name, i| {
        const tree = try fixture.path(arena, name);
        try testing.expectEqual(i == 0, (try check(arena, io, env_store, tree, .{})).trusted);
        try testing.expectEqual(i == 1, (try check(arena, io, flag_store, tree, .{})).trusted);
    }
}

test "workspace trust flags: saved consent uses the command state folder" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    try fixture.tmp.dir.createDirPath(testing.io, "flagged");
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", fixture.base);
    try env.put(paths.STATE_ENV, try fixture.path(arena, "state"));
    var err: std.Io.Writer.Allocating = .init(arena);
    const repo = try fixture.path(arena, "repo");
    const other = try fixture.path(arena, "other");
    const env_store = try fixture.path(arena, "state/" ++ STORE_FILE);
    const flag_store = try fixture.path(arena, "flagged/" ++ STORE_FILE);

    const usage = try run_in(arena, testing.io, &env, .save, &.{}, .{}, 1, &err.writer);
    try testing.expectEqual(@as(u8, 2), usage);
    try testing.expectEqual(
        @as(u8, 2),
        try run_in(arena, testing.io, &env, .save, &.{"--host"}, .{}, 1, &err.writer),
    );
    try testing.expectEqual(
        @as(u8, 2),
        try run_in(arena, testing.io, &env, .save, &.{""}, .{}, 1, &err.writer),
    );
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(testing.io, env_store, .{}),
    );

    try testing.expectEqual(
        @as(u8, 0),
        try run_in(
            arena,
            testing.io,
            &env,
            .save,
            &.{try fixture.path(arena, "repo/sub")},
            .{},
            1,
            &err.writer,
        ),
    );
    try testing.expect((try check(arena, testing.io, env_store, repo, .{})).trusted);
    try testing.expect(
        std.mem.endsWith(u8, err.written(), try arena.print("ymir-server: trusted {s}\n", .{repo})),
    );

    // The command's --state wins over YMIR_STATE_DIR.
    try testing.expectEqual(@as(u8, 0), try run_in(
        arena,
        testing.io,
        &env,
        .save,
        &.{other},
        .{ .state = try fixture.path(arena, "flagged") },
        1,
        &err.writer,
    ));
    try testing.expect((try check(arena, testing.io, flag_store, other, .{})).trusted);
    try testing.expect(!(try check(arena, testing.io, env_store, other, .{})).trusted);

    // A missing folder is not a valid DIR: nothing recorded.
    const missing = try fixture.path(arena, "missing");
    try testing.expectEqual(
        @as(u8, 1),
        try run_in(arena, testing.io, &env, .save, &.{missing}, .{}, 1, &err.writer),
    );
}

test "workspace trust: a private state takes the HOME consent with its accepted hosts" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const repo = try fixture.path(arena, "repo");
    const state = try fixture.path(arena, "state");
    try fixture.tmp.dir.createDirPath(io, "repo/.ymir");
    try fixture.tmp.dir.writeFile(io, .{
        .sub_path = "repo/.ymir/settings.json",
        .data = "{\"net_allow\": [\"a.example\"]}",
    });
    // The consent is in the HOME store only; the private state has none.
    _ = try trust(arena, io, try fixture.path(arena, ".ymir/" ++ STORE_FILE), repo, 1);
    const answer = try effective(arena, io, state, fixture.base, repo, .{});
    try testing.expect(answer.trusted);
    try testing.expectEqualStrings(repo, answer.root);
    try testing.expectEqual(@as(usize, 1), answer.hosts.?.len);
    try testing.expectEqualStrings("a.example", answer.hosts.?[0]);
    try testing.expectEqualStrings("a.example", answer.tree().trusted.?[0]);
    // The HOME state itself reads the HOME store once, as its own store.
    const home_state = try fixture.path(arena, ".ymir");
    const own = try effective(arena, io, home_state, fixture.base, repo, .{});
    try testing.expectEqualStrings("a.example", own.hosts.?[0]);
    // Another tree has no consent in either store.
    const other_tree = try fixture.path(arena, "other");
    const other = try effective(arena, io, state, fixture.base, other_tree, .{});
    try testing.expect(!other.trusted);
}

test "workspace trust: an accepted-host list is bounded before it is decoded" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(null, try decode_hosts(arena, "null"));
    const two = (try decode_hosts(arena, "[\"a.example\",\"b.example:22\"]")).?;
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqualStrings("b.example:22", two[1]);
    try testing.expectEqual(@as(usize, 0), (try decode_hosts(arena, "[]")).?.len);
    // One host over the count.
    var many: std.Io.Writer.Allocating = .init(arena);
    try many.writer.writeByte('[');
    for (0..layers.SHARED_HOSTS_MAX + 1) |i| {
        if (i > 0) try many.writer.writeByte(',');
        try many.writer.writeAll("\"h\"");
    }
    try many.writer.writeByte(']');
    try testing.expectError(error.BadHosts, decode_hosts(arena, many.written()));
    // One byte over the size.
    const long = try arena.alloc(u8, HOSTS_BYTES_MAX + 1);
    @memset(long, ' ');
    long[0] = '[';
    long[long.len - 1] = ']';
    try testing.expectError(error.BadHosts, decode_hosts(arena, long));
    for ([_][]const u8{ "", "{}", "[1]", "\"a\"", "[\"a\"] x", "null null" }) |bad| {
        try testing.expectError(error.BadHosts, decode_hosts(arena, bad));
    }
}

test "workspace trust: trust records the shared file's hosts; a new trust replaces them; a process-only root accepts every host" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = try .init(arena);
    defer fixture.tmp.cleanup();
    const store_path = try fixture.path(arena, "state/" ++ STORE_FILE);
    const repo = try fixture.path(arena, "repo");
    try fixture.tmp.dir.createDirPath(testing.io, "repo/.ymir");
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{
            .sub_path = "repo/.ymir/settings.json",
            .data = "{net_allow: [\"b.example\", \"a.example:22\"]}",
        },
    );
    const first = try trust(arena, testing.io, store_path, try fixture.path(arena, "repo/sub"), 1);
    try testing.expectEqual(@as(usize, 2), first.hosts.?.len);
    const answer = try check(arena, testing.io, store_path, repo, .{});
    try testing.expect(answer.trusted);
    try testing.expectEqual(@as(usize, 2), answer.hosts.?.len);
    try testing.expectEqualStrings("a.example:22", answer.hosts.?[0]);
    try testing.expectEqualStrings("b.example", answer.hosts.?[1]);
    try testing.expectEqualStrings("a.example:22", answer.tree().trusted.?[0]);
    // The repository changes its list: the trust in force keeps the old one until a new trust.
    try fixture.tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "repo/.ymir/settings.json", .data = "{\"net_allow\": [\"c.example\"]}" },
    );
    try testing.expectEqual(
        @as(usize, 2),
        (try check(arena, testing.io, store_path, repo, .{})).hosts.?.len,
    );
    _ = try trust(arena, testing.io, store_path, repo, 2);
    const again = try check(arena, testing.io, store_path, repo, .{});
    try testing.expectEqual(@as(usize, 1), again.hosts.?.len);
    try testing.expectEqualStrings("c.example", again.hosts.?[0]);
    // No file: no hosts. A process-only root: every host. Untrusted: the shared file narrows.
    const other = try trust(arena, testing.io, store_path, try fixture.path(arena, "other"), 3);
    try testing.expectEqual(@as(usize, 0), other.hosts.?.len);
    const process = try check(arena, testing.io, store_path, repo, .{ .list = repo });
    try testing.expect(process.hosts == null);
    const fresh = try check(arena, testing.io, try fixture.path(arena, "state/none.db"), repo, .{});
    try testing.expect(fresh.tree() == .untrusted);
}
