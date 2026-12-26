//! The session host: one per user. One loop thread accepts local clients on a Unix socket,
//! answers `initialize`, starts one runner per active session and routes requests, replies
//! and events between clients and runners. Event lines of a runner go to the subscribers as
//! they came (only their leading `seq` is read). Snapshot and replay reads and session forks
//! run on the pool, so a long read never stops the loop.
//!
//! Clients and runners live in fixed slot arrays. What outlives a request (a forwarded call, a
//! backlog line, an ask, a pool job, a loop token) keeps a slot index and its generation, never
//! a pointer, so a slot that was freed and used again is found stale.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const c = std.c;
const loop_root = @import("../loop/root.zig");
pub const Loop = loop_root.Loop;
pub const Pool = loop_root.Pool;
pub const Event = loop_root.Event;
pub const Token = loop_root.Token;
pub const fd_module = loop_root.fd;
const unix_socket = loop_root.unix_socket;
pub const transport = @import("../loop/host_transport.zig");
pub const frame = @import("../wire/frame.zig");
pub const members_module = @import("../wire/members.zig");
pub const Member = members_module.Member;
const scan = @import("../wire/scan.zig");
pub const methods = @import("../wire/methods.zig");
const errors = @import("../wire/errors.zig");
const codec = @import("../wire/codec.zig");
const protocol = @import("../wire/protocol.zig");
const grammars_table = @import("../syntax/licences.zig");
pub const session_module = @import("../session/session.zig");
pub const highlight_module = @import("../syntax/highlight.zig");
const project = @import("../platform/project.zig");
const WriterLock = @import("../session/lock.zig").WriterLock;
const file_holder = @import("../session/lock.zig").file_holder;
pub const paths = @import("../platform/paths.zig");
pub const process = @import("../process/root.zig");
/// The agent backends of a session; the tags are the wire names.
pub const Clock = @import("../clock.zig").Clock;
pub const runners = @import("runners.zig");
pub const work = @import("work.zig");
pub const records = @import("records.zig");
pub const subagents = @import("subagents.zig");
const workflows = @import("workflows.zig");
pub const session_index = @import("session_index.zig");
const inbox = @import("inbox.zig");
const plans = @import("plans.zig");
const project_settings = @import("project_settings.zig");
const session_read = @import("session_read.zig");
pub const model_catalog = @import("model_catalog.zig");
pub const provider_settings = @import("provider_settings.zig");
pub const pool_settings = @import("pool_settings.zig");
pub const plugin_settings = @import("plugin_settings.zig");
pub const vcs_ops = @import("vcs_ops.zig");
pub const wal_fold = @import("wal_fold.zig");
pub const peer = @import("peer.zig");
pub const gui_ops = @import("gui_ops.zig");
const keep_awake = @import("keep_awake.zig");
const Bell = @import("../subagent/bell.zig");
const Prep = @import("../subagent/prep.zig");
const store = @import("../store/store.zig");
const sqlite = @import("../store/sqlite.zig");
const ymir_db_module = @import("../store/ymir_db.zig");
const prices = @import("../spend/prices.zig");

pub const Fd = c.fd_t;
/// The value of a slot without a file: -1, or the invalid handle on Windows.
pub const FD_NONE: Fd = if (builtin.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else -1;
pub const ErrorKind = errors.ErrorKind;
pub const Level = methods.Level;

/// The product version of this build (`-Dversion`, shared/Version.zig), or `dev`.
pub const VERSION: []const u8 = @import("build_options").version;
pub const PROTOCOL_VERSION: i64 = 1;
/// `capabilities.limits.queue`: the prompts a session queues.
pub const QUEUE: u32 = 64;
pub const EVENT_PREFIX = session_module.EVENT_PREFIX;
pub const SOCKET_FILE = "server.sock";
/// `<state_root>/run/host/server.lock`: the host holds it while it runs, so a second host for
/// the same state folder stops before it listens.
pub const STATE_LOCK_FILE = "server.lock";

pub const CLIENTS_MAX: u32 = 256;
pub const RUNNERS_MAX: u32 = 256;
pub const PROJECTS_MAX: u32 = 64;
/// Sessions one client subscribes at once.
pub const SUBS_MAX: u32 = 64;
/// Top-level members of one message or of its params.
pub const MEMBERS_MAX: u32 = 256;
/// A client message with more top-level members gets invalid_request (01 §6.1).
pub const TOP_MEMBERS_MAX: u32 = 32;
pub const CALLS_MAX: u32 = 65536;
/// Answers kept for `client_request_id` replays; past it new ones are not kept.
pub const RETRIES_MAX: u32 = 4096;
/// Asks kept; past it the resolved ones are dropped.
pub const ASKS_MAX: u32 = 4096;
pub const SESSION_ID_MAX: u32 = 128;

const EVENTS_PER_WAIT = 64;
const READS_PER_EVENT = 16;
const WRITES_PER_FLUSH = 64;
const ACCEPTS_PER_EVENT = 64;
/// Shutdown: how long the host waits for its runners to exit after their sockets close.
const CLOSE_DEADLINE_NS: u64 = 2 * std.time.ns_per_s;
/// The idle check runs at least this often.
pub const IDLE_CHECK_MAX_NS: u64 = 30 * std.time.ns_per_s;
pub const IDLE_CHECK_MIN_NS: u64 = 100 * std.time.ns_per_ms;
/// Grace period before a `--exit-when-empty` host stops once the last client disconnects.
pub const EMPTY_EXIT_GRACE_NS: u64 = 500 * std.time.ns_per_ms;
/// What a loop token names. The token holds the kind, a slot, its generation and a part.
pub const Kind = enum(u5) {
    none,
    listener,
    client,
    runner_fd,
    runner_child,
    runner_timer,
    pool_signal,
    snapshot_job,
    fork_job,
    stop,
    idle_check,
    empty_exit,
    /// The subagents' bell: a ring for new request or mail rows.
    bell,
    /// The subagents' slice timer.
    subagents_slice,
    /// A worktree preparation job; the slot is the project, the part the job.
    subagent_prep,
    /// A subagent runner process; the slot is its process slot, the part the child's.
    subagent_child,
    /// A worktree cleanup check; the slot is the project, the part the job.
    subagent_clean,
    /// A subagent delete selection; the slot is the project.
    subagent_delete,
    model_catalog,
    runner_launch,
    /// `x-ymir/providers/list` or `x-ymir/providers/key` with no session.
    provider_settings,
    /// `x-ymir/providers/pool`: shared credential pool, failover rules and safety cap.
    pool_settings,
    /// `x-ymir/plugin/inspect` with no session, or `x-ymir/plugin/set`.
    plugin_settings,
    /// Off-loop read-only session op (`vcs/status`, `vcs/diff`, `x-ymir/fs/exists`,
    /// `x-ymir/grammars/status`) served without starting a runner.
    vcs_op,
    /// The WAL fold of an ended runner's database.
    wal_fold,
    /// A peer lookup of a running agent (`peer.zig`).
    peer_lookup,
};

const GEN_MASK: u32 = (1 << 28) - 1;
const SLOT_MASK: u64 = (1 << 24) - 1;

pub fn token(kind: Kind, slot: u32, gen: u32, part: u4) Token {
    assert(slot <= SLOT_MASK);
    return (@as(Token, @backingInt(kind)) << 56) | (@as(Token, slot) << 32) |
        (@as(Token, gen & GEN_MASK) << 4) | part;
}

pub const Decoded = struct { kind: Kind, slot: u32, gen: u32, part: u4 };

pub fn decode(value: Token) Decoded {
    return .{
        .kind = @fromBackingInt(@intCast(@as(u5, @truncate(value >> 56)))),
        .slot = @intCast((value >> 32) & SLOT_MASK),
        .gen = @intCast((value >> 4) & GEN_MASK),
        .part = @truncate(value),
    };
}

pub fn next_gen(gen: u32) u32 {
    return (gen + 1) & GEN_MASK;
}

/// A slot and the generation it had when the reference was taken.
pub const Ref = struct { slot: u32, gen: u32 };

/// How a runner without a process of the host ended (a starter's own report).
pub const Exit = struct { code: i64, signal: i64 };

pub const StartRequest = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    session: []const u8,
    /// A new session's working folder below the root; empty: the root.
    cwd: []const u8,
};

pub const Started = if (transport.is_windows) process.Child.Redirected else struct {
    /// The host's end of the runner's standard input and output: non-blocking, close-on-exec.
    fd: Fd,
    /// A wait right that the host takes when it attaches the child to its loop.
    pid: ?std.c.pid_t = null,
};

/// Starts runners. Production starts `ymir-server --run`; tests pass a starter of their own.
pub const Starter = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Runs on the launch task; the context must stay valid until host shutdown.
        /// Null: the runner did not start (nothing is left to clean).
        start: *const fn (context: *anyopaque, request: StartRequest) ?Started,
        /// How the runner of `session` ended, for a runner without a process; null: not known.
        exit: ?*const fn (context: *anyopaque, session: []const u8) ?Exit = null,
    };
};

pub const ProjectRoot = struct {
    id: []const u8,
    root: []const u8,
};

/// Closed set of host lifecycle scopes.
pub const HostScope = enum {
    /// Shared daemon at `<state_root>/run/host/server.sock`, guarded by
    /// `<state_root>/run/host/server.lock`.
    shared,
    /// Per-instance ephemeral host at `<listen_dir>/server.sock`, guarded by
    /// `<listen_dir>/server.lock`, removing its own listen folder on exit.
    ephemeral,
};

pub const Config = struct {
    /// The socket folder: `<listen_dir>/server.sock`; runner logs go here too.
    listen_dir: []const u8,
    scope: HostScope = .shared,
    projects: []const ProjectRoot = &.{},
    starter: Starter,
    clock: Clock,
    build: []const u8,
    /// Set only when the starter supplies an account usage reader.
    provider_usage: bool = false,
    version: []const u8 = VERSION,
    /// Real paths; a project there is refused (`project.check_root`).
    home: []const u8 = "",
    state_root: []const u8 = "",
    settings_file: []const u8 = "",
    /// The client author's name (USER).
    user: []const u8 = "local",
    /// Event bytes queued for one client before it resyncs.
    out_limit: u32 = frame.OUTPUT_BYTES_MAX,
    ready_timeout_ns: u64 = runners.READY_TIMEOUT_NS,
    idle_exit_ns: u64 = runners.IDLE_EXIT_NS,
    /// When > 0, stop the host once all clients disconnect (after at least one connected).
    empty_exit_ns: u64 = 0,
    reap_grace_ns: u64 = runners.REAP_GRACE_NS,
    /// The crash records folder of the host's children; empty: none.
    records_dir: []const u8 = "",
    /// Called once when the socket listens, before the first accept.
    ready: ?*const fn (context: ?*anyopaque, socket_path: []const u8) void = null,
    ready_context: ?*anyopaque = null,
    pool_threads: u32 = 4,
    /// The subagent runner binary (`<exe> --run --subagent`); empty: subagents do not start.
    subagent_exe: []const u8 = "",
    /// Dynamic runner executable path (un-resolved symlink or path) resolved freshly on every
    /// subagent spawn; empty: pin and run `subagent_exe`. Falls back to `subagent_exe` if missing.
    runner_bin: []const u8 = "",
    /// The environment of a subagent runner; the host adds the run's own entries.
    subagent_env: []const []const u8 = &.{},
    /// The state root that `--state` names ("": none). A subagent runner gets it as
    /// YMIR_STATE_DIR, as a session runner gets `--state`.
    state_dir: []const u8 = "",
    /// Where the host writes why it stopped with a failure; null: stderr.
    error_out: ?*std.Io.Writer = null,
    /// A fixed free-disk reading for the subagent cleaner's disk notices; null: the project's
    /// real volume.
    disk_free_bytes: ?u64 = null,
};

pub const Sub = struct {
    session: []u8,
    /// The last durable seq sent to the client.
    last: i64,
    /// The snapshot cutoff the runner's events must reach before deltas go out again.
    fence: ?i64 = null,
};

pub const Client = struct {
    live: bool = false,
    gen: u32 = 0,
    fd: Fd = FD_NONE,
    stream: transport.Stream = if (transport.is_windows) .{} else {},
    /// The API's client id (`c_<id>`): never reused, unlike a slot.
    id: u64 = 0,
    /// `reader`, `outbox` and `device` hold buffers. A closed slot keeps small buffers, so
    /// the next client of the slot connects without an allocation.
    held: bool = false,
    reader: frame.LineReader = undefined,
    outbox: frame.Outbox = undefined,
    write_watched: bool = false,
    answered: bool = false,
    initialized: bool = false,
    /// A framing error: close when the queue is sent.
    close_after: bool = false,
    level: Level = .drive,
    /// How the client reached the host. The host listens only on its local Unix socket.
    transport: Transport = .local,
    device: std.ArrayList(u8) = .empty,
    since: [24]u8 = undefined,
    since_len: u8 = 0,
    subs: std.ArrayList(Sub) = .empty,
    /// The projects whose sessions it listed: it hears of held mail in each of their sessions.
    listed: std.bit_set.Static(PROJECTS_MAX) = .empty,
};

pub const Transport = enum { local };

pub const Call = struct {
    client: Ref,
    runner: Ref,
    /// The client's id as JSON text.
    id: []u8,
    /// `session\nclient_request_id`; empty: none.
    retry: []u8,
    /// Only session/export can send more than one reply to a call.
    chunked: bool = false,
};

pub const Ask = struct {
    session: []u8,
    /// The runner's id as JSON text.
    id: []u8,
    /// The request line for a client; freed when resolved.
    line: []u8,
    sent: std.ArrayList(Ref) = .empty,
    resolved: bool = false,
};

var stop_requested: std.atomic.Value(bool) = .init(false);
var stop_loop: std.atomic.Value(?*Loop) = .init(null);
var stop_signal_id: std.atomic.Value(u8) = .init(0);

/// Thread-safe and safe in a signal handler: the running host stops after its current wake.
pub fn request_stop() void {
    stop_requested.store(true, .release);
    if (stop_loop.load(.acquire)) |loop| loop.signal(@intCast(stop_signal_id.load(.acquire)));
}

pub const Host = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    loop: *Loop,
    pool: *Pool,
    config: Config,
    /// Null: not listening yet.
    listener: ?Fd = null,
    pipe_listener: transport.Listener = if (transport.is_windows) .{} else {},
    clients: []Client = &.{},
    runners: []runners.Runner = &.{},
    launch_queue: std.Deque(u32) = .empty,
    launch_active: bool = false,
    next_client_id: u64 = 0,
    id: [18]u8 = undefined,
    wire: [16]u8 = undefined,
    started_ms: i64 = 0,
    projects: std.ArrayList(ProjectRoot) = .empty,
    calls: std.hash_map.Auto(u64, Call) = .empty,
    next_call: u64 = 0,
    asks: std.hash_map.Auto(u64, Ask) = .empty,
    next_ask: u64 = 0,
    retries: std.hash_map.String([]u8) = .empty,
    jobs: [work.SNAPSHOT_JOBS]work.SnapshotJob = @splat(.{}),
    forks: [work.FORK_JOBS]work.ForkJob = @splat(.{}),
    catalog_job: ?model_catalog.Job = null,
    catalog_refresh_job: ?model_catalog.RefreshJob = null,
    /// The last `model/list` of each project (`model_catalog.CACHE_TTL_NS`).
    catalog_cache: std.ArrayList(model_catalog.Cached) = .empty,
    provider_job: ?provider_settings.Job = null,
    pool_job: ?pool_settings.Job = null,
    plugin_job: ?plugin_settings.Job = null,
    vcs_ops: [vcs_ops.OPS_JOBS]vcs_ops.Job = @splat(.{}),
    wal_folds: [wal_fold.JOBS]wal_fold.Job = @splat(.{}),
    peer_jobs: [peer.JOBS]peer.Job = @splat(.{}),
    /// The subagents of each project, by project index; `PROJECTS_MAX` slots that never move.
    subagents: []subagents.Project = &.{},
    /// The last Settings > Subagents limits a client sent; a project that opens later gets them.
    subagent_limits: ?subagents.SentLimits = null,
    reaper: records.Reaper = .{},
    subagent_procs: []subagents.Proc = &.{},
    bell: ?Bell = null,
    bell_watch: Bell.Watch = .{},
    live_bytes: u32 = 0,
    live_lines: u32 = 0,
    /// Builds one outgoing line; reused.
    out: std.Io.Writer.Allocating,
    /// Unescaped strings of the message being handled; reset per message.
    arena: std.heap.ArenaAllocator,
    /// Shared built-in highlighter for snapshot items missing `x-ymir/highlight`.
    highlighter: ?*highlight_module.Highlighter = null,
    /// Global ymir.db opened lazily read-only for cold host stats and tree_cost; null when absent.
    ymir_db: ?sqlite.Db = null,
    db_pricer: prices.DbPricer = undefined,
    stopping: bool = false,
    failed: bool = false,
    had_client: bool = false,
    empty_exit_gen: u32 = 0,

    pub fn now_ms(h: *const Host) i64 {
        return h.config.clock.wall_ms();
    }

    /// Starts a new outgoing line.
    pub fn begin(h: *Host) *std.Io.Writer {
        h.out.clearRetainingCapacity();
        return &h.out.writer;
    }

    pub fn written(h: *Host) []const u8 {
        return h.out.written();
    }

    pub fn client(h: *Host, ref: Ref) ?*Client {
        if (ref.slot >= h.clients.len) return null;
        const entry = &h.clients[ref.slot];
        if (!entry.live or entry.gen != ref.gen) return null;
        return entry;
    }

    pub fn client_ref(h: *Host, slot: u32) Ref {
        return .{ .slot = slot, .gen = h.clients[slot].gen };
    }

    pub const YmirDb = struct {
        db: sqlite.Db,
        pricer: prices.Pricer,
    };

    /// Lazily opens `<state_root>/ymir.db` read-only for host-side cold stats and `tree_cost`.
    pub fn open_ymir_db(h: *Host) ?YmirDb {
        if (h.ymir_db) |ydb| {
            return .{ .db = ydb, .pricer = h.db_pricer.pricer() };
        }
        if (h.config.state_root.len == 0) return null;
        const path = paths.join(
            h.gpa,
            .native,
            &.{ h.config.state_root, ymir_db_module.FILE_NAME },
        ) catch return null;
        defer h.gpa.free(path);
        const path_z = h.gpa.dupeSentinel(u8, path, 0) catch return null;
        defer h.gpa.free(path_z);
        var refusal: store.Refusal = .{};
        const ydb = store.open(.ymir, path_z, .read_only, &refusal) catch return null;
        h.ymir_db = ydb;
        h.db_pricer = .{ .db = ydb, .gpa = h.gpa };
        return .{ .db = ydb, .pricer = h.db_pricer.pricer() };
    }
};

/// The wire id: the fnv64a hash of docs/api/schema-v1.json as 16 hex digits.
pub fn wire_id() [16]u8 {
    const schema = @embedFile("wire_schema");
    const hash = std.hash.Fnv1a_64.hash(schema);
    var out: [16]u8 = undefined;
    _ = std.mem.print(&out, "{x:0>16}", .{hash}) catch unreachable;
    return out;
}

/// Runs the host until `request_stop`. 0: a clean stop; 1: a failure (written to
/// `config.error_out`).
pub fn run(gpa: std.mem.Allocator, io: std.Io, config: Config) u8 {
    const socket_path = paths.join(
        gpa,
        .native,
        &.{ config.listen_dir, SOCKET_FILE },
    ) catch return fail(config.error_out, "out of memory");
    defer gpa.free(socket_path);
    if (!transport.is_windows) {
        // No fallback path: clients find the host only at this path.
        var path_error_buffer: [SOCKET_PATH_ERROR_BYTES]u8 = undefined;
        unix_socket.check_path(socket_path) catch |err| return fail(
            config.error_out,
            socket_path_text(&path_error_buffer, socket_path, err),
        );
    }
    std.Io.Dir.cwd().createDirPath(io, config.listen_dir) catch return fail(
        config.error_out,
        "cannot make the socket folder",
    );
    if (!transport.is_windows) {
        var dir_z: [std.fs.max_path_bytes:0]u8 = undefined;
        if (config.listen_dir.len < dir_z.len) {
            @memcpy(dir_z[0..config.listen_dir.len], config.listen_dir);
            dir_z[config.listen_dir.len] = 0;
            _ = c.chmod(&dir_z, 0o700);
        }
    }
    // Before the listen: a stale socket goes only while this host holds its lock.
    var state_lock: ?WriterLock = null;
    if (config.scope == .ephemeral or config.state_root.len > 0) {
        state_lock = take_state_lock(gpa, io, config) orelse return 1;
    }
    defer {
        if (state_lock) |*lock| lock.release();
        if (config.scope == .ephemeral) cleanup_ephemeral_dir(gpa, io, config);
    }
    const listener = if (transport.is_windows)
        FD_NONE
    else
        listen_socket(io, config.error_out, socket_path) orelse return 1;
    var listener_open = !transport.is_windows;
    defer if (!transport.is_windows and listener_open) fd_module.close(listener);

    var highlighter: highlight_module.Highlighter = .init(gpa, io, null);
    defer highlighter.deinit();
    var loop = Loop.init(gpa, io, config.clock, .{}) catch return fail(
        config.error_out,
        "no event loop",
    );
    defer loop.deinit();
    var pool = Pool.init(gpa, io, &loop, token(.pool_signal, 0, 0, 0), .{
        .threads = config.pool_threads,
        .jobs_max = work.SNAPSHOT_JOBS + work.FORK_JOBS + 4 * Prep.PREP_MAX,
    }) catch return fail(config.error_out, "no pool");
    defer pool.deinit();
    const signal_id = loop.signal_register(token(.stop, 0, 0, 0)) catch return fail(
        config.error_out,
        "no stop signal",
    );
    stop_signal_id.store(signal_id, .release);
    stop_loop.store(&loop, .release);
    defer stop_loop.store(null, .release);

    var h: Host = .{
        .gpa = gpa,
        .io = io,
        .loop = &loop,
        .pool = &pool,
        .config = config,
        .listener = if (transport.is_windows) null else listener,
        .out = .init(gpa),
        .arena = .init(gpa),
        .highlighter = &highlighter,
        .wire = wire_id(),
        .started_ms = config.clock.wall_ms(),
    };
    defer h.out.deinit();
    defer h.arena.deinit();
    var id_bytes: [8]u8 = undefined;
    io.random(&id_bytes);
    _ = std.mem.print(
        &h.id,
        "h_{x:0>16}",
        .{std.mem.readInt(u64, &id_bytes, .little)},
    ) catch unreachable;
    h.clients = gpa.alloc(Client, CLIENTS_MAX) catch return fail(config.error_out, "out of memory");
    defer gpa.free(h.clients);
    for (h.clients) |*entry| entry.* = .{};
    h.runners = gpa.alloc(runners.Runner, RUNNERS_MAX) catch return fail(
        config.error_out,
        "out of memory",
    );
    defer gpa.free(h.runners);
    for (h.runners) |*entry| entry.* = .{};
    defer host_free(&h);
    h.subagents = gpa.alloc(subagents.Project, PROJECTS_MAX) catch return fail(
        config.error_out,
        "out of memory",
    );
    defer gpa.free(h.subagents);
    subagents.init_table(h.subagents);
    h.subagent_procs = gpa.alloc(subagents.Proc, subagents.PROCS_MAX) catch return fail(
        config.error_out,
        "out of memory",
    );
    defer gpa.free(h.subagent_procs);
    for (h.subagent_procs) |*entry| entry.* = .{};
    subagents.start(&h);
    var clean_stop = false;
    defer if (clean_stop) records.finish(gpa, io, config.records_dir);
    // After `work.wait_all`: no preparation job is left on the pool.
    defer h.reaper.join();
    defer subagents.stop(&h);
    for (config.projects) |entry| {
        add_project(&h, entry.id, entry.root) catch return fail(config.error_out, "out of memory");
    }

    var pipe_path: [@import("../loop/named_pipe.zig").NAME_MAX]u8 = undefined;
    const address = if (transport.is_windows) address: {
        const source = if (config.scope == .shared and config.state_root.len > 0)
            config.state_root
        else
            config.listen_dir;
        h.pipe_listener.name = @import("../loop/named_pipe.zig").name_for(source) catch
            return fail(config.error_out, "cannot name the pipe");
        const n = std.unicode.utf16LeToUtf8(&pipe_path, h.pipe_listener.name.slice()) catch
            return fail(config.error_out, "cannot encode the pipe name");
        pipe_listen(&h, true) catch |err| return fail(config.error_out, switch (err) {
            error.PipeNameTaken => "another process owns the pipe name",
            else => "cannot listen on the pipe",
        });
        break :address pipe_path[0..n];
    } else address: {
        loop.watch_fd(listener, .{ .read = true }, token(.listener, 0, 0, 0)) catch return fail(
            config.error_out,
            "cannot watch the listener",
        );
        break :address socket_path;
    };
    records.start(gpa, io, config.records_dir);
    if (config.scope == .shared) recover_subagent_roots(&h);
    if (config.ready) |ready| ready(config.ready_context, address);
    runners.arm_idle_check(&h);

    const setting = keep_awake.setting_at_start(gpa, io, config.settings_file);
    var power: keep_awake.Controller = .{};
    defer power.release();
    var events: [EVENTS_PER_WAIT]Event = undefined;
    // The stop is consumed when the loop ends: a later run in the same process starts again.
    defer stop_requested.store(false, .release);
    while (!h.failed and !stop_requested.load(.acquire)) {
        if (setting == .when_working) power.update(setting, active_runs(&h), loop.now_ns());
        const ready_events = loop.wait(&events, null) catch {
            h.failed = true;
            break;
        };
        for (ready_events) |ev| {
            dispatch(&h, ev);
            if (h.stopping) break;
        }
        flush_all(&h);
        if (h.stopping) break;
        h.reaper.schedule(h.io, h.config.records_dir);
    }

    // Shutdown: no new client; the clients close; the runners read EOF and exit; a runner
    // still running after the deadline is killed with its group.
    if (transport.is_windows) {
        h.pipe_listener.close();
    } else {
        loop.unwatch_fd(listener) catch |err| std.log.warn(
            "host: the listener unwatch failed: {t}",
            .{err},
        );
        fd_module.close(listener);
        listener_open = false;
        std.Io.Dir.cwd().deleteFile(io, socket_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("host: the socket file was not removed: {t}", .{err}),
        };
    }
    h.stopping = true;
    // On Windows named pipes, overlapped writes started by flush_all need a brief drain so
    // shutdown replies and closing notifications reach clients before their handles close.
    if (transport.is_windows) {
        const drain_deadline = loop.now_ns() +| (200 * std.time.ns_per_ms);
        var drain_rounds: u32 = 0;
        while (drain_rounds < 256) : (drain_rounds += 1) {
            var pending_writes = false;
            for (h.clients) |*entry| {
                if (entry.live and
                    (entry.stream.write_op.pending or entry.outbox.pending_bytes() > 0))
                {
                    pending_writes = true;
                    break;
                }
            }
            if (!pending_writes) break;
            const now = loop.now_ns();
            if (now >= drain_deadline) break;
            const ready_events = loop.wait(&events, drain_deadline - now) catch break;
            for (ready_events) |ev| {
                if (decode(ev.token).kind == .client) dispatch(&h, ev);
            }
            flush_all(&h);
        }
    }
    for (h.clients, 0..) |*entry, slot| {
        if (entry.live) client_close(&h, @intCast(slot));
        client_release(&h, @intCast(slot));
    }
    for (h.runners, 0..) |*entry, slot| {
        if (entry.state == .live) runners.gone(&h, @intCast(slot), "the host stopped", false);
    }
    work.cancel_all(&h);
    runners.submit_launches(&h);
    const deadline = loop.now_ns() +| CLOSE_DEADLINE_NS;
    var rounds: u32 = 0;
    while (runners.any_process(&h) and rounds < 10_000) : (rounds += 1) {
        const now = loop.now_ns();
        if (now >= deadline) break;
        const ready_events = loop.wait(&events, deadline - now) catch break;
        for (ready_events) |ev| dispatch(&h, ev);
    }
    // Kill and reap the children we already own even if the pool will not stop.
    // Launching slots stay reserved for the jobs that still own their results.
    runners.release_owned(&h);
    work.wait_all(&h) catch |err| {
        // A pool task can still use the host's storage: no teardown may free it.
        std.log.err("host: the pool did not stop in time: {t}", .{err});
        std.process.exit(1);
    };
    clean_stop = !h.failed;
    return if (h.failed) 1 else 0;
}

/// Only running work counts, not idle session processes, UI reads or sleeping subagents.
fn active_runs(h: *const Host) u32 {
    var count: u32 = 0;
    for (h.subagents) |*project_slot| {
        if (!project_slot.open) continue;
        for (project_slot.scheduler.actor.entries.items) |entry| {
            if (entry.run.state == .queued or entry.run.state == .running) count += 1;
        }
    }
    for (h.runners) |entry| {
        if (entry.state == .live and (entry.turn_open or entry.command_active)) count += 1;
    }
    return count;
}

/// The bytes of a socket path message: the path, its length and the limit.
const SOCKET_PATH_ERROR_BYTES = std.fs.max_path_bytes + 128;

/// Why the host cannot listen on `path`: the text of `unix_socket.check_path`'s error.
pub fn socket_path_text(
    buffer: *[SOCKET_PATH_ERROR_BYTES]u8,
    path: []const u8,
    err: unix_socket.PathError,
) []const u8 {
    const shown = path[0..@min(path.len, std.fs.max_path_bytes)];
    return switch (err) {
        error.SocketPathTooLong => std.mem.print(
            buffer,
            "the socket path {s} has {d} bytes; a Unix socket path holds at most {d}: pass a " ++
                "shorter --state or --listen",
            .{ shown, path.len, unix_socket.PATH_MAX },
        ) catch unreachable,
        error.SocketPathEmpty => "the socket path is empty",
        error.SocketPathHasZero => "the socket path has a zero byte",
    };
}

/// Writes `message` as one line to `error_out` (null: stderr). Returns the failure code 1.
fn fail(error_out: ?*std.Io.Writer, message: []const u8) u8 {
    var buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(std.Options.debug_io, &buffer);
    const out = error_out orelse &stderr.interface;
    // The error output is the last report: a failed write has nowhere else to go.
    out.print("ymir-server: {s}\n", .{message}) catch |err| switch (err) {
        error.WriteFailed => return 1,
    };
    out.flush() catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return 1;
}

/// Takes `<state_root>/run/host/server.lock` (shared) or `<listen_dir>/server.lock` (ephemeral).
/// Null: another host holds it, or it cannot be made (the failure is written).
fn take_state_lock(gpa: std.mem.Allocator, io: std.Io, config: Config) ?WriterLock {
    const folder = if (config.scope == .ephemeral)
        gpa.dupe(u8, config.listen_dir) catch {
            _ = fail(config.error_out, "out of memory");
            return null;
        }
    else
        paths.join(gpa, .native, &.{ config.state_root, "run", "host" }) catch {
            _ = fail(config.error_out, "out of memory");
            return null;
        };
    defer gpa.free(folder);
    std.Io.Dir.cwd().createDirPath(io, folder) catch {
        _ = fail(config.error_out, "cannot make the host's run folder");
        return null;
    };
    const lock_path = paths.join(gpa, .native, &.{ folder, STATE_LOCK_FILE }) catch {
        _ = fail(config.error_out, "out of memory");
        return null;
    };
    defer gpa.free(lock_path);
    return WriterLock.acquire_file(gpa, lock_path) catch |err| switch (err) {
        error.OutOfMemory => {
            _ = fail(config.error_out, "out of memory");
            return null;
        },
        error.Busy => {
            var buffer: [std.fs.max_path_bytes + 128]u8 = undefined;
            const pid = file_holder(gpa, lock_path);
            const target = if (config.scope == .ephemeral) config.listen_dir else config.state_root;
            const message = std.mem.print(
                &buffer,
                "another host (pid {d}) serves the state folder {s}",
                .{ pid, target },
            ) catch "another host serves the state folder";
            _ = fail(config.error_out, message);
            return null;
        },
    };
}

/// Removes an ephemeral host's private lock file, empty records folder, and listen folder on exit.
fn cleanup_ephemeral_dir(gpa: std.mem.Allocator, io: std.Io, config: Config) void {
    const cwd = std.Io.Dir.cwd();
    if (paths.join(gpa, .native, &.{ config.listen_dir, STATE_LOCK_FILE })) |lock_path| {
        defer gpa.free(lock_path);
        cwd.deleteFile(io, lock_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.debug("host: ephemeral lock cleanup skipped: {t}", .{err}),
        };
    } else |_| {}
    if (config.records_dir.len > 0) {
        cwd.deleteTree(io, config.records_dir) catch |err| {
            std.log.debug("host: ephemeral records cleanup skipped: {t}", .{err});
        };
    }
    cwd.deleteDir(io, config.listen_dir) catch |err| switch (err) {
        error.FileNotFound, error.DirNotEmpty => {},
        else => std.log.debug("host: ephemeral dir cleanup skipped: {t}", .{err}),
    };
}

/// Listens on `path`. A socket file that no host answers is stale and goes; one that a host
/// answers is refused.
fn listen_socket(io: std.Io, error_out: ?*std.Io.Writer, path: []const u8) ?Fd {
    var attempt: u32 = 0;
    while (attempt < 2) : (attempt += 1) {
        const fd = unix_socket.listen(path) catch |err| switch (err) {
            error.AddressInUse => {
                if (unix_socket.connect(path)) |probe| {
                    fd_module.close(probe);
                    _ = fail(error_out, "another host listens on the socket");
                    return null;
                } else |_| {}
                // A stale file that stays makes the next listen fail, which reports it.
                std.Io.Dir.cwd().deleteFile(io, path) catch |delete_err| switch (delete_err) {
                    error.FileNotFound => {},
                    else => std.log.warn(
                        "host: the stale socket file was not removed: {t}",
                        .{delete_err},
                    ),
                };
                continue;
            },
            else => {
                _ = fail(error_out, "cannot listen on the socket");
                return null;
            },
        };
        // Clients accept only a private socket: owner read and write, nothing else.
        var path_z: [std.fs.max_path_bytes:0]u8 = undefined;
        if (std.mem.printSentinel(&path_z, "{s}", .{path}, 0)) |text| {
            if (builtin.os.tag != .windows) _ = c.chmod(text, 0o600);
        } else |_| {}
        return fd;
    }
    _ = fail(error_out, "cannot listen on the socket");
    return null;
}

pub fn add_project(h: *Host, id: []const u8, root: []const u8) error{OutOfMemory}!void {
    const id_copy = try h.gpa.dupe(u8, id);
    errdefer h.gpa.free(id_copy);
    const root_copy = try h.gpa.dupe(u8, root);
    errdefer h.gpa.free(root_copy);
    try h.projects.append(h.gpa, .{ .id = id_copy, .root = root_copy });
}

/// Recover only projects that had an open scheduler. A registered root alone does not
/// start one. A later session runner can open a scheduler for that root.
fn recover_subagent_roots(h: *Host) void {
    const roots_bytes_max = PROJECTS_MAX * (std.fs.max_path_bytes + 1);
    const contents = (records.read_subagent_roots(
        h.gpa,
        h.io,
        h.config.records_dir,
        roots_bytes_max,
    ) catch |err| {
        std.log.warn("host: the subagent roots record was not read: {t}", .{err});
        return;
    }) orelse return;
    defer h.gpa.free(contents);

    var lines = std.mem.tokenizeScalar(u8, contents, '\n');
    for (0..PROJECTS_MAX) |_| {
        const root = lines.next() orelse break;
        const index = for (h.projects.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.root, root)) break @as(u32, @intCast(index));
        } else register_root(h, root) orelse continue;
        _ = subagents.open(h, index, .recover);
    }
}

fn host_free(h: *Host) void {
    h.launch_queue.deinit(h.gpa);
    var calls = h.calls.valueIterator();
    while (calls.next()) |call| call_free(h, call.*);
    h.calls.deinit(h.gpa);
    var asks = h.asks.valueIterator();
    while (asks.next()) |entry| ask_free(h, entry);
    h.asks.deinit(h.gpa);
    var retries = h.retries.iterator();
    while (retries.next()) |entry| {
        h.gpa.free(entry.key_ptr.*);
        h.gpa.free(entry.value_ptr.*);
    }
    h.retries.deinit(h.gpa);
    for (h.projects.items) |entry| {
        h.gpa.free(entry.id);
        h.gpa.free(entry.root);
    }
    h.projects.deinit(h.gpa);
    model_catalog.deinit_cache(h);
    if (h.ymir_db) |*ydb| ydb.close();
    h.ymir_db = null;
}

pub fn call_free(h: *Host, call: Call) void {
    h.gpa.free(call.id);
    h.gpa.free(call.retry);
}

pub fn ask_free(h: *Host, entry: *Ask) void {
    h.gpa.free(entry.session);
    h.gpa.free(entry.id);
    h.gpa.free(entry.line);
    entry.sent.deinit(h.gpa);
}

fn dispatch(h: *Host, ev: Event) void {
    const d = decode(ev.token);
    switch (d.kind) {
        .listener => if (!transport.is_windows) accept_all(h),
        .client => {
            if (transport.is_windows) {
                if (h.pipe_listener.handle != null and h.pipe_listener.key == ev.token) {
                    pipe_accept(h, d.slot, ev);
                    return;
                }
            }
            if (d.slot >= h.clients.len) return;
            const entry = &h.clients[d.slot];
            if (!entry.live or entry.gen != d.gen) return;
            if (transport.is_windows) {
                client_completion(h, d.slot, ev);
            } else switch (ev.kind) {
                .readable => client_readable(h, d.slot),
                .writable => flush(h, d.slot),
                else => {},
            }
        },
        .runner_fd => runners.on_fd(h, d.slot, d.gen, ev),
        .runner_child => runners.on_child(h, d.slot, d.gen, ev),
        .runner_timer => runners.on_timer(h, d.slot, d.gen, d.part),
        .pool_signal => work.on_pool(h),
        .stop => h.stopping = true,
        .idle_check => runners.on_idle_check(h),
        .empty_exit => {
            if (d.gen == h.empty_exit_gen and h.had_client and live_clients(h) == 0) {
                h.stopping = true;
            }
        },
        .bell => subagents.on_bell(h),
        .subagents_slice => subagents.on_slice(h),
        .subagent_child => subagents.on_child(h, d.slot, d.gen, ev),
        else => {},
    }
}

fn accept_all(h: *Host) void {
    const listener = h.listener orelse return;
    var count: u32 = 0;
    while (count < ACCEPTS_PER_EVENT) : (count += 1) {
        const fd = (unix_socket.accept(listener) catch {
            // A failed accept (fds exhausted) drops that peer only; the listener stays.
            return;
        }) orelse return;
        const slot = for (h.clients, 0..) |*entry, index| {
            if (!entry.live) break @as(u32, @intCast(index));
        } else {
            fd_module.close(fd);
            continue;
        };
        const entry = &h.clients[slot];
        init_client(h, slot, fd) catch {
            fd_module.close(fd);
            continue;
        };
        entry.gen = next_gen(entry.gen);
        h.loop.watch_fd(fd, .{ .read = true }, token(.client, slot, entry.gen, 0)) catch {
            client_close(h, slot);
            continue;
        };
    }
}

fn init_client(h: *Host, slot: u32, fd: Fd) error{OutOfMemory}!void {
    const entry = &h.clients[slot];
    if (!entry.held) {
        entry.reader = try frame.LineReader.init(h.gpa, frame.MESSAGE_BYTES_MAX);
        entry.outbox = .init(client_outbox_limit(h));
        entry.held = true;
    }
    entry.reader.reset();
    entry.outbox.reset();
    entry.device.clearRetainingCapacity();
    h.next_client_id += 1;
    entry.live = true;
    entry.fd = fd;
    entry.id = h.next_client_id;
    note_client_connected(h);
}

fn live_clients(h: *const Host) u32 {
    var count: u32 = 0;
    for (h.clients) |entry| {
        if (entry.live) count += 1;
    }
    return count;
}

fn note_client_connected(h: *Host) void {
    h.had_client = true;
    h.empty_exit_gen = next_gen(h.empty_exit_gen);
}

fn maybe_arm_empty_exit(h: *Host) void {
    if (h.stopping or h.config.empty_exit_ns == 0 or !h.had_client) return;
    if (live_clients(h) > 0) return;
    h.empty_exit_gen = next_gen(h.empty_exit_gen);
    if (h.loop.timer_after(
        h.config.empty_exit_ns,
        token(.empty_exit, 0, h.empty_exit_gen, 0),
    )) |_| {} else |err| {
        std.log.warn("host: empty-exit timer failed; stopping now: {t}", .{err});
        h.stopping = true;
    }
}

/// Reserve the next generation before associating the handle. Its IOCP key cannot change
/// when the instance becomes a client. If full, a closing client reopens the listener.
fn pipe_listen(h: *Host, first: bool) transport.Listener.Error!void {
    if (h.stopping or h.pipe_listener.handle != null) return;
    for (h.clients, 0..) |*entry, index| {
        if (entry.live) continue;
        entry.gen = next_gen(entry.gen);
        try h.pipe_listener.arm(h.loop, first, token(.client, @intCast(index), entry.gen, 0));
        return;
    }
}

fn rearm_pipe(h: *Host) void {
    if (h.pipe_listener.name.len == 0) return;
    pipe_listen(h, false) catch |err| {
        std.log.err("host: cannot reopen the pipe listener: {t}", .{err});
        h.failed = true;
    };
}

fn pipe_accept(h: *Host, slot: u32, ev: Event) void {
    const named_pipe = @import("../loop/named_pipe.zig");
    const fd = h.pipe_listener.take(ev) catch {
        h.pipe_listener.close();
        rearm_pipe(h);
        return;
    };
    var owned = true;
    defer if (owned) named_pipe.close(fd);
    if (!(named_pipe.client_is_same_user(fd) catch false)) {
        std.log.warn("host: refused a pipe client whose user could not be verified", .{});
        rearm_pipe(h);
        return;
    }
    init_client(h, slot, fd) catch {
        rearm_pipe(h);
        return;
    };
    const entry = &h.clients[slot];
    entry.stream.open(h.loop, fd, fd, ev.token, .already_associated) catch unreachable;
    owned = false;
    rearm_pipe(h);
    client_read_next(h, slot);
}

fn client_read_next(h: *Host, slot: u32) void {
    const entry = &h.clients[slot];
    if (entry.close_after) return;
    const space = entry.reader.writable(h.gpa) catch {
        client_close(h, slot);
        return;
    };
    entry.stream.read(space) catch client_close(h, slot);
}

fn client_completion(h: *Host, slot: u32, ev: Event) void {
    if (ev.kind != .completion) return;
    const entry = &h.clients[slot];
    if (entry.stream.read_op.finish(ev)) {
        if (ev.status != 0 or ev.bytes == 0) return client_close(h, slot);
        if (!client_bytes(h, slot, ev.bytes)) return;
        client_read_next(h, slot);
    } else if (entry.stream.write_op.finish(ev)) {
        if (ev.status != 0 or ev.bytes == 0) return client_close(h, slot);
        entry.outbox.consume(ev.bytes);
    }
    flush(h, slot);
}

/// Replies always go out; only events count against `out_limit`. The outbox bound is above
/// it by two whole messages, so a reply never fails while events still fit.
fn client_outbox_limit(h: *const Host) u32 {
    const total: u64 = @as(u64, h.config.out_limit) + 2 * @as(u64, frame.MESSAGE_BYTES_MAX) + 64 *
        1024;
    return @intCast(@min(total, std.math.maxInt(u32)));
}

fn client_readable(h: *Host, slot: u32) void {
    var reads: u32 = 0;
    while (reads < READS_PER_EVENT) : (reads += 1) {
        const entry = &h.clients[slot];
        if (entry.close_after) break;
        const space = entry.reader.writable(h.gpa) catch {
            client_close(h, slot);
            return;
        };
        const count = c.read(entry.fd, space.ptr, space.len);
        if (count < 0) {
            switch (c.errno(count)) {
                .AGAIN => break,
                .INTR => continue,
                else => {
                    client_close(h, slot);
                    return;
                },
            }
        }
        if (count == 0) {
            client_close(h, slot);
            return;
        }
        if (!client_bytes(h, slot, @intCast(count))) return;
    }
    flush(h, slot);
}

fn client_bytes(h: *Host, slot: u32, count: u32) bool {
    const gen = h.clients[slot].gen;
    h.clients[slot].reader.commit(count);
    var lines: u32 = 0;
    while (lines <= frame.MESSAGE_BYTES_MAX) : (lines += 1) {
        const live = &h.clients[slot];
        const next = live.reader.next();
        switch (next.status) {
            .more => break,
            .too_long => {
                reply_error(
                    h,
                    .{ .slot = slot, .gen = gen },
                    "null",
                    .invalid_request,
                    "message too large",
                );
                live.close_after = true;
                break;
            },
            .line => {
                if (is_blank(next.line)) continue;
                handle(h, .{ .slot = slot, .gen = gen }, next.line);
                // The line may have closed the client: its buffers are gone.
                if (h.client(.{ .slot = slot, .gen = gen }) == null) return false;
            },
        }
    }
    return true;
}

fn is_blank(line: []const u8) bool {
    for (line) |byte| {
        if (byte != ' ' and byte != '\t' and byte != '\r') return false;
    }
    return true;
}

/// Sends what the client's outbox holds; the rest waits for writable.
pub fn flush(h: *Host, slot: u32) void {
    const entry = &h.clients[slot];
    if (!entry.live) return;
    if (transport.is_windows) {
        if (entry.stream.write_op.pending) return;
        const pending = entry.outbox.pending();
        if (pending.len > 0) {
            entry.stream.write(pending) catch client_close(h, slot);
        } else if (entry.close_after) client_close(h, slot);
        return;
    }
    var writes: u32 = 0;
    while (entry.outbox.pending_bytes() > 0 and writes < WRITES_PER_FLUSH) : (writes += 1) {
        const pending = entry.outbox.pending();
        const count = c.write(entry.fd, pending.ptr, pending.len);
        if (count < 0) {
            switch (c.errno(count)) {
                .AGAIN => break,
                .INTR => continue,
                else => {
                    client_close(h, slot);
                    return;
                },
            }
        }
        entry.outbox.consume(@intCast(count));
    }
    const want_write = entry.outbox.pending_bytes() > 0;
    if (want_write != entry.write_watched) {
        h.loop.watch_fd(
            entry.fd,
            .{ .read = true, .write = want_write },
            token(.client, slot, entry.gen, 0),
        ) catch {
            client_close(h, slot);
            return;
        };
        entry.write_watched = want_write;
    }
    if (entry.close_after and !want_write) client_close(h, slot);
}

pub fn flush_all(h: *Host) void {
    for (h.clients, 0..) |*entry, slot| {
        if (entry.live and entry.outbox.pending_bytes() > 0 and
            !entry.write_watched) flush(h, @intCast(slot));
    }
}

/// Closes the client: its pending snapshot jobs are cancelled and the other subscribers of
/// its sessions get presence without it. Its slot is stale from here.
pub fn client_close(h: *Host, slot: u32) void {
    const entry = &h.clients[slot];
    if (!entry.live) return;
    work.snapshot_cancel(h, h.client_ref(slot), null, false);
    if (transport.is_windows) {
        entry.live = false;
        rearm_pipe(h);
        entry.stream.close();
    } else {
        h.loop.unwatch_fd(entry.fd) catch |err| std.log.warn(
            "host: a client unwatch failed: {t}",
            .{err},
        );
        fd_module.close(entry.fd);
        entry.live = false;
    }
    // A buffer that grew past its first size goes back; the slot keeps the small ones.
    if (entry.reader.buffer.len > frame.READER_BYTES_INITIAL or
        entry.outbox.bytes.capacity > frame.READER_BYTES_INITIAL or
        entry.device.capacity > DEVICE_BYTES_KEPT) client_release(h, slot);
    var subs = entry.subs;
    entry.subs = .empty;
    for (subs.items) |sub| presence_changed(h, sub.session);
    for (subs.items) |sub| h.gpa.free(sub.session);
    subs.deinit(h.gpa);
    const live = &h.clients[slot];
    live.* = .{
        .gen = live.gen,
        .held = live.held,
        .reader = live.reader,
        .outbox = live.outbox,
        .device = live.device,
    };
    maybe_arm_empty_exit(h);
}

/// The most device-name bytes a closed slot keeps allocated.
const DEVICE_BYTES_KEPT = 256;

/// Frees the buffers of a closed slot.
fn client_release(h: *Host, slot: u32) void {
    const entry = &h.clients[slot];
    assert(!entry.live);
    if (entry.held) {
        entry.reader.deinit(h.gpa);
        entry.outbox.deinit(h.gpa);
        entry.held = false;
    }
    entry.device.deinit(h.gpa);
    entry.device = .empty;
}

/// Queues one line for the client. A client whose outbox is full of replies is too slow to
/// keep: it is closed.
pub fn push_line(h: *Host, ref: Ref, line: []const u8) void {
    const entry = h.client(ref) orelse return;
    entry.outbox.push(h.gpa, line) catch client_close(h, ref.slot);
}

// Message handling.

/// One JSON-RPC message of a client. Only top-level members are read; params pass on as
/// they came.
pub fn handle(h: *Host, ref: Ref, line: []const u8) void {
    handle_request(h, ref, line, .allowed);
}

const LaunchAccess = enum { allowed, failed };

/// Replay the backlog without trying the failed launch again.
pub fn handle_after_failed_launch(h: *Host, ref: Ref, line: []const u8) void {
    handle_request(h, ref, line, .failed);
}

fn handle_request(h: *Host, ref: Ref, line: []const u8, launch: LaunchAccess) void {
    _ = h.arena.reset(.retain_capacity);
    const entry = h.client(ref) orelse return;
    var list_buffer: [TOP_MEMBERS_MAX]Member = undefined;
    const list = members_module.members(line, &list_buffer) catch |err| {
        switch (err) {
            error.NotAnObject => if (is_json(line))
                reply_error(h, ref, "null", .invalid_request, "not a JSON-RPC message")
            else
                reply_error(h, ref, "null", .parse, "not JSON"),
            error.TooManyMembers => reply_error(
                h,
                ref,
                "null",
                .invalid_request,
                "too many members",
            ),
            else => reply_error(h, ref, "null", .parse, "not JSON"),
        }
        return;
    };
    var id: []const u8 = "null";
    const id_member = members_module.find(list, "id");
    if (id_member) |member| {
        if (!(member.kind == .string or (member.kind == .number and is_integer(member.value)))) {
            reply_error(h, ref, "null", .invalid_request, "id must be a string or an integer");
            return;
        }
        id = member.value;
    }
    const method = string_member(h, list, "method") orelse {
        if (members_module.find(list, "result") != null or
            members_module.find(list, "error") != null)
        {
            if (id_member) |member| {
                if (member.kind == .string) {
                    const key = members_module.string(member, h.arena.allocator()) catch return;
                    runners.answer(h, ref, key, list);
                }
            }
            return;
        }
        reply_error(h, ref, id, .invalid_request, "no method");
        return;
    };
    // Null for a method the API does not name: the runner answers it.
    const index = methods.find(method);
    if (id_member == null) {
        if (index == .initialized and entry.answered) entry.initialized = true;
        return;
    }
    var params_buffer: [MEMBERS_MAX]Member = undefined;
    const params = object_members(list, "params", &params_buffer);
    if (index == .initialize) {
        if (entry.answered) {
            reply_error(h, ref, id, .invalid_request, "already initialized");
            return;
        }
        const version = int_member(params, "protocol_version") orelse 0;
        if (version < 1) {
            reply_error(h, ref, id, .invalid_params, "protocol_version: an integer of at least 1");
            return;
        }
        client_level(h, ref, params);
        reply_initialize(h, ref, id, @min(version, PROTOCOL_VERSION));
        if (h.client(ref)) |still| still.answered = true;
        return;
    }
    if (!entry.initialized) {
        reply_error(h, ref, id, .not_initialized, "send initialize and initialized first");
        return;
    }
    // First: a client below the method's level registers no project root either.
    if (!allowed(h, ref, id, index, params)) return;
    if (index) |known_index| {
        if (methods.get(known_index).served == .none) {
            reply_unsupported(h, ref, id, method);
            return;
        }
        if (model_catalog.changes_models(known_index)) model_catalog.forget(h);
    }
    if (index == .@"fs/read") {
        // File contents must not go into the mutation retry cache.
        if (members_module.find(params, "client_request_id") != null) {
            reply_error(h, ref, id, .invalid_params, "fs/read does not accept client_request_id");
            return;
        }
    }
    if (index == .@"session/export") {
        // The reply stream does not go into the mutation retry cache.
        if (members_module.find(params, "client_request_id") != null) {
            return reply_error(h, ref, id, .invalid_params, "export does not accept a retry id");
        }
        // A long id is repeated on every chunk; keep the whole stream below the outbox limit.
        if (id.len > 1024) return reply_error(h, ref, "null", .invalid_request, "id too long");
        if (string_member(h, params, "session") == null)
            return reply_error(h, ref, id, .invalid_params, "session: expected a session id");
    }
    if (index == .@"x-ymir/usage") {
        if (!h.config.provider_usage) {
            reply_unsupported(h, ref, id, method);
            return;
        }
        // Do not let a caller reuse a mutation reply or put account data in the retry cache.
        if (members_module.find(params, "client_request_id") != null) {
            reply_error(h, ref, id, .invalid_params, "usage does not accept client_request_id");
            return;
        }
    }
    var known: ?u32 = null;
    if (string_member(h, params, "root")) |root| {
        known = register_root(h, root) orelse {
            reply_error(h, ref, id, .invalid_params, "root: not a project folder");
            return;
        };
    }
    if (index == .@"session/create") return create_session(h, ref, id, params, known);
    if (index == .@"project/sessions" or index == .@"x-ymir/sessions/find") {
        const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
        const find = index == .@"x-ymir/sessions/find";
        return session_index.serve(h, ref, id, params, raw, known, if (find) .find else .list);
    }
    if (index == .@"plan/read") return plans.serve(h, ref, id, params, known);
    if (index) |host_index| switch (host_index) {
        inline .@"workflow/catalog",
        .@"workflow/get",
        .@"workflow/validate",
        .@"workflow/save",
        .@"workflow/start",
        .@"workflow/control",
        => |tag| {
            const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
            return workflows.serve(
                h,
                ref,
                id,
                @field(protocol.WorkflowMethod, @tagName(tag)),
                raw,
                known,
            );
        },
        .@"x-ymir/session/trash",
        .@"x-ymir/session/untrash",
        .@"x-ymir/session/reload",
        .@"x-ymir/sessions/open",
        .@"x-ymir/host/summary",
        .@"x-ymir/host/shutdown",
        .@"x-ymir/providers/pool",
        .@"x-ymir/subagents/cleanup",
        .@"x-ymir/subagents/limits",
        .@"x-ymir/worktree/create",
        .@"x-ymir/worktree/list",
        .@"x-ymir/worktree/branches",
        .@"x-ymir/worktree/remove",
        .@"x-ymir/worktree/merge",
        => {
            const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
            return switch (host_index) {
                .@"x-ymir/providers/pool" => pool_settings.submit(h, ref, id, raw),
                .@"x-ymir/session/trash" => gui_ops.serve_session_trash(h, ref, id, raw, known),
                .@"x-ymir/session/untrash" => gui_ops.serve_session_untrash(h, ref, id, raw, known),
                .@"x-ymir/session/reload" => serve_session_reload(h, ref, id, raw, params, known),
                .@"x-ymir/sessions/open" => gui_ops.serve_open_sessions(h, ref, id, raw),
                .@"x-ymir/host/summary" => gui_ops.serve_host_summary(h, ref, id, raw, known),
                .@"x-ymir/host/shutdown" => serve_host_shutdown(h, ref, id, params),
                .@"x-ymir/subagents/cleanup" => subagents.serve_cleanup(h, ref, id, raw),
                .@"x-ymir/subagents/limits" => subagents.serve_limits(h, ref, id, raw),
                .@"x-ymir/worktree/create" => gui_ops.serve_worktree_create(h, ref, id, raw, known),
                .@"x-ymir/worktree/list" => gui_ops.serve_worktree_list(h, ref, id, raw, known),
                .@"x-ymir/worktree/branches" => gui_ops.serve_worktree_branches(
                    h,
                    ref,
                    id,
                    raw,
                    known,
                ),
                .@"x-ymir/worktree/remove" => gui_ops.serve_worktree_remove(h, ref, id, raw, known),
                .@"x-ymir/worktree/merge" => gui_ops.serve_worktree_merge(h, ref, id, raw, known),
                else => unreachable,
            };
        },
        else => {},
    };
    const session = string_member(h, params, "session") orelse {
        reply_error(h, ref, id, .method_not_found, method);
        return;
    };
    if (runners.launching(h, session)) |slot| {
        // Reads of an admitted persisted DB do not wait on the runner's pipe: the client
        // sees the session, its settings, and older items while its runner starts.
        if (!h.runners[slot].creates_db) {
            const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
            if (index) |known_index| switch (known_index) {
                .@"session/subscribe" => if (work.snapshot_now(h, params)) {
                    return work.subscribe(h, ref, session, id, params, h.runners[slot].project);
                },
                .@"session/read" => return session_read.serve_read(
                    h,
                    ref,
                    id,
                    raw,
                    h.runners[slot].project,
                    session,
                    true,
                ),
                .@"settings/read" => return session_read.serve_settings(
                    h,
                    ref,
                    id,
                    raw,
                    h.runners[slot].project,
                    session,
                ),
                .@"session/items" => return work.serve_items(
                    h,
                    ref,
                    id,
                    raw,
                    h.runners[slot].project,
                    session,
                    .session,
                ),
                .@"session/stats" => return session_read.serve_stats(
                    h,
                    ref,
                    id,
                    raw,
                    h.runners[slot].project,
                    session,
                ),
                .@"queue/list" => return session_read.serve_queue_list(
                    h,
                    ref,
                    id,
                    raw,
                    h.runners[slot].project,
                    session,
                ),
                .@"subagents/list" => return subagents.serve_list(h, ref, id, session),
                .@"inbox/list" => return inbox.serve(h, ref, id, session),
                else => {},
            };
        }
        // Read-only project/VCS ops answer off-loop without waiting for the launching runner.
        if (index) |known_index| {
            const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
            if (vcs_op_kind(known_index)) |op_kind| {
                return vcs_ops.submit(h, ref, id, op_kind, h.runners[slot].project, session, raw);
            }
        }
        // A kept list answers at once; the runner's own list waits for its start.
        if (index == .@"model/list" and
            model_catalog.serve_cached(h, ref, id, h.runners[slot].project)) return;
        return runners.backlog_add(h, slot, ref, line);
    }
    if (index) |known_index| switch (known_index) {
        .@"model/list" => if (session.len == 0) {
            const project_index = project_settings.project_index(h, params, known) orelse
                return reply_error(h, ref, id, .not_found, "no such project");
            return switch (model_catalog.submit(h, ref, id, project_index)) {
                .taken => {},
                .busy => reply_overloaded(h, ref, id, "a model catalog read is in progress"),
            };
        } else if (launch != .failed and runners.runner_of(h, session) == null) {
            // No live runner: the project's list answers without a cold runner start.
            const project_index = session_project(h, session, params, known) orelse
                return reply_error(h, ref, id, .not_found, "no such session");
            return switch (model_catalog.submit(h, ref, id, project_index)) {
                .taken => {},
                .busy => reply_overloaded(h, ref, id, "a model catalog read is in progress"),
            };
        },
        .@"x-ymir/providers/list",
        .@"x-ymir/providers/key",
        .@"x-ymir/providers/custom",
        .@"x-ymir/providers/models",
        => if (session.len == 0) {
            const project_index = project_settings.project_index(h, params, known) orelse
                return reply_error(h, ref, id, .not_found, "no such project");
            const raw = members_module.find(list, "params").?.value;
            return provider_settings.submit(h, ref, id, known_index, raw, project_index);
        },
        .@"x-ymir/plugin/inspect" => if (session.len == 0) {
            const project_index = project_settings.project_index(h, params, known) orelse
                return reply_error(h, ref, id, .not_found, "no such project");
            return plugin_settings.submit(h, ref, id, known_index, "", project_index);
        },
        .@"x-ymir/plugin/set" => {
            const project_index = project_settings.project_index(h, params, known) orelse
                return reply_error(h, ref, id, .not_found, "no such project");
            const raw = members_module.find(list, "params").?.value;
            return plugin_settings.submit(h, ref, id, known_index, raw, project_index);
        },
        .@"session/read" => {
            if (idle_session_project(h, session, params, known, launch)) |target| {
                const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
                return session_read.serve_read(
                    h,
                    ref,
                    id,
                    raw,
                    target.project,
                    session,
                    target.held,
                );
            }
            if (runners.runner_of(h, session) == null) {
                return reply_error(h, ref, id, .not_found, "no such session");
            }
        },
        .@"session/stats" => {
            if (idle_session_project(h, session, params, known, launch)) |target| {
                const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
                return session_read.serve_stats(h, ref, id, raw, target.project, session);
            }
            if (runners.runner_of(h, session) == null) {
                return reply_error(h, ref, id, .not_found, "no such session");
            }
        },
        .@"queue/list" => {
            if (idle_session_project(h, session, params, known, launch)) |target| {
                const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
                return session_read.serve_queue_list(h, ref, id, raw, target.project, session);
            }
            if (runners.runner_of(h, session) == null) {
                return reply_error(h, ref, id, .not_found, "no such session");
            }
        },
        .@"settings/read" => {
            const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
            if (session.len == 0) {
                return project_settings.serve(h, ref, id, known_index, params, raw, known);
            }
            if (idle_session_project(h, session, params, known, launch)) |target| {
                return session_read.serve_settings(h, ref, id, raw, target.project, session);
            }
            if (runners.runner_of(h, session) == null) {
                return reply_error(h, ref, id, .not_found, "no such session");
            }
        },
        .@"settings/write" => if (session.len == 0) {
            const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
            return project_settings.serve(h, ref, id, known_index, params, raw, known);
        },
        .@"session/fork" => return work.fork(h, ref, id, session, params, known),
        .@"subagents/start" => return start_subagent(h, ref, id, session, params),
        .@"subagents/list" => return subagents.serve_list(h, ref, id, session),
        .@"inbox/list" => return inbox.serve(h, ref, id, session),
        .@"subagents/cancel" => return subagents.serve_action(h, ref, id, session, .cancel),
        .@"subagents/pause" => return subagents.serve_action(h, ref, id, session, .pause),
        .@"subagents/resume" => return subagents.serve_action(h, ref, id, session, .@"resume"),
        .@"subagents/discard" => return subagents.serve_action(h, ref, id, session, .discard),
        .@"subagents/set_model" => return subagents.serve_set_model(h, ref, id, session, params),
        .@"session/unsubscribe" => return unsubscribe(h, ref, session, id),
        .@"participants/list" => return participants(h, ref, session, id),
        .@"session/close" => {
            const force = members_module.find(params, "force");
            if (force) |value| switch (value.kind) {
                .true, .false => {},
                else => return reply_error(h, ref, id, .invalid_params, "force: a boolean"),
            };
            return close_session(h, ref, session, id, force != null and force.?.kind == .true);
        },
        // Admission comes before any database read. A reader never starts a runner.
        .@"session/subscribe" => return work.subscribe(h, ref, session, id, params, known),
        .@"session/items" => {
            const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
            if (idle_session_project(h, session, params, known, launch)) |target| {
                return work.serve_items(h, ref, id, raw, target.project, session, .session);
            }
            if (runners.runner_of(h, session) == null) {
                if (launch != .failed) {
                    if (run_project(h, session, params, known)) |project_index| {
                        return work.serve_items(h, ref, id, raw, project_index, session, .run);
                    }
                }
                return reply_error(h, ref, id, .not_found, "no such session");
            }
        },
        .@"vcs/status",
        .@"vcs/diff",
        .@"x-ymir/fs/exists",
        .@"x-ymir/grammars/status",
        .@"x-ymir/git/panel",
        .@"x-ymir/git/action",
        => |op| if (runners.runner_of(h, session) == null or op == .@"x-ymir/git/panel" or
            op == .@"x-ymir/git/action")
        {
            if (launch == .failed) return reply_error(h, ref, id, .not_found, "no such session");
            const project_index = session_project(h, session, params, known) orelse
                return reply_error(h, ref, id, .not_found, "no such session");
            const raw = if (members_module.find(list, "params")) |m| m.value else "{}";
            return vcs_ops.submit(
                h,
                ref,
                id,
                vcs_op_kind(known_index).?,
                project_index,
                session,
                raw,
            );
        },
        else => {},
    };
    if (launch == .failed) return reply_error(h, ref, id, .not_found, "no such session");
    const live = runners.runner_of(h, session);
    const slot = live orelse start: {
        const project_index = session_project(h, session, params, known) orelse
            return reply_error(h, ref, id, .not_found, "no such session");
        const reserved = runners.runner_for(h, project_index, session, "", .request);
        break :start reserved orelse return reply_error(h, ref, id, .not_found, "no such session");
    };
    // Admission errors take precedence. Release a new reservation before rejecting usage.
    if (index == .@"x-ymir/usage") {
        if (!usage_project_matches(h, h.runners[slot].project, params, known)) {
            if (live == null) runners.cancel_last_reservation(h, slot);
            return reply_error(h, ref, id, .not_found, "no such session in this project");
        }
    }
    if (!h.runners[slot].ready) {
        runners.backlog_add(h, slot, ref, line);
        runners.submit_launches(h);
        return;
    }
    if (index == .@"turn/start" and !h.runners[slot].queue_update) {
        const before = members_module.find(params, "before");
        if (before != null and before.?.kind != .null) {
            return reply_error(h, ref, id, .invalid_params, OLD_RUNNER_BEFORE);
        }
    }
    runners.forward(h, ref, slot, id, method, params, index == .@"session/export");
}

const OLD_RUNNER_BEFORE = "the runner of this session is older than the host and cannot put a " ++
    "message in front of another one; send it without `before`";

fn vcs_op_kind(index: methods.Index) ?vcs_ops.OpKind {
    return switch (index) {
        .@"vcs/status" => .vcs_status,
        .@"vcs/diff" => .vcs_diff,
        .@"x-ymir/fs/exists" => .fs_exists,
        .@"x-ymir/grammars/status" => .grammars_status,
        .@"x-ymir/git/panel" => .git_panel,
        .@"x-ymir/git/action" => .git_action,
        else => null,
    };
}

fn is_json(text: []const u8) bool {
    const start = scan.skip_whitespace(text, 0);
    if (start >= text.len) return false;
    // A text that does not scan is not JSON: that is the answer.
    const end = scan.value_end(text, start) catch return false;
    return scan.skip_whitespace(text, end) == text.len;
}

fn is_integer(text: []const u8) bool {
    for (text, 0..) |byte, index| {
        if (byte == '-' and index == 0) continue;
        if (byte < '0' or byte > '9') return false;
    }
    return text.len > 0;
}

/// A string member's text (unescaped into the message arena); null when absent or not a string.
pub fn string_member(h: *Host, list: []const Member, name: []const u8) ?[]const u8 {
    const member = members_module.find(list, name) orelse return null;
    // A member that is no string (or does not unescape) counts as absent: the callers refuse
    // a missing member with their own text.
    return members_module.string(member, h.arena.allocator()) catch null;
}

/// An integer member; null when absent or not an integer.
pub fn int_member(list: []const Member, name: []const u8) ?i64 {
    const member = members_module.find(list, name) orelse return null;
    // A member that is no integer counts as absent, as in `string_member`.
    return members_module.integer(member) catch null;
}

/// The members of an object member; empty when absent or not an object.
pub fn object_members(list: []const Member, name: []const u8, out: []Member) []Member {
    const member = members_module.find(list, name) orelse return out[0..0];
    if (member.kind != .object) return out[0..0];
    return members_module.members(member.value, out) catch out[0..0];
}

// Replies.

pub fn quote(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try std.json.Stringify.encodeJsonString(text, .{}, w);
}

pub fn write_at(h: *Host, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var buffer: [24]u8 = undefined;
    try w.writeByte('"');
    try w.writeAll(session_module.rfc3339_ms(&buffer, h.now_ms()));
    try w.writeByte('"');
}

pub fn reply_error(h: *Host, ref: Ref, id: []const u8, kind: ErrorKind, message: []const u8) void {
    reply_error_extra(h, ref, id, kind, message, "");
}

/// `extra`: more `data` members as JSON text, each with its leading comma.
pub fn reply_error_extra(
    h: *Host,
    ref: Ref,
    id: []const u8,
    kind: ErrorKind,
    message: []const u8,
    extra: []const u8,
) void {
    const w = h.begin();
    write_error(w, id, kind, message, extra) catch return;
    push_line(h, ref, h.written());
}

pub fn write_error(
    w: *std.Io.Writer,
    id: []const u8,
    kind: ErrorKind,
    message: []const u8,
    extra: []const u8,
) std.Io.Writer.Error!void {
    try w.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":",
        .{ id, kind.code() },
    );
    try quote(w, message);
    try w.print(",\"data\":{{\"kind\":\"{s}\"{s}}}}}}}", .{ @tagName(kind), extra });
}

fn reply_unsupported(h: *Host, ref: Ref, id: []const u8, method: []const u8) void {
    const w = h.begin();
    (struct {
        fn build(
            out: *std.Io.Writer,
            id_text: []const u8,
            name: []const u8,
        ) std.Io.Writer.Error!void {
            try out.print(
                "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":",
                .{ id_text, ErrorKind.unsupported.code() },
            );
            try out.writeAll("\"not served by this runner yet\"");
            try out.writeAll(",\"data\":{\"kind\":\"unsupported\",\"capability\":");
            try quote(out, name);
            try out.writeAll("}}}");
        }
    }).build(w, id, method) catch return;
    push_line(h, ref, h.written());
}

pub fn reply_overloaded(h: *Host, ref: Ref, id: []const u8, message: []const u8) void {
    var extra: [48]u8 = undefined;
    const text = std.mem.print(
        &extra,
        ",\"retry_after_ms\":{d}",
        .{work.RETRY_MS},
    ) catch unreachable;
    reply_error_extra(h, ref, id, .overloaded, message, text);
}

/// `x-ymir/host/shutdown`: stops the host cleanly after flushing the reply and optional
/// `x-ymir/host/closing` notifications to other connected clients.
fn serve_host_shutdown(h: *Host, ref: Ref, id: []const u8, params: []const Member) void {
    const close_member = members_module.find(params, "close_clients");
    if (close_member) |value| switch (value.kind) {
        .true, .false => {},
        else => return reply_error(h, ref, id, .invalid_params, "close_clients: a boolean"),
    };
    const close_clients = close_member != null and close_member.?.kind == .true;
    reply_raw(h, ref, id, .result, "{\"ok\":true}");
    if (close_clients) {
        const notice =
            "{\"jsonrpc\":\"2.0\",\"method\":\"x-ymir/host/closing\"," ++
            "\"params\":{\"close_clients\":true}}";
        for (h.clients, 0..) |*entry, slot| {
            if (!entry.live or !entry.initialized) continue;
            if (slot == ref.slot and entry.gen == ref.gen) continue;
            push_line(h, h.client_ref(@intCast(slot)), notice);
        }
    }
    h.stopping = true;
}

/// The member of a JSON-RPC reply that holds its value.
pub const ReplyKind = enum { result, @"error" };

/// `{"jsonrpc":"2.0","id":ID,"KIND":VALUE}` with VALUE as JSON text.
pub fn reply_raw(h: *Host, ref: Ref, id: []const u8, kind: ReplyKind, value: []const u8) void {
    const w = h.begin();
    w.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"{s}\":{s}}}",
        .{ id, @tagName(kind), value },
    ) catch return;
    push_line(h, ref, h.written());
}

pub fn reply_session(h: *Host, ref: Ref, id: []const u8, session: []const u8) void {
    const w = h.begin();
    (struct {
        fn build(
            out: *std.Io.Writer,
            id_text: []const u8,
            name: []const u8,
        ) std.Io.Writer.Error!void {
            try out.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"session\":", .{id_text});
            try quote(out, name);
            try out.writeAll("}}");
        }
    }).build(w, id, session) catch return;
    push_line(h, ref, h.written());
}

pub fn write_author(h: *Host, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try write_local_author(w, h.config.user);
}

/// The author of a client on the local socket: the OS user. An empty user name is `local`.
fn write_local_author(w: *std.Io.Writer, user: []const u8) std.Io.Writer.Error!void {
    const name = if (user.len > 0) user else "local";
    try w.writeAll("{\"id\":");
    try w.writeAll("\"local:");
    try std.json.Stringify.encodeJsonStringChars(name, .{}, w);
    try w.writeAll("\",\"name\":");
    try quote(w, name);
    try w.writeAll(",\"via\":\"local\"}");
}

fn client_level(h: *Host, ref: Ref, params: []const Member) void {
    const entry = h.client(ref) orelse return;
    const level = string_member(h, params, "level") orelse "";
    // Only view lowers the level; another word gets drive.
    entry.level = switch (std.meta.stringToEnum(Level, level) orelse .drive) {
        .view => .view,
        .mail, .drive, .admin => .drive,
    };
    var info_buffer: [MEMBERS_MAX]Member = undefined;
    const info = object_members(params, "client_info", &info_buffer);
    const name = string_member(h, info, "name") orelse "";
    entry.device.clearRetainingCapacity();
    entry.device.appendSlice(h.gpa, name) catch entry.device.clearRetainingCapacity();
    if (entry.since_len == 0) {
        const text = session_module.rfc3339_ms(&entry.since, h.now_ms());
        entry.since_len = @intCast(text.len);
    }
}

fn write_grammar_licence(
    w: *std.Io.Writer,
    row: protocol.GrammarLicence,
    comma: bool,
) std.Io.Writer.Error!void {
    if (comma) try w.writeByte(',');
    try w.writeAll("{\"name\":");
    try quote(w, row.name);
    try w.writeAll(",\"version\":");
    try quote(w, row.version);
    try w.writeAll(",\"licence\":");
    try quote(w, row.licence);
    try w.writeAll(",\"repo\":");
    try quote(w, row.repo);
    if (row.installed) try w.writeAll(",\"installed\":true");
    if (row.local) try w.writeAll(",\"local\":true");
    try w.writeByte('}');
}

fn reply_initialize(h: *Host, ref: Ref, id: []const u8, version: i64) void {
    const entry = h.client(ref) orelse return;
    const w = h.begin();
    write_initialize(h, w, entry, id, version) catch return;
    push_line(h, ref, h.written());
}

fn write_initialize(
    h: *Host,
    w: *std.Io.Writer,
    entry: *const Client,
    id: []const u8,
    version: i64,
) std.Io.Writer.Error!void {
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"protocol_version\":{d},\"server" ++
        "_info\":{{\"name\":\"ymir-server\",\"version\":", .{ id, version });
    try quote(w, h.config.version);
    try w.writeAll(",\"backend\":\"ymir\",\"build\":");
    try quote(w, h.config.build);
    try w.print(",\"wire\":\"{s}\",\"pid\":{d},\"started\":{d},\"grammars\":[", .{
        &h.wire, process_id(), h.started_ms,
    });
    var gram_count: usize = 0;
    for (grammars_table.GRAMMARS) |row| {
        try write_grammar_licence(w, row, gram_count > 0);
        gram_count += 1;
    }
    if (h.config.state_root.len > 0) {
        var gram_arena: std.heap.ArenaAllocator = .init(h.gpa);
        defer gram_arena.deinit();
        const ga = gram_arena.allocator();
        if (std.fs.path.join(ga, &.{ h.config.state_root, "grammars" })) |groot| {
            if (grammars_table.read_installed(ga, h.io, groot)) |installed| {
                for (installed) |row| {
                    try write_grammar_licence(w, row, gram_count > 0);
                    gram_count += 1;
                }
            } else |_| {}
        } else |_| {}
    }
    try w.print("]}},\"client\":{{\"id\":\"c_{d}\",\"author\":", .{entry.id});
    try write_author(h, w);
    try w.print(",\"level\":\"{s}\"}},\"capabilities\":{{\"methods\":[", .{@tagName(entry.level)});
    for (methods.advertised_for(h.config.provider_usage), 0..) |name, index| {
        if (index > 0) try w.writeByte(',');
        try quote(w, name);
    }
    try w.print("],\"events\":[],\"limits\":{{\"message_bytes\":{d},\"queue\":{d}}}," ++
        "\"queue_cancel_images\":true,\"queue_update\":true}}," ++
        "\"host\":{{\"id\":\"{s}\",\"projects\":[", .{
        frame.MESSAGE_BYTES_MAX, QUEUE, &h.id,
    });
    for (h.projects.items, 0..) |entry_project, index| {
        if (index > 0) try w.writeByte(',');
        try w.writeAll("{\"id\":");
        try quote(w, entry_project.id);
        try w.writeAll(",\"name\":");
        try quote(w, std.fs.path.basename(entry_project.root));
        try w.writeAll(",\"root\":");
        try quote(w, entry_project.root);
        try w.writeByte('}');
    }
    try w.writeAll("]}}}");
}

test "runner: provider usage capability is opt-in in the initialize reply" {
    const gpa = std.testing.allocator;
    var h: Host = .{
        .gpa = gpa,
        .io = std.testing.io,
        .loop = undefined,
        .pool = undefined,
        .config = .{ .listen_dir = "", .starter = undefined, .clock = undefined, .build = "test" },
        .id = @splat('a'),
        .wire = @splat('b'),
        .out = .init(gpa),
        .arena = .init(gpa),
    };
    defer h.out.deinit();
    defer h.arena.deinit();
    const entry: Client = .{};
    for ([_]bool{ false, true }) |enabled| {
        h.config.provider_usage = enabled;
        const writer = h.begin();
        try write_initialize(&h, writer, &entry, "1", PROTOCOL_VERSION);
        const found = std.mem.find(u8, h.written(), "\"x-ymir/usage\"") != null;
        try std.testing.expectEqual(enabled, found);
    }
}

// reference: src/vendor/grammars/grammars.txt:4 (odin, its repository, revision and licence) and
// src/syntax_tree/licences.odin:60-61 (the version is the first 8 characters of a revision, the
// repository gets "github.com/"), :65-67 (the odin queries row).
test "host: the initialize reply lists the built-in grammars with their licences" {
    const gpa = std.testing.allocator;
    var h: Host = .{
        .gpa = gpa,
        .io = std.testing.io,
        .loop = undefined,
        .pool = undefined,
        .config = .{ .listen_dir = "", .starter = undefined, .clock = undefined, .build = "test" },
        .id = @splat('a'),
        .wire = @splat('b'),
        .out = .init(gpa),
        .arena = .init(gpa),
    };
    defer h.out.deinit();
    defer h.arena.deinit();
    const entry: Client = .{};
    const writer = h.begin();
    try write_initialize(&h, writer, &entry, "1", PROTOCOL_VERSION);
    const line = h.written();
    const odin = "{\"name\":\"odin\",\"version\":\"d2ca8efb\",\"licence\":\"MIT\"," ++
        "\"repo\":\"github.com/tree-sitter-grammars/tree-sitter-odin\"}";
    try std.testing.expect(std.mem.find(u8, line, odin) != null);
    const queries = "{\"name\":\"odin queries\",\"version\":\"0.3.16\",\"licence\":\"MIT\"," ++
        "\"repo\":\"github.com/zed-extensions/odin\"}";
    try std.testing.expect(std.mem.find(u8, line, queries) != null);
    // The reply stays one JSON value with the list inside server_info.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const reply = try std.json.parseFromSliceLeaky(
        struct { result: protocol.InitializeResult },
        arena.allocator(),
        line,
        .{ .ignore_unknown_fields = true },
    );
    const grammars = reply.result.server_info.grammars;
    try std.testing.expectEqual(
        std.enums.values(grammars_table.Builtin).len + grammars_table.QUERIES.len,
        grammars.len,
    );
}

// reference: src/syntax_tree/store_test.odin:96-98 (local grammar) and :119-121 (installed
// grammar); fields and sort order: src/syntax_tree/licences.odin:78-102.
test "host: the initialize reply lists installed and local grammars from the store" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const state_root = try tmp.dir.realPathFileAlloc(io, ".", alloc);

    try tmp.dir.createDirPath(io, "grammars/mine/local");
    try tmp.dir.writeFile(io, .{
        .sub_path = "grammars/mine/local/meta.json",
        .data = "{\"name\":\"Mine\",\"licence\":\"MIT\"," ++
            "\"repo\":\"https://github.com/example/mine\"}",
    });
    try tmp.dir.createDirPath(io, "grammars/fixture/1");
    try tmp.dir.writeFile(io, .{
        .sub_path = "grammars/fixture/1/meta.json",
        .data = "{\"name\":\"Fixture\",\"version\":\"1\",\"licence\":\"MIT\"," ++
            "\"queries_licence\":\"Apache-2.0\"," ++
            "\"repo\":\"https://github.com/example/fixture\"}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "grammars/index.json",
        .data = "{\"langs\":{\"fixture\":{\"version\":\"1\"}," ++
            "\"mine\":{\"version\":\"9\"}," ++
            "\"kotlin\":{\"version\":\"1852ea17b7f60fb3f9d84e0b1555d56b46b39fb1\"}}}",
    });

    var h: Host = .{
        .gpa = gpa,
        .io = io,
        .loop = undefined,
        .pool = undefined,
        .config = .{
            .listen_dir = "",
            .state_root = state_root,
            .starter = undefined,
            .clock = undefined,
            .build = "test",
        },
        .id = @splat('a'),
        .wire = @splat('b'),
        .out = .init(gpa),
        .arena = .init(gpa),
    };
    defer h.out.deinit();
    defer h.arena.deinit();
    const entry: Client = .{};
    const writer = h.begin();
    try write_initialize(&h, writer, &entry, "1", PROTOCOL_VERSION);
    const reply = try std.json.parseFromSliceLeaky(
        struct { result: protocol.InitializeResult },
        alloc,
        h.written(),
        .{ .ignore_unknown_fields = true },
    );
    const all = reply.result.server_info.grammars;
    const base = grammars_table.GRAMMARS.len;
    try std.testing.expectEqual(base + 3, all.len);
    const installed = all[base..];
    // Sorted by name: Fixture, Kotlin, Mine (local mine overrides index mine).
    try std.testing.expectEqualStrings("Fixture", installed[0].name);
    try std.testing.expectEqualStrings("1", installed[0].version);
    try std.testing.expectEqualStrings(
        "MIT (parser); Apache-2.0 (queries)",
        installed[0].licence,
    );
    try std.testing.expectEqualStrings("github.com/example/fixture", installed[0].repo);
    try std.testing.expect(installed[0].installed);
    try std.testing.expect(!installed[0].local);

    try std.testing.expectEqualStrings("Kotlin", installed[1].name);
    try std.testing.expectEqualStrings("1852ea17", installed[1].version);
    try std.testing.expectEqualStrings("MIT (parser); MIT (queries)", installed[1].licence);
    try std.testing.expectEqualStrings("github.com/fwcd/tree-sitter-kotlin", installed[1].repo);
    try std.testing.expect(installed[1].installed);
    try std.testing.expect(!installed[1].local);

    try std.testing.expectEqualStrings("Mine", installed[2].name);
    try std.testing.expectEqualStrings("local", installed[2].version);
    try std.testing.expectEqualStrings("MIT", installed[2].licence);
    try std.testing.expectEqualStrings("github.com/example/mine", installed[2].repo);
    try std.testing.expect(installed[2].installed);
    try std.testing.expect(installed[2].local);
}

/// The client checks this pid against the link's server before it stops a stale host.
fn process_id() i64 {
    if (builtin.os.tag == .windows) return std.os.windows.GetCurrentProcessId();
    return c.getpid();
}

/// False: the client's level is under the method's (forbidden sent). A method the API does
/// not name passes: the runner answers method_not_found.
fn allowed(
    h: *Host,
    ref: Ref,
    id: []const u8,
    method: ?methods.Index,
    params: []const Member,
) bool {
    const index = method orelse return true;
    var level = methods.get(index).level;
    // settings/write of the project or the global layer reaches other sessions: admin.
    if (index == .@"settings/write") {
        const scope = string_member(h, params, "scope") orelse "";
        const session = string_member(h, params, "session") orelse "";
        if (session.len == 0 or std.meta.stringToEnum(protocol.WriteScope, scope) != .session)
            level = .admin;
    }
    // A local drive client is the session's user: it may call the admin methods.
    const need: Level = if (level == .admin) .drive else level;
    const entry = h.client(ref) orelse return false;
    if (@backingInt(entry.level) >= @backingInt(need)) return true;
    reply_forbidden(h, ref, id, level);
    return false;
}

/// forbidden with `data.need`, the least level of the method (ErrorData in the schema).
pub fn reply_forbidden(h: *Host, ref: Ref, id: []const u8, need: Level) void {
    var extra: [32]u8 = undefined;
    const text = std.mem.print(&extra, ",\"need\":\"{s}\"", .{@tagName(need)}) catch unreachable;
    reply_error_extra(h, ref, id, .forbidden, "this client may only read the session", text);
}

/// The project of an absolute root, registered on first use so later initialize replies list
/// it. Null: not an absolute folder, no project id can be made, or a refused folder (HOME
/// itself, or the state folder or a folder in it), checked before project.json is made.
fn register_root(h: *Host, root: []const u8) ?u32 {
    if (!paths.is_absolute(.native, root)) return null;
    // Every failure below is the one refusal the doc names: the client gets the same reply.
    const real = paths.real_path(h.gpa, h.io, root) catch return null;
    defer h.gpa.free(real);
    const probe_state: paths.FileSystemProbe = .{ .io = h.io };
    const top = paths.project_root(h.gpa, .native, real, probe_state.probe()) catch return null;
    defer h.gpa.free(top);
    project.check_root(top, h.config.home, h.config.state_root) catch |err| switch (err) {
        error.HomeFolder, error.StateFolder => return null,
    };
    var resolved = project.resolve(h.gpa, h.io, root, true) catch return null;
    defer resolved.deinit(h.gpa);
    for (h.projects.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.id, &resolved.id) or
            std.mem.eql(u8, entry.root, resolved.root)) return @intCast(index);
    }
    if (h.projects.items.len >= PROJECTS_MAX) return null;
    add_project(h, &resolved.id, resolved.root) catch return null;
    return @intCast(h.projects.items.len - 1);
}

/// The index of a registered project, by the id the host reports at initialize.
pub fn project_of_id(h: *const Host, id: []const u8) ?u32 {
    for (h.projects.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.id, id)) return @intCast(index);
    }
    return null;
}

pub fn valid_session_id(id: []const u8) bool {
    if (id.len == 0 or id.len > SESSION_ID_MAX) return false;
    for (id) |byte| {
        const ok = (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or
            (byte >= '0' and byte <= '9') or byte == '_' or byte == '-';
        if (!ok) return false;
    }
    return true;
}

const IdleSession = struct {
    project: u32,
    held: bool,
};

/// Returns the admitted project for a persisted session when no live ready runner owns it
/// (either no runner exists, or a runner is starting for an existing DB).
fn idle_session_project(
    h: *Host,
    session: []const u8,
    params: []const Member,
    known: ?u32,
    launch: LaunchAccess,
) ?IdleSession {
    if (runners.runner_of(h, session)) |slot| {
        const entry = &h.runners[slot];
        if (entry.ready or entry.creates_db) return null;
        return .{ .project = entry.project, .held = true };
    }
    if (launch == .failed) return null;
    const project_index = session_project(h, session, params, known) orelse return null;
    return .{ .project = project_index, .held = false };
}

/// The project that holds the session's session.db. `known`: the project the client named
/// with `root`; else params.project (an id) narrows the search.
pub fn session_project(h: *Host, session: []const u8, params: []const Member, known: ?u32) ?u32 {
    if (!valid_session_id(session)) return null;
    const hint = string_member(h, params, "project") orelse "";
    for (h.projects.items, 0..) |entry, index| {
        if (known) |k| {
            if (k != index) continue;
        } else if (hint.len > 0 and !std.mem.eql(u8, entry.id, hint)) continue;
        const path = session_module.db_path(h.gpa, entry.root, session) catch continue;
        defer h.gpa.free(path);
        std.Io.Dir.cwd().access(h.io, path, .{}) catch continue;
        return @intCast(index);
    }
    return null;
}

/// The project whose run folder holds the subagent run's session.db, with the same narrowing
/// as `session_project`. Only a reader takes it: a runner never opens a run as a session.
pub fn run_project(h: *Host, run_id: []const u8, params: []const Member, known: ?u32) ?u32 {
    if (!valid_session_id(run_id)) return null;
    const hint = string_member(h, params, "project") orelse "";
    for (h.projects.items, 0..) |entry, index| {
        if (known) |k| {
            if (k != index) continue;
        } else if (hint.len > 0 and !std.mem.eql(u8, entry.id, hint)) continue;
        const path = session_module.run_db_path(h.gpa, entry.root, run_id) catch continue;
        defer h.gpa.free(path);
        std.Io.Dir.cwd().access(h.io, path, .{}) catch continue;
        return @intCast(index);
    }
    return null;
}

/// The ordinary route can reuse a live runner by session ID before consulting project hints.
/// Do not serve account data from that runner if either hint names a different project.
fn usage_project_matches(h: *Host, project_index: u32, params: []const Member, known: ?u32) bool {
    if (known) |index| {
        if (index != project_index) return false;
    } else if (members_module.find(params, "root") != null) return false;
    if (members_module.find(params, "project") != null) {
        const hint = string_member(h, params, "project") orelse return false;
        return std.mem.eql(u8, hint, h.projects.items[project_index].id);
    }
    return true;
}

/// params.cwd when it is a folder below root: the session's working folder; empty: the root.
pub fn work_dir(h: *Host, params: []const Member, root: []const u8) []const u8 {
    const cwd = string_member(h, params, "cwd") orelse return "";
    return work_folder(h.arena.allocator(), h.io, cwd, root);
}

/// The real path of `cwd` when it is an existing folder below `root` (a real path); empty
/// otherwise. The real path has no `..` and no links, so neither leaves the root.
fn work_folder(arena: std.mem.Allocator, io: std.Io, cwd: []const u8, root: []const u8) []const u8 {
    if (!paths.is_absolute(.native, cwd)) return "";
    // A path that does not resolve is no working folder: the root.
    const real = paths.real_path(arena, io, cwd) catch return "";
    if (!paths.is_inside(.native, real, root) or paths.equal(.native, real, root)) return "";
    // A path that does not open as a folder is no working folder: the root.
    var dir = std.Io.Dir.cwd().openDir(io, real, .{}) catch return "";
    dir.close(io);
    return real;
}

test "host: a local client's author is the OS user; an empty user name is local" {
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try write_local_author(&w, "ann");
    const ann = "{\"id\":\"local:ann\",\"name\":\"ann\",\"via\":\"local\"}";
    try std.testing.expectEqualStrings(ann, w.buffered());
    w = .fixed(&buffer);
    try write_local_author(&w, "");
    const local = "{\"id\":\"local:local\",\"name\":\"local\",\"via\":\"local\"}";
    try std.testing.expectEqualStrings(local, w.buffered());
}

test "host: the working folder is the real path of a folder below the root; .. and a link out of the root are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/a");
    try tmp.dir.createDirPath(io, "root/b");
    try tmp.dir.createDirPath(io, "outside");
    const base = try paths.real_path(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const root = try paths.join(arena, .native, &.{ base, "root" });
    const b = try paths.join(arena, .native, &.{ root, "b" });
    try std.testing.expectEqualStrings(
        b,
        work_folder(arena, io, try paths.join(arena, .native, &.{ root, "a", "..", "b" }), root),
    );
    try std.testing.expectEqualStrings(
        "",
        work_folder(arena, io, try paths.join(arena, .native, &.{ root, "..", "outside" }), root),
    );
    try std.testing.expectEqualStrings("", work_folder(arena, io, root, root));
    try std.testing.expectEqualStrings(
        "",
        work_folder(arena, io, try paths.join(arena, .native, &.{ root, "missing" }), root),
    );
    try std.testing.expectEqualStrings("", work_folder(arena, io, "root/a", root));
    if (builtin.os.tag == .windows) return;
    try tmp.dir.symLink(
        io,
        try paths.join(arena, .native, &.{ base, "outside" }),
        "root/out",
        .{ .is_directory = true },
    );
    try std.testing.expectEqualStrings(
        "",
        work_folder(arena, io, try paths.join(arena, .native, &.{ root, "out" }), root),
    );
}

/// session/create {project | root, title}: a new session id; its runner starts now on ymir and
/// makes session.db. A title that is not empty goes to the index row and to the runner as a
/// session/update. The settings param is not applied here.
fn create_session(h: *Host, ref: Ref, id: []const u8, params: []const Member, known: ?u32) void {
    var want = string_member(h, params, "project") orelse "";
    if (known) |index| want = h.projects.items[index].id;
    const title = string_member(h, params, "title") orelse "";
    for (h.projects.items, 0..) |entry, index| {
        if (!std.mem.eql(u8, entry.id, want) and !(want.len == 0 and
            h.projects.items.len == 1)) continue;
        var session_buffer: [18]u8 = undefined;
        const session = new_session_id(h, &session_buffer, "s_");
        const cwd = work_dir(h, params, entry.root);
        const create: runners.AfterLaunch.Create = .{
            .client = ref,
            .id = id,
            .title = title,
        };
        _ = runners.start_session(h, @intCast(index), session, cwd, .{
            .create = create,
        }) orelse return finish_create(h, create, null);
        runners.submit_launches(h);
        return;
    }
    reply_error(h, ref, id, .not_found, "no such project");
}

pub fn finish_create(
    h: *Host,
    create: runners.AfterLaunch.Create,
    slot: ?u32,
) void {
    const runner_slot = slot orelse
        return reply_error(h, create.client, create.id, .internal, runners.START_FAILED);
    const runner = &h.runners[runner_slot];
    session_index.created(h, runner.project, .{
        .id = runner.session,
        .title = create.title,
        .at_ms = h.now_ms(),
    });
    if (create.title.len > 0) runners.send_title(h, runner_slot, create.title);
    reply_session(h, create.client, create.id, runner.session);
}

/// subagents/start {session, task, plan?, step?, model?}: a run of the session's project that the
/// session
/// started; the reply's `session` is the run id. The run is admitted before the reply; its
/// worktree and its runner come later, off the request path.
fn start_subagent(
    h: *Host,
    ref: Ref,
    id: []const u8,
    session: []const u8,
    params: []const Member,
) void {
    const task = string_member(h, params, "task") orelse "";
    if (task.len == 0) {
        reply_error(h, ref, id, .invalid_params, "task: a non-empty string");
        return;
    }
    const plan = int_member(params, "plan") orelse 0;
    const step = int_member(params, "step") orelse 0;
    if (plan < 0 or step < 0 or step > std.math.maxInt(u32)) {
        reply_error(h, ref, id, .invalid_params, "plan, step: integers of at least 0");
        return;
    }
    const project_index = subagents.project_of_session(h, session) orelse {
        reply_error(h, ref, id, .not_found, "no such session");
        return;
    };
    var run_buffer: [19]u8 = undefined;
    const model = string_member(h, params, "model") orelse "";
    const name = string_member(h, params, "name") orelse "";
    const run_id = subagents.start_run(
        h,
        project_index,
        session,
        name,
        task,
        model,
        plan,
        @intCast(step),
        &run_buffer,
    ) catch |err| {
        std.log.warn("subagents: the run did not start: {t}", .{err});
        reply_error(h, ref, id, .internal, "the run did not start");
        return;
    };
    reply_session(h, ref, id, run_id);
}

/// `<prefix><16 hex>` from random bytes.
pub fn new_session_id(h: *Host, buffer: *[18]u8, prefix: []const u8) []const u8 {
    assert(prefix.len == 2);
    var bytes: [8]u8 = undefined;
    h.io.random(&bytes);
    return std.mem.print(
        buffer,
        "{s}{x:0>16}",
        .{ prefix, std.mem.readInt(u64, &bytes, .little) },
    ) catch unreachable;
}

/// session/close {session, force}: ends the session's runner so its writer lock goes. Without
/// force only an idle one; else conflict with why. Force ends a busy one: its open requests
/// are resolved as cancelled, its calls fail, its subscribers are told and unsubscribed.
fn close_session(h: *Host, ref: Ref, session: []const u8, id: []const u8, force: bool) void {
    const entry = h.client(ref) orelse return;
    if (@backingInt(entry.level) < @backingInt(Level.drive)) {
        reply_forbidden(h, ref, id, .drive);
        return;
    }
    const slot = runners.runner_of(h, session) orelse {
        work.snapshot_invalidate(h, session, null);
        const arena = h.arena.allocator();
        if (session_project(h, session, &.{}, null)) |proj_idx| {
            const root = h.projects.items[proj_idx].root;
            if (session_module.db_path(arena, root, session)) |db_file| {
                const is_busy = session_module.lock.probe_busy(arena, h.io, db_file) catch false;
                if (is_busy) {
                    reply_raw(
                        h,
                        ref,
                        id,
                        .result,
                        "{\"closed\":true,\"held\":true,\"held_outside\":true," ++
                            "\"lock\":\"held_outside\"}",
                    );
                    return;
                }
            } else |_| {}
        }
        reply_raw(h, ref, id, .result, "{\"closed\":true}");
        return;
    };
    if (runners.busy(h, ref, slot)) |why| {
        if (!force) {
            reply_error(h, ref, id, .conflict, why.text());
            return;
        }
    }
    end_session(h, slot, "the session was closed");
    reply_raw(h, ref, id, .result, "{\"closed\":true,\"ended\":true}");
}

const EndMode = enum {
    /// Ends the runner and drops every client's subscription on the session.
    close,
    /// Ends the runner while keeping every client's subscription attached so the next request or
    /// turn spawns a fresh runner from the newest binary reading the same session.db.
    reload,
};

/// `x-ymir/session/reload`: ends a session's current runner process without dropping the host,
/// client connections, sibling sessions, or existing subscriptions on that session.
fn serve_session_reload(
    h: *Host,
    ref: Ref,
    id: []const u8,
    raw_params: []const u8,
    params: []const Member,
    known: ?u32,
) void {
    const arena = h.arena.allocator();
    const decoded = codec.decode(protocol.XSessionReloadParams, arena, raw_params, null) catch {
        return reply_error(h, ref, id, .invalid_params, "expected session");
    };
    if (!valid_session_id(decoded.session)) {
        return reply_error(h, ref, id, .invalid_params, "session: expected a session id");
    }
    const hint = decoded.project orelse "";
    if (runners.runner_of(h, decoded.session)) |slot| {
        const proj_idx = h.runners[slot].project;
        if (!project_matches_hint(h, proj_idx, known, hint)) {
            return reply_error(h, ref, id, .not_found, "no such session");
        }
        if (runners.busy_with(h, ref, slot, .reload)) |why| {
            if (!decoded.force) {
                return reply_error(h, ref, id, .conflict, why.text());
            }
        }
        end_session_with(h, slot, "the session runner was reloaded", .reload);
        return reply_json(protocol.XSessionReloadResult, h, ref, id, .{
            .session = decoded.session,
            .reloaded = true,
            .was_running = true,
        });
    }
    if (runners.launching(h, decoded.session)) |slot| {
        const proj_idx = h.runners[slot].project;
        if (!project_matches_hint(h, proj_idx, known, hint)) {
            return reply_error(h, ref, id, .not_found, "no such session");
        }
        return reply_error(h, ref, id, .conflict, runners.Busy.starting.text());
    }
    if (session_project(h, decoded.session, params, known) == null) {
        return reply_error(h, ref, id, .not_found, "no such session");
    }
    reply_json(protocol.XSessionReloadResult, h, ref, id, .{
        .session = decoded.session,
        .reloaded = false,
        .was_running = false,
    });
}

fn project_matches_hint(h: *const Host, project_index: u32, known: ?u32, hint: []const u8) bool {
    if (known) |k| return k == project_index;
    if (hint.len > 0) return std.mem.eql(u8, h.projects.items[project_index].id, hint);
    return true;
}

fn reply_json(comptime T: type, h: *Host, ref: Ref, id: []const u8, value: T) void {
    const arena = h.arena.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    codec.encode(&out.writer, value) catch {
        return reply_error(h, ref, id, .internal, "out of memory");
    };
    reply_raw(h, ref, id, .result, out.written());
}

/// Ends the runner of a session in order: the socket closes first, and `runners.gone` kills
/// the process after the reap grace. Every client loses the session's subscription.
pub fn end_session(h: *Host, slot: u32, why: []const u8) void {
    end_session_with(h, slot, why, .close);
}

fn end_session_with(h: *Host, slot: u32, why: []const u8, mode: EndMode) void {
    const runner = &h.runners[slot];
    const session = runner.session;
    work.snapshot_invalidate(h, session, null);
    // Still starting: nothing of it to end in order.
    if (!runner.ready and runner.has_process) runner.child.kill();
    var asks = h.asks.valueIterator();
    while (asks.next()) |ask_entry| {
        if (ask_entry.resolved or !std.mem.eql(u8, ask_entry.session, session)) continue;
        // The runner's own request.resolved goes nowhere now: the clients that show the
        // request learn it here.
        const w = h.begin();
        write_cancelled(h, w, session, ask_entry.id) catch continue;
        for (ask_entry.sent.items) |sent| push_line(h, sent, h.written());
    }
    switch (mode) {
        .close => {
            // The subscribers get the runner's last status first; `gone` can free the session text.
            const copy = h.gpa.dupe(u8, session) catch |err| switch (err) {
                error.OutOfMemory => {
                    unsubscribe_all(h, session);
                    return runners.gone(h, slot, why, false);
                },
            };
            defer h.gpa.free(copy);
            runners.gone(h, slot, why, false);
            unsubscribe_all(h, copy);
        },
        .reload => {
            runners.gone(h, slot, why, false);
        },
    }
}

fn unsubscribe_all(h: *Host, session: []const u8) void {
    for (h.clients, 0..) |*other, other_slot| {
        if (!other.live) continue;
        _ = remove_sub(h, @intCast(other_slot), session);
    }
}

fn write_cancelled(
    h: *Host,
    w: *std.Io.Writer,
    session: []const u8,
    request_id: []const u8,
) std.Io.Writer.Error!void {
    try w.writeAll(EVENT_PREFIX ++ "{\"session\":");
    try quote(w, session);
    try w.writeAll(",\"type\":\"request.resolved\",\"at\":");
    try write_at(h, w);
    try w.print(",\"data\":{{\"request\":{s},\"decision\":\"cancel\"}}}}}}", .{request_id});
}

// Subscriptions, fan-out and presence.

pub fn find_sub(h: *Host, slot: u32, session: []const u8) ?*Sub {
    for (h.clients[slot].subs.items) |*sub| {
        if (std.mem.eql(u8, sub.session, session)) return sub;
    }
    return null;
}

/// Sets the client's cursor of a session, subscribing it when needed. False: no room.
pub fn set_sub(h: *Host, slot: u32, session: []const u8, last: i64) bool {
    if (find_sub(h, slot, session)) |sub| {
        sub.last = last;
        return true;
    }
    const entry = &h.clients[slot];
    if (entry.subs.items.len >= SUBS_MAX) return false;
    // Out of memory is no room too.
    const copy = h.gpa.dupe(u8, session) catch |err| switch (err) {
        error.OutOfMemory => return false,
    };
    entry.subs.append(h.gpa, .{ .session = copy, .last = last }) catch |err| switch (err) {
        error.OutOfMemory => {
            h.gpa.free(copy);
            return false;
        },
    };
    return true;
}

/// Ends the client's subscription of a session; returns whether it had one.
pub fn remove_sub(h: *Host, slot: u32, session: []const u8) bool {
    const entry = &h.clients[slot];
    for (entry.subs.items, 0..) |sub, index| {
        if (!std.mem.eql(u8, sub.session, session)) continue;
        h.gpa.free(sub.session);
        _ = entry.subs.swapRemove(index);
        return true;
    }
    return false;
}

/// Queues one event of a subscribed session. Over the output limit a non-durable event (no
/// seq) is dropped; a durable one ends the subscription with `resync` at the last seq sent,
/// and the other subscribers get presence. A durable event that goes out moves the cursor.
/// False: the client resynced.
pub fn queue_event(h: *Host, slot: u32, session: []const u8, line: []const u8, seq: ?i64) bool {
    const entry = &h.clients[slot];
    const used: u64 = entry.outbox.pending_bytes();
    if (used == 0 or used + line.len + 1 <= h.config.out_limit) {
        if (seq) |durable| {
            if (find_sub(h, slot, session)) |sub| sub.last = durable;
        }
        push_line(h, h.client_ref(slot), line);
        return true;
    }
    if (seq == null) return true;
    resync(h, slot, session);
    return false;
}

/// Ends the subscription with `resync {reason: slow, last_seq}`; the client subscribes again
/// from there.
pub fn resync(h: *Host, slot: u32, session: []const u8) void {
    const last = if (find_sub(h, slot, session)) |sub| sub.last else 0;
    _ = remove_sub(h, slot, session);
    const w = h.begin();
    write_resync(h, w, session, last) catch return;
    push_line(h, h.client_ref(slot), h.written());
    presence_changed(h, session);
}

fn write_resync(
    h: *Host,
    w: *std.Io.Writer,
    session: []const u8,
    last: i64,
) std.Io.Writer.Error!void {
    try w.writeAll(EVENT_PREFIX ++ "{\"session\":");
    try quote(w, session);
    try w.writeAll(",\"type\":\"resync\",\"at\":");
    try write_at(h, w);
    try w.print(",\"data\":{{\"reason\":\"slow\",\"last_seq\":{d}}}}}}}", .{last});
}

/// Sends one event line to every subscriber of the session; a durable one (with a seq) once per
/// client, in seq order. A client with a snapshot read in flight gets it in its live bridge.
pub fn fan_out(h: *Host, session: []const u8, line: []const u8, seq: ?i64) void {
    for (h.clients, 0..) |*entry, index| {
        if (!entry.live) continue;
        const slot: u32 = @intCast(index);
        if (work.snapshot_buffer(h, slot, session, line, seq)) continue;
        const sub = find_sub(h, slot, session) orelse continue;
        if (sub.fence) |fence| {
            // The snapshot is ahead of the runner's delivery: old partial output.
            const durable = seq orelse continue;
            if (durable >= fence) sub.fence = null;
        }
        if (seq) |durable| {
            if (durable <= sub.last) continue;
        }
        _ = queue_event(h, slot, session, line, seq);
    }
}

fn write_presence(h: *Host, w: *std.Io.Writer, session: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('[');
    var count: u32 = 0;
    for (h.clients, 0..) |*entry, slot| {
        if (!entry.live) continue;
        if (find_sub(h, @intCast(slot), session) == null) continue;
        if (count > 0) try w.writeByte(',');
        count += 1;
        try w.print("{{\"client\":\"c_{d}\",\"author\":", .{entry.id});
        try write_author(h, w);
        try w.print(",\"level\":\"{s}\",\"device\":", .{@tagName(entry.level)});
        try quote(w, entry.device.items);
        try w.writeAll(",\"since\":");
        try quote(w, entry.since[0..entry.since_len]);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

/// Sends presence.updated to the session's subscribers: a client subscribed, unsubscribed,
/// resynced or left. The event has no seq and is not stored.
pub fn presence_changed(h: *Host, session: []const u8) void {
    const w = h.begin();
    (struct {
        fn build(host: *Host, out: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
            try out.writeAll(EVENT_PREFIX ++ "{\"session\":");
            try quote(out, name);
            try out.writeAll(",\"type\":\"presence.updated\",\"at\":");
            try write_at(host, out);
            try out.writeAll(",\"data\":");
            try write_presence(host, out, name);
            try out.writeAll("}}");
        }
    }).build(h, w, session) catch return;
    // The line is copied: queue_event may build a resync line in the same buffer.
    const line = h.gpa.dupe(u8, h.written()) catch return;
    defer h.gpa.free(line);
    for (h.clients, 0..) |*entry, index| {
        if (!entry.live) continue;
        const slot: u32 = @intCast(index);
        if (find_sub(h, slot, session) == null) continue;
        _ = queue_event(h, slot, session, line, null);
    }
}

fn session_belongs_to_project(h: *const Host, session: []const u8, project_index: u32) bool {
    for (h.runners) |entry| {
        if (entry.state == .free) continue;
        if (std.mem.eql(u8, entry.session, session)) return entry.project == project_index;
    }
    return false;
}

fn participants(h: *Host, ref: Ref, session: []const u8, id: []const u8) void {
    const w = h.begin();
    (struct {
        fn build(
            host: *Host,
            out: *std.Io.Writer,
            id_text: []const u8,
            name: []const u8,
        ) std.Io.Writer.Error!void {
            try out.print(
                "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"presence\":",
                .{id_text},
            );
            try write_presence(host, out, name);
            try out.writeAll("}}");
        }
    }).build(h, w, id, session) catch return;
    push_line(h, ref, h.written());
}

fn unsubscribe(h: *Host, ref: Ref, session: []const u8, id: []const u8) void {
    work.snapshot_cancel(h, ref, session, true);
    if (remove_sub(h, ref.slot, session)) presence_changed(h, session);
    reply_raw(h, ref, id, .result, "{}");
}
