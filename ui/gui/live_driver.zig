//! The debug-only live-window driver (docs/design/titan-testing.md section 8.2): an agent
//! drives a real window through JSON-RPC lines and gets L1 input ops, a tree query and a
//! screenshot. Three gates keep it out of a user's build:
//!
//! 1. Compile time: `Live` has declarations only when `builtin.mode == .debug` and the build
//!    passes `-Dlive_driver=true`. In any other build it is an empty struct, so no socket code
//!    is linked.
//! 2. Run time: nothing starts unless `YMIR_UI_DRIVER` is `socket:<path>` or `stdin`.
//! 3. Transport: a Unix socket of mode 0o600 in a directory of mode 0o700 that only the user
//!    can enter (also on Windows, where std gives AF_UNIX sockets; the directory ACL of the
//!    user profile limits the access there).
//!
//! The protocol decodes each request into an L1 `ymui.sim.InputOp` list or a query; the app
//! that serves it is a `Host` type with `inspect_tree`, `send_input`, `screenshot` and
//! `query_state`. This file imports no L3 code.

const std = @import("std");
const builtin = @import("builtin");
const ymui = @import("ymui");
const options = @import("live_driver_options");

const assert = std.debug.assert;
const sim = ymui.sim;
const native_os = builtin.os.tag;

/// True only in a debug build made with `-Dlive_driver=true`.
pub const enabled = builtin.mode == .debug and options.live_driver;

/// The environment variable that opts in at run time.
pub const ENV_NAME = "YMIR_UI_DRIVER";
/// The bytes of one request line, newline excluded.
pub const REQUEST_BYTES_MAX = 64 * 1024;
/// The input ops of one `send_input` request.
pub const OPS_MAX = 256;
/// The bytes of a socket path, NUL excluded: `sun_path` holds 104 bytes on Darwin and the
/// BSDs and 108 on Linux and Windows, one of them for the NUL.
pub const SOCKET_PATH_MAX: usize = switch (native_os) {
    .macos, .ios, .tvos, .watchos, .visionos, .freebsd, .netbsd, .openbsd, .dragonfly => 103,
    else => 107,
};

pub const Method = enum { inspect_tree, send_input, screenshot, query_state };

pub const Screenshot = struct { path: ?[]const u8 = null };

pub const Request = union(Method) {
    inspect_tree,
    send_input: []const sim.InputOp,
    screenshot: Screenshot,
    query_state,
};

pub const Parsed = struct { id: i64, request: Request };

pub const Transport = union(enum) {
    socket: []const u8,
    stdin,
};

pub const ConfigError = error{
    UnknownTransport,
    PathEmpty,
    PathRelative,
    PathTooLong,
    PathHasNul,
    PathHasNoParent,
    PathEndsInSeparator,
};

pub const ParseError = error{
    RequestTooLarge,
    BadJson,
    BadVersion,
    UnknownMethod,
    BadParams,
    TooManyOps,
    OutOfMemory,
};

/// JSON-RPC 2.0 error codes.
pub const ErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    host_error = -32000,
};

/// The transport of `YMIR_UI_DRIVER`, or null when it is not set (the driver stays off).
pub fn transport_from_env(environ: *const std.process.Environ.Map) ConfigError!?Transport {
    const value = environ.get(ENV_NAME) orelse return null;
    return try parse_transport(value);
}

pub fn parse_transport(value: []const u8) ConfigError!Transport {
    if (std.mem.eql(u8, value, "stdin")) return .stdin;
    const prefix = "socket:";
    if (!std.mem.startsWith(u8, value, prefix)) return error.UnknownTransport;
    const path = value[prefix.len..];
    try validate_socket_path(path);
    return .{ .socket = path };
}

/// An absolute path to a file (no trailing separator) that fits `sun_path` with its NUL and has
/// a parent directory.
pub fn validate_socket_path(path: []const u8) ConfigError!void {
    if (path.len == 0) return error.PathEmpty;
    if (std.mem.findScalar(u8, path, 0) != null) return error.PathHasNul;
    if (path.len > SOCKET_PATH_MAX) return error.PathTooLong;
    if (!std.fs.path.isAbsolute(path)) return error.PathRelative;
    if (std.fs.path.isSep(path[path.len - 1])) return error.PathEndsInSeparator;
    const parent = std.fs.path.dirname(path) orelse return error.PathHasNoParent;
    if (parent.len == 0) return error.PathHasNoParent;
}

const WireRequest = struct {
    jsonrpc: []const u8,
    id: i64,
    method: []const u8,
    params: std.json.Value = .null,
};

const SendInputParams = struct { ops: []const sim.InputOp };

/// Decodes one request line. The result lives in `arena`.
pub fn parse_request(arena: std.mem.Allocator, line: []const u8) ParseError!Parsed {
    var id: ?i64 = null;
    return parse_request_id(arena, line, &id);
}

/// Like `parse_request`, and sets `id` as soon as the line has one, so that an error reply
/// after that point can echo it.
fn parse_request_id(arena: std.mem.Allocator, line: []const u8, id: *?i64) ParseError!Parsed {
    if (line.len > REQUEST_BYTES_MAX) return error.RequestTooLarge;
    const wire = std.json.parseFromSliceLeaky(WireRequest, arena, line, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadJson,
        };
    id.* = wire.id;
    if (!std.mem.eql(u8, wire.jsonrpc, "2.0")) return error.BadVersion;
    const method = std.meta.stringToEnum(Method, wire.method) orelse return error.UnknownMethod;
    const request: Request = switch (method) {
        .inspect_tree => .inspect_tree,
        .query_state => .query_state,
        .send_input => blk: {
            const params = std.json.parseFromValueLeaky(
                SendInputParams,
                arena,
                wire.params,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.BadParams,
            };
            if (params.ops.len > OPS_MAX) return error.TooManyOps;
            break :blk .{ .send_input = params.ops };
        },
        .screenshot => blk: {
            if (wire.params == .null) break :blk .{ .screenshot = .{} };
            const params = std.json.parseFromValueLeaky(
                Screenshot,
                arena,
                wire.params,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.BadParams,
            };
            break :blk .{ .screenshot = params };
        },
    };
    return .{ .id = wire.id, .request = request };
}

fn parse_error_code(err: ParseError) ErrorCode {
    return switch (err) {
        error.BadJson, error.RequestTooLarge, error.OutOfMemory => .parse_error,
        error.BadVersion => .invalid_request,
        error.UnknownMethod => .method_not_found,
        error.BadParams, error.TooManyOps => .invalid_params,
    };
}

/// Answers one request line with one response line on `out`. `Host` has an `Error` set and
/// `inspect_tree(*Host, *Writer)`, `send_input(*Host, []const sim.InputOp) Error!u32`,
/// `screenshot(*Host, Screenshot, *Writer)` and `query_state(*Host, *Writer)`; each writes one
/// JSON value. A host failure becomes a JSON-RPC error, not a failed call.
pub fn handle_line(
    comptime Host: type,
    host: *Host,
    arena: std.mem.Allocator,
    line: []const u8,
    out: *std.Io.Writer,
) error{ WriteFailed, OutOfMemory }!void {
    var id: ?i64 = null;
    const parsed = parse_request_id(arena, line, &id) catch |err| {
        return write_error(out, id, parse_error_code(err), @errorName(err));
    };
    var result: std.Io.Writer.Allocating = .init(arena);
    const host_result = switch (parsed.request) {
        .inspect_tree => host.inspect_tree(&result.writer),
        .query_state => host.query_state(&result.writer),
        .screenshot => |shot| host.screenshot(shot, &result.writer),
        .send_input => |ops| if (host.send_input(ops)) |accepted|
            result.writer.print("{{\"accepted\":{d}}}", .{accepted})
        else |err|
            err,
    };
    host_result catch |err| {
        return write_error(out, parsed.id, .host_error, @errorName(err));
    };
    try out.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}\n", .{
        parsed.id,
        result.written(),
    });
}

fn write_error(
    out: *std.Io.Writer,
    id: ?i64,
    code: ErrorCode,
    message: []const u8,
) error{WriteFailed}!void {
    try out.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id) |value| try out.print("{d}", .{value}) else try out.writeAll("null");
    try out.print(",\"error\":{{\"code\":{d},\"message\":", .{@backingInt(code)});
    try std.json.Stringify.encodeJsonString(message, .{}, out);
    try out.writeAll("}}\n");
}

pub const ServeError = error{ WriteFailed, ReadFailed, OutOfMemory };

/// Serves request lines from `reader` until the end of the stream or `requests_max`.
pub fn serve(
    comptime Host: type,
    host: *Host,
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    requests_max: u32,
) ServeError!u32 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var served: u32 = 0;
    while (served < requests_max) : (served += 1) {
        _ = arena_state.reset(.retain_capacity);
        const maybe_line = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                try write_error(writer, null, .parse_error, "RequestTooLarge");
                try writer.flush();
                return served;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        const line = maybe_line orelse break;
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len == 0) continue;
        try handle_line(Host, host, arena_state.allocator(), trimmed, writer);
        try writer.flush();
    }
    return served;
}

/// The transport side: present only in the gated build (gate 1).
pub const Live = if (enabled) struct {
    pub const ListenError = ConfigError || std.Io.net.UnixAddress.ListenError ||
        std.Io.Dir.CreateDirError || std.Io.Dir.StatFileError ||
        std.Io.Dir.SetFilePermissionsError || error{ UnsafeDirectory, NameTooLong };

    /// Listens on `path` after the directory check: the parent is made 0o700 when missing and
    /// refused when it is a symbolic link or another user can enter it; the socket gets mode
    /// 0o600. A failure after the bind closes the server and removes the socket file.
    pub fn listen(io: std.Io, path: []const u8) ListenError!std.Io.net.Server {
        try validate_socket_path(path);
        const cwd = std.Io.Dir.cwd();
        const parent = std.fs.path.dirname(path) orelse return error.PathHasNoParent;
        if (native_os != .windows) {
            cwd.createDir(io, parent, .fromMode(0o700)) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => |rest| return rest,
            };
            // Do not follow a link: the check must apply to the directory the path names.
            const stat = try cwd.statFile(io, parent, .{ .follow_symlinks = false });
            if (stat.kind != .directory) return error.UnsafeDirectory;
            if (stat.permissions.toMode() & 0o077 != 0) return error.UnsafeDirectory;
        }
        const address = try std.Io.net.UnixAddress.init(path);
        var server = try address.listen(io, .{});
        errdefer {
            server.deinit(io);
            cwd.deleteFile(io, path) catch |err| {
                std.log.warn("live_driver: failed to remove socket {s}: {}", .{ path, err });
            };
        }
        if (native_os != .windows) {
            try cwd.setFilePermissions(io, path, .fromMode(0o600), .{});
        }
        return server;
    }
} else struct {};

const TestHost = struct {
    ops: std.ArrayList(sim.InputOp) = .empty,
    gpa: std.mem.Allocator,
    fail: bool = false,

    pub const Error = error{ OutOfMemory, WindowGone };

    pub fn inspect_tree(_: *TestHost, out: *std.Io.Writer) (Error || error{WriteFailed})!void {
        try out.writeAll("{\"role\":\"window\",\"children\":[]}");
    }

    pub fn query_state(_: *TestHost, out: *std.Io.Writer) (Error || error{WriteFailed})!void {
        try out.writeAll("{\"focused\":null}");
    }

    pub fn screenshot(
        host: *TestHost,
        shot: Screenshot,
        out: *std.Io.Writer,
    ) (Error || error{WriteFailed})!void {
        if (host.fail) return error.WindowGone;
        try out.print("{{\"path\":\"{s}\"}}", .{shot.path orelse "-"});
    }

    pub fn send_input(host: *TestHost, ops: []const sim.InputOp) Error!u32 {
        try host.ops.appendSlice(host.gpa, ops);
        return @intCast(ops.len);
    }
};

test "live_driver: the gate is debug plus the build flag, and the stub has no declarations" {
    try std.testing.expectEqual(builtin.mode == .debug and options.live_driver, enabled);
    if (!enabled) {
        try std.testing.expectEqual(0, @typeInfo(Live).@"struct".decl_names.len);
        try std.testing.expectEqual(0, @sizeOf(Live));
    }
}

test "live_driver: the transport comes only from the variable and checks the socket path" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try std.testing.expectEqual(@as(?Transport, null), try transport_from_env(&environ));
    try environ.put(ENV_NAME, "stdin");
    try std.testing.expectEqual(Transport.stdin, (try transport_from_env(&environ)).?);
    const socket_path = if (native_os == .windows)
        "C:\\ymir-ui\\driver.sock"
    else
        "/tmp/ymir-ui/driver.sock";
    const socket = try parse_transport("socket:" ++ socket_path);
    try std.testing.expectEqualStrings(socket_path, socket.socket);
    try std.testing.expectError(error.PathEndsInSeparator, validate_socket_path("/tmp/ymir/"));
    try std.testing.expectError(error.UnknownTransport, parse_transport("tcp:127.0.0.1:1"));
    try std.testing.expectError(error.PathEmpty, parse_transport("socket:"));
    try std.testing.expectError(error.PathRelative, validate_socket_path("run/driver.sock"));
    try std.testing.expectError(error.PathHasNul, validate_socket_path("/tmp/a\x00b"));
    const long: [SOCKET_PATH_MAX + 1]u8 = @splat('a');
    var path: [SOCKET_PATH_MAX + 1]u8 = long;
    path[0] = '/';
    try std.testing.expectError(error.PathTooLong, validate_socket_path(&path));
    try validate_socket_path(path[0..SOCKET_PATH_MAX]);
}

test "live_driver: requests decode into L1 input ops and dispatch to the host" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line =
        \\{"jsonrpc":"2.0","id":7,"method":"send_input","params":{"ops":[
    ++
        \\{"pointer_move":{"position":{"x":12,"y":8}}},
    ++
        \\{"pointer_press":{"position":{"x":12,"y":8}}},
    ++
        \\{"key":{"code":"tab"}},{"text":"hi"}]}}
    ;
    const parsed = try parse_request(arena, line);
    try std.testing.expectEqual(7, parsed.id);
    const ops = parsed.request.send_input;
    try std.testing.expectEqual(4, ops.len);
    try std.testing.expectEqual(12, ops[0].pointer_move.position.x);
    try std.testing.expectEqual(ymui.event.MouseButton.left, ops[1].pointer_press.button);
    try std.testing.expectEqual(ymui.event.KeyCode.tab, ops[2].key.code);
    try std.testing.expectEqualStrings("hi", ops[3].text);

    var host: TestHost = .{ .gpa = gpa };
    defer host.ops.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try handle_line(TestHost, &host, arena, line, &out.writer);
    try handle_line(
        TestHost,
        &host,
        arena,
        \\{"jsonrpc":"2.0","id":8,"method":"inspect_tree"}
    ,
        &out.writer,
    );
    host.fail = true;
    try handle_line(
        TestHost,
        &host,
        arena,
        \\{"jsonrpc":"2.0","id":9,"method":"screenshot","params":{"path":"/tmp/s.png"}}
    ,
        &out.writer,
    );
    try std.testing.expectEqual(4, host.ops.items.len);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":7,"result":{"accepted":4}}
        \\{"jsonrpc":"2.0","id":8,"result":{"role":"window","children":[]}}
        \\{"jsonrpc":"2.0","id":9,"error":{"code":-32000,"message":"WindowGone"}}
        \\
    , out.written());
}

test "live_driver: bad requests get JSON-RPC errors and the serve loop keeps going" {
    const gpa = std.testing.allocator;
    var host: TestHost = .{ .gpa = gpa };
    defer host.ops.deinit(gpa);
    var reader: std.Io.Reader = .fixed(
        \\not json
        \\{"jsonrpc":"1.0","id":1,"method":"inspect_tree"}
        \\{"jsonrpc":"2.0","id":2,"method":"delete_everything"}
        \\{"jsonrpc":"2.0","id":3,"method":"send_input","params":{"ops":[{"nope":1}]}}
        \\{"jsonrpc":"2.0","id":4,"method":"query_state"}
        \\
    );
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const served = try serve(TestHost, &host, gpa, &reader, &out.writer, 16);
    try std.testing.expectEqual(5, served);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"BadJson"}}
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"BadVersion"}}
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"UnknownMethod"}}
        \\{"jsonrpc":"2.0","id":3,"error":{"code":-32602,"message":"BadParams"}}
        \\{"jsonrpc":"2.0","id":4,"result":{"focused":null}}
        \\
    , out.written());
    try std.testing.expectEqual(0, host.ops.items.len);
}
test "live_driver: listen makes a 0o700 directory and a 0o600 socket and refuses unsafe parents" {
    if (comptime enabled and native_os != .windows) {
        try listen_checks();
    } else {
        return error.SkipZigTest;
    }
}

/// Runs only in the gated build; the paths stay under /tmp so that they fit `sun_path`.
fn listen_checks() !void {
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    var random: [6]u8 = undefined;
    io.random(&random);
    var root_buffer: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buffer, "/tmp/ymir-live-{s}", .{
        &std.fmt.bytesToHex(random, .lower),
    });
    try cwd.createDir(io, root, .fromMode(0o700));
    defer cwd.deleteTree(io, root) catch |err| {
        std.log.warn("live_driver: failed to clean test dir {s}: {}", .{ root, err });
    };

    var fresh_buffer: [128]u8 = undefined;
    const fresh = try std.fmt.bufPrint(&fresh_buffer, "{s}/fresh/driver.sock", .{root});
    var server = try Live.listen(io, fresh);
    defer server.deinit(io);
    const fresh_dir = std.fs.path.dirname(fresh).?;
    const dir_stat = try cwd.statFile(io, fresh_dir, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o700), dir_stat.permissions.toMode() & 0o777);
    const socket_stat = try cwd.statFile(io, fresh, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o600), socket_stat.permissions.toMode() & 0o777);

    var loose_buffer: [128]u8 = undefined;
    const loose_dir = try std.fmt.bufPrint(&loose_buffer, "{s}/loose", .{root});
    try cwd.createDir(io, loose_dir, .fromMode(0o755));
    try cwd.setFilePermissions(io, loose_dir, .fromMode(0o755), .{});
    var loose_path_buffer: [128]u8 = undefined;
    const loose = try std.fmt.bufPrint(&loose_path_buffer, "{s}/driver.sock", .{loose_dir});
    try std.testing.expectError(error.UnsafeDirectory, Live.listen(io, loose));

    var link_buffer: [128]u8 = undefined;
    const link_dir = try std.fmt.bufPrint(&link_buffer, "{s}/link", .{root});
    try cwd.symLink(io, fresh_dir, link_dir, .{});
    var link_path_buffer: [128]u8 = undefined;
    const linked = try std.fmt.bufPrint(&link_path_buffer, "{s}/driver.sock", .{link_dir});
    try std.testing.expectError(error.UnsafeDirectory, Live.listen(io, linked));
}
