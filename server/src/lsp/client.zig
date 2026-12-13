//! The LSP client behind `lsp{}` and the scout relations. One server runs per (server id,
//! root): the root is the nearest folder above the file that holds one of the server's project
//! markers, else the workspace. A server starts on the first call that needs it (servers.zig
//! starts it in the sandbox), gets `initialize` with the table's init options, and stays up
//! until the session's agent closes (no idle timer). A server that crashes or does not answer
//! in time is reported in one line and freed, so the next call starts a fresh one.
//!
//! Diagnostics: a pull server (`diagnosticProvider`) is asked with `textDocument/diagnostic`;
//! a failed pull falls back to push. A push server's publish of the file is waited for, then
//! until no newer publish comes for the settle time.
//!
//! A file with no server (no table entry, or the program is not installed) gets one line that
//! says why, and the definition finder passed in (tree-sitter, or the line finder for files
//! without a grammar) answers instead.
//!
//! Calls are serialized: one exchange at a time, on the caller's thread, with a deadline on
//! every read and write.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const JsonValue = std.json.Value;
const Clock = @import("../clock.zig").Clock;
const LibraryRoots = @import("../harness/library_roots.zig");
const languages = @import("../settings/languages.zig");
const Finder = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const rpc = @import("rpc.zig");
const definition_snapshot = @import("definition_snapshot.zig");
const config_module = @import("config.zig");
const Servers = @import("servers.zig");
const ServerId = Servers.ServerId;
const Fd = Servers.Fd;
const End = @import("../process/root.zig").Child.End;

const IS_WINDOWS = builtin.os.tag == .windows;

/// A file larger than this is not sent to a server.
pub const FILE_BYTES_MAX: u32 = 4 << 20;
/// Rows of one navigation answer at most.
pub const ROWS_MAX: u32 = 200;
/// Diagnostic rows of one file at most (errors first).
pub const DIAGNOSTICS_MAX: u32 = 50;
/// `initialize` waits this long (a big project indexes first).
pub const INIT_NS: u64 = 60 * std.time.ns_per_s;
/// Any other request waits this long.
pub const REQUEST_NS: u64 = 20 * std.time.ns_per_s;
const WRITE_NS: u64 = 10 * std.time.ns_per_s;
/// A push server's first publish of the file is waited for this long.
pub const PUSH_NS: u64 = 3 * std.time.ns_per_s;
/// After a publish, the answer waits until no newer one comes for this long.
pub const SETTLE_NS: u64 = 300 * std.time.ns_per_ms;
/// A pull request waits this long; past it the push wait answers.
pub const PULL_NS: u64 = 5 * std.time.ns_per_s;
/// Bounded scout navigation over a page waits this long at most.
pub const SCOUT_NS: u64 = 1 * std.time.ns_per_s;
/// Files whose lines an answer reads for its rows.
const FILES_READ_MAX: u32 = 32;
const SOURCE_LINE_BYTES_MAX: u32 = 160;
const DEFINITION_BODY_LINES_MAX: u32 = 40;
const SHARED_BODY_LINES_MAX: u32 = 12;
const DOC_COMMENT_LINES_MAX: u32 = 8;
const WORKSPACE_SYMBOLS_MAX: u32 = 50;
/// The entries the workspace probe reads in one folder.
const PROBE_ENTRIES_MAX: u32 = 1 << 16;
/// The folders the workspace probe reads: the workspace and its folders down to the depth.
const PROBE_FOLDERS_MAX: u32 = 4096;
const PROBE_DEPTH_MAX: u32 = 2;
const PREFERENCES_MAX: u32 = 1024;
const WORKSPACE_SYMBOL_METHOD = "workspace/symbol";
const FALLBACK_PATH_BYTES_MAX: u32 = 512;
const FOLDER_ENTRIES_MAX: u32 = 2048;
const SymbolView = enum { document, folder_member, symbol_home };
/// Hover text kept.
const HOVER_BYTES_MAX: u32 = 4000;
const SNAPSHOT_BYTES_MAX = 64 * 1024;
/// Documents one server has open at most; the oldest is closed past it.
const DOCS_MAX: u32 = 128;
/// Messages one exchange reads at most (notifications and server requests included).
const MESSAGES_MAX: u32 = 100_000;
/// Folder levels the root search climbs at most.
const ROOT_DEPTH_MAX: u32 = 64;
/// Document symbols nest at most this deep.
const SYMBOL_DEPTH_MAX: u32 = 32;
const READ_CHUNK: u32 = 64 * 1024;
/// After a read error, the wait for the server's end, to name it.
/// The request kinds of `lsp{}`.
pub const Kind = enum { definition, references, hover, symbols, diagnostics };

/// The LSP method of each kind ("" for diagnostics: the server pushes them).
const METHODS = std.EnumArray(Kind, []const u8).init(.{
    .definition = "textDocument/definition",
    .references = "textDocument/references",
    .hover = "textDocument/hover",
    .symbols = "textDocument/documentSymbol",
    .diagnostics = "",
});

/// The messages from a server the client acts on; it skips the others.
const ServerMethod = enum { @"workspace/configuration", @"textDocument/publishDiagnostics" };

/// LSP SymbolKind 1..26 by name.
const SYMBOL_KINDS = [_][]const u8{
    "file",
    "module",
    "namespace",
    "package",
    "class",
    "method",
    "property",
    "field",
    "constructor",
    "enum",
    "interface",
    "function",
    "variable",
    "constant",
    "string",
    "number",
    "boolean",
    "array",
    "object",
    "key",
    "null",
    "enum member",
    "struct",
    "event",
    "operator",
    "type parameter",
};
pub const Request = struct {
    kind: Kind,
    /// Relative to the workspace, or absolute inside it.
    path: []const u8,
    /// Nonempty on a workspace symbol search. The path can select a server.
    query: []const u8 = "",
    /// An explicit server ID from settings; empty means infer.
    server: []const u8 = "",
    /// 1-based; 0: none.
    line: u32 = 0,
    /// The name the request is about (definition, references, hover); its last part after a
    /// '.' or ':' is looked for.
    symbol: []const u8 = "",
    /// 1-based byte column on `line` when there is no symbol; 0: the first non-blank byte.
    column: u32 = 0,
    /// Overall wait for this call; 0: no overall deadline.
    within_ns: u64 = 0,
    /// Who asks; scout compares no root markers.
    route: Route = .navigate,
};

/// Who asks the client. With several installed servers for a file and no kept choice,
/// `navigate` takes the nearest root marker and `scout` gets no server.
pub const Route = enum { navigate, scout };

/// The scout answer for several installed servers and no kept choice.
pub const SCOUT_AMBIGUOUS = "multiple installed language servers; scout did not probe root " ++
    "markers; choose a server with explicit lsp navigation";

/// One row: a place and its text.
pub const Item = struct {
    path: []const u8,
    /// 1-based.
    line: u32,
    /// 1-based byte column; 0: none.
    column: u32 = 0,
    text: []const u8,
};

pub const Source = enum { server, finder, none };

/// Why a server did not answer: none is configured or installed, it did not start or
/// initialize, it did not answer in time, or the call failed otherwise.
pub const Outcome = enum { answered, unavailable, startup, timeout, failed };

pub const DiagnosticBatch = struct {
    received: bool = false,
    total: u32 = 0,
    errors: u32 = 0,
};

pub const Answer = struct {
    diagnostics: ?DiagnosticBatch = null,
    /// The text a model reads.
    text: []const u8,
    items: []const Item = &.{},
    /// More rows than ROWS_MAX: the rest were left out.
    truncated: bool = false,
    failed: bool = false,
    /// Who answered: the language server, the definition finder, or nobody.
    source: Source = .none,
    outcome: Outcome = .answered,
    /// Unavailable: the servers that would take the file and what each misses
    /// (`lsp: no language server for …`); empty when no server would take it.
    /// Diagnostics: why no server answers, in a few words.
    reason: []const u8 = "",
    /// Unavailable: the whole line that says no installed server answers the file, its
    /// `lsp: ` prefix included; "" when the absence has no missing or skipped server.
    miss: []const u8 = "",
    /// The file to suggest for syntax-only navigation, on eligible server failures only.
    fallback_path: []const u8 = "",
};

pub const Options = struct {
    gpa: Allocator,
    io: Io,
    clock: Clock,
    servers: *Servers,
    admission: *@import("../sandbox/admission.zig"),
    /// The absolute workspace folder: files outside it are refused.
    workspace: []const u8,
    /// The PATH the servers are looked for in.
    path_env: []const u8,
    checks_files: config_module.ChecksFiles = config_module.NO_CHECKS,
    /// The finder that answers a file without a server; null: none.
    fallback: ?Finder = null,
    /// The session harness owns this store and outlives the client.
    library_roots: ?*LibraryRoots = null,
    init_ns: u64 = INIT_NS,
    request_ns: u64 = REQUEST_NS,
    write_ns: u64 = WRITE_NS,
    push_ns: u64 = PUSH_NS,
    settle_ns: u64 = SETTLE_NS,
    pull_ns: u64 = PULL_NS,
    scout_ns: u64 = SCOUT_NS,
};

comptime {
    assert(INIT_NS == 60 * std.time.ns_per_s);
    assert(REQUEST_NS == 20 * std.time.ns_per_s);
    assert(PUSH_NS == 3 * std.time.ns_per_s);
    assert(SETTLE_NS == 300 * std.time.ns_per_ms);
    assert(PULL_NS == 5 * std.time.ns_per_s);
    // A server lives until the session's agent closes: the servers have no idle setting.
    assert(!@hasField(Servers.Options, "idle_ns"));
}

const Doc = struct {
    uri: []u8,
    version: u32,
    hash: u64,
    /// The last published diagnostics array (JSON), and whether it is for this version.
    diagnostics: std.ArrayList(u8) = .empty,
    fresh: bool = false,
    /// Publishes kept for this document, to see a newer one during the settle wait.
    published: u32 = 0,
    definition_source: []const u8 = "",
    definition_before: ?DefinitionBefore = null,

    const DefinitionBefore = struct { source: []const u8, symbols: []const u8 };

    fn deinit(doc: *Doc, gpa: Allocator) void {
        gpa.free(doc.uri);
        doc.diagnostics.deinit(gpa);
        gpa.free(doc.definition_source);
        if (doc.definition_before) |before| {
            gpa.free(before.source);
            gpa.free(before.symbols);
        }
    }
};

const Session = struct {
    server: []u8,
    root: []u8,
    id: ServerId,
    socket: Fd,
    inbox: rpc.Inbox = .{},
    next_id: u32 = 1,
    docs: std.ArrayList(Doc) = .empty,
    /// The server answers `textDocument/diagnostic` (pull diagnostics).
    pull: bool = false,
    repair_definitions: bool = false,

    fn deinit(session: *Session, gpa: Allocator) void {
        gpa.free(session.server);
        gpa.free(session.root);
        session.inbox.deinit(gpa);
        for (session.docs.items) |*doc| doc.deinit(gpa);
        session.docs.deinit(gpa);
    }
};

/// Why an exchange ended early.
const Broken = error{ Closed, Timeout, WriteTimeout, BadMessage, NonJson, MissingResult };

pub const Client = struct {
    options: Options,
    sessions: std.ArrayList(Session) = .empty,
    // The client belongs to one session; keep copies across calls and settings reloads.
    preferences: std.array_hash_map.String([]const u8) = .empty,
    mutex: Io.Mutex = .init,
    /// The servers line was given: the first lsp answer of a session carries it.
    introduced: std.atomic.Value(bool) = .init(false),

    pub fn init(options: Options) Client {
        assert(std.fs.path.isAbsolute(options.workspace));
        return .{ .options = options };
    }

    /// Invalidate reported writes without opening or reading a new path. A later request
    /// reopens a changed document with its current text through normal navigation admission.
    pub fn invalidate_opened(
        client: *Client,
        arena: Allocator,
        root: []const u8,
        paths: []const []const u8,
    ) Allocator.Error!void {
        const io = client.options.io;
        client.mutex.lockUncancelable(io);
        defer client.mutex.unlock(io);
        if (client.sessions.items.len == 0) return;
        const deadline = client.options.clock.monotonic_ns() +| client.options.write_ns;
        var scratch: std.heap.ArenaAllocator = .init(arena);
        defer scratch.deinit();
        for (paths) |path| {
            _ = scratch.reset(.retain_capacity);
            const temp = scratch.allocator();
            const absolute = try std.fs.path.resolveAlloc(temp, &.{ root, path });
            const uri = try uri_of(temp, absolute);
            // Walk backwards so that dropping a broken server cannot move a preceding one.
            var index = client.sessions.items.len;
            while (index > 0) {
                index -= 1;
                try client.close_opened(temp, index, uri, deadline);
            }
        }
    }

    fn close_opened(
        client: *Client,
        arena: Allocator,
        index: usize,
        uri: []const u8,
        deadline: u64,
    ) Allocator.Error!void {
        const docs = &client.sessions.items[index].docs;
        for (docs.items, 0..) |doc, position| {
            if (!std.mem.eql(u8, doc.uri, uri)) continue;
            const params = try arena.print(
                "{{\"textDocument\":{{\"uri\":{f}}}}}",
                .{json_string(uri)},
            );
            client.notify(arena, index, "textDocument/didClose", params, deadline) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        client.drop(index);
                        return;
                    },
                };
            var removed = docs.orderedRemove(position);
            removed.deinit(client.options.gpa);
            return;
        }
    }

    /// Frees every server. No call may be open.
    pub fn deinit(client: *Client) void {
        for (client.sessions.items) |*session| {
            client.options.servers.free(session.id);
            session.deinit(client.options.gpa);
        }
        const gpa = client.options.gpa;
        client.sessions.deinit(gpa);
        for (client.preferences.keys(), client.preferences.values()) |extension, server| {
            gpa.free(extension);
            gpa.free(server);
        }
        client.preferences.deinit(gpa);
        client.* = undefined;
    }

    pub const ScoutAction = union(enum) {
        symbols,
        definition: Position,
        references: Position,
    };
    pub const ScoutReply = union(enum) {
        ready: struct { value: JsonValue, changed: []const []const u8 },
        failed: struct { status: enum {
            busy,
            timeout,
            startup,
            unavailable,
            @"error",
        }, detail: []const u8 },
    };
    pub const ScoutDocument = struct {
        root: []const u8,
        path: []const u8,
        bytes: []const u8,
    };

    /// Ask only about this admitted snapshot. Never resolve a returned location or its text.
    pub fn scout_document(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        doc: ScoutDocument,
        action: ScoutAction,
        deadline: u64,
    ) Allocator.Error!ScoutReply {
        if (!client.mutex.tryLock()) return .{ .failed = .{
            .status = .busy,
            .detail = "language server is in use; bounded scout did not wait",
        } };
        defer client.mutex.unlock(client.options.io);
        return client.scout_locked(arena, table, doc, action, deadline);
    }

    pub fn scout_locked(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        doc: ScoutDocument,
        action: ScoutAction,
        deadline: u64,
    ) Allocator.Error!ScoutReply {
        const late: ScoutReply = .{ .failed = .{
            .status = .timeout,
            .detail = "exploration deadline reached",
        } };
        const clock = client.options.clock;
        if (clock.monotonic_ns() >= deadline) return late;
        if (doc.bytes.len > 256 * 1024 or !std.fs.path.isAbsolute(doc.path)) return .{ .failed = .{
            .status = .@"error",
            .detail = "file is not bounded regular source",
        } };
        var picked: ?Probe = null;
        var installed: u32 = 0;
        var absent: Absence = .{};
        const preferred = client.preferences.get(std.fs.path.extension(doc.path)) orelse "";
        for (try client.candidates(arena, table, doc.path)) |candidate| {
            const config = candidate.config;
            if (clock.monotonic_ns() >= deadline) return late;
            if (skipped_folder(client.options.workspace, doc.path, config.skip)) |folder| {
                try absent.skipped.append(arena, .{ .server = config.server, .detail = folder });
                continue;
            }
            const program = try client.find_program(arena, config) orelse {
                try absent.missing.append(
                    arena,
                    .{
                        .server = config.server,
                        .detail = config.command[0],
                    },
                );
                continue;
            };
            installed += 1;
            if (picked == null or std.mem.eql(u8, preferred, config.server))
                picked = .{ .config = config, .program = program, .root = doc.root };
        }
        const p = picked orelse {
            const why = try client.no_installed_text(arena, doc.path, absent);
            return .{ .failed = .{
                .status = .unavailable,
                .detail = if (why.len != 0) why else "no configured language server for this file",
            } };
        };
        if (installed > 1 and !std.mem.eql(u8, preferred, p.config.server))
            return .{ .failed = .{ .status = .unavailable, .detail = SCOUT_AMBIGUOUS } };
        var notes: StartupNotes = .{};
        const index = try client.session_of(
            arena,
            p.config,
            p.program,
            doc.root,
            deadline,
            &notes,
        ) orelse {
            if (clock.monotonic_ns() >= deadline) return late;
            return .{ .failed = .{ .status = .startup, .detail = notes.reason } };
        };
        const uri = try uri_of(arena, doc.path);
        const method = switch (action) {
            .symbols => METHODS.get(.symbols),
            .definition => METHODS.get(.definition),
            .references => METHODS.get(.references),
        };
        const params = switch (action) {
            .symbols => try std.json.Stringify.valueAlloc(
                arena,
                .{ .textDocument = .{ .uri = uri } },
                .{},
            ),
            .definition => |pos| try std.json.Stringify.valueAlloc(
                arena,
                .{
                    .textDocument = .{ .uri = uri },
                    .position = pos,
                },
                .{},
            ),
            .references => |pos| try std.json.Stringify.valueAlloc(arena, .{
                .textDocument = .{ .uri = uri },
                .position = pos,
                .context = .{ .includeDeclaration = false },
            }, .{}),
        };
        const reply = rpc: {
            _ = client.sync(arena, index, p.config.language, uri, doc.bytes, deadline) catch |err|
                break :rpc @as((Allocator.Error || Broken)!Reply, err);
            break :rpc client.call_reply_bounded(
                arena,
                index,
                method,
                params,
                deadline,
                client.options.request_ns,
                if (action == .symbols) rpc.BODY_BYTES_MAX else 256 * 1024,
            );
        };
        const response = reply catch |err| switch (err) {
            error.RelationLimit => return .{ .failed = .{
                .status = .@"error",
                .detail = "relation response exceeds bounded parse limit",
            } },
            error.OutOfMemory => return error.OutOfMemory,
            else => |why| {
                const line = if (try request_failure(
                    arena,
                    why,
                    method,
                    client.options.request_ns,
                )) |detail| report: {
                    client.drop(index);
                    break :report detail;
                } else try client.broken(arena, index, why, method, client.options.request_ns);
                if (clock.monotonic_ns() >= deadline) return late;
                return .{ .failed = .{ .status = .@"error", .detail = line } };
            },
        };
        if (clock.monotonic_ns() >= deadline) return late;
        return switch (response) {
            .result => |v| result: {
                var changed: std.ArrayList([]const u8) = .empty;
                if (action != .symbols) for (client.sessions.items[index].docs.items) |open| {
                    if (open.definition_before != null) {
                        try changed.append(arena, try arena.dupe(u8, open.uri));
                    }
                };
                break :result .{ .ready = .{ .value = v, .changed = changed.items } };
            },
            .rejected => |why| .{ .failed = .{
                .status = .@"error",
                .detail = try arena.print("{s}: {s}", .{ method, why }),
            } },
        };
    }

    /// One `lsp{}` call. Texts live in `arena`.
    pub fn ask(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        request: Request,
    ) Allocator.Error!Answer {
        const clock = client.options.clock;
        const deadline = if (request.within_ns > 0)
            clock.monotonic_ns() +| request.within_ns
        else
            std.math.maxInt(u64);
        client.mutex.lockUncancelable(client.options.io);
        defer client.mutex.unlock(client.options.io);
        if (clock.monotonic_ns() >= deadline) return navigation_timeout();
        const answer = try client.ask_until(arena, table, request, deadline);
        if (clock.monotonic_ns() >= deadline) return navigation_timeout();
        return answer;
    }

    /// The server `ask` picks for `path` when the call names none: the session's kept choice,
    /// else the one installed server, else the nearest root marker. Null: no installed server
    /// takes the file, or the nearest markers tie. A path outside the workspace has a server too.
    pub fn server_of(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        path: []const u8,
    ) Allocator.Error!?[]const u8 {
        assert(path.len > 0);
        const absolute = try client.absolute_of(arena, path);
        client.mutex.lockUncancelable(client.options.io);
        defer client.mutex.unlock(client.options.io);
        return switch (try client.select_probe(arena, table, absolute, "", .navigate)) {
            .probe => |probe| probe.config.server,
            .refused, .missing => null,
        };
    }

    fn ask_until(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        request: Request,
        deadline: u64,
    ) Allocator.Error!Answer {
        if (request.kind == .symbols and request.query.len > 0)
            return client.ask_workspace(arena, table, request, deadline);
        if (is_positional(request.kind) and request.path.len == 0)
            return client.ask_file(arena, table, request, "", .document, deadline);
        // A file outside the workspace is asked of its own server, with the root of its project.
        const absolute = try client.absolute_of(arena, request.path);
        const io = client.options.io;
        const stat = Io.Dir.cwd().statFile(io, absolute, .{}) catch null;
        if (stat) |info| {
            if (info.kind == .directory) {
                if (request.kind == .symbols) return client.folder_outline(arena, table, absolute, deadline);
                return .{ .text = try arena.print(
                    "lsp: {s} is a folder: give a file (symbols takes a folder: the outline of its files)",
                    .{request.path},
                ), .failed = true };
            }
        }
        return client.ask_file(arena, table, request, absolute, .document, deadline);
    }

    fn ask_file(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        request: Request,
        absolute: []const u8,
        view: SymbolView,
        deadline: u64,
    ) Allocator.Error!Answer {
        if (client.options.clock.monotonic_ns() >= deadline) return navigation_timeout();
        const can_search = is_positional(request.kind) and request.symbol.len > 0 and view != .symbol_home;
        if (absolute.len == 0 and !can_search)
            return .{ .text = "lsp: give path, or symbol", .failed = true };
        const data: ?[]const u8 = if (absolute.len == 0) null else Io.Dir.cwd().readFileAlloc(
            client.options.io,
            absolute,
            arena,
            .limited(FILE_BYTES_MAX),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => if (can_search) null else return client.no_file(arena, absolute),
            error.StreamTooLong => return fail(
                arena,
                "lsp: {s} is over {d} bytes",
                .{ request.path, FILE_BYTES_MAX },
            ),
            else => return fail(arena, "lsp: cannot read {s}: {t}", .{ request.path, err }),
        };
        const path = if (absolute.len > 0) absolute else try client.infer_workspace_path(arena, table) orelse return no_workspace_server();
        const selection =
            try client.select_probe(arena, table, path, request.server, request.route);
        const probe = switch (selection) {
            .probe => |selected| selected,
            .refused => |answer| return answer,
            .missing => |absence| {
                if (data == null and absolute.len > 0) return client.no_file(arena, absolute);
                return client.unavailable(arena, table, request, path, data, absence);
            },
        };
        const config = probe.config;
        var notes: StartupNotes = .{};
        const index = try client.session_of(
            arena,
            config,
            probe.program,
            probe.root,
            deadline,
            &notes,
        ) orelse {
            if (IS_WINDOWS) return client.fallback(
                arena,
                request,
                absolute,
                data orelse "",
                "language servers do not run on Windows yet",
            );
            return .{
                .text = notes.text.items,
                .failed = true,
                .outcome = .startup,
                .reason = if (request.kind == .diagnostics) notes.reason else "",
                .fallback_path = if (request.kind != .diagnostics and !notes.timed_out)
                    try client.fallback_file(arena, absolute)
                else
                    "",
            };
        };
        const position = if (is_positional(request.kind) and data != null)
            position_of(data.?, request.line, request.column, request.symbol)
        else
            null;
        if (request.route == .scout and is_positional(request.kind)) {
            // Scout asks only at the name on the given line; it never follows a nearer guess.
            const exact = if (position) |found| found.line + 1 == request.line else false;
            if (!exact) return .{ .text = "", .source = .server };
        }
        const missing = is_positional(request.kind) and position == null;
        const method = if (missing and can_search) WORKSPACE_SYMBOL_METHOD else METHODS.get(request.kind);
        var answer = answer: {
            if (missing) {
                if (can_search) break :answer client.find_symbol_home(arena, table, index, config, request, absolute, data, deadline);
                break :answer no_position(arena, request, "");
            }
            break :answer client.exchange(arena, index, config, request, absolute, data.?, view, position, deadline);
        } catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |broken_err| {
                const line = try client.broken(arena, index, broken_err, method, client.options.request_ns);
                const outcome = broken_outcome(broken_err);
                return .{ .text = try std.mem.concat(
                    arena,
                    u8,
                    &.{ notes.text.items, line },
                ), .failed = true, .outcome = outcome, .reason = if (request.kind == .diagnostics)
                    (try request_failure(arena, broken_err, method, client.options.request_ns)) orelse ""
                else
                    "" };
            },
        };
        if (notes.text.items.len > 0)
            answer.text = try std.mem.concat(arena, u8, &.{ notes.text.items, answer.text });
        return answer;
    }

    fn find_symbol_home(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        index: usize,
        config: config_module.Config,
        request: Request,
        absolute: []const u8,
        data: ?[]const u8,
        navigation_deadline: u64,
    ) (Allocator.Error || Broken)!Answer {
        if (data) |source| {
            const uri = try uri_of(arena, absolute);
            _ = client.sync(arena, index, config.language, uri, source, navigation_deadline) catch |err| switch (err) {
                error.Closed => return client.sync_failed(arena, index, config.server, request.path),
                else => |other| return other,
            };
        }
        const name = last_part(request.symbol);
        const params = try arena.print("{{\"query\":{f}}}", .{json_string(name)});
        const reply = try client.call_reply(
            arena,
            index,
            WORKSPACE_SYMBOL_METHOD,
            params,
            navigation_deadline,
            client.options.request_ns,
        );
        const result = switch (reply) {
            .result => |value| value,
            .rejected => |message| return rpc_rejected(arena, WORKSPACE_SYMBOL_METHOD, message),
        };
        const home = try client.symbol_home(arena, result, name);
        if (home.count > 1) return .{ .text = try arena.print(
            "lsp: {f} is in several files; ask again with one path:\n{s}",
            .{ json_string(request.symbol), std.mem.trimEnd(u8, home.exact.items, "\n") },
        ), .failed = true };
        if (home.count == 1 and !std.mem.eql(u8, absolute, home.path)) {
            const path = client.shown_path(home.path);
            var next = request;
            next.path = path;
            next.server = ""; // The target file uses its own extension preference.
            next.line = home.line;
            next.column = 0;
            var answer = try client.ask_file(arena, table, next, home.path, .symbol_home, navigation_deadline);
            answer.fallback_path = "";
            const from = if (request.path.len == 0) "found by name" else try arena.print("not in {s}", .{request.path});
            answer.text = try arena.print("({s} is in {s}:{d}, {s})\n{s}", .{
                request.symbol, path, home.line, from, answer.text,
            });
            return answer;
        }
        if (request.path.len > 0 and data == null) return client.no_file(arena, absolute);
        return no_position(arena, request, home.nearby.items);
    }

    const SymbolHome = struct {
        path: []const u8 = "",
        line: u32 = 0,
        count: u32 = 0,
        exact: std.ArrayList(u8) = .empty,
        nearby: std.ArrayList(u8) = .empty,
    };

    fn symbol_home(client: *Client, arena: Allocator, result: JsonValue, name: []const u8) Allocator.Error!SymbolHome {
        var home: SymbolHome = .{};
        if (result != .array) return home;
        var nearby_count: u32 = 0;
        const workspace = client.options.workspace;
        for (result.array.items) |value| {
            const location = field(value, "location") orelse continue;
            const hit = try Location.decode(arena, location) orelse continue;
            const absolute = try std.fs.path.resolve(arena, &.{hit.path});
            if (absolute.len <= workspace.len or !inside(absolute, workspace)) continue;
            if (std.mem.find(u8, absolute[workspace.len..], "/.") != null) continue;
            // Do not read a target reached through a link outside the workspace.
            const io = client.options.io;
            const real = Io.Dir.cwd().realPathFileAlloc(io, absolute, arena) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (real.len <= workspace.len or !inside(real, workspace)) continue;
            if (std.mem.find(u8, real[workspace.len..], "/.") != null) continue;
            const stat = Io.Dir.cwd().statFile(io, real, .{}) catch continue;
            if (stat.kind != .file) continue;
            const symbol = field(value, "name") orelse continue;
            if (symbol != .string) continue;
            const leaf = last_part(symbol.string);
            const shown = client.shown_path(real);
            const line = hit.position.line + 1;
            if (std.mem.eql(u8, leaf, name)) {
                if (home.count == 0) {
                    home.path = real;
                    home.line = line;
                }
                home.count += 1;
                if (home.count <= WORKSPACE_SYMBOLS_MAX)
                    try home.exact.print(arena, "{s}:{d}\n", .{ shown, line });
            } else if (nearby_count < 5 and name.len >= 3) {
                if (std.ascii.findIgnoreCase(leaf, name) != null or
                    (leaf.len >= 3 and std.ascii.findIgnoreCase(name, leaf) != null))
                {
                    if (nearby_count > 0) try home.nearby.appendSlice(arena, ", ");
                    try home.nearby.print(arena, "{s} ({s}:{d})", .{ symbol.string, shown, line });
                    nearby_count += 1;
                }
            }
        }
        return home;
    }

    fn no_file(client: *Client, arena: Allocator, absolute: []const u8) Allocator.Error!Answer {
        return .{ .text = try arena.print(
            "lsp: no file {s}. Do not guess paths: symbols path=<folder> outlines a folder, " ++
                "symbols query=<name> searches the project.",
            .{client.shown_path(absolute)},
        ), .failed = true };
    }

    fn folder_outline(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        folder: []const u8,
        deadline: u64,
    ) Allocator.Error!Answer {
        const shown = client.shown_path(folder);
        const io = client.options.io;
        const dir = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch
            return unreadable_folder(arena, shown);
        defer dir.close(io);
        const Entry = struct {
            name: []const u8,
            is_folder: bool,

            fn less(_: void, a: @This(), b: @This()) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        };
        var entries: std.ArrayList(Entry) = .empty;
        var scratch: std.heap.ArenaAllocator = .init(client.options.gpa);
        defer scratch.deinit();
        var iterator = dir.iterate();
        for (0..FOLDER_ENTRIES_MAX) |_| {
            const entry = (iterator.next(io) catch return unreadable_folder(arena, shown)) orelse break;
            switch (entry.kind) {
                .directory => if (std.mem.startsWith(u8, entry.name, ".")) continue,
                .file => {},
                else => continue,
            }
            try entries.append(arena, .{
                .name = try arena.dupe(u8, entry.name),
                .is_folder = entry.kind == .directory,
            });
        }
        std.mem.sort(Entry, entries.items, {}, Entry.less);
        var out: std.ArrayList(u8) = .empty;
        var items: std.ArrayList(Item) = .empty;
        var subfolders: std.ArrayList([]const u8) = .empty;
        var files: u32 = 0;
        var cut = false;
        for (entries.items) |entry| {
            if (client.options.clock.monotonic_ns() >= deadline) return navigation_timeout();
            if (entry.is_folder) {
                try subfolders.append(arena, entry.name);
                continue;
            }
            _ = scratch.reset(.retain_capacity);
            const file_arena = scratch.allocator();
            const absolute = try std.fs.path.join(file_arena, &.{ folder, entry.name });
            const answer = try client.ask_file(file_arena, table, .{
                .kind = .symbols,
                .path = client.shown_path(absolute),
            }, absolute, .folder_member, deadline);
            if (answer.failed or answer.source != .server) continue;
            files += 1;
            const count = @min(answer.items.len, ROWS_MAX - items.items.len);
            for (answer.items[0..count]) |item| {
                try write_item(arena, &out, item);
                try items.append(arena, .{
                    .path = try arena.dupe(u8, item.path),
                    .line = item.line,
                    .text = try arena.dupe(u8, item.text),
                });
            }
            if (answer.truncated or count < answer.items.len) {
                cut = true;
                try out.appendSlice(arena, "… (more: ask for one file)\n");
            }
        }
        if (subfolders.items.len > 0) {
            const names = try std.mem.join(arena, ", ", subfolders.items);
            try out.print(arena, "(subfolders: {s})\n", .{names});
        } else if (files == 0) {
            try out.print(arena, "No source files with a language server in {s}.", .{shown});
        }
        return .{
            .text = std.mem.trimEnd(u8, out.items, &std.ascii.whitespace),
            .items = items.items,
            .source = .server,
            .truncated = cut,
        };
    }

    fn unreadable_folder(arena: Allocator, shown: []const u8) Allocator.Error!Answer {
        return .{ .text = try arena.print("lsp: cannot read the folder {s}", .{shown}), .failed = true };
    }

    fn ask_workspace(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        request: Request,
        navigation_deadline: u64,
    ) Allocator.Error!Answer {
        const absolute = try client.absolute_of(arena, request.path);
        const stat = Io.Dir.cwd().statFile(client.options.io, absolute, .{}) catch null;
        if (stat == null and request.path.len > 0) return client.no_file(arena, absolute);
        const use_workspace = request.path.len == 0 or (stat != null and stat.?.kind == .directory);
        const path = if (use_workspace)
            try client.infer_workspace_path(arena, table) orelse return no_workspace_server()
        else
            absolute;
        const selection =
            try client.select_probe(arena, table, path, request.server, request.route);
        const probe = switch (selection) {
            .probe => |selected| selected,
            .refused => |answer| return answer,
            .missing => |absence| return client.unavailable(arena, table, request, path, null, absence),
        };
        var notes: StartupNotes = .{};
        const index = try client.session_of(
            arena,
            probe.config,
            probe.program,
            probe.root,
            navigation_deadline,
            &notes,
        ) orelse return .{ .text = notes.text.items, .failed = true, .outcome = .startup };
        const params = try arena.print("{{\"query\":{f}}}", .{json_string(request.query)});
        const reply = client.call_reply(
            arena,
            index,
            WORKSPACE_SYMBOL_METHOD,
            params,
            navigation_deadline,
            client.options.request_ns,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |broken_err| {
                const line = try client.broken(arena, index, broken_err, WORKSPACE_SYMBOL_METHOD, client.options.request_ns);
                return .{
                    .text = try std.mem.concat(arena, u8, &.{ notes.text.items, line }),
                    .failed = true,
                    .outcome = broken_outcome(broken_err),
                };
            },
        };
        var rows: Rows = .{ .client = client, .arena = arena };
        var answer = switch (reply) {
            .result => |value| try rows.workspace_symbols(value, request.query),
            .rejected => |message| try rpc_rejected(arena, WORKSPACE_SYMBOL_METHOD, message),
        };
        if (notes.text.items.len > 0)
            answer.text = try std.mem.concat(arena, u8, &.{ notes.text.items, answer.text });
        return answer;
    }

    const Probe = struct { config: config_module.Config, program: []const u8, root: []const u8 };

    const AbsentCandidate = struct { server: []const u8, detail: []const u8 };

    const Absence = struct {
        missing: std.ArrayList(AbsentCandidate) = .empty,
        skipped: std.ArrayList(AbsentCandidate) = .empty,
    };

    const Selection = union(enum) {
        probe: Probe,
        refused: Answer,
        missing: Absence,

        fn refuse(message: []const u8) Selection {
            return .{ .refused = .{ .text = message, .failed = true } };
        }
    };

    fn select_probe(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        path: []const u8,
        want: []const u8,
        route: Route,
    ) Allocator.Error!Selection {
        if (want.len > 0) return client.explicit_probe(arena, table, path, want);
        const workspace = client.options.workspace;
        const io = client.options.io;
        const extension = std.fs.path.extension(path);
        const preferred = client.preferences.get(extension) orelse "";
        var installed: std.ArrayList(Probe) = .empty;
        var absence: Absence = .{};
        for (try client.candidates(arena, table, path)) |candidate| {
            const config = candidate.config;
            if (skipped_folder(workspace, path, config.skip)) |folder| {
                try absence.skipped.append(arena, .{ .server = config.server, .detail = folder });
                continue;
            }
            const program = try client.find_program(arena, config) orelse {
                try absence.missing.append(arena, .{ .server = config.server, .detail = config.command[0] });
                continue;
            };
            try installed.append(
                arena,
                .{ .config = config, .program = program, .root = workspace },
            );
        }
        for (installed.items) |*probe| {
            if (!std.mem.eql(u8, probe.config.server, preferred)) continue;
            probe.root = try root_of(arena, io, workspace, path, probe.config.markers);
            return .{ .probe = probe.* };
        }
        if (installed.items.len > 1) switch (route) {
            .navigate => {},
            // A kept choice that is not installed here is still the choice.
            .scout => {
                if (preferred.len > 0) return client.explicit_probe(arena, table, path, preferred);
                return .{ .refused = .{
                    .text = SCOUT_AMBIGUOUS,
                    .failed = true,
                    .outcome = .unavailable,
                    .reason = SCOUT_AMBIGUOUS,
                } };
            },
        };
        var best: ?Probe = null;
        var nearest: usize = 0;
        var tied: std.ArrayList([]const u8) = .empty;
        for (installed.items) |installed_probe| {
            var probe = installed_probe;
            const config = probe.config;
            const marker = try marked_root(arena, io, workspace, path, config.markers);
            probe.root = if (marker) |folder|
                folder
            else
                try root_of(arena, io, workspace, path, config.markers);
            // All roots are ancestors of the same path. No marker ranks below any marker.
            const marker_rank = if (marker) |dir| dir.len else 0;
            if (best == null or marker_rank > nearest) {
                best = probe;
                nearest = marker_rank;
                tied.clearRetainingCapacity();
            }
            if (marker_rank == nearest) try tied.append(arena, config.server);
        }
        if (best) |probe| {
            if (tied.items.len == 1) return .{ .probe = probe };
            return .refuse(try arena.print(
                "lsp: {d} servers take {s} with equally near root markers: {s}. " ++
                    "Name one: lsp{{..., server={f}}} (kept for *{s} this session), " ++
                    "or set \"enabled\": false for the other in {s}.",
                .{ tied.items.len, std.fs.path.basename(path), try std.mem.join(arena, ", ", tied.items), json_string(tied.items[0]), extension, try client.user_checks_path(arena) },
            ));
        }
        return .{ .missing = absence };
    }

    fn skipped_folder(workspace: []const u8, path: []const u8, skip: []const []const u8) ?[]const u8 {
        // A path outside the workspace is tested whole.
        const relative = if (inside(path, workspace)) path[workspace.len..] else path;
        return config_module.skipped_folder(relative, skip);
    }

    fn unavailable(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        request: Request,
        path: []const u8,
        source: ?[]const u8,
        absence: Absence,
    ) Allocator.Error!Answer {
        const miss = try client.no_installed_text(arena, path, absence);
        if (source) |data| {
            if (request.kind == .symbols or (request.kind == .definition and request.symbol.len > 0)) {
                const shown = client.shown_path(path);
                if (try outline_fallback(arena, request, path, shown, data, miss)) |answer| {
                    var found = answer;
                    found.miss = miss;
                    return found;
                }
            }
        }
        const message = if (miss.len > 0) miss else try arena.print(
            "lsp: no language server for {s} (servers: {s}; Settings → Code checks, {s}). " ++
                "grep pattern=<name> path={s} finds names.",
            .{
                std.fs.path.basename(path),
                try config_module.server_list(arena, client.options.io, client.options.path_env, table),
                try client.user_checks_path(arena),
                if (request.path.len > 0) request.path else ".",
            },
        );
        return .{
            .text = message,
            .failed = true,
            .outcome = .unavailable,
            .reason = miss,
            .miss = miss,
        };
    }

    fn no_installed_text(client: *Client, arena: Allocator, path: []const u8, absence: Absence) Allocator.Error![]const u8 {
        const missing = absence.missing.items;
        const skipped = absence.skipped.items;
        if (missing.len == 0 and skipped.len == 0) return "";
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "lsp: no language server for {s}:", .{std.fs.path.basename(path)});
        for (missing, 0..) |entry, index| {
            try out.print(arena, "{s} {s} ({s} not found on PATH)", .{
                if (index == 0) "" else ",", entry.server, entry.detail,
            });
        }
        for (skipped, 0..) |entry, index| {
            try out.print(arena, "{s} {s} skips {s}/", .{
                if (index == 0 and missing.len == 0) "" else ",", entry.server, entry.detail,
            });
        }
        try out.print(
            arena,
            ". Install one, or add another in {s}: {{\"servers\": [{{\"id\": \"<name>\", " ++
                "\"include\": [\"*{s}\"], \"command\": [\"<program>\"]}}]}}.",
            .{ try client.user_checks_path(arena), std.fs.path.extension(path) },
        );
        return out.items;
    }

    fn explicit_probe(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        path: []const u8,
        server: []const u8,
    ) Allocator.Error!Selection {
        const config = switch (try config_module.of_server_with_checks(
            arena,
            client.options.io,
            client.options.checks_files,
            table,
            path,
            server,
        )) {
            .config => |config| config,
            .disabled => return .refuse(try arena.print(
                "lsp: server {f} is disabled in the settings (\"enabled\": true in {s} turns it on)",
                .{ json_string(server), try client.user_checks_path(arena) },
            )),
            .unknown => |ids| return .refuse(try arena.print(
                "lsp: no server {f} (servers: {s})",
                .{ json_string(server), ids },
            )),
        };
        const program = try client.find_program(arena, config) orelse return .refuse(try arena.print(
            "lsp: server {f} is not installed ({s} not found on PATH)",
            .{ json_string(server), config.command[0] },
        ));
        const root = try root_of(arena, client.options.io, client.options.workspace, path, config.markers);
        try client.remember_server(std.fs.path.extension(path), config.server);
        return .{ .probe = .{ .config = config, .program = program, .root = root } };
    }

    fn remember_server(client: *Client, extension: []const u8, server: []const u8) Allocator.Error!void {
        if (extension.len == 0) return;
        const gpa = client.options.gpa;
        const preferences = &client.preferences;
        if (preferences.getPtr(extension)) |saved| {
            if (std.mem.eql(u8, saved.*, server)) return;
            const replacement = try gpa.dupe(u8, server);
            gpa.free(saved.*);
            saved.* = replacement;
            return;
        }
        const key = try gpa.dupe(u8, extension);
        errdefer gpa.free(key);
        const value = try gpa.dupe(u8, server);
        errdefer gpa.free(value);
        if (preferences.count() == PREFERENCES_MAX) {
            // Bound storage even when explicit calls name files with arbitrary extensions.
            const oldest_key = preferences.keys()[0];
            const oldest_server = preferences.values()[0];
            preferences.orderedRemoveAt(0);
            gpa.free(oldest_key);
            gpa.free(oldest_server);
        } else try preferences.ensureUnusedCapacity(gpa, 1);
        preferences.putAssumeCapacity(key, value);
    }

    fn user_checks_path(client: *Client, arena: Allocator) Allocator.Error![]const u8 {
        var home: []const u8 = "";
        for (client.options.servers.env) |entry| {
            const key, const value = std.mem.cutScalar(u8, entry, '=') orelse continue;
            if (std.mem.eql(u8, key, "YMIR_CHECKS_FILE") and value.len > 0) return value;
            if (std.mem.eql(u8, key, "HOME")) home = value;
        }
        return arena.print("{s}/.ymir/checks.json", .{home});
    }

    fn infer_workspace_path(client: *Client, arena: Allocator, table: *const languages.Table) Allocator.Error!?[]const u8 {
        var folders: u32 = 0;
        const workspace = client.options.workspace;
        const sample = try client.workspace_probe(arena, table, workspace, 0, &folders) orelse
            return null;
        // A workspace search ranks root markers from the workspace, not the sampled subfolder.
        return try std.fs.path.join(arena, &.{ workspace, sample.name });
    }

    fn no_workspace_server() Answer {
        return .{ .text = "lsp: give path (no server matches the project's files)", .failed = true };
    }

    fn candidates(
        client: *const Client,
        arena: Allocator,
        table: *const languages.Table,
        path: []const u8,
    ) Allocator.Error![]const config_module.Candidate {
        return config_module.candidates_with_checks(
            arena,
            client.options.io,
            client.options.checks_files,
            table,
            path,
        );
    }

    fn find_program(client: *Client, arena: Allocator, config: config_module.Config) Allocator.Error!?[]const u8 {
        return config_module.find_program(arena, client.options.io, client.options.path_env, config.command[0]);
    }

    const WorkspaceProbe = struct { name: []const u8, priority: usize };

    /// Find a file name read by the first installed server in table order. Every folder down to
    /// `PROBE_DEPTH_MAX` counts, each read whole: a large folder does not hide the others. A
    /// dot folder is skipped; any other entry that is not a folder (a dot file, a link) is
    /// matched by its name. `folders` counts the folders read.
    fn workspace_probe(
        client: *Client,
        arena: Allocator,
        table: *const languages.Table,
        folder: []const u8,
        depth: u32,
        folders: *u32,
    ) Allocator.Error!?WorkspaceProbe {
        assert(depth <= PROBE_DEPTH_MAX);
        if (folders.* == PROBE_FOLDERS_MAX) return null;
        folders.* += 1;
        const io = client.options.io;
        const open_options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
        var dir = Io.Dir.cwd().openDir(io, folder, open_options) catch return null;
        defer dir.close(io);
        var it = dir.iterate();
        var best: ?WorkspaceProbe = null;
        for (0..PROBE_ENTRIES_MAX) |_| {
            const item = (it.next(io) catch break) orelse break;
            const found: WorkspaceProbe = switch (item.kind) {
                .directory => child: {
                    if (depth == PROBE_DEPTH_MAX) continue;
                    if (std.mem.startsWith(u8, item.name, ".")) continue;
                    const path = try std.fs.path.join(arena, &.{ folder, item.name });
                    const next = depth + 1;
                    const child = try client.workspace_probe(arena, table, path, next, folders);
                    break :child child orelse continue;
                },
                else => file: {
                    for (try client.candidates(arena, table, item.name)) |candidate| {
                        if (best) |current| {
                            if (candidate.priority >= current.priority) break;
                        }
                        if (try client.find_program(arena, candidate.config) == null) continue;
                        const name = if (candidate.suffix.len > 0)
                            try arena.print("x{s}", .{candidate.suffix})
                        else
                            try arena.dupe(u8, item.name);
                        break :file .{ .name = name, .priority = candidate.priority };
                    }
                    continue;
                },
            };
            if (best == null or found.priority < best.?.priority) best = found;
            if (found.priority == 0) break;
        }
        return best;
    }

    /// The absolute path of a request path; a relative one is below the workspace.
    fn absolute_of(client: *Client, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
        const joined = if (std.fs.path.isAbsolute(path))
            path
        else
            try std.fs.path.join(arena, &.{ client.options.workspace, path });
        return std.fs.path.resolve(arena, &.{joined});
    }

    const StartupNotes = struct {
        text: std.ArrayList(u8) = .empty,
        reason: []const u8 = "",
        timed_out: bool = false,
    };

    pub fn launch_server(
        client: *Client,
        argv: []const []const u8,
        root: []const u8,
    ) Servers.Launched {
        const profile = client.options.admission.select();
        return client.options.servers.launch(argv, root, if (profile) |base| base.* else null);
    }

    /// The session of (server, root), started and initialized when there is none. Null: it
    /// did not start; `notes` says why. A server that ended since the last call adds a line.
    fn session_of(
        client: *Client,
        arena: Allocator,
        config: config_module.Config,
        program: []const u8,
        root: []const u8,
        navigation_deadline: u64,
        notes: *StartupNotes,
    ) Allocator.Error!?usize {
        if (client.options.clock.monotonic_ns() >= navigation_deadline) return null;
        const servers = client.options.servers;
        for (client.sessions.items, 0..) |*session, index| {
            if (!std.mem.eql(u8, session.server, config.server) or
                !std.mem.eql(u8, session.root, root))
                continue;
            if (servers.use(session.id)) return index;
            const state = servers.state(session.id);
            try notes.text.print(
                arena,
                "lsp: {s} ended since the last call ({f}); a fresh server starts.\n",
                .{ config.server, EndText{ .end = state.end } },
            );
            client.drop(index);
            break;
        }
        if (IS_WINDOWS) return null;
        var argv = try arena.dupe([]const u8, config.command);
        argv[0] = program;
        const launched = client.launch_server(argv, root);
        const started = switch (launched) {
            .failure => |failure| {
                switch (failure) {
                    .socket => |step| {
                        notes.reason = switch (step) {
                            .create => "pipe failed",
                            .nonblocking => "cannot make language server stdin nonblocking",
                        };
                    },
                    .start => |status| {
                        if (posix_status_name(status.code)) |name| {
                            notes.reason = try arena.print("cannot start {s}: E{s}", .{ config.command[0], name });
                        }
                    },
                    else => {},
                }
                if (notes.reason.len > 0) {
                    try notes.text.print(arena, "lsp: {s}", .{notes.reason});
                    return null;
                }
                const detail: FailureText = .{ .failure = failure };
                notes.reason = try arena.print("cannot start {s}: {f}", .{ config.command[0], detail });
                try notes.text.print(arena, "lsp: {s} did not start: {f}\n", .{ config.server, detail });
                return null;
            },
            .server => |started| started,
        };
        const gpa = client.options.gpa;
        try client.sessions.ensureUnusedCapacity(gpa, 1);
        const server = gpa.dupe(u8, config.server) catch |err| {
            servers.free(started.id);
            return err;
        };
        const root_copy = gpa.dupe(u8, root) catch |err| {
            gpa.free(server);
            servers.free(started.id);
            return err;
        };
        client.sessions.appendAssumeCapacity(
            .{
                .server = server,
                .root = root_copy,
                .id = started.id,
                .socket = started.socket,
                .repair_definitions = std.mem.eql(u8, std.fs.path.basename(config.command[0]), "ols"),
            },
        );
        const index = client.sessions.items.len - 1;
        const initialized = client.initialize(arena, index, config, navigation_deadline) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |broken_err| {
                notes.timed_out = broken_outcome(broken_err) == .timeout;
                const line = try client.broken(arena, index, broken_err, "initialize", client.options.init_ns);
                if (try request_failure(arena, broken_err, "initialize", client.options.init_ns)) |cause|
                    notes.reason = try arena.print("{s} did not start: {s}", .{ config.server, cause });
                try notes.text.appendSlice(arena, line);
                return null;
            },
        };
        switch (initialized) {
            .accepted => return index,
            .rejected => |message| {
                client.drop(index);
                notes.reason = try arena.print("{s} did not start: initialize: {s}", .{ config.server, message });
            },
            .input_closed, .notify_failed => {
                if (initialized == .notify_failed) notes.timed_out = initialized.notify_failed;
                client.drop(index);
                notes.reason = if (initialized == .input_closed)
                    "the server ended (cannot send initialized notification)"
                else
                    "cannot send initialized notification";
            },
        }
        try notes.text.print(arena, "lsp: {s}", .{notes.reason});
        return null;
    }

    const Initialize = union(enum) {
        accepted,
        rejected: []const u8,
        input_closed,
        notify_failed: bool,
    };

    fn initialize(
        client: *Client,
        arena: Allocator,
        index: usize,
        config: config_module.Config,
        deadline: u64,
    ) (Allocator.Error || Broken)!Initialize {
        const session = &client.sessions.items[index];
        const root_uri = try uri_of(arena, session.root);
        const params = try arena.print(
            \\{{"processId":null,"rootUri":{f},"rootPath":{f},"workspaceFolders":[{{"uri":{f},"name":{f}}}],"initializationOptions":{s},"capabilities":{{"textDocument":{{"synchronization":{{"didSave":false}},"definition":{{"linkSupport":true}},"references":{{}},"hover":{{"contentFormat":["plaintext","markdown"]}},"documentSymbol":{{"hierarchicalDocumentSymbolSupport":true}},"publishDiagnostics":{{"versionSupport":true}},"diagnostic":{{}}}},"workspace":{{"configuration":true,"workspaceFolders":true,"symbol":{{}}}}}}}}
        , .{
            json_string(root_uri),
            json_string(session.root),
            json_string(root_uri),
            json_string(std.fs.path.basename(session.root)),
            config.init_json,
        });
        const result = switch (try client.call_reply(arena, index, "initialize", params, deadline, client.options.init_ns)) {
            .result => |value| value,
            .rejected => |message| return .{ .rejected = message },
        };
        if (field(result, "capabilities")) |capabilities| {
            if (field(capabilities, "diagnosticProvider")) |provider|
                client.sessions.items[index].pull = switch (provider) {
                    .null => false,
                    .bool => |on| on,
                    else => true,
                };
        }
        client.notify(arena, index, "initialized", "{}", deadline) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Closed => .input_closed,
            else => |broken_err| .{ .notify_failed = broken_outcome(broken_err) == .timeout },
        };
        return .accepted;
    }

    /// Sends the file (open or changed), then asks the request's question.
    fn exchange(
        client: *Client,
        arena: Allocator,
        index: usize,
        config: config_module.Config,
        request: Request,
        absolute: []const u8,
        data: []const u8,
        view: SymbolView,
        found: ?Position,
        navigation_deadline: u64,
    ) (Allocator.Error || Broken)!Answer {
        const uri = try uri_of(arena, absolute);
        if (request.kind == .diagnostics) {
            const deadline = client.limit_wait(navigation_deadline, client.options.request_ns);
            return client.diagnostic_answer(arena, index, config, uri, absolute, data, deadline);
        }
        if (client.sessions.items[index].repair_definitions and request.kind == .definition)
            try client.refresh_definitions(index, config.language, uri, navigation_deadline);
        _ = client.sync(arena, index, config.language, uri, data, navigation_deadline) catch |err| switch (err) {
            error.Closed => return client.sync_failed(arena, index, config.server, request.path),
            else => |other| return other,
        };
        const shown = client.shown_path(absolute);
        var rows: Rows = .{ .client = client, .arena = arena };
        try rows.files.append(
            arena,
            try Rows.File.init(arena, absolute, data),
        );
        switch (request.kind) {
            .diagnostics => unreachable,
            .symbols => {
                const params = try arena.print(
                    "{{\"textDocument\":{{\"uri\":{f}}}}}",
                    .{json_string(uri)},
                );
                const method = METHODS.get(.symbols);
                const reply = try client.navigation_reply(arena, index, method, params, absolute, navigation_deadline);
                return switch (reply) {
                    .result => |value| rows.symbols(shown, request.path, value, view),
                    .failure => |answer| answer,
                };
            },
            .definition, .references, .hover => {
                const position = found.?;
                const context = if (request.kind == .references) switch (request.route) {
                    .scout => ",\"context\":{\"includeDeclaration\":false}",
                    else => ",\"context\":{\"includeDeclaration\":true}",
                } else "";
                const params = try arena.print(
                    "{{\"textDocument\":{{\"uri\":{f}}},\"position\":{{\"line\":{d}," ++
                        "\"character\":{d}}}{s}}}",
                    .{ json_string(uri), position.line, position.character, context },
                );
                const method = METHODS.get(request.kind);
                const reply = try client.navigation_reply(arena, index, method, params, absolute, navigation_deadline);
                const result = switch (reply) {
                    .result => |value| value,
                    .failure => |answer| return answer,
                };
                if (request.kind == .hover) {
                    return client.hover_answer(arena, index, .{
                        .request = request,
                        .absolute = absolute,
                        .position = position,
                        .params = params,
                        .deadline = navigation_deadline,
                    }, result);
                }
                return rows.navigation(result, request, config.server, position.line, index, navigation_deadline);
            },
        }
    }

    const NavigationReply = union(enum) { result: JsonValue, failure: Answer };

    fn navigation_reply(
        client: *Client,
        arena: Allocator,
        index: usize,
        method: []const u8,
        params: []const u8,
        absolute: []const u8,
        deadline: u64,
    ) Allocator.Error!NavigationReply {
        const wait_ns = client.options.request_ns;
        const reply = client.call_reply(arena, index, method, params, deadline, wait_ns) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |broken_err| {
                const line = try client.broken(arena, index, broken_err, method, wait_ns);
                const outcome = broken_outcome(broken_err);
                return .{ .failure = .{
                    .text = line,
                    .failed = true,
                    .outcome = outcome,
                    .fallback_path = if (outcome == .failed) try client.fallback_file(arena, absolute) else "",
                } };
            },
        };
        switch (reply) {
            .result => |value| return .{ .result = value },
            .rejected => |message| {
                var answer = try rpc_rejected(arena, method, message);
                answer.fallback_path = try client.fallback_file(arena, absolute);
                return .{ .failure = answer };
            },
        }
    }

    fn fallback_file(client: *const Client, arena: Allocator, absolute: []const u8) Allocator.Error![]const u8 {
        if (absolute.len == 0) return "";
        const io = client.options.io;
        const real = Io.Dir.cwd().realPathFileAlloc(io, absolute, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "",
        };
        if (real.len > FALLBACK_PATH_BYTES_MAX) return "";
        const info = Io.Dir.cwd().statFile(io, real, .{}) catch return "";
        return if (info.kind == .file) real else "";
    }

    fn sync_failed(
        client: *Client,
        arena: Allocator,
        index: usize,
        server: []const u8,
        path: []const u8,
    ) Allocator.Error!Answer {
        client.drop(index);
        return .{
            .text = try arena.print(
                "lsp: {s} did not take {s} (the server stopped or is busy; it restarts on the next call). " ++
                    "read path={s} works meanwhile.",
                .{ server, path, path },
            ),
            .failed = true,
            .outcome = .failed,
        };
    }

    fn diagnostic_answer(
        client: *Client,
        arena: Allocator,
        index: usize,
        config: config_module.Config,
        uri: []const u8,
        absolute: []const u8,
        source: []const u8,
        deadline: u64,
    ) (Allocator.Error || Broken)!Answer {
        const clock = client.options.clock;
        const started = clock.monotonic_ns();
        const synced = client.sync(arena, index, config.language, uri, source, deadline) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteTimeout => return error.WriteTimeout,
            else => {
                client.drop(index);
                return .{
                    .text = try arena.print("lsp {s}: {s} did not take {s}", .{ config.server, config.server, absolute }),
                    .reason = try arena.print("{s} did not take {s}", .{ config.server, absolute }),
                    .outcome = .failed,
                    .failed = true,
                };
            },
        };
        const report = client.diagnostics_of(arena, index, config, synced, uri, deadline) catch |err| switch (err) {
            error.Closed => {
                client.drop(index);
                return .{
                    .text = try arena.print("lsp {s}: the server ended", .{config.server}),
                    .reason = "the server ended",
                    .outcome = .failed,
                    .failed = true,
                };
            },
            else => |other| return other,
        };
        const elapsed = clock.monotonic_ns() -| started;
        return render_diagnostics(arena, config.server, client.shown_path(absolute), report, elapsed);
    }

    fn hover_answer(
        client: *Client,
        arena: Allocator,
        index: usize,
        site: NavigationSite,
        result: JsonValue,
    ) (Allocator.Error || Broken)!Answer {
        var out: std.ArrayList(u8) = .empty;
        const contents = field(result, "contents") orelse .null;
        if (try append_hover(arena, &out, contents)) {
            if (client.call(
                arena,
                index,
                METHODS.get(.definition),
                site.params,
                site.deadline,
                client.options.request_ns,
            )) |definition| {
                const first = switch (definition) {
                    .array => |array| if (array.items.len > 0) array.items[0] else .null,
                    else => definition,
                };
                if (try Location.decode(arena, first)) |location| {
                    if (location.position.line != site.position.line or !std.mem.eql(u8, location.path, site.absolute)) {
                        try out.print(arena, "\n(defined at {s}:{d})", .{
                            client.shown_path(location.path), location.position.line + 1,
                        });
                    }
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Hover already answered; a failed definition is not a failed hover.
                else => client.drop(index),
            }
        }
        try append_moved(arena, &out, site.request, site.position.line);
        const text = std.mem.trim(u8, out.items, &std.ascii.whitespace);
        return .{
            .text = if (text.len == 0) "No hover information there." else text[0..@min(text.len, HOVER_BYTES_MAX)],
            .source = .server,
        };
    }

    const Synced = struct {
        doc: u8,
        /// The text went to the server in this call (open or change).
        sent: bool,
    };

    /// Opens the document, or sends its new text when it changed.
    fn sync(
        client: *Client,
        arena: Allocator,
        index: usize,
        language: []const u8,
        uri: []const u8,
        data: []const u8,
        deadline: u64,
    ) (Allocator.Error || Broken)!Synced {
        const gpa = client.options.gpa;
        const hash = std.hash.Fnv1a_64.hash(data);
        const session = &client.sessions.items[index];
        comptime assert(DOCS_MAX - 1 <= std.math.maxInt(u8));
        assert(session.docs.items.len <= DOCS_MAX);
        for (session.docs.items, 0..) |*doc, position| {
            if (!std.mem.eql(u8, doc.uri, uri)) continue;
            const doc_index: u8 = @intCast(position);
            if (doc.hash == hash) return .{ .doc = doc_index, .sent = false };
            if (session.repair_definitions and doc.definition_before == null) {
                const symbols = try client.capture_definition_symbols(arena, index, uri, deadline);
                doc.definition_before = .{ .source = doc.definition_source, .symbols = symbols };
                doc.definition_source = "";
            }
            const params = try arena.print(
                "{{\"textDocument\":{{\"uri\":{f},\"version\":{d}}},\"contentChanges\":[{{\"text" ++
                    "\":{f}}}]}}",
                .{ json_string(uri), doc.version + 1, json_string(data) },
            );
            try client.notify(arena, index, "textDocument/didChange", params, deadline);
            doc.version += 1;
            doc.hash = hash;
            doc.fresh = false;
            return .{ .doc = doc_index, .sent = true };
        }
        if (session.docs.items.len >= DOCS_MAX) {
            var oldest = session.docs.orderedRemove(0);
            defer oldest.deinit(gpa);
            const params = try arena.print(
                "{{\"textDocument\":{{\"uri\":{f}}}}}",
                .{json_string(oldest.uri)},
            );
            try client.notify(arena, index, "textDocument/didClose", params, deadline);
        }
        try session.docs.ensureUnusedCapacity(gpa, 1);
        const owned_uri = try gpa.dupe(u8, uri);
        errdefer gpa.free(owned_uri);
        const source = if (session.repair_definitions and data.len <= SNAPSHOT_BYTES_MAX)
            try gpa.dupe(u8, data)
        else
            "";
        errdefer gpa.free(source);
        const params = try arena.print(
            "{{\"textDocument\":{{\"uri\":{f},\"languageId\":{f},\"version\":1,\"text\":{f}}}}}",
            .{ json_string(uri), json_string(language), json_string(data) },
        );
        try client.notify(arena, index, "textDocument/didOpen", params, deadline);
        session.docs.appendAssumeCapacity(.{
            .uri = owned_uri,
            .version = 1,
            .hash = hash,
            .definition_source = source,
        });
        errdefer comptime unreachable;
        assert(session.docs.items.len <= DOCS_MAX);
        return .{ .doc = @intCast(session.docs.items.len - 1), .sent = true };
    }

    // Refresh previously opened definition targets, not other files in the workspace.
    fn refresh_definitions(
        client: *Client,
        index: usize,
        language: []const u8,
        current_uri: []const u8,
        deadline: u64,
    ) (Allocator.Error || Broken)!void {
        var scratch: std.heap.ArenaAllocator = .init(client.options.gpa);
        defer scratch.deinit();
        const session = &client.sessions.items[index];
        for (session.docs.items) |doc| {
            if (std.mem.eql(u8, doc.uri, current_uri)) continue;
            if (client.options.clock.monotonic_ns() >= deadline) return error.Timeout;
            _ = scratch.reset(.retain_capacity);
            const arena = scratch.allocator();
            const path = try path_of(arena, doc.uri) orelse continue;
            const text = Io.Dir.cwd().readFileAlloc(
                client.options.io,
                path,
                arena,
                .limited(FILE_BYTES_MAX),
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            _ = try client.sync(arena, index, language, doc.uri, text, deadline);
        }
    }

    fn capture_definition_symbols(
        client: *Client,
        arena: Allocator,
        index: usize,
        uri: []const u8,
        deadline: u64,
    ) (Allocator.Error || Broken)![]const u8 {
        const result = try client.definition_symbols(arena, index, uri, deadline);
        var buffer: [SNAPSHOT_BYTES_MAX]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        std.json.Stringify.value(result, .{}, &writer) catch return "";
        return client.options.gpa.dupe(u8, writer.buffered());
    }

    fn definition_symbols(
        client: *Client,
        arena: Allocator,
        index: usize,
        uri: []const u8,
        deadline: u64,
    ) (Allocator.Error || Broken)!JsonValue {
        const params = try arena.print("{{\"textDocument\":{{\"uri\":{f}}}}}", .{json_string(uri)});
        return client.call(arena, index, METHODS.get(.symbols), params, deadline, client.options.request_ns);
    }

    /// The diagnostics array of a document, or null when the server gave none. A pull server
    /// is asked first; a failed or late pull falls back to the push wait: the file's publish
    /// within the push wait, then until no newer one comes for the settle time. A server that
    /// publishes nothing newer leaves its last publish of the file.
    fn diagnostics_of(
        client: *Client,
        arena: Allocator,
        index: usize,
        config: config_module.Config,
        synced: Synced,
        uri: []const u8,
        deadline: u64,
    ) (Allocator.Error || Broken)!DiagnosticReport {
        const clock = client.options.clock;
        if (client.sessions.items[index].pull) {
            const pull_ns = if (config.pull_grace_ms > 0)
                @as(u64, config.pull_grace_ms) * std.time.ns_per_ms
            else
                client.options.pull_ns;
            const params = try arena.print(
                "{{\"textDocument\":{{\"uri\":{f}}}}}",
                .{json_string(uri)},
            );
            if (client.call(
                arena,
                index,
                "textDocument/diagnostic",
                params,
                deadline,
                pull_ns,
            )) |result| {
                if (field(result, "items")) |items| {
                    if (items == .array) return .{ .pull = items };
                }
            } else |err| switch (err) {
                // A late answer is skipped when it comes (its id is not asked for).
                error.Timeout => {},
                else => |other| return other,
            }
        }
        const push_ns = if (config.push_grace_ms > 0)
            @as(u64, config.push_grace_ms) * std.time.ns_per_ms
        else
            client.options.push_ns;
        const doc = synced.doc;
        const before = client.sessions.items[index].docs.items[doc];
        if (!before.fresh and (synced.sent or before.diagnostics.items.len == 0)) {
            client.wait_diagnostics(
                arena,
                index,
                doc,
                @min(deadline, clock.monotonic_ns() +| push_ns),
            ) catch |err| switch (err) {
                // No publish in time: the last one known, or none.
                error.Timeout => {},
                else => |other| return other,
            };
        }
        if (synced.sent and client.sessions.items[index].docs.items[doc].fresh)
            try client.settle(arena, index, doc, deadline);
        const saved = client.sessions.items[index].docs.items[doc];
        if (saved.diagnostics.items.len == 0) return .{ .missing = push_ns };
        const list = try parse(arena, saved.diagnostics.items);
        if (synced.sent and !saved.fresh) return .{ .previous = .{ .list = list, .wait_ns = push_ns } };
        return .{ .push = list };
    }

    /// Reads messages until no newer publish of the document comes for the settle time.
    fn settle(
        client: *Client,
        arena: Allocator,
        index: usize,
        doc: usize,
        deadline: u64,
    ) (Allocator.Error || Broken)!void {
        const clock = client.options.clock;
        var seen = client.sessions.items[index].docs.items[doc].published;
        var until = @min(deadline, clock.monotonic_ns() +| client.options.settle_ns);
        var messages: u32 = 0;
        while (messages < MESSAGES_MAX) : (messages += 1) {
            const message = client.receive(arena, index, until) catch |err| switch (err) {
                error.Timeout => return,
                else => |other| return other,
            };
            _ = try client.handle(arena, index, message, deadline);
            const published = client.sessions.items[index].docs.items[doc].published;
            if (published == seen) continue;
            seen = published;
            until = @min(deadline, clock.monotonic_ns() +| client.options.settle_ns);
        }
    }

    /// The workspace-relative path when inside, else the absolute one.
    fn shown_path(client: *Client, absolute: []const u8) []const u8 {
        const workspace = client.options.workspace;
        if (inside(absolute, workspace)) {
            if (absolute.len == workspace.len) return ".";
            const separator: usize = if (std.fs.path.isSep(workspace[workspace.len - 1])) 0 else 1;
            return absolute[workspace.len + separator ..];
        }
        return absolute;
    }

    // ---- the exchange

    fn send(
        client: *Client,
        arena: Allocator,
        index: usize,
        body: []const u8,
        deadline: u64,
    ) (Allocator.Error || Broken)!void {
        if (body.len > rpc.BODY_BYTES_MAX) return error.BadMessage;
        const bytes = try rpc.frame(arena, body);
        const write_deadline = client.limit_wait(deadline, client.options.write_ns);
        try write_all(client.options.clock, client.sessions.items[index].socket, bytes, write_deadline);
    }

    fn notify(
        client: *Client,
        arena: Allocator,
        index: usize,
        method: []const u8,
        params: []const u8,
        deadline: u64,
    ) (Allocator.Error || Broken)!void {
        const body = try arena.print(
            "{{\"jsonrpc\":\"2.0\",\"method\":{f},\"params\":{s}}}",
            .{ json_string(method), params },
        );
        try client.send(arena, index, body, deadline);
    }

    /// Best-effort requests can ignore a valid server rejection without losing the session.
    fn call(
        client: *Client,
        arena: Allocator,
        index: usize,
        method: []const u8,
        params: []const u8,
        deadline: u64,
        reply_ns: u64,
    ) (Allocator.Error || Broken)!JsonValue {
        return switch (try client.call_reply(arena, index, method, params, deadline, reply_ns)) {
            .result => |value| value,
            .rejected => .null,
        };
    }

    fn call_reply(
        client: *Client,
        arena: Allocator,
        index: usize,
        method: []const u8,
        params: []const u8,
        navigation_deadline: u64,
        reply_ns: u64,
    ) (Allocator.Error || Broken)!Reply {
        return client.call_reply_bounded(
            arena,
            index,
            method,
            params,
            navigation_deadline,
            reply_ns,
            rpc.BODY_BYTES_MAX,
        ) catch |err| switch (err) {
            error.RelationLimit => unreachable,
            else => |rest| return rest,
        };
    }

    fn call_reply_bounded(
        client: *Client,
        arena: Allocator,
        index: usize,
        method: []const u8,
        params: []const u8,
        navigation_deadline: u64,
        reply_ns: u64,
        result_max: usize,
    ) (Allocator.Error || Broken || error{RelationLimit})!Reply {
        const session = &client.sessions.items[index];
        const id = session.next_id;
        session.next_id += 1;
        const body = try arena.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f},\"params\":{s}}}",
            .{ id, json_string(method), params },
        );
        const write_ns = @min(client.options.write_ns, reply_ns);
        try client.send(arena, index, body, client.limit_wait(navigation_deadline, write_ns));
        const deadline = client.limit_wait(navigation_deadline, reply_ns);
        var messages: u32 = 0;
        while (messages < MESSAGES_MAX) : (messages += 1) {
            const bytes = try client.receive_body(arena, index, deadline);
            if (client.options.clock.monotonic_ns() >= deadline) return error.Timeout;
            if (bytes.len > result_max) {
                if (try oversized_result(arena, bytes, id, result_max)) {
                    return error.RelationLimit;
                }
            }
            if (client.options.clock.monotonic_ns() >= deadline) return error.Timeout;
            const message = try parse_received(arena, bytes);
            if (try client.handle(arena, index, message, deadline)) |response| {
                if (response.id != id) continue;
                return response.reply orelse return error.MissingResult;
            }
        }
        return error.BadMessage;
    }

    /// Reads messages until the document's diagnostics are fresh.
    fn wait_diagnostics(
        client: *Client,
        arena: Allocator,
        index: usize,
        doc: usize,
        deadline: u64,
    ) (Allocator.Error || Broken)!void {
        var messages: u32 = 0;
        while (messages < MESSAGES_MAX) : (messages += 1) {
            if (client.sessions.items[index].docs.items[doc].fresh) return;
            const message = try client.receive(arena, index, deadline);
            _ = try client.handle(arena, index, message, deadline);
        }
        return error.BadMessage;
    }

    const Reply = union(enum) { result: JsonValue, rejected: []const u8 };
    const Response = struct { id: i64, reply: ?Reply };

    /// A response is returned; a server request gets its reply; diagnostics are kept.
    fn handle(
        client: *Client,
        arena: Allocator,
        index: usize,
        message: JsonValue,
        deadline: u64,
    ) (Allocator.Error || Broken)!?Response {
        if (message != .object) return error.BadMessage;
        const object = message.object;
        const method: ?[]const u8 = if (object.get("method")) |m|
            (if (m == .string) m.string else null)
        else
            null;
        const id = object.get("id");
        if (method == null) {
            const number = id orelse return null;
            if (number != .integer) return null;
            const reply: ?Reply = reply: {
                if (object.get("error")) |failure| {
                    if (failure != .null) {
                        const message_value = field(failure, "message") orelse .null;
                        break :reply .{ .rejected = if (message_value == .string) message_value.string else "" };
                    }
                }
                if (object.get("result")) |value| break :reply .{ .result = value };
                break :reply null;
            };
            return .{ .id = number.integer, .reply = reply };
        }
        if (id) |request_id| {
            // A server request: configuration items get nulls, the rest a null result.
            var result: []const u8 = "null";
            if (std.meta.stringToEnum(ServerMethod, method.?) == .@"workspace/configuration")
                result = try nulls(arena, object.get("params"));
            const reply = try arena.print(
                "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}",
                .{ std.json.fmt(request_id, .{}), result },
            );
            try client.send(arena, index, reply, deadline);
            return null;
        }
        if (std.meta.stringToEnum(ServerMethod, method.?) == .@"textDocument/publishDiagnostics")
            try client.keep_diagnostics(arena, index, object.get("params"));
        return null;
    }

    fn keep_diagnostics(
        client: *Client,
        arena: Allocator,
        index: usize,
        params: ?JsonValue,
    ) Allocator.Error!void {
        const p = params orelse return;
        if (p != .object) return;
        const uri = p.object.get("uri") orelse return;
        if (uri != .string) return;
        const list = p.object.get("diagnostics") orelse return;
        if (list != .array) return;
        const session = &client.sessions.items[index];
        for (session.docs.items) |*doc| {
            if (!std.mem.eql(u8, doc.uri, uri.string)) continue;
            if (p.object.get("version")) |version| {
                if (version == .integer and version.integer != doc.version) return;
            }
            doc.diagnostics.clearRetainingCapacity();
            try doc.diagnostics.appendSlice(
                client.options.gpa,
                try std.json.Stringify.valueAlloc(arena, list, .{}),
            );
            doc.fresh = true;
            doc.published +%= 1;
            return;
        }
    }

    /// The next message from the server.
    fn receive(
        client: *Client,
        arena: Allocator,
        index: usize,
        deadline: u64,
    ) (Allocator.Error || Broken)!JsonValue {
        return parse_received(
            arena,
            try client.receive_body(
                arena,
                index,
                deadline,
            ),
        );
    }

    fn receive_body(
        client: *Client,
        arena: Allocator,
        index: usize,
        deadline: u64,
    ) (Allocator.Error || Broken)![]const u8 {
        const session = &client.sessions.items[index];
        var buffer: [READ_CHUNK]u8 = undefined;
        // Each read waits for data or the deadline; the inbox caps the message size.
        while (true) {
            if (client.options.clock.monotonic_ns() >= deadline) return error.Timeout;
            const body = session.inbox.next(arena) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadHeader, error.TooLarge => return error.BadMessage,
            };
            if (body) |text| return text;
            const n = try read_some(client.options.clock, session.socket, &buffer, deadline);
            session.inbox.push(client.options.gpa, buffer[0..n]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadHeader, error.TooLarge => return error.BadMessage,
            };
        }
    }

    fn limit_wait(client: *const Client, deadline: u64, duration_ns: u64) u64 {
        return @min(deadline, client.options.clock.monotonic_ns() +| duration_ns);
    }

    /// Frees a session whose exchange broke, and the line that reports it.
    fn broken(
        client: *Client,
        arena: Allocator,
        index: usize,
        err: Broken,
        method: []const u8,
        wait_ns: u64,
    ) Allocator.Error![]const u8 {
        const server = client.sessions.items[index].server;
        const line = switch (err) {
            error.Timeout => try arena.print("lsp: {s}: no answer in {d} s", .{
                method, @divFloor(wait_ns, std.time.ns_per_s),
            }),
            error.WriteTimeout => "lsp: language server write deadline reached",
            error.Closed => "lsp: the server ended",
            error.NonJson => "lsp: a reply that is not JSON",
            error.MissingResult => "lsp: a reply without a result or error",
            error.BadMessage => try arena.print("lsp: {s} sent a message that is not valid " ++
                "JSON-RPC during {s}; it was stopped; the next call starts a fresh server.\n", .{
                server,
                method,
            }),
        };
        client.drop(index);
        return line;
    }

    fn drop(client: *Client, index: usize) void {
        var session = client.sessions.orderedRemove(index);
        client.options.servers.free(session.id);
        session.deinit(client.options.gpa);
    }

    // ---- no server: the definition finder answers

    fn fallback(
        client: *Client,
        arena: Allocator,
        request: Request,
        absolute: []const u8,
        data: []const u8,
        why: []const u8,
    ) Allocator.Error!Answer {
        const shown = client.shown_path(absolute);
        if (request.kind == .symbols or (request.kind == .definition and request.symbol.len > 0)) {
            if (try outline_fallback(arena, request, absolute, shown, data, why)) |answer|
                return answer;
        }
        const finder = client.options.fallback orelse return .{ .text = try arena.print(
            "lsp: {s}; no definition finder answers.\n",
            .{why},
        ), .failed = true, .outcome = .unavailable, .reason = why };
        var items: std.ArrayList(Item) = .empty;
        var cut = false;
        var left: usize = 0;
        const lines = try line_finder.split_lines(arena, data);
        const name = last_part(request.symbol);
        switch (request.kind) {
            .diagnostics => return .{ .text = try arena.print(
                "lsp: {s}; no diagnostics without a language server (use check{{}}).\n",
                .{why},
            ), .failed = true, .outcome = .unavailable, .reason = why },
            .definition, .hover, .symbols => {
                const defs = try finder.defs(arena, absolute, data) orelse &.{};
                for (defs) |d| {
                    if (items.items.len >= ROWS_MAX) {
                        cut = true;
                        break;
                    }
                    if (request.kind != .symbols and !std.mem.eql(u8, last_part(d.name), name))
                        continue;
                    const text = if (request.kind == .symbols)
                        try arena.print(
                            "{t} {s} lines {d}-{d}",
                            .{ d.kind, d.name, d.first, d.last },
                        )
                    else if (d.first >= 1 and d.first <= lines.len)
                        std.mem.trim(u8, lines[d.first - 1], " \t")
                    else
                        d.name;
                    try items.append(arena, .{ .path = shown, .line = d.first, .text = text });
                }
            },
            .references => {
                const refs = try finder.refs(arena, absolute, data, request.symbol) orelse &.{};
                for (refs) |r| {
                    if (r.kind == .comment or r.line == 0 or r.line > lines.len) continue;
                    if (items.items.len >= ROWS_MAX) {
                        cut = true;
                        left += 1;
                        continue;
                    }
                    try items.append(arena, .{ .path = shown, .line = r.line, .text = std.mem.trim(
                        u8,
                        lines[r.line - 1],
                        " \t",
                    ) });
                }
            },
        }
        const head = try arena.print(
            "lsp: {s}; tree-sitter or the line finder answers, by syntax only.\n",
            .{why},
        );
        const body = try render(arena, request.kind, shown, "syntax", items.items, cut, left);
        return .{
            .text = try std.mem.concat(arena, u8, &.{ head, body }),
            .items = items.items,
            .truncated = cut,
            .source = .finder,
            .outcome = .unavailable,
            .reason = why,
        };
    }
};

fn fail(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!Answer {
    return .{ .text = try arena.print(format ++ "\n", args), .failed = true };
}

fn inside(path: []const u8, folder: []const u8) bool {
    if (!std.mem.startsWith(u8, path, folder)) return false;
    return path.len == folder.len or path[folder.len] == '/' or path[folder.len] == '\\' or
        (folder.len > 0 and (folder[folder.len - 1] == '/' or folder[folder.len - 1] == '\\'));
}

fn is_positional(kind: Kind) bool {
    return switch (kind) {
        .definition, .references, .hover => true,
        .symbols, .diagnostics => false,
    };
}

fn no_position(arena: Allocator, request: Request, nearby: []const u8) Allocator.Error!Answer {
    if (request.symbol.len == 0) return .{
        .text = try arena.print("lsp: {s} has no line {d}", .{ request.path, request.line }),
        .failed = true,
    };
    const close_names = if (nearby.len > 0) try arena.print(" Close names: {s}.", .{nearby}) else "";
    if (request.path.len == 0) return .{ .text = try arena.print(
        "lsp: no symbol {f} in the project.{s} symbols query=<part of the name> searches it.",
        .{ json_string(request.symbol), close_names },
    ), .failed = true };
    return .{ .text = try arena.print(
        "lsp: {f} is not in {s}.{s} Do not guess names: symbols path={s} lists its names, " ++
            "symbols query=<name> searches the project.",
        .{ json_string(request.symbol), request.path, close_names, request.path },
    ), .failed = true };
}

fn last_part(name: []const u8) []const u8 {
    const cut = std.mem.findLastAny(u8, name, ".:") orelse return name;
    return name[cut + 1 ..];
}

fn navigation_timeout() Answer {
    return .{
        .text = "lsp: navigation deadline reached",
        .reason = "navigation deadline reached",
        .failed = true,
        .outcome = .timeout,
    };
}

fn request_failure(arena: Allocator, err: Broken, method: []const u8, wait_ns: u64) Allocator.Error!?[]const u8 {
    return switch (err) {
        error.Closed => "the server ended",
        error.Timeout => try arena.print("{s}: no answer in {d} s", .{ method, @divFloor(wait_ns, std.time.ns_per_s) }),
        error.WriteTimeout => "language server write deadline reached",
        error.NonJson => "a reply that is not JSON",
        error.MissingResult => "a reply without a result or error",
        error.BadMessage => null,
    };
}

fn broken_outcome(err: Broken) Outcome {
    return switch (err) {
        error.Timeout, error.WriteTimeout => .timeout,
        else => .failed,
    };
}

fn rpc_rejected(arena: Allocator, method: []const u8, message: []const u8) Allocator.Error!Answer {
    return .{
        .text = try arena.print("lsp: {s}: {s}", .{ method, message }),
        .failed = true,
        .outcome = .failed,
    };
}

fn parse_received(arena: Allocator, bytes: []const u8) (Allocator.Error || Broken)!JsonValue {
    return parse(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadMessage => error.NonJson,
    };
}

/// Measure the raw result, not the envelope. Skip nested values without building a JSON tree.
fn oversized_result(
    arena: Allocator,
    bytes: []const u8,
    wanted: u32,
    max: usize,
) (Allocator.Error || Broken)!bool {
    var scan = std.json.Scanner.initCompleteInput(arena, bytes);
    defer scan.deinit();
    if ((scan.next() catch return error.NonJson) != .object_begin) return error.BadMessage;
    var matches = false;
    var large = false;
    while (scan.cursor < bytes.len) {
        const key = scan.nextAllocMax(arena, .alloc_if_needed, 1024) catch return error.NonJson;
        if (key == .object_end) break;
        const name = switch (key) {
            .string => |s| s,
            .allocated_string => |s| s,
            else => return error.BadMessage,
        };
        const kind = scan.peekNextTokenType() catch return error.NonJson;
        switch (kind) {
            .object_end, .array_end, .end_of_document => return error.BadMessage,
            else => {},
        }
        const start = scan.cursor;
        scan.skipValue() catch return error.NonJson;
        const raw = bytes[start..scan.cursor];
        if (std.mem.eql(u8, name, "result")) large = raw.len > max;
        if (std.mem.eql(
            u8,
            name,
            "id",
        )) matches = (std.fmt.parseInt(
            u32,
            raw,
            10,
        ) catch 0) == wanted;
    }
    return matches and large;
}

fn parse(arena: Allocator, text: []const u8) error{ OutOfMemory, BadMessage }!JsonValue {
    return std.json.parseFromSliceLeaky(JsonValue, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadMessage,
    };
}

/// A JSON array of one null per configuration item asked for.
fn nulls(arena: Allocator, params: ?JsonValue) Allocator.Error![]const u8 {
    const p = params orelse return "[]";
    if (p != .object) return "[]";
    const list = p.object.get("items") orelse return "[]";
    if (list != .array) return "[]";
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (0..@min(list.array.items.len, ROWS_MAX)) |index| {
        if (index > 0) try out.append(arena, ',');
        try out.appendSlice(arena, "null");
    }
    try out.append(arena, ']');
    return out.items;
}

const JsonString = struct {
    text: []const u8,

    pub fn format(s: JsonString, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.json.Stringify.encodeJsonString(s.text, .{}, w);
    }
};

fn json_string(text: []const u8) JsonString {
    return .{ .text = text };
}

const EndText = struct {
    end: ?End,

    pub fn format(e: EndText, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const end = e.end orelse return w.writeAll("its output closed");
        switch (end) {
            .exited => |code| try w.print("exit {d}", .{code}),
            .signaled => |signal| try w.print("signal {d}", .{signal}),
            .crashed => |code| try w.print("crash 0x{x}", .{code}),
            .failed_start => |failure| try w.print("start failed: {t}", .{failure.reason}),
        }
    }
};

fn posix_status_name(code: u32) ?[]const u8 {
    if (IS_WINDOWS or code == 0 or code > std.math.maxInt(u16)) return null;
    const status: std.c.E = @fromBackingInt(@as(u16, @intCast(code)));
    return std.enums.tagName(std.c.E, status);
}

const FailureText = struct {
    failure: Servers.Failure,

    pub fn format(f: FailureText, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (f.failure) {
            .busy => try w.writeAll("every language server slot is in use"),
            .unsupported => try w.writeAll("language servers do not run on this system yet"),
            .sandbox => |missing| {
                try w.writeAll("the sandbox lacks");
                var it = missing.iterator();
                while (it.next()) |capability| try w.print(" {t}", .{capability});
            },
            .socket => unreachable, // The caller reports the setup step directly.
            .start => |failure| try w.print("{t} (code {d})", .{ failure.reason, failure.code }),
        }
    }
};

/// A `file://` URI: the path with every byte outside the unreserved set and '/' as %XX.
pub fn uri_of(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "file://");
    for (path) |byte| {
        const plain = std.ascii.isAlphanumeric(
            byte,
        ) or byte == '/' or byte == '-' or byte == '_' or byte == '.' or byte == '~';
        if (plain) try out.append(arena, byte) else try out.print(arena, "%{X:0>2}", .{byte});
    }
    return out.items;
}

/// The path of a `file://` URI, or null.
pub fn path_of(arena: Allocator, uri: []const u8) Allocator.Error!?[]const u8 {
    const PREFIX = "file://";
    if (!std.mem.startsWith(u8, uri, PREFIX)) return null;
    const rest = uri[PREFIX.len..];
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < rest.len) : (index += 1) {
        if (rest[index] == '%' and index + 2 < rest.len + 0 and index + 2 <= rest.len - 1) {
            const byte = std.fmt.parseInt(u8, rest[index + 1 .. index + 3], 16) catch {
                try out.append(arena, '%');
                continue;
            };
            try out.append(arena, byte);
            index += 2;
            continue;
        }
        try out.append(arena, rest[index]);
    }
    return out.items;
}

/// The nearest folder from the file's up to the workspace that holds one of `markers`; the
/// workspace when none does. A marker with a '*' is a pattern and is not looked for. A file
/// outside the workspace gets the root of its own project (`outside_root`).
pub fn root_of(
    arena: Allocator,
    io: Io,
    workspace: []const u8,
    file: []const u8,
    markers: []const []const u8,
) Allocator.Error![]const u8 {
    const folder = std.fs.path.dirname(file) orelse return workspace;
    if (!inside(folder, workspace)) return outside_root(arena, io, folder, markers);
    return try marked_root(arena, io, workspace, file, markers) orelse workspace;
}

/// The nearest folder from the file's that holds one of `markers`, up to the workspace. A file
/// outside the workspace tests its own folder only.
fn marked_root(
    arena: Allocator,
    io: Io,
    workspace: []const u8,
    file: []const u8,
    markers: []const []const u8,
) Allocator.Error!?[]const u8 {
    if (markers.len == 0) return null;
    var folder = std.fs.path.dirname(file) orelse return null;
    var depth: u32 = 0;
    while (depth < ROOT_DEPTH_MAX) : (depth += 1) {
        if (try has_marker(arena, io, folder, markers)) return folder;
        if (folder.len <= workspace.len) break;
        folder = std.fs.path.dirname(folder) orelse break;
        if (!inside(folder, workspace)) break;
    }
    return null;
}

/// The root of a file outside the workspace: its own project, never the workspace, so that the
/// folders of two projects do not mix in one server. With a git folder above `folder`: the
/// nearest folder up to it that holds a marker, else the git folder. Without one: the nearest
/// folder above that holds a marker, else `folder`.
fn outside_root(
    arena: Allocator,
    io: Io,
    folder: []const u8,
    markers: []const []const u8,
) Allocator.Error![]const u8 {
    const git = try git_root(arena, io, folder);
    var current = folder;
    var depth: u32 = 0;
    while (depth < ROOT_DEPTH_MAX) : (depth += 1) {
        if (try has_marker(arena, io, current, markers)) return current;
        if (git) |boundary| {
            if (std.mem.eql(u8, current, boundary)) break;
        }
        const up = std.fs.path.dirname(current) orelse break;
        if (git) |boundary| {
            if (!inside(up, boundary)) break;
        }
        current = up;
    }
    return git orelse folder;
}

/// The nearest folder from `folder` up that holds `.git`, the file system root left out.
fn git_root(arena: Allocator, io: Io, folder: []const u8) Allocator.Error!?[]const u8 {
    var current = folder;
    var depth: u32 = 0;
    while (depth < ROOT_DEPTH_MAX) : (depth += 1) {
        if (try has_marker(arena, io, current, &.{".git"})) return current;
        const up = std.fs.path.dirname(current) orelse return null;
        if (up.len <= 1) return null;
        current = up;
    }
    return null;
}

/// `folder` holds one of `markers`; a marker with a '*' is a pattern and is not looked for.
fn has_marker(
    arena: Allocator,
    io: Io,
    folder: []const u8,
    markers: []const []const u8,
) Allocator.Error!bool {
    for (markers) |marker| {
        if (marker.len == 0 or std.mem.findScalar(u8, marker, '*') != null) continue;
        const candidate = try std.fs.path.join(arena, &.{ folder, marker });
        _ = Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
        return true;
    }
    return false;
}

const Position = definition_snapshot.Position;

fn position_of(data: []const u8, line: u32, column: u32, symbol: []const u8) ?Position {
    const leaf = last_part(symbol);
    const word = if (std.mem.find(u8, data, symbol) != null) symbol else leaf;
    var lines = std.mem.splitScalar(u8, data, '\n');
    var number: u32 = 0;
    var closest: ?Position = null;
    var closest_comment: ?Position = null;
    const requested = @max(line, 1);
    while (lines.next()) |text| {
        number += 1;
        if (word.len == 0) {
            if (number != line) continue;
            const start = if (column > 0)
                @min(column - 1, text.len)
            else
                text.len - std.mem.trimStart(u8, text, " \t").len;
            return .{ .line = number - 1, .character = utf16_length(text[0..start]) };
        }
        const at = word_at(text, word) orelse continue;
        const position: Position = .{
            .line = number - 1,
            .character = utf16_length(text[0 .. at + word.len - leaf.len]),
        };
        if (line == number) return position;
        const candidate = if (is_comment_line(text)) &closest_comment else &closest;
        const distance = @max(number, requested) - @min(number, requested);
        if (candidate.*) |previous| {
            const old = previous.line + 1;
            if (distance >= @max(old, requested) - @min(old, requested)) continue;
        }
        candidate.* = position;
    }
    return closest orelse closest_comment;
}

fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

/// The byte offset of `word` in `text` as a whole word, or null.
fn word_at(text: []const u8, word: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, word)) |at| {
        const before_ok = at == 0 or !is_word_byte(text[at - 1]);
        const after = at + word.len;
        const after_ok = after == text.len or !is_word_byte(text[after]);
        if (before_ok and after_ok) return at;
        from = at + 1;
    }
    return null;
}

/// UTF-16 code units of UTF-8 bytes: a 4-byte sequence is two, a continuation byte none.
fn utf16_length(bytes: []const u8) u32 {
    var units: u32 = 0;
    for (bytes) |byte| {
        if (byte & 0xC0 == 0x80) continue;
        units += if (byte >= 0xF0) 2 else 1;
    }
    return units;
}

/// The byte offset of UTF-16 column `character` in `text` (clamped to its end).
fn byte_offset(text: []const u8, character: u32) usize {
    var units: u32 = 0;
    for (text, 0..) |byte, index| {
        if (byte & 0xC0 == 0x80) continue;
        if (units >= character) return index;
        units += if (byte >= 0xF0) 2 else 1;
    }
    return text.len;
}

fn integer_of(value: ?JsonValue) ?u32 {
    const v = value orelse return null;
    if (v != .integer or v.integer < 0 or v.integer > std.math.maxInt(u32)) return null;
    return @intCast(v.integer);
}

fn field(value: JsonValue, name: []const u8) ?JsonValue {
    if (value != .object) return null;
    return value.object.get(name);
}

fn start_of(range: ?JsonValue) ?Position {
    const start = field(range orelse return null, "start") orelse return null;
    return .{ .line = integer_of(field(
        start,
        "line",
    )) orelse return null, .character = integer_of(field(start, "character")) orelse return null };
}

fn end_line_of(range: ?JsonValue) ?u32 {
    const end = field(range orelse return null, "end") orelse return null;
    return integer_of(field(end, "line"));
}

/// The rows of one answer, with the lines of the files they cite.
const Rows = struct {
    client: *Client,
    arena: Allocator,
    items: std.ArrayList(Item) = .empty,
    cut: bool = false,
    files: std.ArrayList(File) = .empty,

    const File = struct {
        path: []const u8,
        data: []const u8,
        lines: []const []const u8,
        definitions: ?[]const Finder.Def = null,

        fn init(arena: Allocator, path: []const u8, data: []const u8) Allocator.Error!File {
            return .{ .path = path, .data = data, .lines = try line_finder.split_lines(arena, data) };
        }

        fn line_at(file: File, line: u32) []const u8 {
            return if (line > 0 and line <= file.lines.len) file.lines[line - 1] else "";
        }
    };

    fn file_of(rows: *Rows, path: []const u8) Allocator.Error!?usize {
        for (rows.files.items, 0..) |file, index| {
            if (std.mem.eql(u8, file.path, path)) return index;
        }
        if (rows.files.items.len >= FILES_READ_MAX or !std.fs.path.isAbsolute(path)) return null;
        const data = Io.Dir.cwd().readFileAlloc(
            rows.client.options.io,
            path,
            rows.arena,
            .limited(FILE_BYTES_MAX),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => "",
        };
        const index = rows.files.items.len;
        try rows.files.append(rows.arena, try File.init(rows.arena, path, data));
        return index;
    }

    fn definitions_of(rows: *Rows, index: usize) Allocator.Error![]const Finder.Def {
        const file = &rows.files.items[index];
        if (file.definitions) |definitions| return definitions;
        const definitions = if (rows.client.options.fallback) |finder|
            (try finder.defs(rows.arena, file.path, file.data)) orelse &.{}
        else if (line_finder.syntax_of(file.path)) |syntax|
            try line_finder.defs(rows.arena, syntax, file.data)
        else
            &.{};
        file.definitions = definitions;
        return definitions;
    }

    fn add(rows: *Rows, item: Item) Allocator.Error!void {
        if (rows.items.items.len >= ROWS_MAX) {
            rows.cut = true;
            return;
        }
        try rows.items.append(rows.arena, item);
    }

    /// Location, Location[], LocationLink[] or null.
    fn navigation(
        rows: *Rows,
        result: JsonValue,
        request: Request,
        server: []const u8,
        requested_line: u32,
        session_index: usize,
        deadline: u64,
    ) Allocator.Error!Answer {
        assert(request.kind == .definition or request.kind == .references);
        const arena = rows.arena;
        var locations: std.ArrayList(Location) = .empty;
        const list: []const JsonValue = switch (result) {
            .array => |array| array.items,
            .object => &.{result},
            else => &.{},
        };
        for (list) |value| {
            const location = try Location.decode(arena, value) orelse continue;
            try locations.append(arena, location);
        }
        if (locations.items.len == 0) return .{
            .text = try arena.print("No {t} found.", .{request.kind}),
            .source = .server,
        };
        const references = request.kind == .references;
        var out: std.ArrayList(u8) = .empty;
        if (references) {
            std.mem.sort(Location, locations.items, {}, Location.less);
            try write_reference_summary(arena, &out, locations.items, server);
        }
        const count = @min(locations.items.len, ROWS_MAX);
        var outline_failed = false;
        defer if (outline_failed) rows.client.drop(session_index);
        const body_budget: u32 = switch (locations.items.len) {
            1 => DEFINITION_BODY_LINES_MAX,
            2, 3 => SHARED_BODY_LINES_MAX,
            else => 0,
        };
        for (locations.items[0..count], 0..) |initial, index| {
            var location = initial;
            const path = rows.client.shown_path(location.path);
            const file_index = try rows.file_of(location.path);
            const stale = if (references or !rows.client.sessions.items[session_index].repair_definitions)
                false
            else
                rows.repair_definition(
                    session_index,
                    &location,
                    file_index,
                    request.symbol,
                    if (outline_failed) null else deadline,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => failed: {
                        outline_failed = true;
                        break :failed true;
                    },
                };
            const line = location.position.line + 1;
            const raw = if (file_index) |file| rows.files.items[file].line_at(line) else "";
            const text = source_line(raw);
            const byte = byte_offset(raw, location.position.character);
            const column = location.position.character + 1;
            try rows.add(.{ .path = path, .line = line, .column = @intCast(byte + 1), .text = text });
            if (rows.client.options.library_roots) |roots| {
                if (std.fs.path.isAbsolute(location.path)) try roots.learn(arena, location.path);
            }
            if (references) {
                if (index == 0 or !std.mem.eql(u8, locations.items[index - 1].path, location.path))
                    try out.print(arena, "{s}\n", .{path});
                const enclosing = if (file_index) |file|
                    Finder.enclosing(try rows.definitions_of(file), line)
                else
                    null;
                const word = if (request.symbol.len > 0) last_part(request.symbol) else word_at_column(raw, byte);
                try write_reference(arena, &out, location.path, raw, text, line, column, byte, word, enclosing);
            } else {
                try out.print(arena, "{s}:{d}:{d}: {s}{s}\n", .{
                    path, line, column, text, if (stale) " (file changed; position may be stale)" else "",
                });
                if (body_budget > 0 and !stale) {
                    if (file_index) |file| {
                        const enclosing = Finder.enclosing(try rows.definitions_of(file), line);
                        const last = if (enclosing != null and enclosing.?.first == line)
                            enclosing.?.last
                        else
                            location.last orelse line;
                        try write_body(arena, &out, rows.files.items[file].lines, path, line, last, body_budget);
                    }
                }
            }
        }
        if (count < locations.items.len) {
            const more = locations.items.len - count;
            if (references) {
                try out.print(arena, "… {d} more (path= with line= narrows to one use)\n", .{more});
            } else {
                try out.print(arena, "… {d} more\n", .{more});
            }
        }
        try append_moved(arena, &out, request, requested_line);
        return .{
            .text = std.mem.trimEnd(u8, out.items, &std.ascii.whitespace),
            .items = rows.items.items,
            .truncated = count < locations.items.len,
            .source = .server,
        };
    }

    /// Keeps the reported position, marked stale, unless both outlines prove a match.
    fn repair_definition(
        rows: *Rows,
        session_index: usize,
        location: *Location,
        file_index: ?usize,
        name: []const u8,
        outline_deadline: ?u64,
    ) (Allocator.Error || Broken)!bool {
        const client = rows.client;
        const arena = rows.arena;
        const uri = try uri_of(arena, location.path);
        const session = &client.sessions.items[session_index];
        for (session.docs.items) |doc| {
            if (!std.mem.eql(u8, doc.uri, uri)) continue;
            const before = doc.definition_before orelse return false;
            const file = file_index orelse return true;
            const deadline = outline_deadline orelse return true;
            if (name.len == 0 or before.symbols.len == 0 or before.source.len == 0) return true;
            const old = try parse(arena, before.symbols);
            const new = try client.definition_symbols(arena, session_index, uri, deadline);
            const position = try definition_snapshot.repair(arena, name, location.position, .{ .symbols = old, .source = before.source }, .{ .symbols = new, .source = rows.files.items[file].data }) orelse return true;
            if (location.position.line != position.line) location.last = null;
            location.position = position;
            return false;
        }
        return false;
    }

    fn workspace_symbols(rows: *Rows, result: JsonValue, query: []const u8) Allocator.Error!Answer {
        const arena = rows.arena;
        var hits: std.ArrayList(WorkspaceHit) = .empty;
        var outside: u32 = 0;
        const workspace = rows.client.options.workspace;
        const list: []const JsonValue = if (result == .array) result.array.items else &.{};
        for (list) |symbol| {
            const location = field(symbol, "location") orelse .null;
            const uri = field(location, "uri") orelse .null;
            const decoded = if (uri == .string) try path_of(arena, uri.string) else null;
            if (decoded == null or !std.fs.path.isAbsolute(decoded.?)) {
                outside += 1;
                continue;
            }
            const path = try std.fs.path.resolve(arena, &.{decoded.?});
            if (path.len <= workspace.len or !inside(path, workspace)) {
                outside += 1;
                continue;
            }
            const name = field(symbol, "name") orelse continue;
            if (name != .string) continue;
            const range = field(location, "range") orelse .null;
            const start = field(range, "start") orelse .null;
            const line = (integer_of(field(start, "line")) orelse 0) +| 1;
            const kind = integer_of(field(symbol, "kind")) orelse 0;
            try hits.append(arena, .{
                .name = name.string,
                .path = path,
                .line = line,
                .rank = WorkspaceHit.rank_of(last_part(name.string), query),
                .kind = symbol_kind_name(kind),
            });
        }
        if (hits.items.len == 0) return .{
            .text = if (outside > 0)
                try arena.print("No symbols in the project match {f} ({d} outside it).", .{ json_string(query), outside })
            else
                try arena.print("No symbols match {f}.", .{json_string(query)}),
            .source = .server,
        };
        std.mem.sort(WorkspaceHit, hits.items, {}, WorkspaceHit.less);
        var out: std.ArrayList(u8) = .empty;
        const shown = @min(hits.items.len, WORKSPACE_SYMBOLS_MAX);
        for (hits.items[0..shown]) |hit| {
            const path = rows.client.shown_path(hit.path);
            const file_index = try rows.file_of(hit.path);
            const text = if (file_index) |file| source_line(rows.files.items[file].line_at(hit.line)) else "";
            try rows.add(.{ .path = path, .line = hit.line, .text = text });
            try out.print(arena, "{s} ({s}) {s}:{d}", .{ hit.name, hit.kind, path, hit.line });
            if (text.len > 0) try out.print(arena, ": {s}", .{text});
            try out.append(arena, '\n');
        }
        if (shown < hits.items.len)
            try out.print(arena, "… {d} more (a longer query narrows them)\n", .{hits.items.len - shown});
        if (outside > 0)
            try out.print(arena, "({d} outside the project left out)\n", .{outside});
        return .{
            .text = std.mem.trimEnd(u8, out.items, &std.ascii.whitespace),
            .items = rows.items.items,
            .truncated = shown < hits.items.len,
            .source = .server,
        };
    }

    /// DocumentSymbol[] (nested, walked with a bounded stack) or SymbolInformation[].
    fn symbols(
        rows: *Rows,
        path: []const u8,
        requested_path: []const u8,
        result: JsonValue,
        view: SymbolView,
    ) Allocator.Error!Answer {
        const arena = rows.arena;
        var out: std.ArrayList(u8) = .empty;
        const Frame = struct { list: []const JsonValue, next: usize, depth: u32 };
        var stack: std.ArrayList(Frame) = .empty;
        if (result == .array)
            try stack.append(arena, .{ .list = result.array.items, .next = 0, .depth = 0 });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.next >= top.list.len) {
                _ = stack.pop();
                continue;
            }
            const symbol = top.list[top.next];
            top.next += 1;
            const depth = top.depth;
            const name = field(symbol, "name") orelse continue;
            if (name != .string) continue;
            if (rows.items.items.len >= ROWS_MAX) {
                rows.cut = true;
                break;
            }
            const kind = symbol_kind_name(integer_of(field(symbol, "kind")) orelse 0);
            const full = field(symbol, "range");
            const range = field(symbol, "selectionRange") orelse full orelse
                if (field(symbol, "location")) |location| field(location, "range") else null;
            const start = field(range orelse continue, "start") orelse continue;
            const line = (integer_of(field(start, "line")) orelse continue) +| 1;
            const last = (end_line_of(full) orelse 0) +| 1;
            const text = switch (view) {
                .folder_member => text: {
                    assert(rows.files.items.len == 1);
                    const source = source_line(rows.files.items[0].line_at(line));
                    break :text if (source.len > 0) source else try arena.print("{s} ({s})", .{ name.string, kind });
                },
                .document, .symbol_home => try outline_row(arena, depth, name.string, kind, line, last),
            };
            try rows.add(.{ .path = path, .line = line, .text = text });
            if (view == .folder_member) continue;
            try out.appendSlice(arena, text);
            try out.append(arena, '\n');
            const children = field(symbol, "children") orelse continue;
            if (children != .array or children.array.items.len == 0) continue;
            if (depth + 1 >= SYMBOL_DEPTH_MAX) {
                rows.cut = true;
                continue;
            }
            try stack.append(
                rows.arena,
                .{ .list = children.array.items, .next = 0, .depth = depth + 1 },
            );
        }
        if (view == .document and rows.items.items.len == 0)
            try out.print(arena, "No symbols in {s}.", .{requested_path});
        return .{
            .text = std.mem.trimEnd(u8, out.items, &std.ascii.whitespace),
            .source = .server,
            .items = rows.items.items,
            .truncated = rows.cut,
        };
    }
};

const NavigationSite = struct {
    request: Request,
    absolute: []const u8,
    position: Position,
    params: []const u8,
    deadline: u64,
};

fn append_moved(arena: Allocator, out: *std.ArrayList(u8), request: Request, line: u32) Allocator.Error!void {
    if (request.symbol.len == 0 or request.line == 0 or request.line == line + 1) return;
    if (!std.mem.endsWith(u8, out.items, "\n")) try out.append(arena, '\n');
    try out.print(arena, "({f} is on line {d} of {s}, not {d})\n", .{
        json_string(request.symbol), line + 1, request.path, request.line,
    });
}

fn append_hover(arena: Allocator, out: *std.ArrayList(u8), first: JsonValue) Allocator.Error!bool {
    const Frame = struct { items: []const JsonValue, next: usize = 0 };
    var frames: [SYMBOL_DEPTH_MAX]Frame = undefined;
    var depth: u32 = 0;
    var value = first;
    var present = false;
    while (out.items.len < HOVER_BYTES_MAX) {
        if (value == .array) {
            if (depth < frames.len) {
                frames[depth] = .{ .items = value.array.items };
                depth += 1;
            }
        } else {
            present = (try append_hover_part(arena, out, value)) or present;
        }
        value = while (depth > 0) {
            const frame = &frames[depth - 1];
            if (frame.next == frame.items.len) {
                depth -= 1;
                continue;
            }
            if (frame.next > 0) try out.appendSlice(arena, "\n\n");
            const part = frame.items[frame.next];
            frame.next += 1;
            break part;
        } else break;
    }
    return present;
}

fn append_hover_part(arena: Allocator, out: *std.ArrayList(u8), contents: JsonValue) Allocator.Error!bool {
    const raw = switch (contents) {
        .string => contents,
        .object => field(contents, "value") orelse return false,
        else => return false,
    };
    if (raw != .string) return false;
    const text = raw.string[0..@min(raw.string.len, HOVER_BYTES_MAX)];
    const language = field(contents, "language") orelse .null;
    if (language == .string) {
        const name = language.string[0..@min(language.string.len, HOVER_BYTES_MAX)];
        try out.print(arena, "```{s}\n{s}\n```", .{ name, text });
    } else {
        try out.appendSlice(arena, text);
    }
    return std.mem.trim(u8, raw.string, &std.ascii.whitespace).len > 0;
}

const Location = struct {
    path: []const u8,
    position: Position,
    last: ?u32,

    fn decode(arena: Allocator, value: JsonValue) Allocator.Error!?Location {
        const uri = field(value, "uri") orelse field(value, "targetUri") orelse return null;
        if (uri != .string) return null;
        const range = field(value, "range") orelse field(value, "targetSelectionRange") orelse field(value, "targetRange");
        const position = start_of(range) orelse return null;
        if (position.line == std.math.maxInt(u32) or position.character == std.math.maxInt(u32)) return null;
        const path = try path_of(arena, uri.string) orelse return null;
        const last = end_line_of(field(value, "targetRange"));
        return .{ .path = path, .position = position, .last = if (last) |line| line +| 1 else null };
    }

    fn less(_: void, a: Location, b: Location) bool {
        return switch (std.mem.order(u8, a.path, b.path)) {
            .lt => true,
            .gt => false,
            .eq => a.position.line < b.position.line,
        };
    }
};

const WorkspaceHit = struct {
    name: []const u8,
    path: []const u8,
    line: u32,
    kind: []const u8,
    rank: Rank,

    const Rank = enum { exact, prefix, contains, fuzzy };

    fn rank_of(name: []const u8, query: []const u8) Rank {
        if (std.ascii.eqlIgnoreCase(name, query)) return .exact;
        if (std.ascii.startsWithIgnoreCase(name, query)) return .prefix;
        if (std.ascii.findIgnoreCase(name, query) != null) return .contains;
        return .fuzzy;
    }

    fn less(_: void, a: WorkspaceHit, b: WorkspaceHit) bool {
        return @backingInt(a.rank) < @backingInt(b.rank);
    }
};

pub fn symbol_kind_name(kind: u32) []const u8 {
    return if (kind > 0 and kind <= SYMBOL_KINDS.len) SYMBOL_KINDS[kind - 1] else "?";
}

fn outline_fallback(
    arena: Allocator,
    request: Request,
    absolute: []const u8,
    shown: []const u8,
    data: []const u8,
    why: []const u8,
) Allocator.Error!?Answer {
    const syntax = line_finder.syntax_of(absolute) orelse return null;
    const definitions = try line_finder.defs(arena, syntax, data);
    const lines = try line_finder.split_lines(arena, data);
    const name = last_part(request.symbol);
    var out: std.ArrayList(u8) = .empty;
    var items: std.ArrayList(Item) = .empty;
    var cut = false;
    for (definitions) |definition| {
        const raw = lines[definition.first - 1];
        switch (request.kind) {
            .symbols => {
                if (definition.kind != .method and raw.len > 0 and
                    (raw[0] == ' ' or raw[0] == '\t')) continue;
            },
            .definition => if (!std.mem.eql(u8, last_part(definition.name), name)) continue,
            else => unreachable,
        }
        if (items.items.len == ROWS_MAX) {
            cut = true;
            try out.appendSlice(arena, "… (more: grep the name)\n");
            break;
        }
        const text = switch (request.kind) {
            .symbols => try outline_row(arena, 0, definition.name, @tagName(definition.kind), definition.first, definition.last),
            .definition => std.mem.trim(u8, raw, &std.ascii.whitespace),
            else => unreachable,
        };
        try items.append(arena, .{ .path = shown, .line = definition.first, .text = text });
        if (request.kind == .definition) {
            try out.print(arena, "{s}:{d}: {s}\n", .{ shown, definition.first, text });
            try write_body(arena, &out, lines, shown, definition.first, definition.last, SHARED_BODY_LINES_MAX);
        } else {
            try out.appendSlice(arena, text);
            try out.append(arena, '\n');
        }
    }
    if (items.items.len == 0) return null;
    return .{
        .text = try arena.print("(no language server for {s}: declarations found by line)\n{s}", .{
            std.fs.path.basename(absolute), std.mem.trimEnd(u8, out.items, &std.ascii.whitespace),
        }),
        .items = items.items,
        .truncated = cut,
        .source = .finder,
        .outcome = .unavailable,
        .reason = why,
    };
}

fn outline_row(arena: Allocator, depth: u32, name: []const u8, kind: []const u8, line: u32, last: u32) Allocator.Error![]const u8 {
    assert(depth < SYMBOL_DEPTH_MAX);
    const spaces: [SYMBOL_DEPTH_MAX * 2]u8 = @splat(' ');
    const indent = spaces[0 .. depth * 2];
    return if (last > line)
        arena.print("{s}{s} ({s}) :{d}-{d}", .{ indent, name, kind, line, last })
    else
        arena.print("{s}{s} ({s}) :{d}", .{ indent, name, kind, line });
}

fn source_line(raw: []const u8) []const u8 {
    const text = std.mem.trim(u8, raw, &std.ascii.whitespace);
    return text[0..@min(text.len, SOURCE_LINE_BYTES_MAX)];
}

fn is_doc_line(raw: []const u8) bool {
    const text = std.mem.trimStart(u8, raw, &std.ascii.whitespace);
    return std.mem.startsWith(u8, text, "@") or is_comment_line(raw);
}

fn is_comment_line(raw: []const u8) bool {
    const text = std.mem.trimStart(u8, raw, &std.ascii.whitespace);
    for ([_][]const u8{ "//", "#", "--", "*", "/*" }) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return true;
    }
    return false;
}

fn write_body(
    arena: Allocator,
    out: *std.ArrayList(u8),
    lines: []const []const u8,
    path: []const u8,
    line: u32,
    end: u32,
    budget: u32,
) Allocator.Error!void {
    if (line == 0 or line > lines.len) return;
    var doc = line - 1;
    while (doc > 0 and line - 1 - doc < DOC_COMMENT_LINES_MAX) : (doc -= 1) {
        if (!is_doc_line(lines[doc - 1])) break;
    }
    for (lines[doc .. line - 1]) |text|
        try out.print(arena, "    {s}\n", .{std.mem.trimEnd(u8, text, &std.ascii.whitespace)});
    const last = @min(end, lines.len);
    const shown = @min(last, line + budget);
    if (shown > line) {
        for (lines[line..shown]) |text|
            try out.print(arena, "    {s}\n", .{std.mem.trimEnd(u8, text, &std.ascii.whitespace)});
    }
    if (last > shown) try out.print(
        arena,
        "    … {d} more lines to {d} (read{{path=\"{s}\", lines={{{d}, {d}}}}})\n",
        .{ last - shown, last, path, shown + 1, last },
    );
}

fn write_reference_summary(
    arena: Allocator,
    out: *std.ArrayList(u8),
    locations: []const Location,
    server: []const u8,
) Allocator.Error!void {
    var files: u32 = 0;
    for (locations, 0..) |location, index| {
        if (index == 0 or !std.mem.eql(u8, locations[index - 1].path, location.path)) files += 1;
    }
    try out.print(arena, "{d} reference{s} in {d} file{s} ({s})\n", .{
        locations.len, if (locations.len == 1) "" else "s", files, if (files == 1) "" else "s", server,
    });
}

fn word_at_column(raw: []const u8, byte: usize) []const u8 {
    assert(byte <= raw.len);
    var start = byte;
    while (start > 0 and is_word_byte(raw[start - 1])) : (start -= 1) {}
    var end = byte;
    while (end < raw.len and is_word_byte(raw[end])) : (end += 1) {}
    return raw[start..end];
}

const ReferenceKind = enum { definition, comment, string, @"test", call, use };

fn reference_kind(path: []const u8, raw: []const u8, byte: usize, word: []const u8, enclosing: ?Finder.Def, line: u32) ReferenceKind {
    const text = std.mem.trimStart(u8, raw, &std.ascii.whitespace);
    for ([_][]const u8{ "*", "/*", "--" }) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return .comment;
    }
    if (std.mem.startsWith(u8, text, "#")) {
        if (!std.mem.startsWith(u8, text, "#include") and
            !std.mem.startsWith(u8, text, "#define") and
            !std.mem.startsWith(u8, text, "#if")) return .comment;
    }
    var quote: u8 = 0;
    var index: usize = 0;
    while (index < byte) : (index += 1) {
        const c = raw[index];
        if (quote != 0) {
            if (c == '\\') {
                index += 1;
            } else if (c == quote) {
                quote = 0;
            }
            continue;
        }
        switch (c) {
            '"', '`' => quote = c,
            '\'' => if (index == 0 or !is_word_byte(raw[index - 1])) {
                quote = c;
            },
            '/' => if (index + 1 < raw.len and raw[index + 1] == '/') return .comment,
            '#' => if (index > 0 and (raw[index - 1] == ' ' or raw[index - 1] == '\t')) return .comment,
            else => {},
        }
    }
    if (quote != 0) return .string;
    const name = if (enclosing) |definition| definition.name else "";
    if (enclosing) |definition| {
        if (definition.first == line and (word.len == 0 or std.mem.eql(u8, last_part(name), word)))
            return .definition;
    }
    const base = std.fs.path.basename(path);
    for ([_][]const u8{ "_test.", ".test.", ".spec." }) |part| {
        if (std.mem.find(u8, base, part) != null) return .@"test";
    }
    if (std.mem.startsWith(u8, base, "test_") or std.mem.startsWith(u8, name, "test") or
        std.mem.startsWith(u8, name, "Test") or std.mem.find(u8, path, "/tests/") != null or
        std.mem.find(u8, path, "/test/") != null) return .@"test";
    if (word.len == 0) return .use;
    const rest = std.mem.trimStart(u8, raw[@min(byte + word.len, raw.len)..], &std.ascii.whitespace);
    if (std.mem.startsWith(u8, rest, "(")) return .call;
    if (std.mem.startsWith(u8, rest, "{") and std.ascii.isUpper(word[0])) return .call;
    return .use;
}

fn write_reference(
    arena: Allocator,
    out: *std.ArrayList(u8),
    path: []const u8,
    raw: []const u8,
    text: []const u8,
    line: u32,
    column: u32,
    byte: usize,
    word: []const u8,
    enclosing: ?Finder.Def,
) Allocator.Error!void {
    const kind = reference_kind(path, raw, byte, word, enclosing, line);
    const name = if (enclosing) |definition| definition.name else "";
    if (name.len > 0 and kind != .definition) {
        try out.print(arena, "  {d}:{d} [{t} in {s}]: {s}\n", .{ line, column, kind, name, text });
    } else {
        try out.print(arena, "  {d}:{d} [{t}]: {s}\n", .{ line, column, kind, text });
    }
}

/// The text of a document outline or a diagnostic report.
fn render(
    arena: Allocator,
    kind: Kind,
    path: []const u8,
    by: []const u8,
    items: []const Item,
    cut: bool,
    left: usize,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (kind == .references) {
        var files: usize = 0;
        for (items, 0..) |item, index| {
            if (index == 0 or !std.mem.eql(u8, items[index - 1].path, item.path)) files += 1;
        }
        const count = items.len + left;
        try out.print(arena, "{d} reference{s} in {d} file{s} ({s})\n", .{ count, if (count == 1)
            ""
        else
            "s", files, if (files == 1) "" else "s", by });
        for (items) |item| try write_item(arena, &out, item);
        if (left > 0)
            try out.print(arena, "… {d} more (path= with line= narrows to one use)\n", .{left});
        return out.items;
    }
    try out.print(arena, "lsp {t} {s} ({s}): {d} rows{s}\n", .{ kind, path, by, items.len, if (cut)
        try arena.print(", cut at {d}", .{ROWS_MAX})
    else
        "" });
    for (items) |item| try write_item(arena, &out, item);
    return out.items;
}

const DiagnosticReport = union(enum) {
    push: JsonValue,
    pull: JsonValue,
    previous: struct { list: JsonValue, wait_ns: u64 },
    missing: u64,

    const ModeText = struct {
        report: DiagnosticReport,

        pub fn format(mode: ModeText, writer: *Io.Writer) Io.Writer.Error!void {
            switch (mode.report) {
                .push => try writer.writeAll("push"),
                .pull => try writer.writeAll("pull"),
                .previous => |previous| try writer.print(
                    "push; the last published, none newer in {f}",
                    .{Seconds{ .ns = previous.wait_ns }},
                ),
                .missing => |wait_ns| try writer.print(
                    "push; none published in {f}",
                    .{Seconds{ .ns = wait_ns }},
                ),
            }
        }
    };

    fn list(report: DiagnosticReport) JsonValue {
        return switch (report) {
            .push, .pull => |value| value,
            .previous => |previous| previous.list,
            .missing => .null,
        };
    }
};

const Seconds = struct {
    ns: u64,

    pub fn format(seconds: Seconds, writer: *Io.Writer) Io.Writer.Error!void {
        const tenth_ns = std.time.ns_per_s / 10;
        const tenth = @divFloor(seconds.ns +| (tenth_ns / 2), tenth_ns);
        try writer.print("{d}.{d} s", .{ @divFloor(tenth, 10), tenth % 10 });
    }
};

const Diagnostic = struct {
    severity: Severity,
    position: Position,
    message: []const u8,

    const Severity = enum { @"error", warning, info, hint };
    const Sort = struct {
        severity: []const Severity,
        positions: []const Position,

        pub fn lessThan(sort: Sort, a: usize, b: usize) bool {
            const rank_a = @min(@backingInt(sort.severity[a]), @backingInt(Severity.info));
            const rank_b = @min(@backingInt(sort.severity[b]), @backingInt(Severity.info));
            return rank_a < rank_b or (rank_a == rank_b and sort.positions[a].line < sort.positions[b].line);
        }
    };

    fn decode(value: JsonValue) Diagnostic {
        const given = integer_of(field(value, "severity")) orelse 1;
        const range = field(value, "range") orelse .null;
        const start = field(range, "start") orelse .null;
        const raw = field(value, "message") orelse .null;
        const trimmed = if (raw == .string) std.mem.trim(u8, raw.string, &std.ascii.whitespace) else "";
        const first = std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len;
        const message = std.mem.trimEnd(u8, trimmed[0..first], &std.ascii.whitespace);
        return .{
            .severity = switch (given) {
                2 => .warning,
                3 => .info,
                4 => .hint,
                else => .@"error",
            },
            .position = .{
                .line = (integer_of(field(start, "line")) orelse 0) +| 1,
                .character = (integer_of(field(start, "character")) orelse 0) +| 1,
            },
            .message = message[0..@min(message.len, 300)],
        };
    }
};

fn render_diagnostics(
    arena: Allocator,
    server: []const u8,
    path: []const u8,
    report: DiagnosticReport,
    elapsed_ns: u64,
) Allocator.Error!Answer {
    const mode: DiagnosticReport.ModeText = .{ .report = report };
    const elapsed: Seconds = .{ .ns = elapsed_ns };
    var batch: DiagnosticBatch = .{};
    if (report == .missing) return .{
        .text = try arena.print("lsp {s}: no diagnostics of {s} ({f}, {f}; not a clean result)", .{ server, path, mode, elapsed }),
        .diagnostics = batch,
    };
    batch.received = true;
    const data = report.list();
    const list = if (data == .array) data.array.items else &.{};
    if (list.len == 0) return .{
        .text = try arena.print("lsp {s}: no problems in {s} ({f}, {f})", .{ server, path, mode, elapsed }),
        .source = .server,
        .diagnostics = batch,
    };
    var diagnostics: std.MultiArrayList(Diagnostic) = .empty;
    try diagnostics.ensureTotalCapacity(arena, list.len);
    var counts: std.EnumArray(Diagnostic.Severity, u32) = .initFill(0);
    for (list) |value| {
        const diagnostic = Diagnostic.decode(value);
        diagnostics.appendAssumeCapacity(diagnostic);
        counts.getPtr(diagnostic.severity).* += 1;
    }
    const errors = counts.get(.@"error");
    const warnings = counts.get(.warning);
    const view = diagnostics.slice();
    diagnostics.sort(Diagnostic.Sort{ .severity = view.items(.severity), .positions = view.items(.position) });
    var text: std.ArrayList(u8) = .empty;
    try text.print(arena, "lsp {s}: {d} errors, {d} warnings, {d} other ({f}, {f})\n", .{
        server, errors, warnings, diagnostics.len - errors - warnings, mode, elapsed,
    });
    const count = @min(DIAGNOSTICS_MAX, diagnostics.len);
    const items = try arena.alloc(Item, count);
    for (items, 0..) |*item, index| {
        const row = view.get(index);
        item.* = .{
            .path = path,
            .line = row.position.line,
            .column = row.position.character,
            .text = try arena.print("{t}: {s}", .{ row.severity, row.message }),
        };
        try write_item(arena, &text, item.*);
    }
    if (count < diagnostics.len) try text.print(arena, "… {d} more\n", .{diagnostics.len - count});
    batch.total = @intCast(diagnostics.len);
    batch.errors = errors;
    return .{
        .text = std.mem.trimEnd(u8, text.items, &std.ascii.whitespace),
        .items = items,
        .truncated = count < diagnostics.len,
        .source = .server,
        .diagnostics = batch,
    };
}

fn write_item(arena: Allocator, out: *std.ArrayList(u8), item: Item) Allocator.Error!void {
    if (item.column > 0) {
        try out.print(
            arena,
            "{s}:{d}:{d}: {s}\n",
            .{ item.path, item.line, item.column, item.text },
        );
    } else try out.print(arena, "{s}:{d}: {s}\n", .{ item.path, item.line, item.text });
}

// ---- socket I/O with deadlines

fn ms_left(clock: Clock, deadline: u64) error{Timeout}!i32 {
    const now = clock.monotonic_ns();
    if (now >= deadline) return error.Timeout;
    const ms = (deadline - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
    return @intCast(@min(ms, std.math.maxInt(i32)));
}

fn write_all(clock: Clock, socket: Fd, bytes: []const u8, deadline: u64) Broken!void {
    if (IS_WINDOWS) return error.Closed;
    var rest = bytes;
    while (rest.len > 0) {
        if (clock.monotonic_ns() >= deadline) return error.WriteTimeout;
        const flags: u32 = if (builtin.os.tag == .linux) std.c.MSG.NOSIGNAL else 0;
        const n = std.c.send(socket, rest.ptr, rest.len, flags);
        if (n > 0) {
            rest = rest[@intCast(n)..];
            continue;
        }
        if (n < 0) {
            switch (std.c.errno(n)) {
                .INTR => continue,
                .AGAIN => {
                    // A server that does not read its input: the write waits only until the
                    // deadline.
                    var poll_fd = [1]std.c.pollfd{
                        .{ .fd = socket, .events = std.c.POLL.OUT, .revents = 0 },
                    };
                    const wait_ms = ms_left(clock, deadline) catch return error.WriteTimeout;
                    if (std.c.poll(&poll_fd, 1, wait_ms) == 0) return error.WriteTimeout;
                    continue;
                },
                else => return error.Closed,
            }
        }
        return error.Closed;
    }
}

fn read_some(clock: Clock, socket: Fd, buffer: []u8, deadline: u64) Broken!usize {
    if (IS_WINDOWS) return error.Closed;
    // Wait for socket data or close. If the socket is not ready, poll to the deadline.
    while (true) {
        if (clock.monotonic_ns() >= deadline) return error.Timeout;
        const n = std.c.read(socket, buffer.ptr, buffer.len);
        if (n > 0) return @intCast(n);
        if (n == 0) return error.Closed;
        switch (std.c.errno(n)) {
            .INTR => continue,
            .AGAIN => {
                var poll_fd = [1]std.c.pollfd{
                    .{ .fd = socket, .events = std.c.POLL.IN, .revents = 0 },
                };
                if (std.c.poll(&poll_fd, 1, try ms_left(clock, deadline)) == 0) return error.Timeout;
            },
            else => return error.Closed,
        }
    }
}

const testing = std.testing;

test "lsp client: positions in UTF-16, URIs and the root by markers" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // "é" is one UTF-16 unit in two bytes, "😀" two units in four bytes.
    const data = "x\n  é😀 foo(food, foo)\n";
    try testing.expectEqual(
        Position{ .line = 1, .character = 6 },
        position_of(data, 0, 0, "a.b.foo").?,
    );
    try testing.expectEqual(Position{ .line = 1, .character = 2 }, position_of(data, 2, 0, "").?);
    try testing.expectEqual(Position{ .line = 1, .character = 3 }, position_of(data, 2, 5, "").?);
    try testing.expectEqual(Position{ .line = 1, .character = 6 }, position_of(data, 1, 0, "foo").?);
    try testing.expectEqual(@as(usize, 9), byte_offset("  é😀 foo", 6));
    const uri = try uri_of(arena, "/a b/c%.zig");
    try testing.expectEqualStrings("file:///a%20b/c%25.zig", uri);
    try testing.expectEqualStrings("/a b/c%.zig", (try path_of(arena, uri)).?);
    try testing.expect(inside("/w/a", "/w"));
    try testing.expect(!inside("/wa", "/w"));
}

test "lsp client: returned references teach the root listing" {
    const Harness = @import("../harness/harness.zig");
    const SystemClock = @import("../clock.zig").SystemClock;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(io, "project");
    try folder.dir.createDirPath(io, "library");
    try folder.dir.writeFile(io, .{
        .sub_path = "library/header file.fk",
        .data = "fn alpha() {}\n",
    });
    const project = try folder.dir.realPathFileAlloc(io, "project", arena);
    const library = try folder.dir.realPathFileAlloc(io, "library", arena);
    const target = try std.fs.path.join(arena, &.{ library, "header file.fk" });
    const base = try folder.dir.realPathFileAlloc(io, ".", arena);
    var system: SystemClock = .init(io);
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = system.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = project,
        .env = &.{},
        .spill_dir = try std.fs.path.join(arena, &.{ base, "spill" }),
        .bash = "",
    });
    defer harness.deinit();
    const stop: std.atomic.Value(bool) = .init(false);
    const list_request = "{\"path\":\":\"}";
    const before = harness.run(arena, .ls, list_request, false, &stop, .script);
    const learned_line = try arena.print("library: {s} (learned)", .{library});
    try testing.expect(!before.failed);
    try testing.expect(std.mem.find(u8, before.text, learned_line) == null);

    // Feed a server reply to navigation without starting a language server.
    var servers: Servers = undefined;
    var client: Client = .init(.{
        .gpa = testing.allocator,
        .io = io,
        .clock = system.clock(),
        .servers = &servers,
        .admission = &harness.admission,
        .workspace = project,
        .path_env = "",
        .library_roots = &harness.library_roots,
    });
    defer client.deinit();
    const reply = try parse(arena, try arena.print(
        "[{{\"uri\":{f},\"range\":{{\"start\":{{\"line\":0,\"character\":3}}}}}}]",
        .{json_string(try uri_of(arena, target))},
    ));
    var rows: Rows = .{ .client = &client, .arena = arena };
    const request: Request = .{ .kind = .references, .path = "" };
    const answer = try rows.navigation(reply, request, "test server", 0, 0, std.math.maxInt(u64));
    try testing.expectEqual(@as(usize, 1), answer.items.len);
    try testing.expectEqualStrings(target, answer.items[0].path);

    const after = harness.run(arena, .ls, list_request, false, &stop, .script);
    try testing.expect(!after.failed);
    try testing.expect(std.mem.find(u8, after.text, learned_line) != null);
}
