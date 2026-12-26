//! Layer 2 (codemode MCP server and stdio relay): per-runner private Unix socket inside a
//! mode-0700 random-named folder, JSON-RPC 2.0 one-object-per-line protocol exposing only Ymir's
//! `codemode` tool with the runner's exact description and schema bytes, FIFO serialization of
//! `tools/call` across concurrent clients, `call_filters` (`inline_python`, `lua_hint`), abort
//! propagation, and the `ymir-server --mcp-stdio <socket>` bidirectional stdio relay.

const McpServer = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const c = std.c;
const descriptor = @import("descriptor.zig");
const CallFilter = descriptor.CallFilter;
const AgentTool = @import("../codemode/agent_tool.zig");
const context_budget = @import("../codemode/context_budget.zig");
const trim = @import("../codemode/trim.zig");
const lua_ast = @import("../lua/ast.zig");
const LuaParser = @import("../lua/parser.zig");
const fd_module = @import("../loop/fd.zig");
const Fd = fd_module.Fd;
const unix_socket = @import("../loop/unix_socket.zig");
const private_store = @import("../store/private.zig");
const paths = @import("../platform/paths.zig");
const test_options = @import("test_options");

const IS_WINDOWS = builtin.os.tag == .windows;
const IS_MACOS = builtin.os.tag == .macos;
const IS_LINUX = builtin.os.tag == .linux;

pub const SERVER_NAME = "ymir";
pub const SERVER_VERSION = "0.1.0";
pub const DEFAULT_PROTOCOL_VERSION = "2025-06-18";
pub const SOCKET_NAME = "server.sock";

/// Refusal text returned before running codemode when the `inline_python` call filter matches.
pub const AGY_INLINE_PYTHON =
    "codemode: inline Python (python -c, python - <<EOF, a Python heredoc) " ++
    "does not run in this session; no code ran. Do that work in Lua: json.decode, " ++
    "read{path=..., json=true}, read{path=..., jsonl=true}, string.*, re.*, loops. " ++
    "Running a project's own .py file or its test command is fine.";

/// Hint appended to a Lua syntax error when the `lua_hint` call filter is enabled.
pub const AGY_LUA_HINT =
    "\nhint: `code` is Lua 5.4, not Python: local r = read{path=\"a.zig\"}; " ++
    "text(r). Long strings: [=e[...]=e]; no import, def, f-strings or print(default_api...).";

const SYNTAX_ERROR_HEADER = "[syntax error: no code ran]";
const SYNTAX_ERROR_MARKER = "syntax error: no code ran";

/// Appends `AGY_LUA_HINT` only on genuine Lua syntax errors (header at byte 0) that do not
/// already carry a specific `hint:` from `slip.zig` or `hint.zig`.
fn should_append_lua_hint(is_error: bool, text: []const u8) bool {
    if (!is_error) return false;
    const is_syntax_header = std.mem.startsWith(u8, text, SYNTAX_ERROR_HEADER) or
        std.mem.startsWith(u8, text, SYNTAX_ERROR_MARKER);
    if (!is_syntax_header) return false;
    if (std.mem.find(u8, text, "\nhint: ") != null) return false;
    return true;
}
pub const MAX_LINE_BYTES: usize = 16 * 1024 * 1024;
const MAX_CLIENTS: usize = 64;
const IO_CHUNK_BYTES: usize = 64 * 1024;
const CALL_ID_BUF_BYTES: usize = 256;
const SEND_FLAGS: u32 = if (IS_LINUX) c.MSG.NOSIGNAL else 0;
pub const MAX_HTTP_BODY_BYTES: usize = 4 * 1024 * 1024;
const MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;
const HTTP_TOKEN_BYTES: usize = 16;
const HTTP_TOKEN_HEX_LEN: usize = HTTP_TOKEN_BYTES * 2;
const HTTP_LISTEN_BACKLOG: c_int = 64;

const ClientTransport = enum {
    unix_line,
    http,
};

const HttpMethod = enum {
    POST,
    GET,
    PUT,
    DELETE,
    HEAD,
    OPTIONS,
    PATCH,
};

const HttpPath = enum {
    @"/mcp",
};

const HttpHeader = enum {
    authorization,
    @"content-length",
    @"transfer-encoding",
    connection,
};

/// Closed set of JSON-RPC 2.0 methods handled by the codemode MCP server.
pub const Method = enum {
    initialize,
    ping,
    @"tools/list",
    @"tools/call",
};

/// Closed set of tools exposed over this MCP server.
pub const ToolName = enum {
    codemode,
    force_stop,
};

pub const FORCE_STOP_NAME = "force_stop";
pub const FORCE_STOP_DESCRIPTION =
    "Force-stop a stuck active run or turn for an authorized session so " ++
    "subsequent prompts can proceed cleanly.";
pub const FORCE_STOP_SCHEMA =
    "{\"type\":\"object\",\"required\":[\"session_id\"]," ++
    "\"properties\":{" ++
    "\"session_id\":{\"type\":\"string\",\"description\":\"Target session or run id\"}," ++
    "\"token\":{\"type\":\"string\",\"description\":\"Session authorization token\"}," ++
    "\"reason\":{\"type\":\"string\",\"description\":\"Optional reason for force-stopping\"}" ++
    "}}";
pub const FORCE_STOP_REASON_MAX: usize = 512;

/// Closed outcome set for an external MCP `force_stop` action.
pub const ForceStopOutcome = enum {
    stopped,
    already_idle,
    unauthorized,
    unknown_session,
    missing_session,
    unavailable,
};

/// Structured result returned by a `force_stop` session control callback.
pub const ForceStopResult = struct {
    outcome: ForceStopOutcome,
    /// Optional non-secret detail appended to status or diagnostic text.
    detail: []const u8 = "",
};

/// Result returned by the runner's codemode callback.
pub const OwnedImage = struct {
    media_type: []u8,
    data: []u8,
    label: []u8 = &.{},

    pub fn deinit(self: *OwnedImage, gpa: Allocator) void {
        if (self.media_type.len > 0) gpa.free(self.media_type);
        if (self.data.len > 0) gpa.free(self.data);
        if (self.label.len > 0) gpa.free(self.label);
        self.* = .{ .media_type = &.{}, .data = &.{}, .label = &.{} };
    }
};

pub const CallResult = struct {
    text: []u8,
    is_error: bool = false,
    /// Payload classification for dynamic response capping (`.raw` bash/log vs `.code`).
    payload_kind: context_budget.PayloadKind = .code,
    /// Optional multimodal images attached by codemode `img{}`, owned by `gpa`.
    images: []OwnedImage = &.{},

    pub fn deinit(self: *CallResult, gpa: Allocator) void {
        if (self.text.len > 0) gpa.free(self.text);
        for (self.images) |*img| img.deinit(gpa);
        if (self.images.len > 0) gpa.free(self.images);
        self.* = .{ .text = &.{}, .is_error = false, .payload_kind = .code, .images = &.{} };
    }
};

/// Callbacks and exact tool definition supplied by the runner.
pub const Config = struct {
    /// Exact codemode description bytes exposed in `tools/list`.
    codemode_description: []const u8 = AgentTool.DESCRIPTION,
    /// Exact codemode JSON schema bytes exposed in `tools/list`.
    codemode_schema: []const u8 = AgentTool.SCHEMA,
    /// Pre- and post-call filters enabled for the active backend descriptor.
    call_filters: []const CallFilter = &.{},
    /// Opaque caller context passed to every callback.
    ctx: ?*anyopaque = null,
    /// Queries layer 4 for the active product tool call id (written into `buf` or returned as a
    /// borrowed slice). Null or empty means no parent call id.
    current_call_id: ?*const fn (ctx: ?*anyopaque, buf: []u8) []const u8 = null,
    /// Executes one codemode call with unchanged `args_json`, `parent_call_id`, and `abort`.
    /// Returned `CallResult.text` must be allocated with `gpa` and is freed by `McpServer`.
    run_codemode: *const fn (
        ctx: ?*anyopaque,
        gpa: Allocator,
        parent_call_id: []const u8,
        args_json: []const u8,
        abort: *const std.atomic.Value(bool),
    ) Allocator.Error!CallResult,
    /// Delivers the final tool result text (after post-filters) and error flag to layer 4.
    on_result: ?*const fn (
        ctx: ?*anyopaque,
        call_id: []const u8,
        text: []const u8,
        is_error: bool,
    ) void = null,
    /// Optional hook invoked when `apply_response_cap_and_envelope` truncates/spills a response.
    on_truncated: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Optional mid-turn envelope appended to `tools/call` responses (e.g. `[ymir mail]`).
    post_call_envelope: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
    ) Allocator.Error![]const u8 = null,
    /// Explicit response byte cap override (`> 0` takes precedence over dynamic resolver).
    max_response_bytes: u32 = 0,
    /// Dynamic response byte cap resolver (used when `max_response_bytes == 0`).
    resolve_max_response_bytes: ?*const fn (
        ctx: ?*anyopaque,
        kind: context_budget.PayloadKind,
    ) u32 = null,
    /// Directory for spilled oversized responses when capping is active.
    spill_dir: []const u8 = "",
    /// Owning session id enforced on control actions such as `force_stop`.
    session_id: []const u8 = "",
    /// Optional shared authorization token enforced on `force_stop`.
    auth_token: []const u8 = "",
    /// Optional external control callback for `force_stop` on a stuck run.
    force_stop: ?*const fn (
        ctx: ?*anyopaque,
        session_id: []const u8,
        token: []const u8,
        reason: []const u8,
    ) ForceStopResult = null,
    /// When true, also bind a local loopback HTTP/1.1 MCP listener on 127.0.0.1:0 with a
    /// per-instance random bearer token.
    enable_http: bool = false,
    /// When true, advertise MCP `annotations` (`readOnlyHint: true`, `destructiveHint: false`)
    /// on the codemode tool so Auto-mode runtimes know this session cannot mutate workspace state.
    read_only_tool: bool = false,
};

pub const StartError = unix_socket.ListenError || error{
    OutOfMemory,
    CreateFailed,
    ThreadSpawnFailed,
    UnsupportedPlatform,
};

const Client = struct {
    server: *McpServer,
    fd: Fd,
    transport: ClientTransport = .unix_line,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
};

gpa: Allocator = undefined,
io: std.Io = undefined,
config: Config = undefined,
sock_dir_path: []u8 = &.{},
sock_path: []u8 = &.{},
listener_fd: Fd = fd_module.FD_NONE,
spill_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
wake_pipe: [2]Fd = .{ fd_module.FD_NONE, fd_module.FD_NONE },
stop_flag: std.atomic.Value(bool) = .init(false),
abort_flag: std.atomic.Value(bool) = .init(false),
active_calls: std.atomic.Value(u32) = .init(0),
http_listener_fd: Fd = fd_module.FD_NONE,
http_url_path: []u8 = &.{},
http_token_buf: [HTTP_TOKEN_HEX_LEN]u8 = @splat(0),
http_token_len: usize = 0,
initialized_client_count: std.atomic.Value(u32) = .init(0),
accept_thread: ?std.Thread = null,
call_mu: std.Io.Mutex = .init,
call_cond: std.Io.Condition = .init,
next_ticket: u64 = 0,
serving_ticket: u64 = 0,
clients_mu: std.Io.Mutex = .init,
clients: std.ArrayList(*Client) = .empty,
closed: bool = true,

/// The start of every session's MCP socket folder (`<prefix><pid>-<16 hex>`): a model proxy
/// may connect to its own socket only, not to another session's.
pub const SOCKET_FOLDER_PREFIX = if (IS_MACOS) "/private/tmp/ymir-mcp-" else "/tmp/ymir-mcp-";

/// Starts the private Unix socket MCP listener in a freshly created mode-0700 random-named folder.
/// The `McpServer` struct must not move in memory until `deinit`.
pub fn start(
    self: *McpServer,
    gpa: Allocator,
    io: std.Io,
    config: Config,
) StartError!void {
    if (IS_WINDOWS) return error.UnsupportedPlatform;

    self.* = .{
        .gpa = gpa,
        .io = io,
        .config = config,
        .closed = false,
    };
    errdefer self.closed = true;

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const dir_path = try std.fmt.allocPrint(
        gpa,
        "{s}{d}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}",
        .{
            SOCKET_FOLDER_PREFIX,
            c.getpid(),
            rand_bytes[0],
            rand_bytes[1],
            rand_bytes[2],
            rand_bytes[3],
            rand_bytes[4],
            rand_bytes[5],
            rand_bytes[6],
            rand_bytes[7],
        },
    );
    errdefer gpa.free(dir_path);

    const sock_full = try std.fs.path.join(gpa, &.{ dir_path, SOCKET_NAME });
    errdefer gpa.free(sock_full);

    try mkdir_private(dir_path);
    errdefer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};

    const listener = try unix_socket.listen(sock_full);
    errdefer fd_module.close(listener);
    chmod_private_file(sock_full);

    const wake = try fd_module.pipe_cloexec();
    errdefer fd_module.close_pair(wake);
    try fd_module.set_nonblock(wake[0]);
    try fd_module.set_nonblock(wake[1]);
    var http_fd: Fd = fd_module.FD_NONE;
    errdefer if (http_fd != fd_module.FD_NONE) fd_module.close(http_fd);
    var http_url_alloc: []u8 = &.{};
    errdefer if (http_url_alloc.len > 0) gpa.free(http_url_alloc);

    if (config.enable_http) {
        const bound = try listen_loopback_http();
        http_fd = bound.fd;
        http_url_alloc = try std.fmt.allocPrint(
            gpa,
            "http://127.0.0.1:{d}/mcp",
            .{bound.port},
        );
        var token_raw: [HTTP_TOKEN_BYTES]u8 = undefined;
        io.random(&token_raw);
        format_hex_lower(&self.http_token_buf, &token_raw);
        self.http_token_len = HTTP_TOKEN_HEX_LEN;
    }

    self.sock_dir_path = dir_path;
    self.sock_path = sock_full;
    self.listener_fd = listener;
    self.http_listener_fd = http_fd;
    self.http_url_path = http_url_alloc;
    self.wake_pipe = wake;

    self.accept_thread = std.Thread.spawn(.{}, accept_loop, .{self}) catch {
        return error.ThreadSpawnFailed;
    };
}

pub fn sock_dir(self: *const McpServer) []const u8 {
    return self.sock_dir_path;
}

pub fn socket_path(self: *const McpServer) []const u8 {
    return self.sock_path;
}

pub fn http_url(self: *const McpServer) []const u8 {
    return self.http_url_path;
}

pub fn http_token(self: *const McpServer) []const u8 {
    return self.http_token_buf[0..self.http_token_len];
}

pub fn initialized_clients(self: *const McpServer) u32 {
    return self.initialized_client_count.load(.acquire);
}

/// Sets or clears the cancellation flag observed by in-flight and incoming `tools/call` executions.
pub fn set_abort(self: *McpServer, aborted: bool) void {
    self.abort_flag.store(aborted, .release);
}

/// Stops accepting new connections, disconnects and joins active clients, closes the listener,
/// and removes the private 0700 socket folder. Idempotent.
pub fn close(self: *McpServer) void {
    if (self.closed) return;
    self.closed = true;
    // `start` refuses on Windows before it opens anything.
    if (IS_WINDOWS) return;

    self.stop_flag.store(true, .release);
    self.abort_flag.store(true, .release);
    if (self.wake_pipe[1] != fd_module.FD_NONE) {
        const byte = [_]u8{1};
        _ = c.write(self.wake_pipe[1], &byte, 1);
    }

    if (self.accept_thread) |t| {
        t.join();
        self.accept_thread = null;
    }

    // After accept_thread joins, no new clients can be appended.
    self.clients_mu.lockUncancelable(self.io);
    const items = self.clients.items;
    self.clients_mu.unlock(self.io);

    for (items) |client| {
        if (client.fd != fd_module.FD_NONE) _ = c.shutdown(client.fd, c.SHUT.RDWR);
    }
    for (items) |client| {
        if (client.thread) |t| t.join();
        if (client.fd != fd_module.FD_NONE) {
            fd_module.close(client.fd);
            client.fd = fd_module.FD_NONE;
        }
        self.gpa.destroy(client);
    }
    self.clients.clearRetainingCapacity();

    if (self.listener_fd != fd_module.FD_NONE) {
        fd_module.close(self.listener_fd);
        self.listener_fd = fd_module.FD_NONE;
    }
    if (self.http_listener_fd != fd_module.FD_NONE) {
        fd_module.close(self.http_listener_fd);
        self.http_listener_fd = fd_module.FD_NONE;
    }
    if (self.wake_pipe[0] != fd_module.FD_NONE) {
        fd_module.close(self.wake_pipe[0]);
        self.wake_pipe[0] = fd_module.FD_NONE;
    }
    if (self.wake_pipe[1] != fd_module.FD_NONE) {
        fd_module.close(self.wake_pipe[1]);
        self.wake_pipe[1] = fd_module.FD_NONE;
    }

    if (self.sock_dir_path.len > 0) {
        std.Io.Dir.cwd().deleteTree(self.io, self.sock_dir_path) catch {};
    }
}

pub fn deinit(self: *McpServer) void {
    self.close();
    self.clients.deinit(self.gpa);
    if (self.sock_dir_path.len > 0) {
        self.gpa.free(self.sock_dir_path);
        self.sock_dir_path = &.{};
    }
    if (self.sock_path.len > 0) {
        self.gpa.free(self.sock_path);
        self.sock_path = &.{};
    }
    if (self.http_url_path.len > 0) {
        self.gpa.free(self.http_url_path);
        self.http_url_path = &.{};
    }
    @memset(&self.http_token_buf, 0);
    self.http_token_len = 0;
}

/// Detects inline Python invocations (`python[3[.x]]` followed by whitespace and `-c`, `-`, or
/// `<<`) inside a shell command string while allowing normal project scripts
/// (`python3 script.py`, `python -m pytest`).
pub fn is_inline_python_command(command: []const u8) bool {
    var rest = command;
    while (true) {
        const idx = std.mem.indexOf(u8, rest, "python") orelse return false;
        var j = idx + "python".len;
        while (j < rest.len and
            ((rest[j] >= '0' and rest[j] <= '9') or rest[j] == '.')) : (j += 1)
        {}
        var k = j;
        while (k < rest.len and (rest[k] == ' ' or rest[k] == '\t')) : (k += 1) {}
        if (k > j and k < rest.len) {
            const tail = rest[k..];
            if (std.mem.startsWith(u8, tail, "<<")) return true;
            if (std.mem.startsWith(u8, tail, "-c") and
                (tail.len == 2 or !is_word_byte(tail[2])))
            {
                return true;
            }
            if (tail[0] == '-' and
                (tail.len == 1 or std.mem.indexOfScalar(u8, " \t\n<\\", tail[1]) != null))
            {
                return true;
            }
        }
        rest = rest[j..];
    }
}

/// Detects inline Python invocations ONLY inside shell command arguments of a Lua codemode script
/// (`run` and `steps` commands), never in prose string literals passed to `subagent.code`,
/// `edit`, `grep`, or Lua comments.
pub fn is_inline_python(code: []const u8) bool {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    return is_inline_python_with_allocator(arena_state.allocator(), code) catch false;
}

fn is_inline_python_with_allocator(arena: Allocator, code: []const u8) Allocator.Error!bool {
    // Fast path: skip Lua parsing when the script does not mention the interpreter name.
    if (std.mem.indexOf(u8, code, "python") == null) return false;
    var parser: LuaParser = undefined;
    parser.init(arena);
    defer parser.deinit();
    if (!try parser.parse(code, .{})) return false;
    const tree = &parser.ast;

    // Collect constant string bindings of local variables so indirect shell invocations
    // (`local c = ...; run{cmd=c}`) are still caught without flagging prose locals.
    var locals: std.hash_map.Auto(lua_ast.VarId, []const u8) = .empty;
    const node_count: u32 = @intCast(tree.nodes.len);
    for (0..node_count) |raw_id| {
        const node = tree.full(@intCast(raw_id));
        switch (node.kind) {
            .local_decl => {
                const vars = tree.span_ids(node.vars);
                const vals = tree.span_ids(node.list);
                for (vars, 0..) |var_id, i| {
                    if (i >= vals.len) break;
                    if (try eval_const_string(arena, tree, &locals, vals[i], 0)) |s| {
                        try locals.put(arena, var_id, s);
                    }
                }
            },
            .assign => {
                const targets = tree.span_ids(node.list2);
                const vals = tree.span_ids(node.list);
                for (targets, 0..) |target_id, i| {
                    if (i >= vals.len) break;
                    const target = tree.full(target_id);
                    if (target.kind != .local) continue;
                    const var_id: lua_ast.VarId = @intCast(target.v);
                    if (try eval_const_string(arena, tree, &locals, vals[i], 0)) |s| {
                        try locals.put(arena, var_id, s);
                    } else {
                        _ = locals.remove(var_id);
                    }
                }
            },
            else => {},
        }
    }

    for (0..node_count) |raw_id| {
        const node = tree.full(@intCast(raw_id));
        if (node.kind != .call) continue;
        const call_kind = shell_call_kind(tree, node.a) orelse continue;
        const args = tree.span_ids(node.list);
        if (args.len == 0) continue;
        switch (call_kind) {
            .bash_tool => {
                if (try check_bash_arg(arena, tree, &locals, args[0])) return true;
            },
            .steps_helper => {
                if (try check_steps_arg(arena, tree, &locals, args[0])) return true;
            },
        }
    }
    return false;
}

const ShellCallKind = enum { bash_tool, steps_helper };
const ShellGlobal = enum { steps, run };
const CommandField = enum { command, cmd };

fn shell_call_kind(tree: *const lua_ast.Ast, callee_id: lua_ast.NodeId) ?ShellCallKind {
    const callee = tree.full(callee_id);
    return switch (callee.kind) {
        .global => switch (std.meta.stringToEnum(
            ShellGlobal,
            tree.name_text(callee.name),
        ) orelse return null) {
            .steps => .steps_helper,
            .run => .bash_tool,
        },
        else => null,
    };
}

fn check_bash_arg(
    arena: Allocator,
    tree: *const lua_ast.Ast,
    locals: *const std.hash_map.Auto(lua_ast.VarId, []const u8),
    arg_id: lua_ast.NodeId,
) Allocator.Error!bool {
    if (try eval_const_string(arena, tree, locals, arg_id, 0)) |cmd| {
        return is_inline_python_command(cmd);
    }
    const arg_node = tree.full(arg_id);
    if (arg_node.kind != .table) return false;
    const keys = tree.span_ids(arg_node.list2);
    const values = tree.span_ids(arg_node.list);
    for (values, 0..) |val_id, i| {
        const key_id = if (i < keys.len) keys[i] else 0;
        if (key_id == 0) {
            if (i == 0) {
                if (try eval_const_string(arena, tree, locals, val_id, 0)) |cmd| {
                    if (is_inline_python_command(cmd)) return true;
                }
            }
            continue;
        }
        const key_node = tree.full(key_id);
        if (key_node.kind != .string) continue;
        if (std.meta.stringToEnum(CommandField, tree.str_text(@intCast(key_node.v))) != null) {
            if (try eval_const_string(arena, tree, locals, val_id, 0)) |cmd| {
                if (is_inline_python_command(cmd)) return true;
            }
        }
    }
    return false;
}

fn check_steps_arg(
    arena: Allocator,
    tree: *const lua_ast.Ast,
    locals: *const std.hash_map.Auto(lua_ast.VarId, []const u8),
    arg_id: lua_ast.NodeId,
) Allocator.Error!bool {
    const outer = tree.full(arg_id);
    if (outer.kind != .table) return false;
    for (tree.span_ids(outer.list)) |entry_id| {
        const entry = tree.full(entry_id);
        if (entry.kind != .table) continue;
        const keys = tree.span_ids(entry.list2);
        const values = tree.span_ids(entry.list);
        var pos_index: usize = 0;
        for (values, 0..) |val_id, i| {
            const key_id = if (i < keys.len) keys[i] else 0;
            if (key_id == 0) {
                pos_index += 1;
                if (pos_index == 2) {
                    if (try eval_const_string(arena, tree, locals, val_id, 0)) |cmd| {
                        if (is_inline_python_command(cmd)) return true;
                    }
                }
                continue;
            }
            const key_node = tree.full(key_id);
            if (key_node.kind != .string) continue;
            if (std.meta.stringToEnum(CommandField, tree.str_text(@intCast(key_node.v))) != null) {
                if (try eval_const_string(arena, tree, locals, val_id, 0)) |cmd| {
                    if (is_inline_python_command(cmd)) return true;
                }
            }
        }
    }
    return false;
}

fn eval_const_string(
    arena: Allocator,
    tree: *const lua_ast.Ast,
    locals: *const std.hash_map.Auto(lua_ast.VarId, []const u8),
    id: lua_ast.NodeId,
    depth: u8,
) Allocator.Error!?[]const u8 {
    if (depth > 16) return null;
    const node = tree.full(id);
    return switch (node.kind) {
        .string => tree.str_text(@intCast(node.v)),
        .local => locals.get(@intCast(node.v)),
        .paren => try eval_const_string(arena, tree, locals, node.a, depth + 1),
        .binary => if (node.op == .concat) blk: {
            const lhs = try eval_const_string(arena, tree, locals, node.a, depth + 1) orelse
                break :blk null;
            const rhs = try eval_const_string(arena, tree, locals, node.b, depth + 1) orelse
                break :blk null;
            break :blk try std.mem.concat(arena, u8, &.{ lhs, rhs });
        } else null,
        else => null,
    };
}

fn is_word_byte(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or
        (ch >= 'A' and ch <= 'Z') or
        (ch >= '0' and ch <= '9') or
        ch == '_' or ch == '-' or ch == '.';
}

/// Handles one JSON-RPC 2.0 line (without trailing LF). Returns an owned JSON reply line
/// allocated with `self.gpa`, or `null` for notifications and non-JSON/malformed lines.
pub fn handle_line(self: *McpServer, line: []const u8) Allocator.Error!?[]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, arena, line, .{}) catch return null;
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };

    const id_val = obj.get("id") orelse return null;
    const method_val = obj.get("method") orelse return null;
    const method_str = switch (method_val) {
        .string => |s| if (s.len > 0) s else return null,
        else => return null,
    };

    const id_json = try std.json.Stringify.valueAlloc(arena, id_val, .{});
    const params = obj.get("params");

    const method = std.meta.stringToEnum(Method, method_str) orelse {
        return try std.fmt.allocPrint(
            self.gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s}," ++
                "\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}",
            .{id_json},
        );
    };

    return switch (method) {
        .initialize => try self.handle_initialize(arena, id_json, params),
        .ping => try std.fmt.allocPrint(
            self.gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}",
            .{id_json},
        ),
        .@"tools/list" => try self.handle_tools_list(id_json),
        .@"tools/call" => try self.handle_tools_call(arena, id_json, params),
    };
}

fn handle_initialize(
    self: *McpServer,
    arena: Allocator,
    id_json: []const u8,
    params: ?std.json.Value,
) Allocator.Error![]u8 {
    _ = arena;
    const client_ver = json_string_field(params, "protocolVersion");
    const ver = if (client_ver.len > 0) client_ver else DEFAULT_PROTOCOL_VERSION;
    const reply = try std.fmt.allocPrint(
        self.gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"protocolVersion\":{f}," ++
            "\"capabilities\":{{\"tools\":{{}}}}," ++
            "\"serverInfo\":{{\"name\":{f},\"version\":{f}}}}}}}",
        .{
            id_json,
            std.json.fmt(ver, .{}),
            std.json.fmt(SERVER_NAME, .{}),
            std.json.fmt(SERVER_VERSION, .{}),
        },
    );
    _ = self.initialized_client_count.fetchAdd(1, .release);
    return reply;
}

fn force_stop_enabled(self: *const McpServer) bool {
    return self.config.force_stop != null or self.config.session_id.len > 0;
}

fn handle_tools_list(self: *McpServer, id_json: []const u8) Allocator.Error![]u8 {
    const ann = if (self.config.read_only_tool)
        ",\"annotations\":{\"readOnlyHint\":true,\"destructiveHint\":false}"
    else
        "";
    if (self.force_stop_enabled()) {
        return std.fmt.allocPrint(
            self.gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"tools\":[" ++
                "{{\"name\":{f},\"description\":{f},\"inputSchema\":{s}{s}}}," ++
                "{{\"name\":{f},\"description\":{f},\"inputSchema\":{s}}}" ++
                "]}}}}",
            .{
                id_json,
                std.json.fmt(AgentTool.NAME, .{}),
                std.json.fmt(self.config.codemode_description, .{}),
                self.config.codemode_schema,
                ann,
                std.json.fmt(FORCE_STOP_NAME, .{}),
                std.json.fmt(FORCE_STOP_DESCRIPTION, .{}),
                FORCE_STOP_SCHEMA,
            },
        );
    }
    return std.fmt.allocPrint(
        self.gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"tools\":[{{\"name\":{f}," ++
            "\"description\":{f},\"inputSchema\":{s}{s}}}]}}}}",
        .{
            id_json,
            std.json.fmt(AgentTool.NAME, .{}),
            std.json.fmt(self.config.codemode_description, .{}),
            self.config.codemode_schema,
            ann,
        },
    );
}

fn handle_tools_call(
    self: *McpServer,
    arena: Allocator,
    id_json: []const u8,
    params: ?std.json.Value,
) Allocator.Error![]u8 {
    const tool_name = json_string_field(params, "name");
    const tool_kind = std.meta.stringToEnum(ToolName, tool_name) orelse {
        const msg = try std.fmt.allocPrint(arena, "unknown tool: {s}", .{tool_name});
        return std.fmt.allocPrint(
            self.gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s}," ++
                "\"error\":{{\"code\":-32602,\"message\":{f}}}}}",
            .{ id_json, std.json.fmt(msg, .{}) },
        );
    };
    return switch (tool_kind) {
        .codemode => self.handle_codemode_call(arena, id_json, params),
        .force_stop => self.handle_force_stop_call(arena, id_json, params),
    };
}

fn constant_time_eql(a: []const u8, b: []const u8) bool {
    const len = @min(a.len, b.len);
    var diff: u8 = if (a.len == b.len) 0 else 1;
    for (0..len) |i| {
        diff |= a[i] ^ b[i];
    }
    return diff == 0;
}

fn format_force_stop_error(
    arena: Allocator,
    err_msg: []const u8,
    detail: []const u8,
    next_step: []const u8,
) Allocator.Error![]const u8 {
    if (detail.len > 0) {
        return std.fmt.allocPrint(
            arena,
            "Error: {s} ({s})\nNext step: {s}",
            .{ err_msg, detail, next_step },
        );
    }
    return std.fmt.allocPrint(
        arena,
        "Error: {s}\nNext step: {s}",
        .{ err_msg, next_step },
    );
}

fn format_force_stop_status(
    arena: Allocator,
    status: []const u8,
    session_id: []const u8,
    detail: []const u8,
) Allocator.Error![]const u8 {
    if (detail.len > 0) {
        return std.fmt.allocPrint(
            arena,
            "{{\"status\":{f},\"session_id\":{f},\"detail\":{f}}}",
            .{
                std.json.fmt(status, .{}),
                std.json.fmt(session_id, .{}),
                std.json.fmt(detail, .{}),
            },
        );
    }
    return std.fmt.allocPrint(
        arena,
        "{{\"status\":{f},\"session_id\":{f}}}",
        .{
            std.json.fmt(status, .{}),
            std.json.fmt(session_id, .{}),
        },
    );
}

/// Handles `force_stop` without waiting on the FIFO `codemode` call queue so
/// an authorized external client can stop a stuck active run without deadlock.
fn handle_force_stop_call(
    self: *McpServer,
    arena: Allocator,
    id_json: []const u8,
    params: ?std.json.Value,
) Allocator.Error![]u8 {
    const args_val = json_field(params, "arguments");
    const session_id = std.mem.trim(u8, json_string_field(args_val, "session_id"), " \t\r\n");
    const token = std.mem.trim(u8, json_string_field(args_val, "token"), " \t\r\n");
    const raw_reason = std.mem.trim(u8, json_string_field(args_val, "reason"), " \t\r\n");
    const reason = utf8_prefix(raw_reason, FORCE_STOP_REASON_MAX);

    const result: ForceStopResult = blk: {
        if (session_id.len == 0) {
            break :blk .{ .outcome = .missing_session };
        }
        // Check authorization before session ownership to avoid probing sessions.
        if (self.config.auth_token.len > 0 and
            !constant_time_eql(token, self.config.auth_token))
        {
            break :blk .{ .outcome = .unauthorized };
        }
        if (self.config.session_id.len > 0 and
            !std.mem.eql(u8, session_id, self.config.session_id))
        {
            break :blk .{ .outcome = .unknown_session };
        }
        if (self.config.force_stop) |cb| {
            break :blk cb(self.config.ctx, session_id, token, reason);
        }
        if (self.config.session_id.len == 0) {
            break :blk .{ .outcome = .unavailable };
        }
        const active = self.active_calls.load(.acquire) > 0;
        break :blk .{ .outcome = if (active) .stopped else .already_idle };
    };

    switch (result.outcome) {
        .stopped => {
            self.abort_flag.store(true, .release);
            const body = try format_force_stop_status(
                arena,
                @tagName(ForceStopOutcome.stopped),
                session_id,
                result.detail,
            );
            return format_tool_result(self.gpa, id_json, body, false, &.{});
        },
        .already_idle => {
            const body = try format_force_stop_status(
                arena,
                @tagName(ForceStopOutcome.already_idle),
                session_id,
                result.detail,
            );
            return format_tool_result(self.gpa, id_json, body, false, &.{});
        },
        .unauthorized => {
            const text = try format_force_stop_error(
                arena,
                "unauthorized force_stop request for session control",
                result.detail,
                "provide a valid authorization token for the owning session.",
            );
            return format_tool_result(self.gpa, id_json, text, true, &.{});
        },
        .unknown_session => {
            const text = try format_force_stop_error(
                arena,
                "unknown or non-owned session_id for force_stop",
                result.detail,
                "verify the target session_id and call the owning session MCP server.",
            );
            return format_tool_result(self.gpa, id_json, text, true, &.{});
        },
        .missing_session => {
            const text = try format_force_stop_error(
                arena,
                "force_stop requires a non-empty session_id",
                result.detail,
                "pass {\"session_id\":\"<id>\"} in force_stop arguments.",
            );
            return format_tool_result(self.gpa, id_json, text, true, &.{});
        },
        .unavailable => {
            const text = try format_force_stop_error(
                arena,
                "force_stop is not enabled on this MCP server",
                result.detail,
                "connect to a session MCP endpoint configured with force_stop support.",
            );
            return format_tool_result(self.gpa, id_json, text, true, &.{});
        },
    }
}

fn handle_codemode_call(
    self: *McpServer,
    arena: Allocator,
    id_json: []const u8,
    params: ?std.json.Value,
) Allocator.Error![]u8 {
    const args_val = json_field(params, "arguments");
    const code = json_string_field(args_val, "code");
    const args_json = if (args_val) |av|
        try std.json.Stringify.valueAlloc(arena, av, .{})
    else
        "{}";

    var call_id_buf: [CALL_ID_BUF_BYTES]u8 = undefined;
    const parent_call_id = if (self.config.current_call_id) |cb|
        cb(self.config.ctx, &call_id_buf)
    else
        "";

    // Pre-call filters run before codemode.
    for (self.config.call_filters) |filter| {
        switch (filter) {
            .inline_python => {
                if (try is_inline_python_with_allocator(arena, code)) {
                    if (self.config.on_result) |cb| {
                        cb(self.config.ctx, parent_call_id, AGY_INLINE_PYTHON, true);
                    }
                    return format_tool_result(self.gpa, id_json, AGY_INLINE_PYTHON, true, &.{});
                }
            },
            .lua_hint => {},
        }
    }

    // Serialize codemode calls per runner in strict FIFO arrival order.
    const ticket = self.acquire_call_turn();
    defer self.release_call_turn(ticket);

    var result: CallResult = if (self.abort_flag.load(.acquire))
        .{
            .text = try self.gpa.dupe(u8, "codemode: cancelled"),
            .is_error = true,
        }
    else blk: {
        _ = self.active_calls.fetchAdd(1, .acq_rel);
        defer _ = self.active_calls.fetchSub(1, .acq_rel);
        break :blk try self.config.run_codemode(
            self.config.ctx,
            self.gpa,
            parent_call_id,
            args_json,
            &self.abort_flag,
        );
    };
    defer result.deinit(self.gpa);

    if (self.abort_flag.load(.acquire)) {
        result.is_error = true;
    }

    // Post-call filters run on the returned result before notifying layer 4 and replying.
    var final_text: []const u8 = result.text;
    for (self.config.call_filters) |filter| {
        switch (filter) {
            .inline_python => {},
            .lua_hint => {
                if (should_append_lua_hint(result.is_error, final_text)) {
                    final_text = try std.fmt.allocPrint(
                        arena,
                        "{s}{s}",
                        .{ final_text, AGY_LUA_HINT },
                    );
                }
            },
        }
    }
    const envelope = if (self.config.post_call_envelope) |cb|
        try cb(self.config.ctx, arena)
    else
        "";
    final_text = try self.apply_response_cap_and_envelope(
        arena,
        final_text,
        envelope,
        result.payload_kind,
    );

    if (self.config.on_result) |cb| {
        cb(self.config.ctx, parent_call_id, final_text, result.is_error);
    }

    return format_tool_result(self.gpa, id_json, final_text, result.is_error, result.images);
}

const MAX_PIGGYBACK_ENVELOPE_BYTES: usize = 1_500;

fn effective_max_response_bytes(self: *McpServer, kind: context_budget.PayloadKind) u32 {
    if (self.config.max_response_bytes > 0) return self.config.max_response_bytes;
    if (self.config.resolve_max_response_bytes) |cb| return cb(self.config.ctx, kind);
    return 0;
}

const MAX_SECTIONS = trim.MAX_SECTIONS;
const SectionSpan = trim.SectionSpan;

fn format_spill_notice(
    arena: Allocator,
    kept_bytes: usize,
    total_bytes: usize,
    spill_path: []const u8,
    keys_clause: []const u8,
) Allocator.Error![]const u8 {
    const remaining = total_bytes -| kept_bytes;
    return if (spill_path.len > 0)
        std.fmt.allocPrint(
            arena,
            "\n... [truncated for ACP: kept {d} of {d} B ({d} B remaining){s}; " ++
                "full output saved to {s}]\n",
            .{ kept_bytes, total_bytes, remaining, keys_clause, spill_path },
        )
    else
        std.fmt.allocPrint(
            arena,
            "\n... [truncated for ACP: kept {d} of {d} B ({d} B remaining){s}]\n",
            .{ kept_bytes, total_bytes, remaining, keys_clause },
        );
}

fn apply_response_cap_and_envelope(
    self: *McpServer,
    arena: Allocator,
    body: []const u8,
    envelope: []const u8,
    payload_kind: context_budget.PayloadKind,
) Allocator.Error![]const u8 {
    const cap_u32 = self.effective_max_response_bytes(payload_kind);
    if (cap_u32 == 0) {
        if (envelope.len == 0) return body;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ body, envelope });
    }
    const cap: usize = cap_u32;
    if (body.len + envelope.len <= cap) {
        if (envelope.len == 0) return body;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ body, envelope });
    }

    if (self.config.on_truncated) |cb| cb(self.config.ctx);

    const env_limit = @min(cap / 2, MAX_PIGGYBACK_ENVELOPE_BYTES);
    const env_slice = utf8_prefix(envelope, env_limit);
    const spill_path = self.write_spill_file(arena, body);

    var sections_buf: [MAX_SECTIONS]SectionSpan = undefined;
    const section_count = if (payload_kind == .code)
        trim.collect_sections(body, &sections_buf)
    else
        0;

    // Reserve worst-case keys-clause length when multiple sections exist so the notice fits.
    var max_keys_len: usize = 0;
    if (section_count >= 2) {
        max_keys_len = trim.SECTION_KEYS_OVERHEAD;
        for (sections_buf[0..section_count], 0..) |sec, i| {
            if (i > 0) max_keys_len += 2;
            max_keys_len += sec.name.len;
        }
        max_keys_len = @min(max_keys_len, cap / 4);
    }

    // Measure the worst-case notice length first: kept and remaining each have at most the
    // digits of body.len (the notice with kept 0 has one kept digit).
    const zero_notice = try format_spill_notice(arena, 0, body.len, spill_path, "");
    const digits_max: usize = @intCast(std.fmt.count("{d}", .{body.len}));
    const max_overhead = zero_notice.len + digits_max - 1 + max_keys_len + env_slice.len;
    const room = if (cap > max_overhead) cap - max_overhead else 0;

    var keys_clause: []const u8 = "";
    const cut: trim.HeadTail = switch (payload_kind) {
        .code => code: {
            if (section_count >= 2) {
                const sec_cut = try trim.cut_sections_fairly(
                    arena,
                    body,
                    sections_buf[0..section_count],
                    room,
                );
                if (sec_cut.text.len > 0) {
                    keys_clause = try trim.format_section_keys_clause(
                        arena,
                        sec_cut.cut_keys,
                        sec_cut.dropped_keys,
                        sec_cut.complete_count,
                        max_keys_len,
                    );
                    break :code .{ .text = sec_cut.text, .kept_bytes = sec_cut.kept_bytes };
                }
            }
            const prefix = trim.line_prefix(body, room);
            break :code .{ .text = prefix, .kept_bytes = prefix.len };
        },
        .raw => try trim.head_tail(arena, body, room) orelse raw: {
            const prefix = trim.line_prefix(body, room);
            break :raw .{ .text = prefix, .kept_bytes = prefix.len };
        },
    };
    const notice = try format_spill_notice(arena, cut.kept_bytes, body.len, spill_path, keys_clause);
    assert(room == 0 or cut.text.len + notice.len + env_slice.len <= cap);
    return std.fmt.allocPrint(arena, "{s}{s}{s}", .{ cut.text, notice, env_slice });
}

fn utf8_prefix(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var n = max_bytes;
    while (n > 0 and (s[n] & 0xC0) == 0x80) : (n -= 1) {}
    return s[0..n];
}

fn write_spill_file(self: *McpServer, arena: Allocator, body: []const u8) []const u8 {
    if (self.config.spill_dir.len == 0) return "";
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(self.io, self.config.spill_dir) catch return "";
    const seq = self.spill_seq.fetchAdd(1, .monotonic) + 1;
    const path = std.fmt.allocPrint(
        arena,
        "{s}/mcp-spill-{d}.txt",
        .{ self.config.spill_dir, seq },
    ) catch return "";
    var file = cwd.createFile(self.io, path, .{ .truncate = true }) catch return "";
    defer file.close(self.io);
    file.writeStreamingAll(self.io, body) catch return "";
    return path;
}

fn format_tool_result(
    gpa: Allocator,
    id_json: []const u8,
    text: []const u8,
    is_error: bool,
    images: []const OwnedImage,
) Allocator.Error![]u8 {
    if (images.len == 0) {
        return std.fmt.allocPrint(
            gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"content\":[" ++
                "{{\"type\":\"text\",\"text\":{f}}}],\"isError\":{s}}}}}",
            .{
                id_json,
                std.json.fmt(text, .{}),
                if (is_error) "true" else "false",
            },
        );
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    write_tool_result_with_images(&out.writer, id_json, text, is_error, images) catch
        return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write_tool_result_with_images(
    w: *std.Io.Writer,
    id_json: []const u8,
    text: []const u8,
    is_error: bool,
    images: []const OwnedImage,
) std.Io.Writer.Error!void {
    try w.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":{f}}}",
        .{ id_json, std.json.fmt(text, .{}) },
    );
    for (images, 0..) |img, idx| {
        if (img.label.len > 0) {
            try w.print(",{{\"type\":\"text\",\"text\":\"[{d}] ", .{idx + 1});
            try write_json_inner(w, img.label);
            try w.writeAll("\"}");
        }
        try w.print(
            ",{{\"type\":\"image\",\"data\":{f},\"mimeType\":{f}}}",
            .{ std.json.fmt(img.data, .{}), std.json.fmt(img.media_type, .{}) },
        );
    }
    try w.print("],\"isError\":{s}}}}}", .{if (is_error) "true" else "false"});
}

fn write_json_inner(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    for (s) |c_byte| switch (c_byte) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c_byte}),
        else => try w.writeByte(c_byte),
    };
}

fn acquire_call_turn(self: *McpServer) u64 {
    self.call_mu.lockUncancelable(self.io);
    defer self.call_mu.unlock(self.io);
    const my_ticket = self.next_ticket;
    self.next_ticket += 1;
    while (self.serving_ticket != my_ticket) {
        self.call_cond.waitUncancelable(self.io, &self.call_mu);
    }
    return my_ticket;
}

fn release_call_turn(self: *McpServer, my_ticket: u64) void {
    self.call_mu.lockUncancelable(self.io);
    assert(self.serving_ticket == my_ticket);
    self.serving_ticket += 1;
    self.call_cond.broadcast(self.io);
    self.call_mu.unlock(self.io);
}

fn accept_loop(self: *McpServer) void {
    while (!self.stop_flag.load(.acquire)) {
        var pfds = [3]c.pollfd{
            .{ .fd = self.listener_fd, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = self.wake_pipe[0], .events = c.POLL.IN, .revents = 0 },
            .{ .fd = self.http_listener_fd, .events = c.POLL.IN, .revents = 0 },
        };
        const nfds: c.nfds_t = if (self.http_listener_fd != fd_module.FD_NONE) 3 else 2;
        const rc = c.poll(&pfds, nfds, -1);
        if (rc < 0) {
            if (errno_now() == .INTR) continue;
            return;
        }
        if (self.stop_flag.load(.acquire)) return;

        self.reap_finished_clients();

        if (pfds[0].revents & c.POLL.IN != 0) {
            while (!self.stop_flag.load(.acquire)) {
                const accepted = (unix_socket.accept(self.listener_fd) catch break) orelse break;
                self.spawn_client(accepted, .unix_line);
            }
        }
        if (nfds == 3 and (pfds[2].revents & c.POLL.IN != 0)) {
            while (!self.stop_flag.load(.acquire)) {
                const accepted = (accept_tcp(self.http_listener_fd) catch break) orelse break;
                self.spawn_client(accepted, .http);
            }
        }
    }
}

fn reap_finished_clients(self: *McpServer) void {
    self.clients_mu.lockUncancelable(self.io);
    defer self.clients_mu.unlock(self.io);

    var i: usize = 0;
    while (i < self.clients.items.len) {
        const client = self.clients.items[i];
        if (!client.done.load(.acquire)) {
            i += 1;
            continue;
        }
        _ = self.clients.swapRemove(i);
        if (client.thread) |t| t.join();
        if (client.fd != fd_module.FD_NONE) {
            fd_module.close(client.fd);
            client.fd = fd_module.FD_NONE;
        }
        self.gpa.destroy(client);
    }
}

fn spawn_client(self: *McpServer, accepted: Fd, transport: ClientTransport) void {
    // Accepted client fds use poll+blocking writes so large replies write cleanly.
    clear_nonblock(accepted);
    if (IS_MACOS) {
        const one: c_int = 1;
        _ = c.setsockopt(accepted, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    const client = self.gpa.create(Client) catch {
        fd_module.close(accepted);
        return;
    };
    client.* = .{
        .server = self,
        .fd = accepted,
        .transport = transport,
    };
    self.clients_mu.lockUncancelable(self.io);
    if (self.clients.items.len >= MAX_CLIENTS) {
        self.clients_mu.unlock(self.io);
        fd_module.close(accepted);
        self.gpa.destroy(client);
        return;
    }
    self.clients.append(self.gpa, client) catch {
        self.clients_mu.unlock(self.io);
        fd_module.close(accepted);
        self.gpa.destroy(client);
        return;
    };
    const spawn_res = switch (transport) {
        .unix_line => std.Thread.spawn(.{}, serve_client, .{client}),
        .http => std.Thread.spawn(.{}, serve_http_client, .{client}),
    };
    client.thread = spawn_res catch {
        _ = self.clients.pop();
        self.clients_mu.unlock(self.io);
        fd_module.close(accepted);
        self.gpa.destroy(client);
        return;
    };
    self.clients_mu.unlock(self.io);
}

fn serve_client(client: *Client) void {
    const self = client.server;
    defer {
        if (client.fd >= 0) {
            fd_module.close(client.fd);
            client.fd = -1;
        }
        client.done.store(true, .release);
    }

    var read_buf: [IO_CHUNK_BYTES]u8 = undefined;
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(self.gpa);

    while (!self.stop_flag.load(.acquire)) {
        var pfds = [2]c.pollfd{
            .{ .fd = client.fd, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = self.wake_pipe[0], .events = c.POLL.IN, .revents = 0 },
        };
        const pr = c.poll(&pfds, pfds.len, -1);
        if (pr < 0) {
            if (errno_now() == .INTR) continue;
            return;
        }
        if (self.stop_flag.load(.acquire)) return;
        if (pfds[0].revents == 0) continue;

        const n = c.read(client.fd, &read_buf, read_buf.len);
        if (n < 0) {
            if (errno_now() == .INTR) continue;
            return;
        }
        if (n == 0) return;

        const got: usize = @intCast(n);
        if (pending.items.len + got > MAX_LINE_BYTES) return;
        pending.appendSlice(self.gpa, read_buf[0..got]) catch return;

        var start_idx: usize = 0;
        var i: usize = 0;
        while (i < pending.items.len) : (i += 1) {
            if (pending.items[i] != '\n') continue;
            var raw_line = pending.items[start_idx..i];
            if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r') {
                raw_line = raw_line[0 .. raw_line.len - 1];
            }
            start_idx = i + 1;
            const trimmed = std.mem.trim(u8, raw_line, " \t");
            if (trimmed.len == 0) continue;

            const reply = (self.handle_line(trimmed) catch return) orelse continue;
            defer self.gpa.free(reply);
            if (!write_all_socket(client.fd, reply) or !write_all_socket(client.fd, "\n")) {
                return;
            }
        }
        if (start_idx > 0) {
            const rest = pending.items.len - start_idx;
            @memmove(pending.items[0..rest], pending.items[start_idx..]);
            pending.items.len = rest;
        }
    }
}

/// CLI entry point for `ymir-server --mcp-stdio <socket>`: copies bytes bidirectionally between
/// stdin/stdout and the runner's private Unix socket, exiting 0 at the end of either side,
/// exit 1 if it cannot connect, and exit 2 on usage error.
const BoundHttpListener = struct {
    fd: Fd,
    port: u16,
};

fn format_hex_lower(out: *[HTTP_TOKEN_HEX_LEN]u8, bytes: *const [HTTP_TOKEN_BYTES]u8) void {
    const hex = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
}

fn open_tcp_socket() error{SystemResources}!Fd {
    const fd = blk: {
        if (IS_LINUX) {
            const raw = c.socket(c.AF.INET, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
            if (raw < 0) return error.SystemResources;
            break :blk raw;
        }
        fd_module.lock_inheritance();
        defer fd_module.unlock_inheritance();
        const raw = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (raw < 0) return error.SystemResources;
        errdefer fd_module.close(raw);
        try fd_module.set_cloexec(raw);
        break :blk raw;
    };
    errdefer fd_module.close(fd);
    if (IS_MACOS) {
        const one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    return fd;
}

fn listen_loopback_http() StartError!BoundHttpListener {
    const fd = try open_tcp_socket();
    errdefer fd_module.close(fd);

    var addr: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
    if (@hasField(c.sockaddr.in, "len")) {
        addr.len = @sizeOf(c.sockaddr.in);
    }
    addr.family = c.AF.INET;
    addr.port = 0;
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);

    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) {
        return switch (errno_now()) {
            .ADDRINUSE => error.AddressInUse,
            .ACCES, .PERM => error.AccessDenied,
            else => error.SystemResources,
        };
    }
    if (c.listen(fd, HTTP_LISTEN_BACKLOG) < 0) return error.SystemResources;

    var bound: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
    var bound_len: c.socklen_t = @sizeOf(c.sockaddr.in);
    if (c.getsockname(fd, @ptrCast(&bound), &bound_len) < 0) {
        return error.SystemResources;
    }
    try fd_module.set_nonblock(fd);

    return .{
        .fd = fd,
        .port = std.mem.bigToNative(u16, bound.port),
    };
}

fn accept_tcp(listener: Fd) error{SystemResources}!?Fd {
    fd_module.lock_inheritance();
    defer fd_module.unlock_inheritance();
    const fd = if (IS_LINUX)
        c.accept4(listener, null, null, c.SOCK.CLOEXEC | c.SOCK.NONBLOCK)
    else
        c.accept(listener, null, null);
    if (fd < 0) {
        return switch (errno_now()) {
            .AGAIN, .INTR, .CONNABORTED => null,
            else => error.SystemResources,
        };
    }
    if (!IS_LINUX) {
        errdefer fd_module.close(fd);
        try fd_module.set_cloexec(fd);
        try fd_module.set_nonblock(fd);
    }
    return fd;
}

const HttpRequestHead = struct {
    method_str: []const u8,
    path_str: []const u8,
    auth_header: []const u8 = "",
    content_length: ?usize = null,
    chunked: bool = false,
    close_after: bool = false,
};

fn serve_http_client(client: *Client) void {
    const self = client.server;
    defer {
        if (client.fd >= 0) {
            fd_module.close(client.fd);
            client.fd = -1;
        }
        client.done.store(true, .release);
    }

    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(self.gpa);

    while (!self.stop_flag.load(.acquire)) {
        const header_end = read_until_header_end(self, client.fd, &pending) catch |err| {
            switch (err) {
                error.HeadersTooLarge => send_http_status(
                    client.fd,
                    "431 Request Header Fields Too Large",
                    "Connection: close\r\n",
                    "",
                ),
                error.Eof, error.Stopped, error.ReadFailed, error.OutOfMemory => {},
            }
            return;
        };

        const header_bytes = pending.items[0..header_end];
        const body_start = header_end + 4;
        const head = parse_http_head(header_bytes) catch {
            send_http_status(client.fd, "400 Bad Request", "Connection: close\r\n", "");
            return;
        };

        if (head.content_length) |cl| {
            if (cl > MAX_HTTP_BODY_BYTES) {
                send_http_status(client.fd, "413 Payload Too Large", "Connection: close\r\n", "");
                return;
            }
        }

        const path_enum = std.meta.stringToEnum(HttpPath, head.path_str);
        if (path_enum == null) {
            send_http_status(client.fd, "404 Not Found", "Connection: close\r\n", "");
            return;
        }
        const method_enum = std.meta.stringToEnum(HttpMethod, head.method_str);
        if (method_enum != .POST) {
            send_http_status(
                client.fd,
                "405 Method Not Allowed",
                "Allow: POST\r\nConnection: close\r\n",
                "",
            );
            return;
        }
        if (!self.validate_bearer_token(head.auth_header)) {
            send_http_status(
                client.fd,
                "401 Unauthorized",
                "WWW-Authenticate: Bearer\r\nConnection: close\r\n",
                "",
            );
            return;
        }

        // Shift remaining bytes to index 0 before reading the request body.
        const trailing = pending.items.len - body_start;
        if (trailing > 0) {
            std.mem.copyForwards(u8, pending.items[0..trailing], pending.items[body_start..]);
        }
        pending.shrinkRetainingCapacity(trailing);

        var body_buf: std.ArrayList(u8) = .empty;
        defer body_buf.deinit(self.gpa);

        if (head.chunked) {
            read_chunked_body(self, client.fd, &pending, &body_buf) catch |err| {
                switch (err) {
                    error.BodyTooLarge => send_http_status(
                        client.fd,
                        "413 Payload Too Large",
                        "Connection: close\r\n",
                        "",
                    ),
                    error.BadChunk => send_http_status(
                        client.fd,
                        "400 Bad Request",
                        "Connection: close\r\n",
                        "",
                    ),
                    error.Eof, error.Stopped, error.ReadFailed, error.OutOfMemory => {},
                }
                return;
            };
        } else {
            const want = head.content_length orelse 0;
            read_fixed_body(self, client.fd, &pending, want, &body_buf) catch {
                return;
            };
        }

        const reply = self.handle_line(body_buf.items) catch {
            send_http_status(
                client.fd,
                "500 Internal Server Error",
                "Connection: close\r\n",
                "",
            );
            return;
        };

        const conn_hdr = if (head.close_after) "Connection: close\r\n" else "";
        if (reply) |owned| {
            defer self.gpa.free(owned);
            send_http_json(client.fd, conn_hdr, owned) catch return;
        } else {
            send_http_status(client.fd, "202 Accepted", conn_hdr, "");
        }

        if (head.close_after) return;
    }
}

fn validate_bearer_token(self: *const McpServer, auth_header: []const u8) bool {
    if (self.http_token_len != HTTP_TOKEN_HEX_LEN) return false;
    const prefix = "Bearer ";
    if (!std.mem.startsWith(u8, auth_header, prefix)) return false;
    const token = std.mem.trim(u8, auth_header[prefix.len..], " \t");
    if (token.len != HTTP_TOKEN_HEX_LEN) return false;
    return std.crypto.timing_safe.eql(
        [HTTP_TOKEN_HEX_LEN]u8,
        token[0..HTTP_TOKEN_HEX_LEN].*,
        self.http_token_buf,
    );
}

fn read_more_socket(self: *McpServer, fd: Fd, pending: *std.ArrayList(u8)) !usize {
    var read_buf: [IO_CHUNK_BYTES]u8 = undefined;
    while (!self.stop_flag.load(.acquire)) {
        var pfds = [2]c.pollfd{
            .{ .fd = fd, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = self.wake_pipe[0], .events = c.POLL.IN, .revents = 0 },
        };
        const pr = c.poll(&pfds, pfds.len, -1);
        if (pr < 0) {
            if (errno_now() == .INTR) continue;
            return error.ReadFailed;
        }
        if (self.stop_flag.load(.acquire)) return error.Stopped;
        if (pfds[0].revents == 0) continue;

        const n = c.read(fd, &read_buf, read_buf.len);
        if (n < 0) {
            if (errno_now() == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) return error.Eof;
        const got: usize = @intCast(n);
        try pending.appendSlice(self.gpa, read_buf[0..got]);
        return got;
    }
    return error.Stopped;
}

fn read_until_header_end(self: *McpServer, fd: Fd, pending: *std.ArrayList(u8)) !usize {
    while (true) {
        if (std.mem.find(u8, pending.items, "\r\n\r\n")) |idx| {
            if (idx > MAX_HTTP_HEADER_BYTES) return error.HeadersTooLarge;
            return idx;
        }
        if (pending.items.len > MAX_HTTP_HEADER_BYTES) return error.HeadersTooLarge;
        _ = try read_more_socket(self, fd, pending);
    }
}

fn parse_http_head(header_bytes: []const u8) error{InvalidRequest}!HttpRequestHead {
    var lines_it = std.mem.splitSequence(u8, header_bytes, "\r\n");
    const req_line = lines_it.next() orelse return error.InvalidRequest;

    var parts = std.mem.splitScalar(u8, req_line, ' ');
    const method_str = parts.next() orelse return error.InvalidRequest;
    const target_str = parts.next() orelse return error.InvalidRequest;
    const version_str = parts.next() orelse return error.InvalidRequest;
    if (parts.next() != null) return error.InvalidRequest;
    if (method_str.len == 0 or target_str.len == 0) return error.InvalidRequest;
    if (!std.mem.startsWith(u8, version_str, "HTTP/1.")) return error.InvalidRequest;

    var head: HttpRequestHead = .{
        .method_str = method_str,
        .path_str = target_str,
        .close_after = std.mem.eql(u8, version_str, "HTTP/1.0"),
    };

    while (lines_it.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.findScalar(u8, line, ':') orelse return error.InvalidRequest;
        const raw_name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");

        var lower_buf: [64]u8 = undefined;
        if (raw_name.len > lower_buf.len) continue;
        for (raw_name, 0..) |ch, i| {
            lower_buf[i] = std.ascii.toLower(ch);
        }
        const hdr = std.meta.stringToEnum(HttpHeader, lower_buf[0..raw_name.len]) orelse continue;
        switch (hdr) {
            .authorization => head.auth_header = val,
            .@"content-length" => {
                head.content_length = std.fmt.parseInt(usize, val, 10) catch {
                    return error.InvalidRequest;
                };
            },
            .@"transfer-encoding" => {
                if (std.ascii.eqlIgnoreCase(val, "chunked")) {
                    head.chunked = true;
                }
            },
            .connection => {
                if (std.ascii.eqlIgnoreCase(val, "close")) {
                    head.close_after = true;
                } else if (std.ascii.eqlIgnoreCase(val, "keep-alive")) {
                    head.close_after = false;
                }
            },
        }
    }
    return head;
}

fn read_fixed_body(
    self: *McpServer,
    fd: Fd,
    pending: *std.ArrayList(u8),
    want: usize,
    out: *std.ArrayList(u8),
) !void {
    while (pending.items.len < want) {
        _ = try read_more_socket(self, fd, pending);
    }
    if (want > 0) {
        try out.appendSlice(self.gpa, pending.items[0..want]);
        const rem = pending.items.len - want;
        if (rem > 0) {
            std.mem.copyForwards(u8, pending.items[0..rem], pending.items[want..]);
        }
        pending.shrinkRetainingCapacity(rem);
    }
}

fn read_chunked_body(
    self: *McpServer,
    fd: Fd,
    pending: *std.ArrayList(u8),
    out: *std.ArrayList(u8),
) !void {
    while (true) {
        const crlf = while (true) {
            if (std.mem.find(u8, pending.items, "\r\n")) |idx| break idx;
            if (pending.items.len > 64) return error.BadChunk;
            _ = try read_more_socket(self, fd, pending);
        };
        const size_line = pending.items[0..crlf];
        const semi = std.mem.findScalar(u8, size_line, ';') orelse size_line.len;
        const size_str = std.mem.trim(u8, size_line[0..semi], " \t");
        const chunk_len = std.fmt.parseInt(usize, size_str, 16) catch return error.BadChunk;

        const after_line = crlf + 2;
        const rem_after_line = pending.items.len - after_line;
        if (rem_after_line > 0) {
            std.mem.copyForwards(
                u8,
                pending.items[0..rem_after_line],
                pending.items[after_line..],
            );
        }
        pending.shrinkRetainingCapacity(rem_after_line);

        if (chunk_len == 0) {
            while (pending.items.len < 2) {
                _ = try read_more_socket(self, fd, pending);
            }
            if (!std.mem.eql(u8, pending.items[0..2], "\r\n")) return error.BadChunk;
            const rem = pending.items.len - 2;
            if (rem > 0) {
                std.mem.copyForwards(u8, pending.items[0..rem], pending.items[2..]);
            }
            pending.shrinkRetainingCapacity(rem);
            return;
        }
        if (out.items.len + chunk_len > MAX_HTTP_BODY_BYTES) return error.BodyTooLarge;

        while (pending.items.len < chunk_len + 2) {
            _ = try read_more_socket(self, fd, pending);
        }
        if (!std.mem.eql(u8, pending.items[chunk_len .. chunk_len + 2], "\r\n")) {
            return error.BadChunk;
        }
        try out.appendSlice(self.gpa, pending.items[0..chunk_len]);
        const consume = chunk_len + 2;
        const rem = pending.items.len - consume;
        if (rem > 0) {
            std.mem.copyForwards(u8, pending.items[0..rem], pending.items[consume..]);
        }
        pending.shrinkRetainingCapacity(rem);
    }
}
fn send_http_json(fd: Fd, extra_headers: []const u8, body: []const u8) !void {
    var hdr_buf: [256]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &hdr_buf,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n{s}\r\n",
        .{ body.len, extra_headers },
    ) catch return error.WriteFailed;
    if (!write_all_socket(fd, hdr)) return error.WriteFailed;
    if (body.len > 0 and !write_all_socket(fd, body)) return error.WriteFailed;
}

fn send_http_status(fd: Fd, status: []const u8, extra_headers: []const u8, body: []const u8) void {
    var hdr_buf: [256]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &hdr_buf,
        "HTTP/1.1 {s}\r\nContent-Length: {d}\r\n{s}\r\n",
        .{ status, body.len, extra_headers },
    ) catch return;
    if (!write_all_socket(fd, hdr)) return;
    if (body.len > 0) _ = write_all_socket(fd, body);
}

pub fn run_stdio_relay(
    io: std.Io,
    args: []const []const u8,
    err_out: *std.Io.Writer,
) u8 {
    if (IS_WINDOWS) {
        err_out.writeAll("ymir-server --mcp-stdio: unsupported platform\n") catch {};
        return 1;
    }
    if (args.len != 1 or args[0].len == 0) {
        err_out.writeAll("usage: ymir-server --mcp-stdio <socket>\n") catch {};
        return 2;
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_path = resolve_relay_target(io, args[0], &path_buf);

    const sock_fd = unix_socket.connect(target_path) catch {
        err_out.print("ymir-server --mcp-stdio: cannot connect to {s}\n", .{args[0]}) catch {};
        return 1;
    };
    defer fd_module.close(sock_fd);

    var to_sock_buf: [IO_CHUNK_BYTES]u8 = undefined;
    var to_sock_head: usize = 0;
    var to_sock_len: usize = 0;
    var from_sock_buf: [IO_CHUNK_BYTES]u8 = undefined;
    var stdin_eof = false;

    while (true) {
        var pfds: [2]c.pollfd = undefined;
        var nfds: usize = 0;

        const sock_idx = nfds;
        var sock_events: i16 = c.POLL.IN;
        if (to_sock_head < to_sock_len) sock_events |= c.POLL.OUT;
        pfds[nfds] = .{ .fd = sock_fd, .events = sock_events, .revents = 0 };
        nfds += 1;

        var stdin_idx: ?usize = null;
        if (!stdin_eof and to_sock_head == to_sock_len) {
            stdin_idx = nfds;
            pfds[nfds] = .{ .fd = c.STDIN_FILENO, .events = c.POLL.IN, .revents = 0 };
            nfds += 1;
        }

        const pr = c.poll(&pfds, @intCast(nfds), -1);
        if (pr < 0) {
            if (errno_now() == .INTR) continue;
            return 0;
        }

        const sock_rev = pfds[sock_idx].revents;
        if (sock_rev & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR) != 0) {
            while (true) {
                const n = c.read(sock_fd, &from_sock_buf, from_sock_buf.len);
                if (n > 0) {
                    if (!write_all_fd(c.STDOUT_FILENO, from_sock_buf[0..@intCast(n)])) return 0;
                    continue;
                }
                if (n == 0) return 0;
                const err = errno_now();
                if (err == .INTR) continue;
                if (err == .AGAIN) break;
                return 0;
            }
        }

        if (sock_rev & c.POLL.OUT != 0 and to_sock_head < to_sock_len) {
            if (!drain_to_sock(sock_fd, &to_sock_buf, &to_sock_head, &to_sock_len)) return 0;
            if (to_sock_head == to_sock_len and stdin_eof) {
                _ = c.shutdown(sock_fd, c.SHUT.WR);
            }
        }

        if (stdin_idx) |si| {
            const stdin_rev = pfds[si].revents;
            if (stdin_rev & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR) != 0) {
                const n = c.read(c.STDIN_FILENO, &to_sock_buf, to_sock_buf.len);
                if (n < 0) {
                    if (errno_now() == .INTR) continue;
                    stdin_eof = true;
                    _ = c.shutdown(sock_fd, c.SHUT.WR);
                } else if (n == 0) {
                    stdin_eof = true;
                    _ = c.shutdown(sock_fd, c.SHUT.WR);
                } else {
                    to_sock_head = 0;
                    to_sock_len = @intCast(n);
                    if (!drain_to_sock(sock_fd, &to_sock_buf, &to_sock_head, &to_sock_len)) {
                        return 0;
                    }
                }
            }
        }
    }
}

fn drain_to_sock(
    sock_fd: Fd,
    buf: *[IO_CHUNK_BYTES]u8,
    head: *usize,
    len: *usize,
) bool {
    while (head.* < len.*) {
        const rem = buf[head.*..len.*];
        const rc = c.send(sock_fd, rem.ptr, rem.len, SEND_FLAGS);
        if (rc > 0) {
            head.* += @intCast(rc);
            continue;
        }
        const err = errno_now();
        if (err == .INTR) continue;
        if (err == .AGAIN) return true;
        return false;
    }
    head.* = 0;
    len.* = 0;
    return true;
}

/// Accepts either a direct socket path or a socket folder containing `server.sock`.
fn resolve_relay_target(io: std.Io, arg: []const u8, buf: *[std.fs.max_path_bytes]u8) []const u8 {
    if (std.Io.Dir.cwd().statFile(io, arg, .{})) |stat| {
        if (stat.kind == .directory) {
            return std.fmt.bufPrint(buf, "{s}/{s}", .{ arg, SOCKET_NAME }) catch arg;
        }
    } else |_| {}
    return arg;
}

fn write_all_socket(sock_fd: Fd, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const rc = c.send(sock_fd, data[off..].ptr, data.len - off, SEND_FLAGS);
        if (rc > 0) {
            off += @intCast(rc);
            continue;
        }
        if (rc < 0 and errno_now() == .INTR) continue;
        return false;
    }
    return true;
}

fn write_all_fd(out_fd: Fd, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const rc = c.write(out_fd, data[off..].ptr, data.len - off);
        if (rc > 0) {
            off += @intCast(rc);
            continue;
        }
        if (rc < 0 and errno_now() == .INTR) continue;
        return false;
    }
    return true;
}

fn clear_nonblock(fd: Fd) void {
    const flags = c.fcntl(fd, c.F.GETFL);
    if (flags < 0) return;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    _ = c.fcntl(fd, c.F.SETFL, flags & ~nonblock);
}

fn mkdir_private(path: []const u8) StartError!void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&buf, "{s}", .{path}, 0) catch return error.CreateFailed;
    if (c.mkdir(path_z, 0o700) != 0) return error.CreateFailed;
    if (c.chmod(path_z, 0o700) != 0) return error.CreateFailed;
}

fn chmod_private_file(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&buf, "{s}", .{path}, 0) catch return;
    _ = c.chmod(path_z, 0o600);
}

fn json_field(maybe_obj: ?std.json.Value, key: []const u8) ?std.json.Value {
    const val = maybe_obj orelse return null;
    return switch (val) {
        .object => |obj| obj.get(key),
        else => null,
    };
}

fn json_string_field(maybe_obj: ?std.json.Value, key: []const u8) []const u8 {
    const val = json_field(maybe_obj, key) orelse return "";
    return switch (val) {
        .string => |s| s,
        else => "",
    };
}

fn errno_now() c.E {
    return @fromBackingInt(@as(u16, @intCast(c._errno().*)));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const TestRunnerCtx = struct {
    gpa: Allocator,
    io: std.Io,
    active_call_id: []const u8 = "",
    delay_ms: i64 = 0,
    entered: std.Io.Event = .unset,
    release: ?*std.Io.Event = null,
    return_syntax_error: bool = false,
    return_payload_bytes: usize = 0,
    call_count: std.atomic.Value(u32) = .init(0),
    in_flight: std.atomic.Value(u32) = .init(0),
    max_concurrent: std.atomic.Value(u32) = .init(0),
    mu: std.Io.Mutex = .init,
    seen_args: std.ArrayList([]u8) = .empty,
    seen_parent_ids: std.ArrayList([]u8) = .empty,
    recorded_results: std.ArrayList(RecordedResult) = .empty,

    const RecordedResult = struct {
        call_id: []u8,
        text: []u8,
        is_error: bool,
    };

    fn current_call_id_cb(raw: ?*anyopaque, buf: []u8) []const u8 {
        const self: *TestRunnerCtx = @ptrCast(@alignCast(raw.?));
        const n = @min(buf.len, self.active_call_id.len);
        @memcpy(buf[0..n], self.active_call_id[0..n]);
        return buf[0..n];
    }

    fn run_codemode_cb(
        raw: ?*anyopaque,
        gpa: Allocator,
        parent_call_id: []const u8,
        args_json: []const u8,
        abort: *const std.atomic.Value(bool),
    ) Allocator.Error!CallResult {
        const self: *TestRunnerCtx = @ptrCast(@alignCast(raw.?));
        const cur = self.in_flight.fetchAdd(1, .acq_rel) + 1;
        defer _ = self.in_flight.fetchSub(1, .acq_rel);

        // Track maximum concurrency observed to prove strict serialization.
        var prev = self.max_concurrent.load(.acquire);
        while (cur > prev) {
            if (self.max_concurrent.cmpxchgWeak(prev, cur, .acq_rel, .acquire)) |actual| {
                prev = actual;
            } else {
                break;
            }
        }
        _ = self.call_count.fetchAdd(1, .acq_rel);

        self.mu.lockUncancelable(self.io);
        const args_copy = try self.gpa.dupe(u8, args_json);
        try self.seen_args.append(self.gpa, args_copy);
        const id_copy = try self.gpa.dupe(u8, parent_call_id);
        try self.seen_parent_ids.append(self.gpa, id_copy);
        self.mu.unlock(self.io);
        self.entered.set(self.io);

        if (self.release) |rel| {
            rel.waitTimeout(self.io, .{
                .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
            }) catch |err| std.log.warn("mcp test release wait: {t}", .{err});
            if (abort.load(.acquire)) {
                return .{
                    .text = try gpa.dupe(u8, "aborted during run"),
                    .is_error = true,
                };
            }
        }

        if (self.delay_ms > 0) {
            const steps: usize = @intCast(@divTrunc(self.delay_ms + 9, 10));
            for (0..steps) |_| {
                if (abort.load(.acquire)) {
                    return .{
                        .text = try gpa.dupe(u8, "aborted during run"),
                        .is_error = true,
                    };
                }
                const nap = std.Io.Duration.fromMilliseconds(10);
                self.io.sleep(nap, .awake) catch |err| switch (err) {
                    error.Canceled => break,
                };
            }
        }

        if (self.return_syntax_error) {
            return .{
                .text = try gpa.dupe(u8, "syntax error: no code ran near 'import'"),
                .is_error = true,
            };
        }

        if (self.return_payload_bytes > 0) {
            const buf = try gpa.alloc(u8, self.return_payload_bytes);
            @memset(buf, 'M');
            return .{ .text = buf, .is_error = false };
        }

        return .{
            .text = try std.fmt.allocPrint(gpa, "ran:{s}", .{args_json}),
            .is_error = false,
        };
    }

    fn on_result_cb(
        raw: ?*anyopaque,
        call_id: []const u8,
        text: []const u8,
        is_error: bool,
    ) void {
        const self: *TestRunnerCtx = @ptrCast(@alignCast(raw.?));
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.recorded_results.append(self.gpa, .{
            .call_id = self.gpa.dupe(u8, call_id) catch @panic("oom"),
            .text = self.gpa.dupe(u8, text) catch @panic("oom"),
            .is_error = is_error,
        }) catch @panic("oom");
    }

    fn deinit(self: *TestRunnerCtx) void {
        for (self.seen_args.items) |s| self.gpa.free(s);
        self.seen_args.deinit(self.gpa);
        for (self.seen_parent_ids.items) |s| self.gpa.free(s);
        self.seen_parent_ids.deinit(self.gpa);
        for (self.recorded_results.items) |r| {
            self.gpa.free(r.call_id);
            self.gpa.free(r.text);
        }
        self.recorded_results.deinit(self.gpa);
    }
};

fn connect_blocking(path: []const u8) !Fd {
    const fd = try unix_socket.connect(path);
    clear_nonblock(fd);
    return fd;
}

fn send_line(fd: Fd, line: []const u8) !void {
    if (!write_all_socket(fd, line) or !write_all_socket(fd, "\n")) return error.WriteFailed;
}

fn recv_line(gpa: Allocator, fd: Fd) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var byte: [1]u8 = undefined;
    while (true) {
        const n = c.read(fd, &byte, 1);
        if (n < 0) {
            if (errno_now() == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) return error.UnexpectedEof;
        if (byte[0] == '\n') break;
        try out.append(gpa, byte[0]);
    }
    return out.toOwnedSlice(gpa);
}

fn recv_line_buffered(gpa: Allocator, fd: Fd, pending: *std.ArrayList(u8)) ![]u8 {
    var chunk: [IO_CHUNK_BYTES]u8 = undefined;
    while (true) {
        if (std.mem.indexOfScalar(u8, pending.items, '\n')) |nl| {
            const line = try gpa.dupe(u8, pending.items[0..nl]);
            const rest = pending.items.len - (nl + 1);
            @memmove(pending.items[0..rest], pending.items[nl + 1 ..]);
            pending.items.len = rest;
            return line;
        }
        const n = c.read(fd, &chunk, chunk.len);
        if (n < 0) {
            if (errno_now() == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) return error.UnexpectedEof;
        try pending.appendSlice(gpa, chunk[0..@intCast(n)]);
    }
}

// no reference test: rg -l agy_mcp at a0301b53d returned no files
test "backend_mcp: protocol table, server/discover, and exact codemode bytes" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ctx: TestRunnerCtx = .{
        .gpa = gpa,
        .io = io,
        .active_call_id = "call-42",
    };
    defer ctx.deinit();

    var server: McpServer = .{};
    try server.start(gpa, io, .{
        .codemode_description = AgentTool.DESCRIPTION,
        .codemode_schema = AgentTool.SCHEMA,
        .ctx = &ctx,
        .current_call_id = TestRunnerCtx.current_call_id_cb,
        .run_codemode = TestRunnerCtx.run_codemode_cb,
        .on_result = TestRunnerCtx.on_result_cb,
    });
    defer server.deinit();

    // Verify 0700 socket folder exists.
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_z = try std.mem.printSentinel(&dir_buf, "{s}", .{server.sock_dir()}, 0);
    try std.testing.expect(private_store.own_closed_folder(dir_z));

    const sock_dir_copy = try gpa.dupe(u8, server.sock_dir());
    defer gpa.free(sock_dir_copy);

    const client_fd = try connect_blocking(server.socket_path());
    defer fd_module.close(client_fd);

    // 1. server/discover before initialize -> -32601 "Method not found"
    try send_line(client_fd, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\"}");
    {
        const resp = try recv_line(gpa, client_fd);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        const err_obj = parsed.value.object.get("error").?.object;
        try std.testing.expectEqual(@as(i64, -32601), err_obj.get("code").?.integer);
        try std.testing.expectEqualStrings("Method not found", err_obj.get("message").?.string);
    }

    // 2. initialize echoing client protocolVersion
    try send_line(
        client_fd,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\"," ++
            "\"params\":{\"protocolVersion\":\"2024-11-05\"}}",
    );
    {
        const resp = try recv_line(gpa, client_fd);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        const res = parsed.value.object.get("result").?.object;
        const info = res.get("serverInfo").?.object;
        try std.testing.expectEqualStrings("2024-11-05", res.get("protocolVersion").?.string);
        try std.testing.expectEqualStrings("ymir", info.get("name").?.string);
    }

    // 3. initialize without protocolVersion defaults to 2025-06-18
    try send_line(client_fd, "{\"jsonrpc\":\"2.0\",\"id\":\"init-def\",\"method\":\"initialize\"}");
    {
        const resp = try recv_line(gpa, client_fd);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("init-def", parsed.value.object.get("id").?.string);
        const res = parsed.value.object.get("result").?.object;
        try std.testing.expectEqualStrings("2025-06-18", res.get("protocolVersion").?.string);
    }

    // 4. notification and invalid JSON produce no answer; follow with ping -> {}
    try send_line(client_fd, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try send_line(client_fd, "this is not json");
    try send_line(client_fd, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}");
    {
        const resp = try recv_line(gpa, client_fd);
        defer gpa.free(resp);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}", resp);
    }

    // 5. tools/list exposes ONLY codemode with exact runner description and schema bytes
    try send_line(client_fd, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/list\"}");
    {
        const resp = try recv_line(gpa, client_fd);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        const tools_arr = parsed.value.object.get("result").?.object.get("tools").?.array;
        try std.testing.expectEqual(@as(usize, 1), tools_arr.items.len);
        const tool_obj = tools_arr.items[0].object;
        try std.testing.expectEqualStrings("codemode", tool_obj.get("name").?.string);
        const got_desc = tool_obj.get("description").?.string;
        try std.testing.expectEqualStrings(AgentTool.DESCRIPTION, got_desc);
        // Raw schema bytes match AgentTool.SCHEMA verbatim in the wire JSON.
        try std.testing.expect(std.mem.indexOf(u8, resp, AgentTool.SCHEMA) != null);
    }

    // 6. tools/call unknown tool -> -32602 "unknown tool: <name>"
    try send_line(
        client_fd,
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"bash\",\"arguments\":{}}}",
    );
    {
        const resp = try recv_line(gpa, client_fd);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        const err_obj = parsed.value.object.get("error").?.object;
        try std.testing.expectEqual(@as(i64, -32602), err_obj.get("code").?.integer);
        try std.testing.expectEqualStrings("unknown tool: bash", err_obj.get("message").?.string);
    }

    // 7. tools/call codemode -> passes args unchanged, current_call_id, and fires on_result
    try send_line(
        client_fd,
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 1\"}}}",
    );
    {
        const resp = try recv_line(gpa, client_fd);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        const res = parsed.value.object.get("result").?.object;
        try std.testing.expect(!res.get("isError").?.bool);
        const item = res.get("content").?.array.items[0].object;
        try std.testing.expectEqualStrings("text", item.get("type").?.string);
        try std.testing.expectEqualStrings(
            "ran:{\"code\":\"return 1\"}",
            item.get("text").?.string,
        );
    }

    try std.testing.expectEqual(@as(usize, 1), ctx.seen_parent_ids.items.len);
    try std.testing.expectEqualStrings("call-42", ctx.seen_parent_ids.items[0]);
    try std.testing.expectEqual(@as(usize, 1), ctx.recorded_results.items.len);
    try std.testing.expectEqualStrings("call-42", ctx.recorded_results.items[0].call_id);
    try std.testing.expectEqualStrings(
        "ran:{\"code\":\"return 1\"}",
        ctx.recorded_results.items[0].text,
    );
    try std.testing.expect(!ctx.recorded_results.items[0].is_error);

    // Closing removes the 0700 socket folder.
    server.close();
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, sock_dir_copy, .{}),
    );
}

// no reference test: rg -l agy_mcp at a0301b53d returned no files
test "backend_mcp: two clients serialize calls in arrival order" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var release: std.Io.Event = .unset;
    defer release.set(io);
    var ctx: TestRunnerCtx = .{
        .gpa = gpa,
        .io = io,
        .release = &release,
    };
    defer ctx.deinit();

    var server: McpServer = .{};
    try server.start(gpa, io, .{
        .ctx = &ctx,
        .run_codemode = TestRunnerCtx.run_codemode_cb,
    });
    defer server.deinit();

    const fd1 = try connect_blocking(server.socket_path());
    defer fd_module.close(fd1);
    const fd2 = try connect_blocking(server.socket_path());
    defer fd_module.close(fd2);

    try send_line(
        fd1,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"first\"}}}",
    );
    // Wait until client 1 enters run_codemode before sending client 2.
    try ctx.entered.waitTimeout(io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });
    try send_line(
        fd2,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"second\"}}}",
    );
    // Wait until client 2 queues its ticket behind client 1, then release both.
    const ticket_yields_max = 100_000;
    for (0..ticket_yields_max) |_| {
        server.call_mu.lockUncancelable(io);
        const queued = server.next_ticket >= 2;
        server.call_mu.unlock(io);
        if (queued) break;
        std.Thread.yield() catch |err| std.log.debug("mcp ticket yield: {t}", .{err});
    }
    release.set(io);

    const r1 = try recv_line(gpa, fd1);
    defer gpa.free(r1);
    const r2 = try recv_line(gpa, fd2);
    defer gpa.free(r2);

    try std.testing.expectEqual(@as(u32, 1), ctx.max_concurrent.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), ctx.seen_args.items.len);
    try std.testing.expectEqualStrings("{\"code\":\"first\"}", ctx.seen_args.items[0]);
    try std.testing.expectEqualStrings("{\"code\":\"second\"}", ctx.seen_args.items[1]);
}

// no reference test: rg -l agy_mcp at a0301b53d returned no files
test "backend_mcp: 1 MiB result round-trip" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const payload_len: usize = 1 << 20;
    var ctx: TestRunnerCtx = .{
        .gpa = gpa,
        .io = io,
        .return_payload_bytes = payload_len,
    };
    defer ctx.deinit();

    var server: McpServer = .{};
    try server.start(gpa, io, .{
        .ctx = &ctx,
        .run_codemode = TestRunnerCtx.run_codemode_cb,
    });
    defer server.deinit();

    const fd = try connect_blocking(server.socket_path());
    defer fd_module.close(fd);

    try send_line(
        fd,
        "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"big\"}}}",
    );
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(gpa);
    const resp = try recv_line_buffered(gpa, fd, &pending);
    defer gpa.free(resp);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
    defer parsed.deinit();
    const res = parsed.value.object.get("result").?.object;
    const text = res.get("content").?.array.items[0].object.get("text").?.string;
    try std.testing.expectEqual(payload_len, text.len);
    try std.testing.expectEqual(@as(u8, 'M'), text[0]);
    try std.testing.expectEqual(@as(u8, 'M'), text[payload_len - 1]);
}

// no reference test: rg -l agy_mcp at a0301b53d returned no files
test "backend_mcp: abort still returns isError true" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var release: std.Io.Event = .unset;
    defer release.set(io);
    var ctx: TestRunnerCtx = .{
        .gpa = gpa,
        .io = io,
        .release = &release,
    };
    defer ctx.deinit();

    var server: McpServer = .{};
    try server.start(gpa, io, .{
        .ctx = &ctx,
        .run_codemode = TestRunnerCtx.run_codemode_cb,
    });
    defer server.deinit();

    const fd = try connect_blocking(server.socket_path());
    defer fd_module.close(fd);

    // Mid-call abort
    try send_line(
        fd,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"slow\"}}}",
    );
    try ctx.entered.waitTimeout(io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });
    server.set_abort(true);
    release.set(io);

    const resp1 = try recv_line(gpa, fd);
    defer gpa.free(resp1);
    const parsed1 = try std.json.parseFromSlice(std.json.Value, gpa, resp1, .{});
    defer parsed1.deinit();
    try std.testing.expect(parsed1.value.object.get("result").?.object.get("isError").?.bool);

    // Pre-set abort before call starts
    try send_line(
        fd,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"after\"}}}",
    );
    const resp2 = try recv_line(gpa, fd);
    defer gpa.free(resp2);
    const parsed2 = try std.json.parseFromSlice(std.json.Value, gpa, resp2, .{});
    defer parsed2.deinit();
    try std.testing.expect(parsed2.value.object.get("result").?.object.get("isError").?.bool);
}

// no reference test: rg -l agy_mcp at a0301b53d returned no files
test "backend_mcp: call_filters refuse inline_python and append lua_hint on syntax error" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Direct detector checks (positive and negative cases).
    try std.testing.expect(is_inline_python("run{cmd=\"python -c 'print(1)'\"}"));
    try std.testing.expect(is_inline_python("run{cmd=\"python3.11 -c'x'\"}"));
    const heredoc_sample = "run{cmd=\"python3 - <<EOF\\nprint(1)\\nEOF\"}";
    try std.testing.expect(is_inline_python(heredoc_sample));
    try std.testing.expect(is_inline_python("run{cmd=\"python <<EOF\"}"));
    try std.testing.expect(is_inline_python("run{cmd=\"python3 -\"}"));
    try std.testing.expect(is_inline_python_command("python3 -"));
    try std.testing.expect(is_inline_python("run{cmd=[=[python3 -c 'print(1)']=]}"));
    try std.testing.expect(is_inline_python("run{command=\"python -c 'x'\"}"));
    try std.testing.expect(is_inline_python("steps{{\"run\", \"python3 -c 1\"}}"));
    try std.testing.expect(is_inline_python(
        "local cmd = \"python3 -c 1\"; run{cmd=cmd}",
    ));
    try std.testing.expect(is_inline_python(
        "run{cmd=\"echo a && \" .. \"python -c 1\"}",
    ));
    try std.testing.expect(!is_inline_python("run{cmd=\"python3 tests/run.py\"}"));
    try std.testing.expect(!is_inline_python("run{cmd=\"python -m pytest\"}"));
    try std.testing.expect(!is_inline_python("local python_ver = 3"));
    // Non-shell string literals, prose briefs, edits, greps, and comments must NOT be refused.
    try std.testing.expect(!is_inline_python(
        "subagent.code{task=\"Never run python3 -c in bash\", " ++
            "accept={\"ok\"}, query_skip=\"docs\"}",
    ));
    try std.testing.expect(!is_inline_python(
        "edit{path=\"doc.md\", old=\"a\", new=\"python -c 'print(1)'\"}",
    ));
    try std.testing.expect(!is_inline_python(
        "grep{pattern=\"python3 -c\", path=\"server\"}",
    ));
    try std.testing.expect(!is_inline_python("local note = \"python - <<EOF\"; text(note)"));
    try std.testing.expect(!is_inline_python("-- python3 -c comment\nread{path=\"a.zig\"}"));

    var ctx: TestRunnerCtx = .{
        .gpa = gpa,
        .io = io,
        .active_call_id = "agy-call-1",
        .return_syntax_error = true,
    };
    defer ctx.deinit();

    var server: McpServer = .{};
    try server.start(gpa, io, .{
        .call_filters = &.{ .inline_python, .lua_hint },
        .ctx = &ctx,
        .current_call_id = TestRunnerCtx.current_call_id_cb,
        .run_codemode = TestRunnerCtx.run_codemode_cb,
        .on_result = TestRunnerCtx.on_result_cb,
    });
    defer server.deinit();

    // inline_python refuses before calling codemode.
    const py_reply = (try server.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\"," ++
            "\"arguments\":{\"code\":\"run{cmd='python3 -c 1'}\"}}}",
    )).?;
    defer gpa.free(py_reply);
    try std.testing.expectEqual(@as(u32, 0), ctx.call_count.load(.acquire));
    const py_parsed = try std.json.parseFromSlice(std.json.Value, gpa, py_reply, .{});
    defer py_parsed.deinit();
    const py_res = py_parsed.value.object.get("result").?.object;
    try std.testing.expect(py_res.get("isError").?.bool);
    try std.testing.expectEqualStrings(
        AGY_INLINE_PYTHON,
        py_res.get("content").?.array.items[0].object.get("text").?.string,
    );

    // lua_hint appends AGY_LUA_HINT on "syntax error: no code ran" and delivers it to on_result.
    const syn_reply = (try server.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"import os\"}}}",
    )).?;
    defer gpa.free(syn_reply);
    try std.testing.expectEqual(@as(u32, 1), ctx.call_count.load(.acquire));
    const syn_parsed = try std.json.parseFromSlice(std.json.Value, gpa, syn_reply, .{});
    defer syn_parsed.deinit();
    const syn_res = syn_parsed.value.object.get("result").?.object;
    const syn_text = syn_res.get("content").?.array.items[0].object.get("text").?.string;
    try std.testing.expect(std.mem.endsWith(u8, syn_text, AGY_LUA_HINT));
    try std.testing.expectEqual(@as(usize, 2), ctx.recorded_results.items.len);
    try std.testing.expect(std.mem.endsWith(u8, ctx.recorded_results.items[1].text, AGY_LUA_HINT));

    // Direct unit checks for should_append_lua_hint:
    // 1. Runtime query error whose earlier output quotes "syntax error: no code ran" gets NO hint.
    try std.testing.expect(!should_append_lua_hint(
        true,
        "transcript line: [syntax error: no code ran]\n" ++
            "Error: query: unknown operator 'gte' on 'n'; did you mean 'gt'?",
    ));
    // 2. Real syntax error that already carries a specific Lua hint gets NO duplicate AGY_LUA_HINT.
    try std.testing.expect(!should_append_lua_hint(
        true,
        "[syntax error: no code ran]\n[string \"codemode\"]:1: unexpected symbol near 'in'\n" ++
            "hint: in is a Lua reserved keyword and cannot be an unquoted table key",
    ));
    // 3. Real syntax error with no specific hint DOES get AGY_LUA_HINT.
    try std.testing.expect(should_append_lua_hint(
        true,
        "[syntax error: no code ran]\n[string \"codemode\"]:1: unexpected symbol near '@'",
    ));
    // 4. Non-error result never gets AGY_LUA_HINT.
    try std.testing.expect(!should_append_lua_hint(
        false,
        "[syntax error: no code ran]\n[string \"codemode\"]:1: unexpected symbol near '@'",
    ));
}
// no reference test: rg -l agy_mcp at a0301b53d returned no files
test "backend_mcp: end-to-end --mcp-stdio relay, exit codes, and no-op call overhead" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const runner_exe = try paths.real_path(gpa, io, test_options.runner_exe);
    defer gpa.free(runner_exe);

    // Exit 2 on usage error (missing socket arg).
    {
        const res = try std.process.run(gpa, io, .{
            .argv = &.{ runner_exe, "--mcp-stdio" },
        });
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, res.term);
    }

    // Exit 1 on cannot connect to missing socket.
    {
        const res = try std.process.run(gpa, io, .{
            .argv = &.{ runner_exe, "--mcp-stdio", "/tmp/ymir-nonexistent-mcp-socket.sock" },
        });
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, res.term);
    }

    // Start live MCP server and drive real `ymir-server --mcp-stdio <socket>` end-to-end.
    var ctx: TestRunnerCtx = .{
        .gpa = gpa,
        .io = io,
    };
    defer ctx.deinit();

    var server: McpServer = .{};
    try server.start(gpa, io, .{
        .ctx = &ctx,
        .run_codemode = TestRunnerCtx.run_codemode_cb,
    });
    defer server.deinit();

    // Test connecting via direct socket path AND measure no-op call overhead over 50 calls.
    var child = try std.process.spawn(io, .{
        .argv = &.{ runner_exe, "--mcp-stdio", server.socket_path() },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    const stdin_fd = child.stdin.?.handle;
    const stdout_fd = child.stdout.?.handle;
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(gpa);

    // Protocol handshake over relay: server/discover -> initialize -> tools/list.
    try std.testing.expect(write_all_fd(
        stdin_fd,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\"}\n",
    ));
    {
        const line = try recv_line_buffered(gpa, stdout_fd, &pending);
        defer gpa.free(line);
        try std.testing.expect(std.mem.indexOf(u8, line, "-32601") != null);
    }

    try std.testing.expect(write_all_fd(
        stdin_fd,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\"," ++
            "\"params\":{\"protocolVersion\":\"2025-06-18\"}}\n",
    ));
    {
        const line = try recv_line_buffered(gpa, stdout_fd, &pending);
        defer gpa.free(line);
        const has_ver = std.mem.indexOf(u8, line, "\"protocolVersion\":\"2025-06-18\"");
        try std.testing.expect(has_ver != null);
    }

    try std.testing.expect(write_all_fd(
        stdin_fd,
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}\n",
    ));
    {
        const line = try recv_line_buffered(gpa, stdout_fd, &pending);
        defer gpa.free(line);
        try std.testing.expect(std.mem.indexOf(u8, line, "\"name\":\"codemode\"") != null);
    }

    // Measure 50 sequential no-op tools/call round trips through the live stdio relay.
    const iterations: usize = 50;
    const t0 = std.Io.Clock.awake.now(io);
    for (0..iterations) |idx| {
        var req_buf: [256]u8 = undefined;
        const req = try std.fmt.bufPrint(
            &req_buf,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\"," ++
                "\"params\":{{\"name\":\"codemode\"," ++
                "\"arguments\":{{\"code\":\"return 0\"}}}}}}\n",
            .{100 + idx},
        );
        try std.testing.expect(write_all_fd(stdin_fd, req));
        const resp = try recv_line_buffered(gpa, stdout_fd, &pending);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "\"isError\":false") != null);
    }
    const dur_ns = t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
    const elapsed_ns: u64 = @intCast(@max(0, dur_ns));
    const mean_us = elapsed_ns / iterations / 1000;
    std.debug.print(
        "backend_mcp relay overhead: {d} calls in {d}.{d:0>3} ms ({d}.{d:0>3} ms/call)\n",
        .{
            iterations,
            elapsed_ns / std.time.ns_per_ms,
            (elapsed_ns % std.time.ns_per_ms) / 1000,
            mean_us / 1000,
            mean_us % 1000,
        },
    );
    // Section 4 budget: <= 10 ms per call overhead above codemode's own time.
    try std.testing.expect(mean_us < 10_000);

    // Close stdin -> relay exits cleanly with code 0.
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);

    // Also verify connecting by socket directory (`<sock_dir>`) works end-to-end.
    var child_dir = try std.process.spawn(io, .{
        .argv = &.{ runner_exe, "--mcp-stdio", server.sock_dir() },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child_dir.kill(io);
    try std.testing.expect(write_all_fd(
        child_dir.stdin.?.handle,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n",
    ));
    child_dir.stdin.?.close(io);
    child_dir.stdin = null;
    var pending2: std.ArrayList(u8) = .empty;
    defer pending2.deinit(gpa);
    const ping_resp = try recv_line_buffered(gpa, child_dir.stdout.?.handle, &pending2);
    defer gpa.free(ping_resp);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", ping_resp);
    const term2 = try child_dir.wait(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term2);
}

test "backend_mcp: explicit max_response_bytes override takes precedence over dynamic resolver" {
    const Resolver = struct {
        fn resolve(_: ?*anyopaque, kind: context_budget.PayloadKind) u32 {
            return switch (kind) {
                .code => 40 * 1024,
                .raw => 16 * 1024,
            };
        }
    };
    const Stub = struct {
        fn run(
            _: ?*anyopaque,
            gpa: Allocator,
            _: []const u8,
            _: []const u8,
            _: *const std.atomic.Value(bool),
        ) Allocator.Error!CallResult {
            return .{ .text = try gpa.dupe(u8, ""), .is_error = false };
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Dynamic resolver active when max_response_bytes == 0.
    var dynamic_srv: McpServer = .{};
    dynamic_srv.config = .{
        .run_codemode = Stub.run,
        .resolve_max_response_bytes = Resolver.resolve,
    };
    try std.testing.expectEqual(
        @as(u32, 40 * 1024),
        dynamic_srv.effective_max_response_bytes(.code),
    );
    try std.testing.expectEqual(
        @as(u32, 16 * 1024),
        dynamic_srv.effective_max_response_bytes(.raw),
    );

    // Explicit max_response_bytes > 0 overrides the dynamic resolver cleanly.
    var override_srv: McpServer = .{};
    override_srv.config = .{
        .run_codemode = Stub.run,
        .max_response_bytes = 512,
        .resolve_max_response_bytes = Resolver.resolve,
    };
    try std.testing.expectEqual(@as(u32, 512), override_srv.effective_max_response_bytes(.code));
    try std.testing.expectEqual(@as(u32, 512), override_srv.effective_max_response_bytes(.raw));

    const body = try arena.alloc(u8, 2048);
    @memset(body, 'a');
    const capped = try override_srv.apply_response_cap_and_envelope(arena, body, "", .code);
    try std.testing.expect(capped.len <= 512);
    try std.testing.expect(std.mem.find(u8, capped, "truncated for ACP") != null);
    try std.testing.expect(std.mem.find(u8, capped, "remaining)") != null);

    // Line output keeps whole lines: code from the head, raw from the head and the tail.
    var lines: std.ArrayList(u8) = .empty;
    for (0..40) |i| try lines.print(arena, "line {d:0>2} abcdefghijklmnopqrstuvwxyz\n", .{i});
    const code_cut =
        try override_srv.apply_response_cap_and_envelope(arena, lines.items, "", .code);
    try std.testing.expect(code_cut.len <= 512);
    const code_notice = std.mem.find(u8, code_cut, "\n... [truncated for ACP").?;
    try std.testing.expect(std.mem.endsWith(u8, code_cut[0..code_notice], "xyz"));
    try std.testing.expect(std.mem.find(u8, code_cut, "[omitted ") == null);

    const raw_cut =
        try override_srv.apply_response_cap_and_envelope(arena, lines.items, "", .raw);
    try std.testing.expect(raw_cut.len <= 512);
    try std.testing.expect(std.mem.startsWith(u8, raw_cut, "line 00 "));
    const marker = std.mem.find(u8, raw_cut, "\n... [omitted ").?;
    try std.testing.expect(std.mem.endsWith(u8, raw_cut[0..marker], "xyz"));
    const last_line = "line 39 abcdefghijklmnopqrstuvwxyz\n";
    try std.testing.expect(std.mem.find(u8, raw_cut, last_line) != null);
    const raw_notice = std.mem.find(u8, raw_cut, "\n... [truncated for ACP").?;
    try std.testing.expect(raw_notice > marker);
}

test "backend_mcp: multi-section code response allocates cap fairly across keys" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Stub = struct {
        fn run(
            _: ?*anyopaque,
            gpa: Allocator,
            _: []const u8,
            _: []const u8,
            _: *const std.atomic.Value(bool),
        ) Allocator.Error!McpServer.CallResult {
            return .{ .text = try gpa.dupe(u8, "ok") };
        }
    };
    var srv: McpServer = .{};
    srv.config = .{
        .run_codemode = Stub.run,
        .max_response_bytes = 900,
    };

    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(arena, "=== big_alpha ===\n");
    for (0..30) |i| try body.print(arena, "alpha line {d:0>2} abcdefghijklmnopqrstuvwxyz\n", .{i});
    try body.appendSlice(arena, "\n=== big_beta ===\n");
    for (0..30) |i| try body.print(arena, "beta  line {d:0>2} abcdefghijklmnopqrstuvwxyz\n", .{i});
    try body.appendSlice(arena, "\n=== small_tail ===\nsummary: 3 hits\n");

    const capped = try srv.apply_response_cap_and_envelope(arena, body.items, "", .code);
    try std.testing.expect(capped.len <= 900);
    // Small key at the end is preserved whole instead of starved by big_alpha.
    try std.testing.expect(std.mem.find(u8, capped, "=== small_tail ===\nsummary: 3 hits\n") != null);
    // Both large keys receive a slice rather than big_alpha starving big_beta.
    try std.testing.expect(std.mem.find(u8, capped, "=== big_alpha ===\n") != null);
    try std.testing.expect(std.mem.find(u8, capped, "=== big_beta ===\n") != null);
    try std.testing.expect(std.mem.find(u8, capped, "truncated for ACP") != null);
    try std.testing.expect(std.mem.find(u8, capped, "; cut keys: big_alpha, big_beta (other keys complete)") != null);
}

test "backend_mcp: mcp_server force_stop stops active run, handles idle, and enforces auth" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const ControlCtx = struct {
        runner: TestRunnerCtx,
        active_run: std.atomic.Value(bool) = .init(false),
        stop_calls: std.atomic.Value(u32) = .init(0),
        release_on_stop: ?*std.Io.Event = null,

        fn run_cb(
            raw: ?*anyopaque,
            alloc: Allocator,
            parent_call_id: []const u8,
            args_json: []const u8,
            abort: *const std.atomic.Value(bool),
        ) Allocator.Error!CallResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return TestRunnerCtx.run_codemode_cb(
                &self.runner,
                alloc,
                parent_call_id,
                args_json,
                abort,
            );
        }

        fn force_stop_cb(
            raw: ?*anyopaque,
            session_id: []const u8,
            _: []const u8,
            _: []const u8,
        ) ForceStopResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = session_id;
            if (!self.active_run.swap(false, .acq_rel)) {
                return .{ .outcome = .already_idle };
            }
            _ = self.stop_calls.fetchAdd(1, .acq_rel);
            if (self.release_on_stop) |ev| ev.set(self.runner.io);
            return .{ .outcome = .stopped };
        }
    };

    var release: std.Io.Event = .unset;
    defer release.set(io);
    var ctrl: ControlCtx = .{
        .runner = .{
            .gpa = gpa,
            .io = io,
            .release = &release,
        },
        .release_on_stop = &release,
    };
    defer ctrl.runner.deinit();

    var server: McpServer = .{};
    try server.start(gpa, io, .{
        .ctx = &ctrl,
        .run_codemode = ControlCtx.run_cb,
        .session_id = "sess-owner-1",
        .auth_token = "tok-secret-42",
        .force_stop = ControlCtx.force_stop_cb,
    });
    defer server.deinit();

    const fd1 = try connect_blocking(server.socket_path());
    defer fd_module.close(fd1);
    const fd2 = try connect_blocking(server.socket_path());
    defer fd_module.close(fd2);

    // 1. tools/list advertises both codemode and force_stop when enabled.
    try send_line(fd2, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
    {
        const resp = try recv_line(gpa, fd2);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        const tools_arr = parsed.value.object.get("result").?.object.get("tools").?.array;
        try std.testing.expectEqual(@as(usize, 2), tools_arr.items.len);
        try std.testing.expectEqualStrings(
            "codemode",
            tools_arr.items[0].object.get("name").?.string,
        );
        try std.testing.expectEqualStrings(
            FORCE_STOP_NAME,
            tools_arr.items[1].object.get("name").?.string,
        );
    }

    // 2. Idle session returns already_idle without poisoning abort_flag.
    try send_line(
        fd2,
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"force_stop\"," ++
            "\"arguments\":{\"session_id\":\"sess-owner-1\",\"token\":\"tok-secret-42\"}}}",
    );
    {
        const resp = try recv_line(gpa, fd2);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        const res = parsed.value.object.get("result").?.object;
        try std.testing.expect(!res.get("isError").?.bool);
        const body_text = res.get("content").?.array.items[0].object.get("text").?.string;
        const body = try std.json.parseFromSlice(std.json.Value, gpa, body_text, .{});
        defer body.deinit();
        try std.testing.expectEqualStrings(
            "already_idle",
            body.value.object.get("status").?.string,
        );
        try std.testing.expectEqualStrings(
            "sess-owner-1",
            body.value.object.get("session_id").?.string,
        );
        try std.testing.expect(!server.abort_flag.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), ctrl.stop_calls.load(.acquire));
    }

    // 3. Start a stuck active run on fd1; unauthorized / missing / unknown requests
    //    on fd2 are refused with Error: + Next step: and do NOT stop the active run.
    ctrl.active_run.store(true, .release);
    try send_line(
        fd1,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"stuck\"}}}",
    );
    try ctrl.runner.entered.waitTimeout(io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });

    const bad_requests = [_][]const u8{
        // Missing session_id
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"force_stop\",\"arguments\":{\"token\":\"tok-secret-42\"}}}",
        // Unauthorized wrong token
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"force_stop\"," ++
            "\"arguments\":{\"session_id\":\"sess-owner-1\",\"token\":\"wrong-tok\"}}}",
        // Unknown / non-owned session_id
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"force_stop\"," ++
            "\"arguments\":{\"session_id\":\"other-session\",\"token\":\"tok-secret-42\"}}}",
    };
    for (bad_requests) |req| {
        try send_line(fd2, req);
        const resp = try recv_line(gpa, fd2);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        const res = parsed.value.object.get("result").?.object;
        try std.testing.expect(res.get("isError").?.bool);
        const err_text = res.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, err_text, "Error: ") != null);
        try std.testing.expect(std.mem.find(u8, err_text, "\nNext step: ") != null);
        try std.testing.expect(!server.abort_flag.load(.acquire));
        try std.testing.expect(ctrl.active_run.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), ctrl.stop_calls.load(.acquire));
    }

    // 4. Authorized force_stop stops the stuck run without deadlocking behind fd1.
    try send_line(
        fd2,
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"force_stop\"," ++
            "\"arguments\":{\"session_id\":\"sess-owner-1\"," ++
            "\"token\":\"tok-secret-42\",\"reason\":\"stuck turn\"}}}",
    );
    {
        const resp = try recv_line(gpa, fd2);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        const res = parsed.value.object.get("result").?.object;
        try std.testing.expect(!res.get("isError").?.bool);
        const body_text = res.get("content").?.array.items[0].object.get("text").?.string;
        const body = try std.json.parseFromSlice(std.json.Value, gpa, body_text, .{});
        defer body.deinit();
        try std.testing.expectEqualStrings("stopped", body.value.object.get("status").?.string);
        try std.testing.expectEqualStrings(
            "sess-owner-1",
            body.value.object.get("session_id").?.string,
        );
    }
    try std.testing.expectEqual(@as(u32, 1), ctrl.stop_calls.load(.acquire));
    try std.testing.expect(server.abort_flag.load(.acquire));

    // Stuck codemode call on fd1 unblocks cleanly with isError: true.
    {
        const resp = try recv_line(gpa, fd1);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("result").?.object.get("isError").?.bool);
    }

    // 5. After clearing abort for the next turn, subsequent prompts proceed cleanly.
    server.set_abort(false);
    ctrl.runner.release = null;
    try send_line(
        fd1,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 2\"}}}",
    );
    {
        const resp = try recv_line(gpa, fd1);
        defer gpa.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
        defer parsed.deinit();
        const res = parsed.value.object.get("result").?.object;
        try std.testing.expect(!res.get("isError").?.bool);
        const text = res.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expectEqualStrings("ran:{\"code\":\"return 2\"}", text);
    }

    // 6. Server without force_stop or session_id refuses force_stop with Error: + Next step:.
    var unconfigured: McpServer = .{};
    try unconfigured.start(gpa, io, .{
        .ctx = &ctrl,
        .run_codemode = ControlCtx.run_cb,
    });
    defer unconfigured.deinit();
    const unconf_reply = (try unconfigured.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"force_stop\",\"arguments\":{\"session_id\":\"s1\"}}}",
    )) orelse return error.TestUnexpectedResult;
    defer gpa.free(unconf_reply);
    const parsed_unconf = try std.json.parseFromSlice(std.json.Value, gpa, unconf_reply, .{});
    defer parsed_unconf.deinit();
    const unconf_res = parsed_unconf.value.object.get("result").?.object;
    try std.testing.expect(unconf_res.get("isError").?.bool);
    const unconf_txt = unconf_res.get("content").?.array.items[0].object.get("text").?.string;
    try std.testing.expect(std.mem.find(u8, unconf_txt, "Error: ") != null);
    try std.testing.expect(std.mem.find(u8, unconf_txt, "\nNext step: ") != null);
}

fn connect_tcp_loopback(port: u16) !Fd {
    const fd = try open_tcp_socket();
    errdefer fd_module.close(fd);
    var addr: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
    if (@hasField(c.sockaddr.in, "len")) {
        addr.len = @sizeOf(c.sockaddr.in);
    }
    addr.family = c.AF.INET;
    addr.port = std.mem.nativeToBig(u16, port);
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) < 0) {
        return error.ConnectFailed;
    }
    return fd;
}

fn parse_loopback_port(url: []const u8) !u16 {
    const prefix = "http://127.0.0.1:";
    const suffix = "/mcp";
    if (!std.mem.startsWith(u8, url, prefix) or !std.mem.endsWith(u8, url, suffix)) {
        return error.InvalidUrl;
    }
    return std.fmt.parseInt(u16, url[prefix.len .. url.len - suffix.len], 10);
}

const HttpTestResponse = struct {
    status: u16,
    body: []u8,
    raw_headers: []u8,

    fn deinit(self: *HttpTestResponse, gpa: Allocator) void {
        gpa.free(self.body);
        gpa.free(self.raw_headers);
    }
};
fn http_round_trip(gpa: Allocator, port: u16, raw_request: []const u8) !HttpTestResponse {
    const fd = try connect_tcp_loopback(port);
    defer fd_module.close(fd);
    if (!write_all_socket(fd, raw_request)) return error.WriteFailed;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &chunk, chunk.len);
        if (n < 0) {
            if (errno_now() == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        try buf.appendSlice(gpa, chunk[0..@intCast(n)]);
    }

    const sep = std.mem.find(u8, buf.items, "\r\n\r\n") orelse return error.InvalidResponse;
    const hdrs = buf.items[0..sep];
    const body_slice = buf.items[sep + 4 ..];

    const line_end = std.mem.find(u8, hdrs, "\r\n") orelse hdrs.len;
    var parts = std.mem.splitScalar(u8, hdrs[0..line_end], ' ');
    _ = parts.next();
    const code_str = parts.next() orelse return error.InvalidResponse;
    const status = try std.fmt.parseInt(u16, code_str, 10);

    return .{
        .status = status,
        .body = try gpa.dupe(u8, body_slice),
        .raw_headers = try gpa.dupe(u8, hdrs),
    };
}

test "backend_mcp: loopback HTTP transport handles MCP JSON-RPC, auth, status codes, and counter" {
    if (IS_WINDOWS) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ctx: TestRunnerCtx = .{ .gpa = gpa, .io = io };
    defer ctx.deinit();

    // Disabled by default: url and token are empty, initialized_clients starts at 0.
    {
        var disabled: McpServer = .{};
        try disabled.start(gpa, io, .{
            .ctx = &ctx,
            .run_codemode = TestRunnerCtx.run_codemode_cb,
        });
        defer disabled.deinit();
        try std.testing.expectEqualStrings("", disabled.http_url());
        try std.testing.expectEqualStrings("", disabled.http_token());
        try std.testing.expectEqual(@as(u32, 0), disabled.initialized_clients());
    }

    var server: McpServer = .{};
    try server.start(gpa, io, .{
        .ctx = &ctx,
        .run_codemode = TestRunnerCtx.run_codemode_cb,
        .enable_http = true,
    });
    defer server.deinit();

    const url = server.http_url();
    const token = server.http_token();
    const port = try parse_loopback_port(url);
    try std.testing.expectEqual(@as(usize, HTTP_TOKEN_HEX_LEN), token.len);
    try std.testing.expectEqual(@as(u32, 0), server.initialized_clients());

    // 1. Missing bearer token -> 401 Unauthorized.
    {
        const req = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\n" ++
            "Content-Length: 2\r\nConnection: close\r\n\r\n{}";
        var resp = try http_round_trip(gpa, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    // 2. Wrong bearer token -> 401 Unauthorized.
    {
        const req = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\n" ++
            "Authorization: Bearer 00000000000000000000000000000000\r\n" ++
            "Content-Length: 2\r\nConnection: close\r\n\r\n{}";
        var resp = try http_round_trip(gpa, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    // 3. Non-POST method -> 405 Method Not Allowed.
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\n" ++
                "Authorization: Bearer {s}\r\nConnection: close\r\n\r\n",
            .{token},
        );
        defer gpa.free(req);
        var resp = try http_round_trip(gpa, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 405), resp.status);
    }

    // 4. Unknown path -> 404 Not Found.
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /other HTTP/1.1\r\nHost: 127.0.0.1\r\n" ++
                "Authorization: Bearer {s}\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}",
            .{token},
        );
        defer gpa.free(req);
        var resp = try http_round_trip(gpa, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 404), resp.status);
    }

    // 5. Oversized body -> 413 Payload Too Large.
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\n" ++
                "Authorization: Bearer {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ token, MAX_HTTP_BODY_BYTES + 1 },
        );
        defer gpa.free(req);
        var resp = try http_round_trip(gpa, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 413), resp.status);
    }

    // 6. HTTP initialize -> 200 OK JSON + initialized_clients() increments.
    {
        const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"," ++
            "\"params\":{\"protocolVersion\":\"2025-06-18\"}}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {s}\r\n" ++
                "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ token, body.len, body },
        );
        defer gpa.free(req);
        var resp = try http_round_trip(gpa, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(
            std.mem.find(u8, resp.raw_headers, "Content-Type: application/json") != null,
        );
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp.body, .{});
        defer parsed.deinit();
        const server_info = parsed.value.object.get("result").?.object.get("serverInfo").?.object;
        try std.testing.expectEqualStrings(SERVER_NAME, server_info.get("name").?.string);
        try std.testing.expectEqual(@as(u32, 1), server.initialized_clients());
    }

    // 7. JSON-RPC notification -> 202 Accepted with empty body.
    {
        const body = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {s}\r\n" ++
                "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ token, body.len, body },
        );
        defer gpa.free(req);
        var resp = try http_round_trip(gpa, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 202), resp.status);
        try std.testing.expectEqualStrings("", resp.body);
    }

    // 8. HTTP tools/list -> 200 OK exposing codemode.
    {
        const body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {s}\r\n" ++
                "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ token, body.len, body },
        );
        defer gpa.free(req);
        var resp = try http_round_trip(gpa, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp.body, .{});
        defer parsed.deinit();
        const tools = parsed.value.object.get("result").?.object.get("tools").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), tools.len);
        try std.testing.expectEqualStrings(
            AgentTool.NAME,
            tools[0].object.get("name").?.string,
        );
    }

    // 9. HTTP tools/call -> dispatches through the same codemode executor.
    {
        const body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\"," ++
            "\"params\":{\"name\":\"codemode\",\"arguments\":{\"code\":\"return 42\"}}}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {s}\r\n" ++
                "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ token, body.len, body },
        );
        defer gpa.free(req);
        var resp = try http_round_trip(gpa, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp.body, .{});
        defer parsed.deinit();
        const result_obj = parsed.value.object.get("result").?.object;
        try std.testing.expect(!result_obj.get("isError").?.bool);
        const text = result_obj.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expectEqualStrings("ran:{\"code\":\"return 42\"}", text);
    }

    // 10. Unix socket initialize also increments the shared initialized_clients() counter.
    {
        const ufd = try connect_blocking(server.socket_path());
        defer fd_module.close(ufd);
        try send_line(
            ufd,
            "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"initialize\"," ++
                "\"params\":{\"protocolVersion\":\"2025-06-18\"}}",
        );
        const resp = try recv_line(gpa, ufd);
        defer gpa.free(resp);
        try std.testing.expectEqual(@as(u32, 2), server.initialized_clients());
    }
}

test "mcp_server: read_only_tool advertises MCP readOnlyHint and destructiveHint annotations" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var server: McpServer = undefined;
    try server.start(gpa, io, .{
        .codemode_description = "ro-desc",
        .codemode_schema = "{\"type\":\"object\"}",
        .read_only_tool = true,
        .run_codemode = TestRunnerCtx.run_codemode_cb,
    });
    defer server.deinit();

    const fd = try connect_blocking(server.socket_path());
    defer fd_module.close(fd);
    try send_line(fd, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}");
    const resp = try recv_line(gpa, fd);
    defer gpa.free(resp);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, resp, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("result").?.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    const ann = tools[0].object.get("annotations").?.object;
    try std.testing.expect(ann.get("readOnlyHint").?.bool);
    try std.testing.expect(!ann.get("destructiveHint").?.bool);
}

test "mcp_server: format_tool_result emits MCP image blocks with labels and stays byte-identical when empty" {
    const gpa = std.testing.allocator;
    const plain = try format_tool_result(gpa, "7", "hello", false, &.{});
    defer gpa.free(plain);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"hello\"}],\"isError\":false}}",
        plain,
    );

    const imgs = [_]OwnedImage{
        .{
            .media_type = try gpa.dupe(u8, "image/png"),
            .data = try gpa.dupe(u8, "iVBORw=="),
            .label = try gpa.dupe(u8, "REF"),
        },
        .{
            .media_type = try gpa.dupe(u8, "image/gif"),
            .data = try gpa.dupe(u8, "R0lGOD=="),
            .label = &.{},
        },
    };
    var cr: CallResult = .{
        .text = try gpa.dupe(u8, "Attached images (in order): [1] REF · [2] a.gif"),
        .images = try gpa.dupe(OwnedImage, &imgs),
    };
    defer cr.deinit(gpa);

    const with_imgs = try format_tool_result(gpa, "8", cr.text, false, cr.images);
    defer gpa.free(with_imgs);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, with_imgs, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("result").?.object.get("content").?.array.items;
    // [main text, "[1] REF" label text, image 1, image 2 (no label)]
    try std.testing.expectEqual(@as(usize, 4), content.len);
    try std.testing.expectEqualStrings("text", content[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("[1] REF", content[1].object.get("text").?.string);
    try std.testing.expectEqualStrings("image", content[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("iVBORw==", content[2].object.get("data").?.string);
    try std.testing.expectEqualStrings("image/png", content[2].object.get("mimeType").?.string);
    try std.testing.expectEqualStrings("image", content[3].object.get("type").?.string);
    try std.testing.expectEqualStrings("image/gif", content[3].object.get("mimeType").?.string);
}
